#Requires -Version 5.1

# Uploads a built cask pkg to Intune as "macOS app (PKG)" (Graph beta macOSPkgApp):
#   1. app record (detection = the pkg's receipt id, pre-install script = check-brew.sh)
#   2. content version + file entry, encrypted upload to the Azure blob Intune hands out,
#      commit with the encryption keys, then point the app at the committed version
#   3. assignments: required -> RQ group, available -> AV group
# An app is recognised by its display name; "Managed by Intune-Homebrew | version=<v>" in
# its notes tells the tool which version it holds, so an unchanged app is not re-uploaded.

Import-Module (Join-Path $PSScriptRoot 'IntuneGraph.psm1')

$mobileAppsPath       = "deviceAppManagement/mobileApps"
$pkgAppType           = "microsoft.graph.macOSPkgApp"
$checkBrewScriptPath  = Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) "macos") "check-brew.sh"
$notesMarker          = "Managed by Intune-Homebrew"
# Shown as the app version in Intune. Detection ignores the version (brew keeps the app
# current), so a fixed label says "managed by brew" instead of a number that goes stale.
# The real built version lives in the notes, where the skip-unchanged check reads it.
$intuneVersionLabel   = "Homebrew"
$encryptionProfile    = "ProfileVersion1"
$keyLength            = 32
$ivLength             = 16
$hmacLength           = 32
$blockSizeBytes       = 4MB
$statePollSeconds     = 3
$statePollAttempts    = 60

# ---------------------------[ Encryption ]---------------------------

function Get-RandomBytes {
    param([int]$Count)
    $bytes = New-Object byte[] $Count
    $generator = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $generator.GetBytes($bytes) } finally { $generator.Dispose() }
    return , $bytes
}

function Protect-IntuneContent {
    # Intune's ProfileVersion1: AES-256-CBC (PKCS7) with a random key and IV; the uploaded
    # file is HMAC-SHA256(IV + ciphertext) + IV + ciphertext. Returns the encrypted bytes and
    # the fileEncryptionInfo the commit call needs.
    param([Parameter(Mandatory)][byte[]]$PlainBytes)

    $encryptionKey = Get-RandomBytes -Count $keyLength
    $macKey        = Get-RandomBytes -Count $keyLength
    $iv            = Get-RandomBytes -Count $ivLength

    $aes = [System.Security.Cryptography.Aes]::Create()
    try {
        $aes.Mode    = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $encryptor   = $aes.CreateEncryptor($encryptionKey, $iv)
        $cipherBytes = $encryptor.TransformFinalBlock($PlainBytes, 0, $PlainBytes.Length)
        $encryptor.Dispose()
    }
    finally {
        $aes.Dispose()
    }

    $ivAndCipher = New-Object byte[] ($ivLength + $cipherBytes.Length)
    [System.Array]::Copy($iv, 0, $ivAndCipher, 0, $ivLength)
    [System.Array]::Copy($cipherBytes, 0, $ivAndCipher, $ivLength, $cipherBytes.Length)

    $hmac = New-Object System.Security.Cryptography.HMACSHA256 (, $macKey)
    try { $mac = $hmac.ComputeHash($ivAndCipher) } finally { $hmac.Dispose() }

    $encryptedBytes = New-Object byte[] ($hmacLength + $ivAndCipher.Length)
    [System.Array]::Copy($mac, 0, $encryptedBytes, 0, $hmacLength)
    [System.Array]::Copy($ivAndCipher, 0, $encryptedBytes, $hmacLength, $ivAndCipher.Length)

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try { $fileDigest = $sha256.ComputeHash($PlainBytes) } finally { $sha256.Dispose() }

    return [PSCustomObject]@{
        Bytes          = $encryptedBytes
        EncryptionInfo = @{
            "@odata.type"        = "#microsoft.graph.fileEncryptionInfo"
            encryptionKey        = [Convert]::ToBase64String($encryptionKey)
            macKey               = [Convert]::ToBase64String($macKey)
            initializationVector = [Convert]::ToBase64String($iv)
            mac                  = [Convert]::ToBase64String($mac)
            profileIdentifier    = $encryptionProfile
            fileDigest           = [Convert]::ToBase64String($fileDigest)
            fileDigestAlgorithm  = "SHA256"
        }
    }
}

# ---------------------------[ Content upload ]---------------------------

function Send-AzureBlob {
    # PUT the bytes as block blob blocks to the SAS URI, then commit the block list.
    param([Parameter(Mandatory)][string]$SasUri, [Parameter(Mandatory)][byte[]]$Bytes)

    $blockIds = New-Object System.Collections.Generic.List[string]
    for ($offset = 0; $offset -lt $Bytes.Length; $offset += $blockSizeBytes) {
        $length = [Math]::Min($blockSizeBytes, $Bytes.Length - $offset)
        $block = New-Object byte[] $length
        [System.Array]::Copy($Bytes, $offset, $block, 0, $length)
        $blockId = [Convert]::ToBase64String([System.Text.Encoding]::ASCII.GetBytes($blockIds.Count.ToString("0000")))
        $blockIds.Add($blockId)
        Invoke-WebRequest -Uri "$SasUri&comp=block&blockid=$([uri]::EscapeDataString($blockId))" -Method Put `
            -Headers @{ "x-ms-blob-type" = "BlockBlob" } -Body $block -ContentType "application/octet-stream" -UseBasicParsing | Out-Null
    }

    $blockList = '<?xml version="1.0" encoding="utf-8"?><BlockList>' + (($blockIds | ForEach-Object { "<Latest>$_</Latest>" }) -join "") + '</BlockList>'
    Invoke-WebRequest -Uri "$SasUri&comp=blocklist" -Method Put -Body $blockList -ContentType "application/xml" -UseBasicParsing | Out-Null
}

function Wait-ContentFileState {
    # Polls the content file until uploadState is $SuccessState; throws on a *Failed state
    # or when Intune takes too long.
    param([Parameter(Mandatory)][string]$FilePath, [Parameter(Mandatory)][string]$SuccessState)

    for ($attempt = 1; $attempt -le $statePollAttempts; $attempt++) {
        $file = Invoke-IntuneGraphRequest -Path $FilePath
        if ($file.uploadState -eq $SuccessState) { return $file }
        if ($file.uploadState -like "*Failed" -or $file.uploadState -like "*TimedOut") {
            throw "Intune reports uploadState '$($file.uploadState)'."
        }
        Start-Sleep -Seconds $statePollSeconds
    }
    throw "Intune did not reach '$SuccessState' within $($statePollSeconds * $statePollAttempts)s."
}

function Publish-PkgContent {
    # New content version with the encrypted pkg, committed and set as the app's current one.
    param([Parameter(Mandatory)][string]$AppId, [Parameter(Mandatory)][string]$PackagePath)

    $plainBytes = [System.IO.File]::ReadAllBytes($PackagePath)
    $encrypted  = Protect-IntuneContent -PlainBytes $plainBytes
    $versionsPath = "$mobileAppsPath/$AppId/$pkgAppType/contentVersions"

    $contentVersionId = (Invoke-IntuneGraphRequest -Method POST -Path $versionsPath -Body @{}).id
    $fileBody = @{
        "@odata.type" = "#microsoft.graph.mobileAppContentFile"
        name          = Split-Path -Leaf $PackagePath
        size          = $plainBytes.Length
        sizeEncrypted = $encrypted.Bytes.Length
        manifest      = $null
        isDependency  = $false
    }
    $fileId   = (Invoke-IntuneGraphRequest -Method POST -Path "$versionsPath/$contentVersionId/files" -Body $fileBody).id
    $filePath = "$versionsPath/$contentVersionId/files/$fileId"

    $file = Wait-ContentFileState -FilePath $filePath -SuccessState "azureStorageUriRequestSuccess"
    Send-AzureBlob -SasUri $file.azureStorageUri -Bytes $encrypted.Bytes

    Invoke-IntuneGraphRequest -Method POST -Path "$filePath/commit" -Body @{ fileEncryptionInfo = $encrypted.EncryptionInfo } | Out-Null
    Wait-ContentFileState -FilePath $filePath -SuccessState "commitFileSuccess" | Out-Null

    $commitBody = @{ "@odata.type" = "#$pkgAppType"; committedContentVersion = $contentVersionId }
    Invoke-IntuneGraphRequest -Method PATCH -Path "$mobileAppsPath/$AppId" -Body $commitBody | Out-Null
}

# ---------------------------[ App record ]---------------------------

function Get-ManagedVersion {
    # The version noted at the last upload, or "" for apps this tool did not upload.
    param([string]$Notes)
    if (([string]$Notes) -match "$([regex]::Escape($notesMarker)).*\bversion=(\S+)") { return $Matches[1] }
    return ""
}

function Get-ManagedPkgToken {
    # Brew tokens of every PKG app this tool uploaded, read from the notes ("token=<token>").
    $tokens = @()
    foreach ($app in @(Get-IntuneGraphCollection -Path "$mobileAppsPath`?`$filter=isof('$pkgAppType')")) {
        if (([string]$app.notes) -match "$([regex]::Escape($notesMarker)).*\btoken=(\S+)") { $tokens += $Matches[1] }
    }
    return $tokens
}

function Find-PkgApp {
    # The macOS PKG app with that display name, or $null.
    param([Parameter(Mandatory)][string]$DisplayName)

    $filter = [uri]::EscapeDataString("displayName eq '$($DisplayName.Replace("'", "''"))'")
    $apps = @(Get-IntuneGraphCollection -Path "$mobileAppsPath`?`$filter=$filter")
    return @($apps | Where-Object { $_.'@odata.type' -eq "#$pkgAppType" }) | Select-Object -First 1
}

function New-PkgAppBody {
    # App metadata. Detection: the receipt our pkg leaves (com.intune-homebrew.<token>),
    # with "ignore version" - brew and update-brewapps keep the version current.
    param([Parameter(Mandatory)]$Build)

    $body = @{
        "@odata.type"          = "#$pkgAppType"
        displayName            = $Build.DisplayName
        description            = $(if ($Build.Description) { $Build.Description } else { $Build.DisplayName })
        publisher              = $Build.DisplayName
        informationUrl         = $Build.Homepage
        notes                  = "$notesMarker | token=$($Build.Token) | version=$($Build.Version)"
        fileName               = Split-Path -Leaf $Build.PackagePath
        primaryBundleId        = $Build.ReceiptId
        primaryBundleVersion   = $intuneVersionLabel
        includedApps           = @(@{
            "@odata.type" = "#microsoft.graph.macOSIncludedApp"
            bundleId      = $Build.ReceiptId
            bundleVersion = $intuneVersionLabel
        })
        ignoreVersionDetection = $true
        minimumSupportedOperatingSystem = @{ "@odata.type" = "#microsoft.graph.macOSMinimumOperatingSystem"; v15_0 = $true }
        preInstallScript       = @{
            "@odata.type"  = "#microsoft.graph.macOSAppScript"
            scriptContent  = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($checkBrewScriptPath))
        }
    }
    if ($Build.IconPath -and (Test-Path -Path $Build.IconPath)) {
        $body["largeIcon"] = @{
            "@odata.type" = "#microsoft.graph.mimeContent"
            type          = "image/png"
            value         = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($Build.IconPath))
        }
    }
    return $body
}

function Set-PkgAppAssignment {
    # Required -> RQ group, available -> AV group; assign replaces all assignments.
    param([Parameter(Mandatory)][string]$AppId, [string]$RequiredGroupId, [string]$AvailableGroupId)

    $assignments = @()
    foreach ($pair in @(@("required", $RequiredGroupId), @("available", $AvailableGroupId))) {
        if (-not $pair[1]) { continue }
        $assignments += @{
            "@odata.type" = "#microsoft.graph.mobileAppAssignment"
            intent        = $pair[0]
            target        = @{ "@odata.type" = "#microsoft.graph.groupAssignmentTarget"; groupId = $pair[1] }
        }
    }
    if ($assignments.Count -eq 0) { return }
    Invoke-IntuneGraphRequest -Method POST -Path "$mobileAppsPath/$AppId/assign" -Body @{ mobileAppAssignments = $assignments } | Out-Null
}

function Publish-PkgApp {
    # Creates the app or updates it to the built version (same Intune app, new content),
    # skips the upload when Intune already holds this version, then assigns the groups.
    # -Force uploads even then: a changed postinstall does not change the brew version.
    param([Parameter(Mandatory)]$Build, [string]$RequiredGroupId, [string]$AvailableGroupId, [switch]$Force)

    $name = $Build.DisplayName
    $existing = Find-PkgApp -DisplayName $name
    $body = New-PkgAppBody -Build $Build

    if ($null -eq $existing) {
        Write-Log "${name}: not in Intune - creating PKG app..." -Tag "Run"
        $appId = (Invoke-IntuneGraphRequest -Method POST -Path $mobileAppsPath -Body $body).id
        Write-Log "${name}: uploading $(Split-Path -Leaf $Build.PackagePath) (encrypted)..." -Tag "Run"
        Publish-PkgContent -AppId $appId -PackagePath $Build.PackagePath
    }
    elseif ((-not $Force) -and (Get-ManagedVersion -Notes $existing.notes) -eq $Build.Version) {
        $appId = $existing.id
        Write-Log "${name}: version $($Build.Version) already in Intune - upload skipped." -Tag "Ok"
    }
    else {
        $appId = $existing.id
        $previous = Get-ManagedVersion -Notes $existing.notes
        Write-Log "${name}: $(if ($previous) { "version $previous" } else { 'not uploaded by this tool' }) -> $($Build.Version) - updating..." -Tag "Run"
        Invoke-IntuneGraphRequest -Method PATCH -Path "$mobileAppsPath/$appId" -Body $body | Out-Null
        Publish-PkgContent -AppId $appId -PackagePath $Build.PackagePath
    }

    Set-PkgAppAssignment -AppId $appId -RequiredGroupId $RequiredGroupId -AvailableGroupId $AvailableGroupId
    Write-Log "${name}: deployed (detection: receipt $($Build.ReceiptId))." -Tag "Ok"
    return $appId
}

Export-ModuleMember -Function Publish-PkgApp, Get-ManagedPkgToken

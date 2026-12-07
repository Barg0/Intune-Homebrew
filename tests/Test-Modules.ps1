#Requires -Version 5.1
<#
.SYNOPSIS
    Offline self-test for FlatPackage.psm1 and BrewCatalog.psm1. Runs on 5.1 and 7, any OS.

.DESCRIPTION
    1. The Bom must match mkbom-root-only.bom byte for byte. That reference was made
       with bomutils: `mkbom -u 0 -g 80 <empty 0755 dir> mkbom-root-only.bom`
       (directory mtime 0x6AF96B69).
    2. A sample pkg is built and read back with a minimal xar reader: header, TOC
       checksum, per-file checksums, the empty receipt payload, and ./postinstall inside
       Scripts (mode 0100755, content unchanged).
    3. Cask parsing against saved API documents in fixtures/: app path and bundle id
       for a plain app cask, a renamed app (target) and a pkg-only cask; search ranking.
    4. The Intune shell-script body: exact script bytes, description hash, run settings.
    5. No exported function is shadowed by an alias from Microsoft.Graph.Authentication.
    Exits 0 when every check passes.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$modulesDirectory = Join-Path (Split-Path $PSScriptRoot -Parent) "modules"
Import-Module (Join-Path $modulesDirectory "FlatPackage.psm1") -Force
Import-Module (Join-Path $modulesDirectory "BrewCatalog.psm1") -Force
$fixturesDirectory = Join-Path $PSScriptRoot "fixtures"

$referenceBomPath     = Join-Path $PSScriptRoot "mkbom-root-only.bom"
$referenceBomTime     = 0x6AF96B69
$xarHeaderSize        = 28
$sha1Length           = 20
$cpioHeaderLength     = 76
$expectedScriptMode   = "100755"
$samplePostinstall    = "#!/bin/bash`necho 'it''s fine'`n"

$failureCount = 0

function Write-CheckResult {
    param([string]$Name, [bool]$IsPassed)
    if ($IsPassed) {
        Write-Host "[ pass ] $Name" -ForegroundColor Green
        return
    }
    Write-Host "[ FAIL ] $Name" -ForegroundColor Red
    $script:failureCount++
}

function Test-ByteArrayEqual {
    param([byte[]]$Left, [byte[]]$Right)
    if ($Left.Length -ne $Right.Length) { return $false }
    for ($position = 0; $position -lt $Left.Length; $position++) {
        if ($Left[$position] -ne $Right[$position]) { return $false }
    }
    return $true
}

function Get-BigEndianValue {
    param([byte[]]$Data, [int]$Offset, [int]$ByteCount)
    [uint64]$value = 0
    for ($position = 0; $position -lt $ByteCount; $position++) {
        $value = ($value -shl 8) -bor $Data[$Offset + $position]
    }
    return $value
}

function Get-Sha1Hex {
    param([byte[]]$Data)
    $sha1 = [System.Security.Cryptography.SHA1]::Create()
    try { return [System.BitConverter]::ToString($sha1.ComputeHash($Data)).Replace("-", "").ToLowerInvariant() }
    finally { $sha1.Dispose() }
}

function Expand-CompressedBytes {
    # $SkipBytes = 2 strips the zlib header so DeflateStream can read the raw stream.
    param([byte[]]$Data, [int]$SkipBytes, [switch]$Gzip)

    $sourceStream = New-Object System.IO.MemoryStream(, $Data)
    $sourceStream.Position = $SkipBytes
    $output = New-Object System.IO.MemoryStream
    try {
        if ($Gzip) { $decoder = New-Object System.IO.Compression.GZipStream($sourceStream, [System.IO.Compression.CompressionMode]::Decompress) }
        else       { $decoder = New-Object System.IO.Compression.DeflateStream($sourceStream, [System.IO.Compression.CompressionMode]::Decompress) }
        $decoder.CopyTo($output)
        $decoder.Dispose()
        return , $output.ToArray()
    }
    finally {
        $output.Dispose()
        $sourceStream.Dispose()
    }
}

function Get-ByteSlice {
    param([byte[]]$Data, [long]$Offset, [long]$Length)
    $slice = New-Object byte[] $Length
    [System.Array]::Copy($Data, $Offset, $slice, 0, $Length)
    return , $slice
}

# ---------------------------[ 1. Bom ]---------------------------
$expectedBom = [System.IO.File]::ReadAllBytes($referenceBomPath)
$actualBom   = New-RootOnlyBom -ModifiedTime $referenceBomTime
Write-CheckResult "Bom identical to mkbom reference" (Test-ByteArrayEqual $actualBom $expectedBom)

# ---------------------------[ 2. Package round trip ]---------------------------
$packagePath = Join-Path ([System.IO.Path]::GetTempPath()) ("flatpackage-test-{0}.pkg" -f [guid]::NewGuid())
try {
    New-FlatPackage -Path $packagePath -Identifier "test.flatpackage" -Version "1.0" -PostinstallContent $samplePostinstall
    $packageBytes = [System.IO.File]::ReadAllBytes($packagePath)
}
finally {
    if (Test-Path $packagePath) { Remove-Item $packagePath -Force }
}

$magic = [System.Text.Encoding]::ASCII.GetString($packageBytes, 0, 4)
Write-CheckResult "xar magic and header size" (($magic -eq "xar!") -and ((Get-BigEndianValue $packageBytes 4 2) -eq $xarHeaderSize))

$compressedTocLength   = Get-BigEndianValue $packageBytes 8 8
$uncompressedTocLength = Get-BigEndianValue $packageBytes 16 8
$compressedToc = Get-ByteSlice $packageBytes $xarHeaderSize $compressedTocLength
$tocBytes      = Expand-CompressedBytes -Data $compressedToc -SkipBytes 2
Write-CheckResult "TOC decompresses to declared length" ($tocBytes.Length -eq $uncompressedTocLength)

$heapStart = $xarHeaderSize + $compressedTocLength
$storedTocChecksum = Get-ByteSlice $packageBytes $heapStart $sha1Length
Write-CheckResult "TOC checksum matches heap" ((Get-Sha1Hex $compressedToc) -eq ([System.BitConverter]::ToString($storedTocChecksum).Replace("-", "").ToLowerInvariant()))

[xml]$toc = [System.Text.Encoding]::UTF8.GetString($tocBytes)
$archiveFiles = @{}
foreach ($fileNode in $toc.xar.toc.file) {
    $fileBytes = Get-ByteSlice $packageBytes ($heapStart + [long]$fileNode.data.offset) ([long]$fileNode.data.length)
    $archiveFiles[$fileNode.name] = $fileBytes
    Write-CheckResult "$($fileNode.name) checksum" ((Get-Sha1Hex $fileBytes) -eq $fileNode.data.'extracted-checksum'.'#text')
}
Write-CheckResult "Archive holds Bom, PackageInfo, Payload, Scripts" ((@($archiveFiles.Keys | Sort-Object) -join ",") -eq "Bom,PackageInfo,Payload,Scripts")

[xml]$packageInfo = [System.Text.Encoding]::UTF8.GetString($archiveFiles["PackageInfo"])
Write-CheckResult "PackageInfo names ./postinstall" ($packageInfo.'pkg-info'.scripts.postinstall.file -eq "./postinstall")
Write-CheckResult "payload goes to a dedicated folder, permissions untouched" (($packageInfo.'pkg-info'.'install-location' -eq "/Library/Application Support/intune-homebrew") -and ($packageInfo.'pkg-info'.'overwrite-permissions' -eq "false"))
$payloadText = [System.Text.Encoding]::ASCII.GetString((Expand-CompressedBytes -Data $archiveFiles["Payload"] -SkipBytes 0 -Gzip))
Write-CheckResult "payload holds only '.' (installs nothing)" (($payloadText.Contains(".`0")) -and -not ($payloadText -match "\./\w"))

$cpioBytes = Expand-CompressedBytes -Data $archiveFiles["Scripts"] -SkipBytes 0 -Gzip
$cpioText  = [System.Text.Encoding]::ASCII.GetString($cpioBytes)
$recordAt  = $cpioText.IndexOf("./postinstall`0") - $cpioHeaderLength
$mode      = $cpioText.Substring($recordAt + 18, 6)
$fileSize  = [Convert]::ToInt64($cpioText.Substring($recordAt + 65, 11), 8)
$nameSize  = [Convert]::ToInt32($cpioText.Substring($recordAt + 59, 6), 8)
$content   = [System.Text.Encoding]::UTF8.GetString($cpioBytes, $recordAt + $cpioHeaderLength + $nameSize, $fileSize)
Write-CheckResult "postinstall mode $expectedScriptMode" ($mode -eq $expectedScriptMode)
Write-CheckResult "postinstall content unchanged" ($content -eq $samplePostinstall)

# ---------------------------[ 3. Cask parsing ]---------------------------
$expectedCasks = @(
    @{ Fixture = "cask-firefox.json";      AppPath = "/Applications/Firefox.app";      BundleId = "org.mozilla.firefox" },
    @{ Fixture = "cask-bitcoin-core.json"; AppPath = "/Applications/Bitcoin Core.app"; BundleId = "org.bitcoinfoundation.Bitcoin-Qt" },
    @{ Fixture = "cask-teamviewer.json";   AppPath = "/Applications/TeamViewer.app";   BundleId = "com.teamviewer.TeamViewer" }
)
foreach ($expected in $expectedCasks) {
    $caskDocument = Get-Content -Path (Join-Path $fixturesDirectory $expected.Fixture) -Raw -Encoding UTF8 | ConvertFrom-Json
    $package = ConvertFrom-BrewCask -Cask $caskDocument
    Write-CheckResult "$($expected.Fixture) app path" ($package.AppPath -eq $expected.AppPath)
    Write-CheckResult "$($expected.Fixture) bundle id" ($package.BundleId -eq $expected.BundleId)
    Write-CheckResult "$($expected.Fixture) app path counts as known (brew names it)" ($package.IsAppPathKnown -eq $true)
}

$searchIndex = @(
    [PSCustomObject]@{ Token = "firefox@nightly"; Name = "Firefox Nightly"; Description = "Web browser"; Version = "1" },
    [PSCustomObject]@{ Token = "firefox";         Name = "Mozilla Firefox"; Description = "Web browser"; Version = "1" },
    [PSCustomObject]@{ Token = "librewolf";       Name = "LibreWolf";       Description = "Firefox fork"; Version = "1" },
    [PSCustomObject]@{ Token = "zoom";            Name = "Zoom";            Description = "Video calls";  Version = "1" }
)
$searchResult = @(Find-BrewPackage -Index $searchIndex -Query "Firefox" | ForEach-Object { $_.Token })
Write-CheckResult "search ranks exact, prefix, then description match" (($searchResult -join ",") -eq "firefox,firefox@nightly,librewolf")

$compactIndex = @(
    [PSCustomObject]@{ Token = "sevenzip"; Name = "sevenzip"; Description = "7-Zip is a file archiver with a high compression ratio"; Version = "1" },
    [PSCustomObject]@{ Token = "zoom";     Name = "Zoom";     Description = "Video calls"; Version = "1" }
)
$compactResult = @(Find-BrewPackage -Index $compactIndex -Query "7zip" | ForEach-Object { $_.Token })
Write-CheckResult "search ignores punctuation as last resort (7zip finds 7-Zip)" (($compactResult -join ",") -eq "sevenzip")

# ---------------------------[ 3b. Receipt ids ]---------------------------
# Identifiers allow letters, digits, "-" and "." only; tokens may carry "@" and "+".
$buildModule = Import-Module (Join-Path $modulesDirectory "AppBuild.psm1") -Force -PassThru
$expectedReceipts = [ordered]@{
    "firefox"           = "com.intune-homebrew.firefox"
    "firefox@esr"       = "com.intune-homebrew.firefox.at.esr"
    "nextpad++"         = "com.intune-homebrew.nextpad.plus.plus"
    "font-m+-nerd-font" = "com.intune-homebrew.font-m.plus-nerd-font"
}
foreach ($receiptToken in $expectedReceipts.Keys) {
    $receiptId = & $buildModule { param($token) ConvertTo-ReceiptId -Prefix "com.intune-homebrew" -Token $token } $receiptToken
    Write-CheckResult "receipt id for '$receiptToken' is $($expectedReceipts[$receiptToken])" ($receiptId -eq $expectedReceipts[$receiptToken])
}

$iconNames = @(& $buildModule { Get-IconFileName -Package ([PSCustomObject]@{ DisplayName = "Microsoft Visual Studio Code"; Token = "visual-studio-code" }) })
Write-CheckResult "icon names: display name first, then token" (($iconNames -join "|") -eq "microsoft_visual_studio_code.png|visual_studio_code.png")
$iconNamesSame = @(& $buildModule { Get-IconFileName -Package ([PSCustomObject]@{ DisplayName = "Zoom"; Token = "zoom" }) })
Write-CheckResult "icon names: no duplicate when both match" ($iconNamesSame.Count -eq 1)

# ---------------------------[ 4. Intune shell-script body ]---------------------------
$deployModule = Import-Module (Join-Path $modulesDirectory "IntuneDeploy.psm1") -Force -PassThru
$scriptBody = & $deployModule {
    $definition = $prerequisiteScripts | Where-Object { (Split-Path -Leaf $_.ScriptPath) -eq "install-homebrew.sh" }
    New-ShellScriptBody -DisplayName $definition.DisplayName -ScriptPath $definition.ScriptPath -Purpose $definition.Purpose
}
$installScriptPath = Join-Path (Join-Path (Split-Path $PSScriptRoot -Parent) "macos") "install-homebrew.sh"
$decodedScript = [System.Convert]::FromBase64String($scriptBody.scriptContent)
Write-CheckResult "shell-script body carries the exact script bytes" (Test-ByteArrayEqual $decodedScript ([System.IO.File]::ReadAllBytes($installScriptPath)))
$storedHash = & $deployModule { param($description) Get-StoredSha256 -Description $description } $scriptBody.description
$fileHash = (Get-FileHash -Path $installScriptPath -Algorithm SHA256).Hash.ToLowerInvariant()
Write-CheckResult "description hash round-trips to the file hash" ($storedHash -eq $fileHash)
Write-CheckResult "runs as root, daily, 3 retries" (($scriptBody.runAsAccount -eq "system") -and ($scriptBody.executionFrequency -eq "P1D") -and ($scriptBody.retryCount -eq 3))

# The tenant-side hash (body as Intune returns it) must equal the local file hash.
# Shape of GET deviceShellScripts/{id}?$expand=assignments (body + assignments in one answer).
$tenantScript = [PSCustomObject]@{
    scriptContent = $scriptBody.scriptContent
    assignments   = @([PSCustomObject]@{ target = [PSCustomObject]@{ "@odata.type" = "#microsoft.graph.allDevicesAssignmentTarget" } })
}
$tenantHash = & $deployModule { param($tenant, $body) Get-TenantScriptSha256 -TenantScript $tenant -Description $body.description } $tenantScript $scriptBody
Write-CheckResult "tenant script hash equals repo file hash" ($tenantHash -eq $fileHash)
$isAssigned = & $deployModule { param($tenant) Test-ScriptAssignment -TenantScript $tenant -Target $allDevicesTarget } $tenantScript
Write-CheckResult "All devices assignment recognised from the expanded answer" ($isAssigned -eq $true)

# ---------------------------[ 4b. Intune content encryption ]---------------------------
# ProfileVersion1: file = HMAC-SHA256(IV + ciphertext) + IV + AES-256-CBC ciphertext.
$pkgModule = Import-Module (Join-Path $modulesDirectory "IntunePkgApp.psm1") -Force -PassThru
$plainContent = [System.Text.Encoding]::UTF8.GetBytes("pkg bytes " * 500)
$protected = & $pkgModule { param($bytes) Protect-IntuneContent -PlainBytes $bytes } $plainContent
$encryptionInfo = $protected.EncryptionInfo
$cipherWithIv = Get-ByteSlice $protected.Bytes 32 ($protected.Bytes.Length - 32)
$hmacCheck = New-Object System.Security.Cryptography.HMACSHA256 (, [Convert]::FromBase64String($encryptionInfo.macKey))
Write-CheckResult "encrypted file starts with HMAC over IV + ciphertext" (Test-ByteArrayEqual (Get-ByteSlice $protected.Bytes 0 32) $hmacCheck.ComputeHash($cipherWithIv))
Write-CheckResult "mac in fileEncryptionInfo matches the file's HMAC" ($encryptionInfo.mac -eq [Convert]::ToBase64String((Get-ByteSlice $protected.Bytes 0 32)))
$aesCheck = [System.Security.Cryptography.Aes]::Create()
$decryptor = $aesCheck.CreateDecryptor([Convert]::FromBase64String($encryptionInfo.encryptionKey), [Convert]::FromBase64String($encryptionInfo.initializationVector))
$cipherOnly = Get-ByteSlice $protected.Bytes 48 ($protected.Bytes.Length - 48)
Write-CheckResult "decrypting gives the original bytes back" (Test-ByteArrayEqual $decryptor.TransformFinalBlock($cipherOnly, 0, $cipherOnly.Length) $plainContent)
$digestCheck = [System.Security.Cryptography.SHA256]::Create().ComputeHash($plainContent)
Write-CheckResult "fileDigest is SHA-256 of the original" ($encryptionInfo.fileDigest -eq [Convert]::ToBase64String($digestCheck))
Write-CheckResult "IV in the file equals initializationVector" ([Convert]::ToBase64String((Get-ByteSlice $protected.Bytes 32 16)) -eq $encryptionInfo.initializationVector)

# ---------------------------[ 4c. Update: tokens from the app notes ]---------------------------
$managedTokens = @(& $pkgModule {
    function Get-IntuneGraphCollection { param($Path)
        [PSCustomObject]@{ notes = "$notesMarker | token=firefox | version=1.0" }
        [PSCustomObject]@{ notes = "someone else's app" }
        [PSCustomObject]@{ notes = "$notesMarker | token=libreoffice@beta | version=2" }
    }
    Get-ManagedPkgToken
})
Write-CheckResult "managed tokens read from notes, foreign apps ignored ($($managedTokens -join ', '))" (($managedTokens -join ',') -eq 'firefox,libreoffice@beta')

# ---------------------------[ 5. No name clashes with the Graph module ]---------------------------
# Microsoft.Graph.Authentication exports aliases (e.g. Invoke-GraphRequest), and an alias
# beats a function of the same name - every call then silently goes to the Graph cmdlet.
if (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication) {
    Import-Module Microsoft.Graph.Authentication
    $ourFunctions = Get-ChildItem -Path $modulesDirectory -Filter *.psm1 | ForEach-Object {
        (Import-Module $_.FullName -Force -PassThru).ExportedFunctions.Keys
    }
    $shadowed = @($ourFunctions | Where-Object { (Get-Command -Name $_ -ErrorAction SilentlyContinue).CommandType -ne "Function" })
    Write-CheckResult "no exported function is shadowed by a Graph alias ($($shadowed -join ', '))" ($shadowed.Count -eq 0)

    # The call sites matter too: a call to an alias name goes to the Graph cmdlet.
    $graphAliases = @((Get-Module Microsoft.Graph.Authentication).ExportedAliases.Keys)
    $sourceFiles  = @(Get-ChildItem -Path $modulesDirectory -Filter *.psm1) + @(Get-Item (Join-Path (Split-Path $PSScriptRoot -Parent) "Start-IntuneHomebrew.ps1"))
    $aliasUses = foreach ($sourceFile in $sourceFiles) {
        $sourceText = [System.IO.File]::ReadAllText($sourceFile.FullName)
        foreach ($graphAlias in $graphAliases) {
            if ($sourceText -match "(?<![\w-])$([regex]::Escape($graphAlias))(?![\w-])") { "$($sourceFile.Name): $graphAlias" }
        }
    }
    $aliasUses = @($aliasUses)
    Write-CheckResult "no Graph alias used as a command in our code ($($aliasUses -join ', '))" ($aliasUses.Count -eq 0)
}
else {
    Write-Host "[ skip ] Microsoft.Graph.Authentication not installed - clash check skipped" -ForegroundColor DarkGray
}

if ($failureCount -gt 0) {
    Write-Host "$failureCount check(s) failed." -ForegroundColor Red
    exit 1
}
Write-Host "All checks passed." -ForegroundColor Green
exit 0

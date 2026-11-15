#Requires -Version 5.1

# Builds apps/<token>/ for one Homebrew token: postinstall, payload-free pkg, icon, info.json.
# Logs through Write-Log, which the entry script imports from Logging.psm1.

Import-Module (Join-Path $PSScriptRoot 'WebRequest.psm1')
Import-Module (Join-Path $PSScriptRoot 'BrewCatalog.psm1')
Import-Module (Join-Path $PSScriptRoot 'PostinstallTemplate.psm1')
Import-Module (Join-Path $PSScriptRoot 'FlatPackage.psm1')

$templatesDirectory    = Join-Path (Split-Path $PSScriptRoot -Parent) "templates"
$postinstallTemplate   = Join-Path $templatesDirectory "postinstall.sh"
$formulaTemplate       = Join-Path $templatesDirectory "formula-install.sh"
$intuneBrewLogosUri    = "https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Logos"
$syntheticBundlePrefix = "com.intune.brew"
$utf8NoBom             = New-Object System.Text.UTF8Encoding($false)
$configBooleanNames    = @("upgradeOnReinstall", "requireBrewTracking", "forceRebuild", "createAssignmentGroups")

function Get-BuildConfig {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -Path $Path)) {
        throw "Config file not found: $Path"
    }
    $config = Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    # [bool]"false" is $true in PowerShell, so a quoted value would silently flip the setting.
    foreach ($settingName in $configBooleanNames) {
        if ($config.$settingName -isnot [bool]) {
            throw "'$settingName' in '$Path' must be true or false (unquoted)."
        }
    }
    return $config
}

function ConvertTo-ReceiptId {
    # Receipt / pkg identifier "<prefix>.<token>". Identifiers allow only letters, digits,
    # "-" and "."; tokens may hold "@" (firefox@esr) and "+" (logi-options+) but never ".",
    # so a dot marks the escapes reversibly: "@" -> ".at.", "+" -> ".plus".
    # macos/update-brewapps.sh decodes the same way - keep both in sync.
    param([Parameter(Mandatory)][string]$Prefix, [Parameter(Mandatory)][string]$Token)
    return "$Prefix." + $Token.Replace("@", ".at.").Replace("+", ".plus")
}

function Resolve-BundleId {
    # Brew metadata first, then IntuneBrew's curated list, then a synthetic placeholder.
    param([Parameter(Mandatory)]$Package)

    if ($Package.Kind -ne "cask" -or $Package.BundleId) { return $Package.BundleId }

    $intuneBrewBundleId = Get-IntuneBrewBundleId -Token $Package.Token
    if ($intuneBrewBundleId) {
        Write-Log "[$($Package.Token)] Bundle id from IntuneBrew: $intuneBrewBundleId" -Tag "Debug"
        return $intuneBrewBundleId
    }

    $syntheticBundleId = "$syntheticBundlePrefix.$($Package.Token)"
    Write-Log "[$($Package.Token)] No bundle id - using placeholder $syntheticBundleId; set the real one in Intune." -Tag "Warn"
    return $syntheticBundleId
}

function New-PostinstallSettings {
    param([Parameter(Mandatory)]$Package, [Parameter(Mandatory)]$Config)

    return [ordered]@{
        CASK_TOKEN            = $Package.Token
        INSTALL_KIND          = $Package.Kind
        APP_NAME              = $Package.DisplayName
        APP_BUNDLE_PATH       = $Package.AppPath
        APP_PATH_KNOWN        = ([string]$Package.IsAppPathKnown).ToLowerInvariant()
        BUNDLE_ID             = $Package.BundleId
        UPGRADE_ON_REINSTALL  = ([string]$Config.upgradeOnReinstall).ToLowerInvariant()
        REQUIRE_BREW_TRACKING = ([string]$Config.requireBrewTracking).ToLowerInvariant()
        INSTALL_TIMEOUT       = [string]$Config.installTimeoutSeconds
    }
}

function Write-Utf8File {
    # LF, no BOM - required for the bash postinstall, harmless for JSON.
    param([string]$Path, [string]$Content)
    [System.IO.File]::WriteAllText($Path, ($Content -replace "`r`n", "`n"), $utf8NoBom)
}

function Get-IconFileName {
    # IntuneBrew logo file names to try, best first: display name, then token.
    param([Parameter(Mandatory)]$Package)
    # Each name in its own brackets: "," binds tighter than "+" and would glue them together.
    return @(
        (($Package.DisplayName.ToLowerInvariant() -replace ' ', '_') + ".png"),
        (($Package.Token -replace '-', '_') + ".png")
    ) | Select-Object -Unique
}

function Save-AppIcon {
    # IntuneBrew logo by display name ("Mozilla Firefox" -> mozilla_firefox.png), then by
    # token. Returns the icon path, or $null when IntuneBrew has none.
    param([Parameter(Mandatory)]$Package, [Parameter(Mandatory)][string]$AppDirectory)

    $iconPath = Join-Path $AppDirectory "icon.png"
    $logoNames = @(Get-IconFileName -Package $Package)

    try {
        foreach ($logoName in $logoNames) {
            if (Save-WebFile -Uri "$intuneBrewLogosUri/$logoName" -Path $iconPath) {
                Write-Log "[$($Package.Token)] Icon saved ($logoName)." -Tag "Ok"
                return $iconPath
            }
        }
        Write-Log "[$($Package.Token)] No IntuneBrew icon ($($logoNames -join ', ')) - Intune shows its default." -Tag "Info"
    }
    catch {
        Write-Log "[$($Package.Token)] Icon download failed: $($_.Exception.Message)" -Tag "Warn"
    }
    if (Test-Path -Path $iconPath) { Remove-Item -Path $iconPath -Force }
    return $null
}

function Get-IntuneDeploymentInfo {
    # How the app goes into Intune: casks as PKG apps, formulae as shell scripts.
    param([Parameter(Mandatory)]$Package)

    if ($Package.Kind -eq "cask") {
        return [ordered]@{
            appType          = "macOS app (PKG) - unmanaged type"
            displayName      = $Package.DisplayName
            publisher        = $Package.DisplayName
            preInstallScript = "macos/check-brew.sh (blocks until Homebrew is present)"
            ignoreAppVersion = $true
            installScope     = "Device (System)"
            detectionRule    = "Included apps: '$($Package.ReceiptId)' (receipt of this pkg), ignore version."
            prerequisites    = @("App - Homebrew shell script (Command Line Tools + Homebrew)")
        }
    }
    return [ordered]@{
        appType       = "macOS shell script"
        runAsAccount  = "system (root)"
        frequency     = "every 1 day (exits at once when installed)"
        maxRetries    = 3
        behaviour     = "Waits for Homebrew and for brew's lock, then brew install; budget 55 min."
        prerequisites = @("App - Homebrew shell script (Command Line Tools + Homebrew)")
    }
}

function New-FormulaScript {
    # Formula -> <AppDirectory>/app-<token>.sh, deployed as an Intune shell script.
    param([Parameter(Mandatory)]$Package, [Parameter(Mandatory)][string]$AppDirectory)

    $scriptPath = Join-Path $AppDirectory "app-$($Package.Token).sh"
    $settings = [ordered]@{ FORMULA_TOKEN = $Package.Token; APP_NAME = $Package.DisplayName }
    Write-Utf8File -Path $scriptPath -Content (New-PostinstallContent -TemplatePath $formulaTemplate -Settings $settings)
    return $scriptPath
}

function Write-AppInfoFile {
    param([Parameter(Mandatory)]$Package, [string]$DeploymentFileName, [string]$AppDirectory)

    $appInfo = [ordered]@{
        name        = $Package.DisplayName
        token       = $Package.Token
        kind        = $Package.Kind
        version     = $Package.Version
        receiptId   = $Package.ReceiptId
        bundleId    = $Package.BundleId
        appBundle   = $Package.AppName
        appPath     = $Package.AppPath
        file        = $DeploymentFileName
        homepage    = $Package.Homepage
        description = $Package.Description
        downloadUrl = $Package.DownloadUrl
        intune      = Get-IntuneDeploymentInfo -Package $Package
        builtAt     = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        builtBy     = "Start-IntuneHomebrew.ps1"
    }
    Write-Utf8File -Path (Join-Path $AppDirectory "info.json") -Content ($appInfo | ConvertTo-Json -Depth 5)
}

function New-AppPackage {
    # Builds <OutputDirectory>/<token>/ and returns what deploy needs: the brew package
    # fields plus PackagePath (casks), ScriptPath (formulae), IconPath, Summary. Throws on failure.
    param(
        [Parameter(Mandatory)][string]$AppToken,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$OutputDirectory
    )

    Write-Log "[$AppToken] Looking up Homebrew metadata..." -Tag "Get"
    $package = Get-BrewPackage -Token $AppToken
    if ($null -eq $package) {
        throw "'$AppToken' is neither a Homebrew cask nor a formula."
    }
    if (-not $package.Version) { $package.Version = "1.0" }
    $package.BundleId = Resolve-BundleId -Package $package

    Write-Log "[$AppToken] $($package.DisplayName) $($package.Version) ($($package.Kind))" -Tag "Get"

    $appDirectory    = Join-Path $OutputDirectory $AppToken
    $result = $package | Select-Object *, @{ Name = "PackagePath"; Expression = { $null } },
        @{ Name = "ScriptPath"; Expression = { $null } }, @{ Name = "IconPath"; Expression = { $null } },
        @{ Name = "Summary"; Expression = { "" } }

    if ($package.Kind -eq "formula") {
        # No .app, so no PKG detection: a formula goes to Intune as a shell script.
        New-Item -ItemType Directory -Path $appDirectory -Force | Out-Null
        $result.ScriptPath = New-FormulaScript -Package $package -AppDirectory $appDirectory
        $scriptFileName = Split-Path -Leaf $result.ScriptPath
        Write-AppInfoFile -Package $package -DeploymentFileName $scriptFileName -AppDirectory $appDirectory
        Write-Log "[$AppToken] $scriptFileName written (Intune shell script)." -Tag "Ok"
        $result.Summary = "apps/$AppToken/$scriptFileName [formula shell script v$($package.Version)]"
        return $result
    }

    $package | Add-Member -NotePropertyName ReceiptId -NotePropertyValue (ConvertTo-ReceiptId -Prefix $Config.packageIdentifierPrefix -Token $AppToken)
    $result | Add-Member -NotePropertyName ReceiptId -NotePropertyValue $package.ReceiptId
    Write-Log "[$AppToken] Detection: receipt $($package.ReceiptId) | app $($package.AppPath)" -Tag "Get"
    Write-Log "[$AppToken] Bundle id (guess, not used for detection): $($package.BundleId)" -Tag "Debug"
    # Fixed character list (not GetInvalidFileNameChars) so every OS produces the same name.
    $packageFileName = ($package.DisplayName -replace '[<>:"/\\|?* ]', '_') + ".pkg"
    $packagePath     = Join-Path $appDirectory $packageFileName
    $iconPath        = Join-Path $appDirectory "icon.png"
    $result.PackagePath = $packagePath

    if ((-not $Config.forceRebuild) -and (Test-Path -Path $packagePath)) {
        Write-Log "[$AppToken] $packageFileName exists - skipped (forceRebuild = false)." -Tag "Info"
        if (Test-Path -Path $iconPath) { $result.IconPath = $iconPath }
        $result.Summary = "apps/$AppToken/$packageFileName (existing, skipped)"
        return $result
    }

    $scriptsDirectory = Join-Path $appDirectory "scripts"
    New-Item -ItemType Directory -Path $scriptsDirectory -Force | Out-Null

    Write-Log "[$AppToken] Rendering postinstall..." -Tag "Debug"
    $settings = New-PostinstallSettings -Package $package -Config $Config
    $postinstallContent = New-PostinstallContent -TemplatePath $postinstallTemplate -Settings $settings
    Write-Utf8File -Path (Join-Path $scriptsDirectory "postinstall") -Content $postinstallContent

    Write-Log "[$AppToken] Writing $packageFileName..." -Tag "Run"
    New-FlatPackage -Path $packagePath -Identifier $package.ReceiptId -Version $package.Version -PostinstallContent $postinstallContent
    $packageSizeKb = [math]::Ceiling((Get-Item -Path $packagePath).Length / 1KB)
    Write-Log "[$AppToken] $packageFileName written ($packageSizeKb KB)." -Tag "Ok"

    $result.IconPath = Save-AppIcon -Package $package -AppDirectory $appDirectory
    Write-AppInfoFile -Package $package -DeploymentFileName $packageFileName -AppDirectory $appDirectory

    $result.Summary = "apps/$AppToken/ [$($package.Kind) $($package.ReceiptId) v$($package.Version)]"
    return $result
}

Export-ModuleMember -Function Get-BuildConfig, New-AppPackage

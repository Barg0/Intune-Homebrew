#Requires -Version 5.1

# Reads cask/formula metadata from the public Homebrew JSON API, so the build machine
# needs neither brew nor python. The API returns the same document as
# `brew info --json=v2` does per cask/formula.

Import-Module (Join-Path $PSScriptRoot 'WebRequest.psm1')

$brewApiBaseUri      = "https://formulae.brew.sh/api"
$intuneBrewAppsUri   = "https://raw.githubusercontent.com/ugurkocde/IntuneBrew/main/Apps"
$applicationsFolder  = "/Applications"
$formulaBinDirectory = "/opt/homebrew/bin"
$cleanupStanzaNames  = @("uninstall", "zap")

function Get-BaseName {
    param([string]$Path)
    return ($Path.TrimEnd('/') -split '/')[-1]
}

function Test-IsJsonObject {
    param($Value)
    return ($Value -is [System.Management.Automation.PSCustomObject])
}

function Get-CaskCleanupEntries {
    # Every object inside the cask's uninstall/zap stanzas, in artifact order.
    param([Parameter(Mandatory)]$Cask)

    foreach ($artifact in @($Cask.artifacts)) {
        if (-not (Test-IsJsonObject $artifact)) { continue }
        foreach ($stanzaName in $cleanupStanzaNames) {
            foreach ($entry in @($artifact.$stanzaName)) {
                if (Test-IsJsonObject $entry) { $entry }
            }
        }
    }
}

function Get-CaskAppArtifactBundle {
    # The installed .app from the cask's `app` artifact, honouring an optional target.
    param([Parameter(Mandatory)]$Cask)

    foreach ($artifact in @($Cask.artifacts)) {
        if (-not (Test-IsJsonObject $artifact) -or $null -eq $artifact.app) { continue }

        $sourceName = $null
        # The API puts a rename next to `app` ({"app": ["Thorium.app"], "target": "/Applications/Thorium Browser.app"});
        # older documents put it inside the list as {"target": ...}. Both are honoured.
        $targetPath = [string]$artifact.target
        foreach ($element in @($artifact.app)) {
            if ($element -is [string]) { $sourceName = $element }
            elseif ((Test-IsJsonObject $element) -and $element.target -and -not $targetPath) { $targetPath = [string]$element.target }
        }

        if ($targetPath) {
            if (-not $targetPath.StartsWith("/")) { $targetPath = "$applicationsFolder/$targetPath" }
            return [PSCustomObject]@{ Name = (Get-BaseName $targetPath); Path = $targetPath }
        }
        if ($sourceName) {
            $appName = Get-BaseName $sourceName
            return [PSCustomObject]@{ Name = $appName; Path = "$applicationsFolder/$appName" }
        }
    }
    return $null
}

function Get-CaskCleanupBundle {
    # pkg-only casks (TeamViewer, Zoom, Teams...) have no `app` artifact; their bundle
    # path is recoverable from the uninstall/zap delete or trash lists.
    param([Parameter(Mandatory)]$Cask)

    foreach ($entry in Get-CaskCleanupEntries -Cask $Cask) {
        foreach ($fieldName in @("delete", "trash")) {
            foreach ($candidate in @($entry.$fieldName)) {
                $candidatePath = [string]$candidate
                if ($candidatePath.EndsWith(".app") -and $candidatePath.Contains("$applicationsFolder/")) {
                    return [PSCustomObject]@{ Name = (Get-BaseName $candidatePath); Path = $candidatePath }
                }
            }
        }
    }
    return $null
}

function Get-CaskBundleId {
    # quit / bundle_id first, then the first non-wildcard pkgutil receipt id.
    param([Parameter(Mandatory)]$Cask)

    $cleanupEntries = @(Get-CaskCleanupEntries -Cask $Cask)

    foreach ($entry in $cleanupEntries) {
        foreach ($fieldName in @("quit", "bundle_id")) {
            $value = @($entry.$fieldName) | Select-Object -First 1
            if ($value) { return [string]$value }
        }
    }
    foreach ($entry in $cleanupEntries) {
        $receiptId = @($entry.pkgutil) | Select-Object -First 1
        if ($receiptId -and -not ([string]$receiptId).Contains("*")) { return [string]$receiptId }
    }
    return ""
}

function ConvertFrom-BrewCask {
    param([Parameter(Mandatory)]$Cask)

    $appBundle = Get-CaskAppArtifactBundle -Cask $Cask
    if ($null -eq $appBundle) { $appBundle = Get-CaskCleanupBundle -Cask $Cask }
    # Only a path brew itself names may be used to decide "app deleted"; a guessed one
    # could be wrong and would trigger a reinstall on every run.
    $isAppPathKnown = ($null -ne $appBundle)

    $displayName = @($Cask.name) | Select-Object -First 1
    if (-not $displayName) { $displayName = $Cask.token }

    # Rare casks expose neither; fall back to "<Display Name>.app" so Intune still has a target.
    if ($null -eq $appBundle) {
        $appName   = "$displayName.app"
        $appBundle = [PSCustomObject]@{ Name = $appName; Path = "$applicationsFolder/$appName" }
    }

    return [PSCustomObject]@{
        Token       = [string]$Cask.token
        Kind        = "cask"
        Version     = [string]$Cask.version
        DisplayName = [string]$displayName
        Description = [string]$Cask.desc
        Homepage    = [string]$Cask.homepage
        DownloadUrl = [string]$Cask.url
        AppName     = $appBundle.Name
        AppPath     = $appBundle.Path
        IsAppPathKnown = $isAppPathKnown
        BundleId    = Get-CaskBundleId -Cask $Cask
    }
}

function ConvertFrom-BrewFormula {
    param([Parameter(Mandatory)]$Formula)

    $displayName = $Formula.full_name
    if (-not $displayName) { $displayName = $Formula.name }

    return [PSCustomObject]@{
        Token       = [string]$Formula.name
        Kind        = "formula"
        Version     = [string]$Formula.versions.stable
        DisplayName = [string]$displayName
        Description = [string]$Formula.desc
        Homepage    = [string]$Formula.homepage
        DownloadUrl = [string]$Formula.urls.stable.url
        AppName     = ""
        AppPath     = "$formulaBinDirectory/$($Formula.name)"
        IsAppPathKnown = $false
        BundleId    = ""
    }
}

function Get-BrewPackage {
    # Looks the token up as a cask first, then as a formula (same order as brew itself).
    # Returns $null when it is neither.
    param([Parameter(Mandatory)][string]$Token)

    $cask = Get-WebJson -Uri "$brewApiBaseUri/cask/$Token.json"
    if ($null -ne $cask) { return ConvertFrom-BrewCask -Cask $cask }

    $formula = Get-WebJson -Uri "$brewApiBaseUri/formula/$Token.json"
    if ($null -ne $formula) { return ConvertFrom-BrewFormula -Formula $formula }

    return $null
}

function Get-IntuneBrewBundleId {
    # IntuneBrew keeps hand-curated bundle ids for casks whose metadata has none.
    param([Parameter(Mandatory)][string]$Token)

    $intuneBrewName = $Token.Replace('-', '_')
    $appDocument = Get-WebJson -Uri "$intuneBrewAppsUri/$intuneBrewName.json"
    if ($null -eq $appDocument) { return "" }
    return [string]$appDocument.bundleId
}

function Get-BrewSearchIndex {
    # Casks and formulae as slim search records (Token, Kind, Name, Description, Version).
    # A formula that shares a cask's token is left out: Get-BrewPackage builds the cask for that token.
    # shortcut: downloads cask.json (~20 MB) and formula.json (~32 MB) on every call, cache to disk if startup gets annoying.
    $casks = Get-WebJson -Uri "$brewApiBaseUri/cask.json"
    if ($null -eq $casks) { throw "Homebrew cask index not found at $brewApiBaseUri/cask.json." }
    $formulae = Get-WebJson -Uri "$brewApiBaseUri/formula.json"
    if ($null -eq $formulae) { throw "Homebrew formula index not found at $brewApiBaseUri/formula.json." }

    $caskTokens = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($cask in $casks) {
        $displayName = @($cask.name) | Select-Object -First 1
        if (-not $displayName) { $displayName = $cask.token }
        [void]$caskTokens.Add([string]$cask.token)
        [PSCustomObject]@{
            Token       = [string]$cask.token
            Kind        = "cask"
            Name        = [string]$displayName
            Description = [string]$cask.desc
            Version     = [string]$cask.version
        }
    }
    foreach ($formula in $formulae) {
        if ($caskTokens.Contains([string]$formula.name)) { continue }
        [PSCustomObject]@{
            Token       = [string]$formula.name
            Kind        = "formula"
            Name        = [string]$formula.name
            Description = [string]$formula.desc
            Version     = [string]$formula.versions.stable
        }
    }
}

function ConvertTo-CompactText {
    # Lower case, letters and digits only: "7-Zip" -> "7zip", "VS Code" -> "vscode".
    param([string]$Text)
    return ($Text.ToLowerInvariant() -replace '[^a-z0-9]', '')
}

function Find-BrewPackage {
    # Ranks matches: exact token, token prefix, name prefix, token/name contains, description
    # contains, then - last resort - the same ignoring punctuation and spaces ("7zip" -> "7-Zip").
    param(
        [Parameter(Mandatory)][object[]]$Index,
        [Parameter(Mandatory)][string]$Query,
        [int]$MaxResults = 50
    )

    $needle = $Query.Trim().ToLowerInvariant()
    if (-not $needle) { return @() }
    $compactNeedle = ConvertTo-CompactText $needle

    $rankedMatches = foreach ($entry in $Index) {
        $token = $entry.Token.ToLowerInvariant()
        $name  = $entry.Name.ToLowerInvariant()
        $rank = if ($token -eq $needle) { 0 }
            elseif ($token.StartsWith($needle)) { 1 }
            elseif ($name.StartsWith($needle)) { 2 }
            elseif ($token.Contains($needle) -or $name.Contains($needle)) { 3 }
            elseif ($entry.Description.ToLowerInvariant().Contains($needle)) { 4 }
            elseif ($compactNeedle -and (ConvertTo-CompactText "$token $name $($entry.Description)").Contains($compactNeedle)) { 5 }
            else { -1 }
        if ($rank -ge 0) { [PSCustomObject]@{ Rank = $rank; Entry = $entry } }
    }

    return @($rankedMatches | Sort-Object Rank, { $_.Entry.Token } | Select-Object -First $MaxResults | ForEach-Object { $_.Entry })
}

Export-ModuleMember -Function Get-BrewPackage, Get-IntuneBrewBundleId, ConvertFrom-BrewCask, Get-BrewSearchIndex, Find-BrewPackage

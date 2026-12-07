#Requires -Version 5.1
<#
.SYNOPSIS
    Builds Homebrew app packages for Intune and deploys Homebrew to Intune.

.DESCRIPTION
    Started from an interactive console it opens a menu: search Homebrew (casks and
    formulae), tick apps, build them, deploy the Homebrew prerequisites to Intune.

    Build: for every app token this writes apps/<token>/ - a payload-free <App>.pkg whose
    postinstall runs `brew install` as the Homebrew owner, icon.png, info.json and
    scripts/postinstall. Needs neither brew nor pkgbuild.

    Deploy: signs in to Microsoft Graph (browser) and makes sure the Homebrew prerequisites
    exist in Intune as shell scripts assigned to All devices - macos/install-homebrew.sh
    (Command Line Tools + Homebrew) and macos/update-brewapps.sh.

    Runs on Windows PowerShell 5.1 and PowerShell 7 (Windows, Linux, macOS).

.PARAMETER Token
    Build only this cask/formula token, no menu.

.PARAMETER NoMenu
    Build the config.json list without the menu (scheduled tasks, CI). The menu is also
    skipped automatically when input is redirected.

.PARAMETER Deploy
    No menu. Builds the requested apps (-Token or the config.json list), deploys the Homebrew
    prerequisites, then the apps (casks as PKG apps, formulae as shell scripts, with the
    macOS - SW - RQ/AV - <App> groups when createAssignmentGroups is true). Without any app
    it only deploys the prerequisites.

.PARAMETER Update
    No menu. Rebuilds every cask app this tool already uploaded to Intune and uploads it
    again, even when the brew version is unchanged (needed after a change to
    templates/postinstall.sh). Assignments stay as they are. With -Token: only that app.
    Formula scripts are compared by content, so -Deploy already updates them.

.PARAMETER UseDeviceCode
    Sign in with a device code instead of the browser (hosts without a browser, SSH).

.PARAMETER ConfigPath
    Build configuration. Defaults to config.json next to this script.

.EXAMPLE
    ./Start-IntuneHomebrew.ps1
.EXAMPLE
    ./Start-IntuneHomebrew.ps1 -Token teamviewer
.EXAMPLE
    ./Start-IntuneHomebrew.ps1 -Deploy
.EXAMPLE
    ./Start-IntuneHomebrew.ps1 -Update
#>
[CmdletBinding()]
param (
    [string]$Token,
    [switch]$NoMenu,
    [switch]$Deploy,
    [switch]$Update,
    [switch]$UseDeviceCode,
    [string]$ConfigPath = (Join-Path $PSScriptRoot "config.json")
)

$ErrorActionPreference = "Stop"

$modulesDirectory = Join-Path $PSScriptRoot "modules"
foreach ($moduleName in @("Logging", "WebRequest", "BrewCatalog", "AppBuild", "IntuneGraph", "IntuneDeploy", "IntunePkgApp", "ConsoleUi")) {
    Import-Module (Join-Path $modulesDirectory "$moduleName.psm1") -Force
}

$outputDirectory = Join-Path $PSScriptRoot "apps"
$scriptName      = "Start-IntuneHomebrew"

Initialize-Log -LogFileDirectory (Join-Path $PSScriptRoot "logs") -LogFileName "$(Get-Date -Format 'yyyy-MM-dd').log"
Write-Log "==================== Start ====================" -Tag "Start"
Write-Log "$([Environment]::MachineName) | $([Environment]::UserName) | $scriptName" -Tag "Info"
Write-Log "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))" -Tag "Debug"

# ---------------------------[ Intune ]---------------------------

function Connect-IntuneSession {
    # Signs in once per run, on first need. Returns $true when a Graph session exists.
    if ($null -ne (Get-IntuneConnection)) { return $true }
    try {
        Write-Log "Signing in to Microsoft Graph..." -Tag "Run"
        $connection = Connect-IntuneGraph -TenantId $config.tenantId -UseDeviceCode:$UseDeviceCode
        Write-Log "Signed in: $($connection.Account) | tenant $($connection.TenantId)" -Tag "Ok"
        return $true
    }
    catch {
        Write-Log "Sign-in failed: $($_.Exception.Message)" -Tag "Error"
        return $false
    }
}

function Get-TenantAppToken {
    # Tokens of the cask apps this tool already uploaded to the tenant; nothing on failure.
    if (-not (Connect-IntuneSession)) { return }
    try {
        $tokens = @(Get-ManagedPkgToken)
        Write-Log "Apps in Intune uploaded by this tool: $($tokens.Count)$(if ($tokens.Count -gt 0) { " ($($tokens -join ', '))" })" -Tag "Get"
        return $tokens
    }
    catch {
        Write-Log "Reading the apps in Intune failed: $($_.Exception.Message)" -Tag "Error"
    }
}

# Apps built this session but not yet deployed (token -> build result), for "Deploy built apps".
$script:pendingBuilds = [ordered]@{}

# Last known prerequisite state for the menu header; $null = not checked this session.
$script:prerequisiteSummary = $null

function Set-PrerequisiteSummary {
    # "up to date", or the scripts that need work: "App - Homebrew: outdated".
    param([object[]]$Statuses)

    $notReady = @($Statuses | Where-Object { $_.State -ne "ok" })
    if ($notReady.Count -eq 0) {
        $script:prerequisiteSummary = "up to date"
        return
    }
    $script:prerequisiteSummary = (@($notReady | ForEach-Object { "$($_.DisplayName): $($_.State)" }) -join ", ")
}

function Invoke-PrerequisiteCheck {
    # Read-only: compares the tenant's scripts with macos/*.sh, changes nothing.
    if (-not (Connect-IntuneSession)) { return "sign-in failed - see log" }
    try {
        $statuses = @(Get-PrerequisiteStatus)
    }
    catch {
        Write-Log "Prerequisite check failed: $($_.Exception.Message)" -Tag "Error"
        return "prerequisite check failed - see log"
    }

    foreach ($status in $statuses) {
        switch ($status.State) {
            "ok"         { Write-Log "$($status.DisplayName): up to date, assigned to All devices." -Tag "Ok" }
            "outdated"   { Write-Log "$($status.DisplayName): outdated (macos/$($status.FileName) changed) - deploy updates it." -Tag "Warn" }
            "unassigned" { Write-Log "$($status.DisplayName): not assigned to All devices - deploy assigns it." -Tag "Warn" }
            "missing"    { Write-Log "$($status.DisplayName): not in the tenant - deploy creates it." -Tag "Warn" }
        }
    }
    Set-PrerequisiteSummary -Statuses $statuses
    return "prerequisites checked"
}

function Invoke-PrerequisiteDeployment {
    # Returns IsDeployed plus a one-line Note for the menu status; logs the details.
    if (-not (Connect-IntuneSession)) {
        return [PSCustomObject]@{ IsDeployed = $false; Note = "sign-in failed - see log" }
    }
    try {
        $statuses = @(Publish-Prerequisite)
        Set-PrerequisiteSummary -Statuses $statuses
        $notReady = @($statuses | Where-Object { $_.State -ne "ok" })
        if ($notReady.Count -eq 0) {
            return [PSCustomObject]@{ IsDeployed = $true; Note = "Homebrew prerequisites deployed (All devices)" }
        }
        return [PSCustomObject]@{ IsDeployed = $false; Note = "prerequisites incomplete - see log" }
    }
    catch {
        Write-Log "Prerequisite deployment failed: $($_.Exception.Message)" -Tag "Error"
        return [PSCustomObject]@{ IsDeployed = $false; Note = "prerequisite deployment failed - see log" }
    }
}

# ---------------------------[ Interactive menu ]---------------------------

$menuToolkit        = "Intune-Homebrew"
$tokenColumnWidth   = 28
$script:searchIndex = $null

function Get-MenuStatus {
    param([System.Collections.Generic.List[string]]$Selection, [string]$Note)

    $selectedText = "none"
    if ($Selection.Count -gt 0) { $selectedText = $Selection -join ", " }
    $intuneText = "not signed in"
    $connection = Get-IntuneConnection
    if ($null -ne $connection) { $intuneText = "$($connection.Account)" }

    $prerequisiteText = "not checked"
    if ($null -ne $script:prerequisiteSummary) { $prerequisiteText = $script:prerequisiteSummary }

    $status = [ordered]@{
        selected = $selectedText
        config   = "$($configTokens.Count) apps in config.json"
        intune   = $intuneText
        prereqs  = $prerequisiteText
    }
    if ($script:pendingBuilds.Count -gt 0) { $status["built"] = "$(@($script:pendingBuilds.Keys) -join ', ') (not deployed)" }
    if ($Note) { $status["note"] = $Note }
    return $status
}

function Get-CachedSearchIndex {
    if ($null -eq $script:searchIndex) {
        Write-UiText -Text "  Loading the Homebrew catalog (casks + formulae, about 50 MB, once per session)..." -Key "muted"
        $script:searchIndex = @(Get-BrewSearchIndex)
    }
    return , $script:searchIndex
}

function Get-SearchResultDetail {
    # Casks become PKG apps, formulae shell scripts - say which on the row itself.
    param([Parameter(Mandatory)]$Result)

    $detail = "$($Result.Name) $($Result.Version) - $($Result.Description)"
    if ($Result.Kind -eq "formula") { return "[formula - shell script] $detail" }
    return $detail
}

function Update-Selection {
    # Applies the ticks of one multi-select blade: only the shown tokens change.
    param(
        [System.Collections.Generic.List[string]]$Selection,
        [string[]]$ShownTokens,
        [string[]]$ChosenTokens
    )

    foreach ($shownToken in $ShownTokens) {
        $isChosen = $ChosenTokens -contains $shownToken
        if ($isChosen -and -not $Selection.Contains($shownToken)) { $Selection.Add($shownToken) }
        if (-not $isChosen) { [void]$Selection.Remove($shownToken) }
    }
}

function Invoke-PackageSearch {
    # One search round: query, result list, ticks. Returns a note for the status line.
    param([System.Collections.Generic.List[string]]$Selection)

    Show-MenuHeader -Toolkit $menuToolkit -Title "Search Homebrew" -StatusLines (Get-MenuStatus -Selection $Selection)
    $query = Read-BladeText -Prompt "Search Homebrew (name, token or description)" -AllowBack
    if ([string]::IsNullOrWhiteSpace($query) -or (Test-MenuBack $query)) { return "" }

    try {
        $searchIndex = Get-CachedSearchIndex
    }
    catch {
        Write-Log "Homebrew catalog download failed: $($_.Exception.Message)" -Tag "Error"
        return "catalog download failed - see log"
    }

    $results = @(Find-BrewPackage -Index $searchIndex -Query $query)
    if ($results.Count -eq 0) { return "nothing matches '$query'" }

    $items = foreach ($result in $results) {
        [PSCustomObject]@{
            Id       = $result.Token
            Label    = $result.Token.PadRight($tokenColumnWidth)
            Detail   = Get-SearchResultDetail -Result $result
            Selected = $Selection.Contains($result.Token)
        }
    }
    $chosenTokens = Show-MultiSelectMenu -Toolkit $menuToolkit -Title "Search results" -Items $items `
        -StatusLines (Get-MenuStatus -Selection $Selection) `
        -Heading "$($results.Count) packages match '$query'" -HeadingHint "Tick the apps to build. Casks (GUI apps) become PKG apps, formulae (CLI tools) shell scripts." -AllowEmpty -AllowBack
    if ($null -eq $chosenTokens -or (Test-MenuBack $chosenTokens)) { return "" }

    Update-Selection -Selection $Selection -ShownTokens @($results | ForEach-Object { $_.Token }) -ChosenTokens $chosenTokens
    return "selection updated from '$query'"
}

function Edit-Selection {
    param([System.Collections.Generic.List[string]]$Selection)

    $currentTokens = $Selection.ToArray()
    $items = foreach ($selectedToken in $currentTokens) {
        [PSCustomObject]@{ Id = $selectedToken; Label = $selectedToken; Selected = $true }
    }
    $chosenTokens = Show-MultiSelectMenu -Toolkit $menuToolkit -Title "Review selection" -Items $items `
        -StatusLines (Get-MenuStatus -Selection $Selection) `
        -Heading "Selected apps" -HeadingHint "Untick to remove." -AllowEmpty -AllowBack
    if ($null -eq $chosenTokens -or (Test-MenuBack $chosenTokens)) { return "" }

    Update-Selection -Selection $Selection -ShownTokens $currentTokens -ChosenTokens $chosenTokens
    return "selection reviewed"
}

function Wait-MenuReturn {
    # Keeps the log lines of an action on screen until the user is done reading them.
    Write-Host ""
    [void](Read-BladeText -Prompt "Enter = back to the menu")
}

function New-MenuSection {
    # A heading row for Show-Menu (empty Label = blank line); never selectable.
    param([AllowEmptyString()][string]$Label)
    return [PSCustomObject]@{ Id = ""; Label = $Label; Separator = $true }
}

function Select-GroupToken {
    # Tick list of the apps about to be deployed: ticked = assignment groups created (when
    # missing) and assigned, unticked = uploaded without groups. Returns the ticked tokens
    # (possibly none), or $null for Backspace.
    param([Parameter(Mandatory)][string[]]$Tokens, [System.Collections.Generic.List[string]]$Selection)

    $labelWidth = ($Tokens | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum
    $items = foreach ($groupToken in $Tokens) {
        $detail = "groups named after the app"
        $known = $script:pendingBuilds[$groupToken]
        if ($null -ne $known -and $known.Kind -eq "cask") { $detail = "macOS - SW - RQ / AV - $($known.DisplayName)" }
        if ($null -ne $known -and $known.Kind -eq "formula") { $detail = "macOS - SW - RQ - $($known.DisplayName) (shell script: required only)" }
        [PSCustomObject]@{ Id = $groupToken; Label = $groupToken.PadRight($labelWidth); Detail = $detail; Selected = $false }
    }
    $groupTokens = Show-MultiSelectMenu -Toolkit $menuToolkit -Title "Deploy" -Items @($items) -StatusLines (Get-MenuStatus -Selection $Selection) `
        -Heading "Create assignment groups?" -HeadingHint "Ticked: groups created (if missing) and assigned. Not ticked: uploaded without groups." -AllowEmpty -AllowBack
    if ($null -eq $groupTokens -or (Test-MenuBack $groupTokens)) { return $null }
    return , @($groupTokens)
}

function Select-BuildTarget {
    # Main menu loop. Returns Tokens, Deploy (build only, or build and deploy) and GroupTokens
    # (apps that get assignment groups), or $null when the user leaves.
    # $Selection belongs to the caller, so it survives a build and the return to the menu.
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Selection,
        [string]$Note
    )
    $selection = $Selection
    $note = $Note

    while ($true) {
        $menuItems = @(
            (New-MenuSection -Label "Apps"),
            [PSCustomObject]@{ Id = "search"; Label = "Search Homebrew and select apps" }
        )
        if ($selection.Count -gt 0) {
            $menuItems += [PSCustomObject]@{ Id = "build-selected"; Label = "Build selected apps ($($selection.Count))" }
            $menuItems += [PSCustomObject]@{ Id = "deploy-selected"; Label = "Build and deploy selected apps to Intune ($($selection.Count))" }
            $menuItems += [PSCustomObject]@{ Id = "edit"; Label = "Review selection" }
        }
        if ($configTokens.Count -gt 0) {
            $menuItems += [PSCustomObject]@{ Id = "build-config"; Label = "Build all apps from config.json ($($configTokens.Count))" }
            $menuItems += [PSCustomObject]@{ Id = "deploy-config"; Label = "Build and deploy all apps from config.json ($($configTokens.Count))" }
        }
        $menuItems += New-MenuSection -Label ""
        $menuItems += New-MenuSection -Label "Intune"
        if ($script:pendingBuilds.Count -gt 0) {
            $menuItems += [PSCustomObject]@{ Id = "deploy-built"; Label = "Deploy built apps to Intune ($($script:pendingBuilds.Count))" }
        }
        $menuItems += [PSCustomObject]@{ Id = "update-apps"; Label = "Update apps already in Intune (rebuild + re-upload)" }
        $menuItems += [PSCustomObject]@{ Id = "check-prerequisites"; Label = "Check Homebrew prerequisites (read-only)" }
        $deployLabel = "Deploy Homebrew prerequisites (All devices)"
        if ($script:prerequisiteSummary -eq "up to date") { $deployLabel = "Deploy Homebrew prerequisites (up to date - nothing to do)" }
        $menuItems += [PSCustomObject]@{ Id = "deploy-prerequisites"; Label = $deployLabel }
        $menuItems += New-MenuSection -Label ""
        $menuItems += [PSCustomObject]@{ Id = "exit"; Label = "Exit" }

        $choice = Show-Menu -Toolkit $menuToolkit -Title "Main" -Items $menuItems `
            -StatusLines (Get-MenuStatus -Selection $selection -Note $note) -Heading "What do you want to do?"
        switch ($choice) {
            "search"               { $note = Invoke-PackageSearch -Selection $selection }
            "edit"                 { $note = Edit-Selection -Selection $selection }
            "check-prerequisites"  { $note = Invoke-PrerequisiteCheck; Wait-MenuReturn }
            "deploy-prerequisites" { $note = (Invoke-PrerequisiteDeployment).Note; Wait-MenuReturn }
            "build-selected"       { return [PSCustomObject]@{ Tokens = $selection.ToArray(); Deploy = $false; GroupTokens = @() } }
            "build-config"         { return [PSCustomObject]@{ Tokens = $configTokens; Deploy = $false; GroupTokens = @() } }
            "update-apps"          {
                $tenantTokens = @(Get-TenantAppToken)
                if ($tenantTokens.Count -gt 0) { return [PSCustomObject]@{ Tokens = $tenantTokens; Deploy = $true; GroupTokens = @(); Force = $true } }
                $note = "no apps to update - see log"
                Wait-MenuReturn
            }
            "deploy-built"         {
                $groupTokens = Select-GroupToken -Tokens @($script:pendingBuilds.Keys) -Selection $selection
                if ($null -ne $groupTokens) { return [PSCustomObject]@{ Tokens = @(); Deploy = $true; GroupTokens = $groupTokens } }
                $note = "deploy cancelled"
            }
            "deploy-selected"      {
                $groupTokens = Select-GroupToken -Tokens $selection.ToArray() -Selection $selection
                if ($null -ne $groupTokens) { return [PSCustomObject]@{ Tokens = $selection.ToArray(); Deploy = $true; GroupTokens = $groupTokens } }
                $note = "deploy cancelled"
            }
            "deploy-config"        {
                $groupTokens = Select-GroupToken -Tokens $configTokens -Selection $selection
                if ($null -ne $groupTokens) { return [PSCustomObject]@{ Tokens = $configTokens; Deploy = $true; GroupTokens = $groupTokens } }
                $note = "deploy cancelled"
            }
            default                { return $null }
        }
    }
}

# ---------------------------[ Build ]---------------------------

function Invoke-AppBuild {
    # Builds every token, logs a summary. Returns Builds (results for deploy) and FailedCount.
    param([Parameter(Mandatory)][string[]]$AppTokens)

    $builds     = New-Object System.Collections.Generic.List[object]
    $failedApps = New-Object System.Collections.Generic.List[string]
    Write-Log "Apps to build: $($AppTokens.Count) | output: $outputDirectory" -Tag "Info"
    New-Item -ItemType Directory -Path $outputDirectory -Force | Out-Null

    foreach ($appToken in $AppTokens) {
        Write-Host ""
        try {
            $builds.Add((New-AppPackage -AppToken $appToken -Config $config -OutputDirectory $outputDirectory))
        }
        catch {
            Write-Log "[$appToken] Build failed: $($_.Exception.Message)" -Tag "Error"
            $failedApps.Add($appToken)
        }
    }

    Write-Host ""
    Write-Log "Built: $($builds.Count) | failed: $($failedApps.Count)" -Tag "Info"
    foreach ($build in $builds)         { Write-Log "  $($build.Summary)" -Tag "Ok" }
    foreach ($failedApp in $failedApps) { Write-Log "  $failedApp" -Tag "Error" }
    return [PSCustomObject]@{ Builds = $builds.ToArray(); FailedCount = $failedApps.Count }
}

function Invoke-AppDeployment {
    # Prerequisites first - every app depends on Homebrew - then each built app: casks as
    # PKG apps, formulae as shell scripts. Apps in $GroupTokens get their groups (casks RQ +
    # AV, formulae RQ - shell scripts have no "available"); the rest is uploaded unassigned.
    # -Force (update): casks are uploaded even when Intune holds the same version.
    # Returns IsDeployed + Note.
    param(
        [Parameter(Mandatory)][object[]]$Builds,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$GroupTokens,
        [switch]$Force
    )

    Write-Host ""
    $prerequisites = Invoke-PrerequisiteDeployment
    if (-not $prerequisites.IsDeployed) {
        Write-Log "Apps not deployed: prerequisites not ready ($($prerequisites.Note))." -Tag "Error"
        return [PSCustomObject]@{ IsDeployed = $false; Note = "apps not deployed - prerequisites not ready" }
    }

    $failedTokens = New-Object System.Collections.Generic.List[string]
    foreach ($build in $Builds) {
        Write-Host ""
        try {
            $requiredGroupId  = $null
            $availableGroupId = $null
            if ($GroupTokens -contains $build.Token) {
                $requiredGroupId = Resolve-AssignmentGroup -Intent "RQ" -AppName $build.DisplayName -Token $build.Token
                if ($build.Kind -eq "cask") {
                    $availableGroupId = Resolve-AssignmentGroup -Intent "AV" -AppName $build.DisplayName -Token $build.Token
                }
            }
            elseif ($Force) {
                Write-Log "[$($build.Token)] Update - assignments stay as they are." -Tag "Info"
            }
            else {
                Write-Log "[$($build.Token)] No groups (not ticked) - uploaded unassigned." -Tag "Info"
            }
            if ($build.Kind -eq "cask") {
                Publish-PkgApp -Build $build -RequiredGroupId $requiredGroupId -AvailableGroupId $availableGroupId -Force:$Force | Out-Null
            }
            else {
                Publish-FormulaScript -Build $build -RequiredGroupId $requiredGroupId | Out-Null
            }
        }
        catch {
            Write-Log "[$($build.Token)] Deploy failed: $($_.Exception.Message)" -Tag "Error"
            $failedTokens.Add($build.Token)
        }
    }

    $deployedCount = $Builds.Count - $failedTokens.Count
    Write-Host ""
    if ($failedTokens.Count -gt 0) {
        Write-Log "Deployed: $deployedCount | failed: $($failedTokens -join ', ')" -Tag "Error"
        return [PSCustomObject]@{ IsDeployed = $false; Note = "deployed $deployedCount, failed $($failedTokens.Count)" }
    }
    Write-Log "Deployed: $deployedCount app(s) to Intune." -Tag "Ok"
    return [PSCustomObject]@{ IsDeployed = $true; Note = "deployed $deployedCount app(s)" }
}

# ---------------------------[ Main ]---------------------------

try {
    $config = Get-BuildConfig -Path $ConfigPath
}
catch {
    Write-Log "Config unreadable: $($_.Exception.Message)" -Tag "Error"
    Complete-Script -ExitCode 1
}

Enable-ModernTls

# An empty "apps": [] can come back as $null on 5.1; filter so the count is honest.
$configTokens = @($config.apps | Where-Object { $_ })
$appTokens = $configTokens
if ($Update) { $Deploy = $true }
if ($Update -and -not $Token) {
    $appTokens = @(Get-TenantAppToken)
    if ($appTokens.Count -eq 0) {
        Write-Log "Update: no app uploaded by this tool found in Intune - nothing to do." -Tag "Warn"
        Complete-Script -ExitCode 0
    }
}
elseif ($Token) {
    $appTokens = @($Token)
    Write-Log "Single app: $Token" -Tag "Info"
}
elseif ((-not $NoMenu) -and (-not $Deploy) -and (Test-InteractiveConsole)) {
    # Menu session: build, show the result, back to the menu - until Exit or Esc.
    $selection = New-Object System.Collections.Generic.List[string]
    $note = ""
    while ($true) {
        $menuChoice = Select-BuildTarget -Selection $selection -Note $note
        if ($null -eq $menuChoice) {
            Write-Log "Menu closed." -Tag "Info"
            Complete-Script -ExitCode 0
        }
        # No tokens + Deploy = "Deploy built apps": deploy what this session already built.
        $isDone = $true
        $note = ""
        if ($menuChoice.Tokens.Count -gt 0) {
            $buildResult = Invoke-AppBuild -AppTokens $menuChoice.Tokens
            foreach ($build in $buildResult.Builds) { $script:pendingBuilds[$build.Token] = $build }
            $note = "last build: $($buildResult.Builds.Count) built, $($buildResult.FailedCount) failed"
            $isDone = ($buildResult.FailedCount -eq 0)
        }
        if ($menuChoice.Deploy -and $script:pendingBuilds.Count -gt 0) {
            $deployResult = Invoke-AppDeployment -Builds @($script:pendingBuilds.Values) -GroupTokens $menuChoice.GroupTokens -Force:([bool]$menuChoice.Force)
            $note = (@($note, $deployResult.Note) | Where-Object { $_ }) -join "; "
            $isDone = $isDone -and $deployResult.IsDeployed
            if ($deployResult.IsDeployed) { $script:pendingBuilds.Clear() }
        }
        if ($isDone) { $selection.Clear() }
        Wait-MenuReturn
    }
}
if ($appTokens.Count -eq 0 -and -not $Deploy) {
    Write-Log "No apps in config.json - nothing to build (use the menu, -Token or -Deploy)." -Tag "Warn"
    Complete-Script -ExitCode 0
}

$failedCount = 0
$builds = @()
if ($appTokens.Count -gt 0) {
    $buildResult = Invoke-AppBuild -AppTokens $appTokens
    $failedCount = $buildResult.FailedCount
    $builds = $buildResult.Builds
}

$isDeployFailed = $false
if ($Deploy) {
    if ($builds.Count -gt 0) {
        # Without the menu, config.json decides: createAssignmentGroups true = groups for every app.
        $groupTokens = @()
        if ($config.createAssignmentGroups -and -not $Update) { $groupTokens = @($builds | ForEach-Object { $_.Token }) }
        $deployResult = Invoke-AppDeployment -Builds $builds -GroupTokens $groupTokens -Force:$Update
    }
    else {
        Write-Host ""
        $deployResult = Invoke-PrerequisiteDeployment
    }
    $deployTag = "Error"
    if ($deployResult.IsDeployed) { $deployTag = "Ok" }
    Write-Log "Deploy: $($deployResult.Note)" -Tag $deployTag
    $isDeployFailed = -not $deployResult.IsDeployed
}

if ($failedCount -gt 0 -or $isDeployFailed) {
    Complete-Script -ExitCode 1
}
Complete-Script -ExitCode 0

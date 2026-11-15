#Requires -Version 5.1

# Puts this repo's shell scripts into Intune and manages the assignment groups.
#   Prerequisites  macos/install-homebrew.sh, macos/update-brewapps.sh -> All devices
#   Formulae       apps/<token>/app-<token>.sh                        -> macOS - SW - RQ - <App>
# Shell scripts run as root, daily, 3 retries. A script is recognised by its display name;
# it counts as current when the SHA-256 of its body in Intune equals the local file (the
# hash stored in the description is the fallback when Graph returns no body).

Import-Module (Join-Path $PSScriptRoot 'IntuneGraph.psm1')

$macosDirectory   = Join-Path (Split-Path $PSScriptRoot -Parent) "macos"
$shellScriptsPath = "deviceManagement/deviceShellScripts"
$dailyFrequency   = "P1D"
$retryCount       = 3
$hashMarker       = "sha256:"
$mailNicknameMaxLength = 64

# Emoji built from code points: the guidelines keep .psm1 files ASCII-only, because
# Windows PowerShell 5.1 can misread non-ASCII characters in a script file.
$packageEmoji = [char]::ConvertFromUtf32(0x1F4E6)   # package
$refreshEmoji = [char]::ConvertFromUtf32(0x1F504)   # counterclockwise arrows

$allDevicesTarget = @{ "@odata.type" = "#microsoft.graph.allDevicesAssignmentTarget" }

$prerequisiteScripts = @(
    [PSCustomObject]@{
        DisplayName = "$packageEmoji App - Homebrew"
        ScriptPath  = Join-Path $macosDirectory "install-homebrew.sh"
        Purpose     = "Installs the Command Line Tools and Homebrew (official pkg, verified)."
    },
    [PSCustomObject]@{
        DisplayName = "$refreshEmoji Update - Homebrew Apps"
        ScriptPath  = Join-Path $macosDirectory "update-brewapps.sh"
        Purpose     = "Upgrades brew-managed formulae and casks."
    }
)

# ---------------------------[ Hashes ]---------------------------

function Get-FileSha256 {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -Path $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-StoredSha256 {
    # The hash written into the description at upload, or "" when there is none.
    param([string]$Description)
    $markerAt = ([string]$Description).LastIndexOf($hashMarker)
    if ($markerAt -lt 0) { return "" }
    return $Description.Substring($markerAt + $hashMarker.Length).Trim()
}

function Get-TenantScriptSha256 {
    # SHA-256 of the script body as Intune holds it - so edits made in the portal count as
    # changes too. Falls back to the hash stored in the description when Graph returns no body.
    param([Parameter(Mandatory)]$TenantScript, [string]$Description)

    if (-not $TenantScript.scriptContent) { return Get-StoredSha256 -Description $Description }

    $contentBytes = [Convert]::FromBase64String([string]$TenantScript.scriptContent)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        return [System.BitConverter]::ToString($sha256.ComputeHash($contentBytes)).Replace("-", "").ToLowerInvariant()
    }
    finally {
        $sha256.Dispose()
    }
}

# ---------------------------[ Shell scripts ]---------------------------

function Get-TenantScript {
    # The script with body and assignments in ONE request. Graph has no route for
    # deviceShellScripts/{id}/assignments ("No OData route exists"); $expand works.
    param([Parameter(Mandatory)][string]$ScriptId)
    return Invoke-IntuneGraphRequest -Path ("$shellScriptsPath/$ScriptId" + '?$expand=assignments')
}

function Test-ScriptAssignment {
    # True when the script carries an assignment to $Target (All devices, or one group).
    param([Parameter(Mandatory)]$TenantScript, [Parameter(Mandatory)][hashtable]$Target)

    $matching = @($TenantScript.assignments) | Where-Object {
        ($_.target.'@odata.type' -eq $Target["@odata.type"]) -and
        ((-not $Target.ContainsKey("groupId")) -or ($_.target.groupId -eq $Target["groupId"]))
    }
    return (@($matching).Count -gt 0)
}

function Get-ShellScriptState {
    # State of one script in the tenant: Id plus ok / outdated / unassigned / missing.
    # $Target = $null means "no assignment expected".
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$TenantScripts,
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][string]$ScriptPath,
        [hashtable]$Target
    )

    $existing = @($TenantScripts | Where-Object { $_.displayName -eq $DisplayName }) | Select-Object -First 1
    if ($null -eq $existing) { return [PSCustomObject]@{ Id = $null; State = "missing" } }

    $tenantScript = Get-TenantScript -ScriptId $existing.id
    $state = "ok"
    if ((Get-TenantScriptSha256 -TenantScript $tenantScript -Description $existing.description) -ne (Get-FileSha256 -Path $ScriptPath)) {
        $state = "outdated"
    }
    elseif (($null -ne $Target) -and -not (Test-ScriptAssignment -TenantScript $tenantScript -Target $Target)) {
        $state = "unassigned"
    }
    return [PSCustomObject]@{ Id = $existing.id; State = $state }
}

function New-ShellScriptBody {
    param([Parameter(Mandatory)][string]$DisplayName, [Parameter(Mandatory)][string]$ScriptPath, [string]$Purpose)

    return @{
        "@odata.type"               = "#microsoft.graph.deviceShellScript"
        displayName                 = $DisplayName
        description                 = "$Purpose Managed by Intune-Homebrew - edits in the portal are overwritten. $hashMarker$(Get-FileSha256 -Path $ScriptPath)"
        fileName                    = Split-Path -Leaf $ScriptPath
        scriptContent               = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($ScriptPath))
        runAsAccount                = "system"
        executionFrequency          = $dailyFrequency
        retryCount                  = $retryCount
        blockExecutionNotifications = $true
    }
}

function Set-ScriptAssignment {
    # assign replaces the whole assignment list, so repeating it is harmless.
    param([Parameter(Mandatory)][string]$ScriptId, [Parameter(Mandatory)][hashtable]$Target)

    $assignment = @{
        deviceManagementScriptAssignments = @(
            @{ "@odata.type" = "#microsoft.graph.deviceManagementScriptAssignment"; target = $Target }
        )
    }
    Invoke-IntuneGraphRequest -Method POST -Path "$shellScriptsPath/$ScriptId/assign" -Body $assignment | Out-Null
}

function Publish-ShellScript {
    # Creates or updates the script when it is missing or differs from $ScriptPath, then
    # assigns it to $Target (skipped when $Target is $null). Returns Id and State "ok".
    param(
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][string]$ScriptPath,
        [string]$Purpose,
        [hashtable]$Target,
        [string]$TargetName,
        [object[]]$TenantScripts
    )

    if ($null -eq $TenantScripts) { $TenantScripts = @(Get-IntuneGraphCollection -Path $shellScriptsPath) }
    $current = Get-ShellScriptState -TenantScripts $TenantScripts -DisplayName $DisplayName -ScriptPath $ScriptPath -Target $Target
    $scriptId = $current.Id

    if ($current.State -eq "ok") {
        Write-Log "${DisplayName}: up to date$(if ($TargetName) { ", assigned to $TargetName" })." -Tag "Ok"
        return [PSCustomObject]@{ Id = $scriptId; State = "ok" }
    }

    $body = New-ShellScriptBody -DisplayName $DisplayName -ScriptPath $ScriptPath -Purpose $Purpose
    if ($current.State -eq "missing") {
        Write-Log "${DisplayName}: missing - creating..." -Tag "Run"
        $scriptId = (Invoke-IntuneGraphRequest -Method POST -Path $shellScriptsPath -Body $body).id
    }
    elseif ($current.State -eq "outdated") {
        Write-Log "${DisplayName}: outdated ($(Split-Path -Leaf $ScriptPath) changed) - updating..." -Tag "Run"
        Invoke-IntuneGraphRequest -Method PATCH -Path "$shellScriptsPath/$scriptId" -Body $body | Out-Null
    }

    if ($null -ne $Target) {
        Write-Log "${DisplayName}: assigning to $TargetName..." -Tag "Run"
        Set-ScriptAssignment -ScriptId $scriptId -Target $Target
    }
    Write-Log "${DisplayName}: deployed$(if ($TargetName) { " and assigned to $TargetName" })." -Tag "Ok"
    return [PSCustomObject]@{ Id = $scriptId; State = "ok" }
}

# ---------------------------[ Prerequisites ]---------------------------

function Get-PrerequisiteStatus {
    # One object per prerequisite: DisplayName, FileName, Id, State (ok / outdated /
    # unassigned / missing). Read-only. Requires a Graph session (Connect-IntuneGraph).
    $tenantScripts = @(Get-IntuneGraphCollection -Path $shellScriptsPath)
    foreach ($definition in $prerequisiteScripts) {
        $current = Get-ShellScriptState -TenantScripts $tenantScripts -DisplayName $definition.DisplayName -ScriptPath $definition.ScriptPath -Target $allDevicesTarget
        [PSCustomObject]@{
            DisplayName = $definition.DisplayName
            FileName    = Split-Path -Leaf $definition.ScriptPath
            Id          = $current.Id
            State       = $current.State
        }
    }
}

function Publish-Prerequisite {
    # Creates or updates every prerequisite that is not current and assigns it to All
    # devices. Returns the status after the run.
    $tenantScripts = @(Get-IntuneGraphCollection -Path $shellScriptsPath)
    foreach ($definition in $prerequisiteScripts) {
        $result = Publish-ShellScript -DisplayName $definition.DisplayName -ScriptPath $definition.ScriptPath `
            -Purpose $definition.Purpose -Target $allDevicesTarget -TargetName "All devices" -TenantScripts $tenantScripts
        [PSCustomObject]@{
            DisplayName = $definition.DisplayName
            FileName    = Split-Path -Leaf $definition.ScriptPath
            Id          = $result.Id
            State       = $result.State
        }
    }
}

# ---------------------------[ Groups ]---------------------------

function Get-AssignmentGroupName {
    # "macOS - SW - RQ - <App>" (required) / "macOS - SW - AV - <App>" (available).
    param([Parameter(Mandatory)][ValidateSet("RQ", "AV")][string]$Intent, [Parameter(Mandatory)][string]$AppName)
    return "macOS - SW - $Intent - $AppName"
}

function Resolve-AssignmentGroup {
    # Id of the Entra security group with that display name; created when missing.
    param(
        [Parameter(Mandatory)][ValidateSet("RQ", "AV")][string]$Intent,
        [Parameter(Mandatory)][string]$AppName,
        [Parameter(Mandatory)][string]$Token
    )

    $groupName = Get-AssignmentGroupName -Intent $Intent -AppName $AppName
    $filter = [uri]::EscapeDataString("displayName eq '$($groupName.Replace("'", "''"))'")
    $existing = @(Get-IntuneGraphCollection -Path "groups?`$filter=$filter&`$select=id,displayName") | Select-Object -First 1
    if ($null -ne $existing) {
        Write-Log "Group '$groupName' exists." -Tag "Get"
        return $existing.id
    }

    # mailNickname: required even for security groups; letters, digits and "-" only.
    $mailNickname = ("macos-sw-$Intent-$Token".ToLowerInvariant() -replace '[^a-z0-9-]', '-')
    if ($mailNickname.Length -gt $mailNicknameMaxLength) { $mailNickname = $mailNickname.Substring(0, $mailNicknameMaxLength) }
    $body = @{
        displayName     = $groupName
        description     = "Intune-Homebrew: $AppName ($Token). Members get the app $(if ($Intent -eq 'RQ') { 'installed' } else { 'offered in Company Portal' })."
        mailEnabled     = $false
        mailNickname    = $mailNickname
        securityEnabled = $true
    }
    Write-Log "Group '$groupName' missing - creating..." -Tag "Run"
    $group = Invoke-IntuneGraphRequest -Method POST -Path "groups" -Body $body
    Write-Log "Group '$groupName' created." -Tag "Ok"
    return $group.id
}

# ---------------------------[ Formula scripts ]---------------------------

function Get-AppScriptDisplayName {
    # Intune name of an app delivered as shell script: "<package emoji> App - <AppName>".
    param([Parameter(Mandatory)][string]$AppName)
    return "$packageEmoji App - $AppName"
}

function Publish-FormulaScript {
    # Uploads apps/<token>/app-<token>.sh as "<package emoji> App - <AppName>"; assigned to
    # the RQ group when one is given (shell scripts have no "available").
    param([Parameter(Mandatory)]$Build, [string]$RequiredGroupId)

    $target = $null
    $targetName = ""
    if ($RequiredGroupId) {
        $target = @{ "@odata.type" = "#microsoft.graph.groupAssignmentTarget"; groupId = $RequiredGroupId }
        $targetName = Get-AssignmentGroupName -Intent "RQ" -AppName $Build.DisplayName
    }
    return Publish-ShellScript -DisplayName (Get-AppScriptDisplayName -AppName $Build.DisplayName) -ScriptPath $Build.ScriptPath `
        -Purpose "Installs the Homebrew formula $($Build.Token) (waits for Homebrew and brew's lock)." -Target $target -TargetName $targetName
}

Export-ModuleMember -Function Get-PrerequisiteStatus, Publish-Prerequisite, Get-AppScriptDisplayName, Resolve-AssignmentGroup, Get-AssignmentGroupName, Publish-FormulaScript

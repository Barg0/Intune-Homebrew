#Requires -Version 5.1

# Turns templates/postinstall.sh into the per-app postinstall: the marker line is
# replaced with bash variable assignments for the build-time settings.

$settingsMarker = "# @BUILD_SETTINGS@"

function ConvertTo-BashLiteral {
    # Single-quoted bash string; an embedded ' becomes '\'' (close, escaped quote, reopen).
    param([AllowEmptyString()][string]$Value)
    return "'" + $Value.Replace("'", "'\''") + "'"
}

function New-PostinstallContent {
    # $Settings is an ordered dictionary of VARIABLE_NAME = value. Returns LF-only text.
    param(
        [Parameter(Mandatory)][string]$TemplatePath,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Settings
    )

    $template = [System.IO.File]::ReadAllText($TemplatePath) -replace "`r`n", "`n"
    if (-not $template.Contains($settingsMarker)) {
        throw "Template '$TemplatePath' has no '$settingsMarker' line."
    }

    $assignmentLines = foreach ($variableName in $Settings.Keys) {
        "$variableName=$(ConvertTo-BashLiteral ([string]$Settings[$variableName]))"
    }

    return $template.Replace($settingsMarker, ($assignmentLines -join "`n"))
}

Export-ModuleMember -Function New-PostinstallContent

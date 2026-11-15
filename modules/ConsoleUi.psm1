#Requires -Version 5.1

# Interactive console menus in the style of HyperV-Scripts/New-Vhdx.ps1: fastfetch-like
# header (logo + facts), arrow-key blades, flicker-free repaint. Colours are the standard
# ConsoleColors, the same family Write-Log uses. Every blade answers with a value, $null
# (Esc = cancel) or the back marker (Backspace = one blade back, see Test-MenuBack).

$script:palette = @{
    fg = "White"; muted = "DarkGray"; accent = "Cyan"
    success = "Green"; danger = "Red"; warn = "Yellow"
}
$script:menuBackId      = "__back__"
$script:vtEnabled       = $false
$script:maxVisibleRows  = 16
$script:ruleWidth       = 62
$script:defaultWidth    = 80
$script:labelWidth      = 8

$keyEnter     = 13
$keyEscape    = 27
$keyBackspace = 8
$keySpace     = 32
$keyUp        = 38
$keyDown      = 40

# Homebrew mug, as tall as the info column beside it. Characters map to palette keys in
# Write-LogoLine: foam (~ ( ) .) white, bubbles (o) yellow, glass cyan.
$script:logoLines = @(
    "      .  ~   .  ~        ",
    "    .-~~~~~~~~~~~~~-.    ",
    "   ( ~   ~   ~   ~   )   ",
    "    |~~~~~~~~~~~~~~~|--. ",
    "    |  o     o    o |  | ",
    "    |     o     o   |  | ",
    "    |  o    o     o |  | ",
    "    |     o    o    |  | ",
    "    |  o     o    o |--' ",
    "    |    o     o    |    ",
    "    '---------------'    "
)
$script:logoWidth = 26

# ---------------------------[ Console capabilities ]---------------------------

function Enable-VirtualTerminal {
    # conhost on Windows renders ANSI only after ENABLE_VIRTUAL_TERMINAL_PROCESSING (0x4).
    if ($script:vtEnabled) { return }
    $script:vtEnabled = $true
    if ($env:OS -ne "Windows_NT") { return }

    try {
        $console = Add-Type -MemberDefinition @"
[DllImport("kernel32.dll", SetLastError=true)]
public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
"@ -Name IntuneBrewVtConsole -Namespace IntuneBrew -PassThru -ErrorAction Stop
        $outputHandle = $console::GetStdHandle(-11)
        $mode = [uint32]0
        if ($console::GetConsoleMode($outputHandle, [ref]$mode)) {
            [void]$console::SetConsoleMode($outputHandle, ($mode -bor 0x4))
        }
    }
    catch {
        # No VT on this host: Test-AnsiSupported decides, and Write-UiText still prints plain colours.
        $script:vtEnabled = $true
    }
}

function Test-AnsiSupported {
    if ($env:NO_COLOR) { return $false }
    try { if ($Host.UI.SupportsVirtualTerminal) { return $true } } catch { return $false }
    return [bool]($env:WT_SESSION -or $env:TERM_PROGRAM -or $env:TERM)
}

function Test-InteractiveConsole {
    # Arrow-key blades need RawUI.ReadKey on a real console: not ISE, no redirected input.
    try {
        if ($null -eq $Host.UI.RawUI) { return $false }
        if ($Host.Name -match "ISE") { return $false }
        return -not [Console]::IsInputRedirected
    }
    catch {
        return $false
    }
}

function Get-ConsoleWidth {
    try {
        $width = $Host.UI.RawUI.WindowSize.Width
        if ($width -gt 20) { return [int]$width }
    }
    catch {
        # No RawUI dimensions on this host.
        return $script:defaultWidth
    }
    return $script:defaultWidth
}

# ---------------------------[ Output ]---------------------------

function Write-UiText {
    # The one console write: takes a palette KEY, never a colour.
    param(
        [AllowEmptyString()][string]$Text = "",
        [string]$Key = "fg",
        [switch]$NoNewline
    )

    $color = [string]$script:palette[$Key]
    if (-not $color) { $color = $script:palette["fg"] }
    Write-Host $Text -NoNewline:$NoNewline -ForegroundColor $color
}

function Get-TruncatedText {
    param([string]$Text, [int]$MaxLength)
    if ($MaxLength -lt 4) { $MaxLength = 4 }
    if ($Text.Length -le $MaxLength) { return $Text }
    return $Text.Substring(0, $MaxLength - 3) + "..."
}

function Write-LogoLine {
    param([string]$Line)

    foreach ($character in $Line.ToCharArray()) {
        $paletteKey = switch ($character) {
            "~" { "fg" }
            "(" { "fg" }
            ")" { "fg" }
            "o" { "warn" }
            default { "accent" }
        }
        Write-UiText -Text ([string]$character) -Key $paletteKey -NoNewline
    }
}

function Write-InfoRow {
    # "label: value", values in one column, truncated so nothing wraps into the logo.
    param([string]$Label, [string]$Value, [int]$ReservedWidth)

    $labelCells = [Math]::Max($script:labelWidth, $Label.Length)
    $available  = (Get-ConsoleWidth) - 1 - $ReservedWidth - $labelCells - 2
    Write-UiText -Text ("{0,-$($script:labelWidth)}: " -f $Label) -Key "accent" -NoNewline
    Write-UiText -Text (Get-TruncatedText -Text $Value -MaxLength $available) -Key "fg"
}

function Show-MenuHeader {
    # Logo left, facts right. $StatusLines: ordered dictionary label -> value.
    param(
        [string]$Toolkit,
        [string]$Title,
        [System.Collections.IDictionary]$StatusLines
    )

    Enable-VirtualTerminal
    Clear-Host
    Write-Host ""

    $infoRows = New-Object System.Collections.Generic.List[object]
    $infoRows.Add(@("", $Toolkit))
    $infoRows.Add(@("menu", $Title))
    $infoRows.Add(@("", ""))
    if ($StatusLines -and $StatusLines.Count -gt 0) {
        foreach ($statusLabel in $StatusLines.Keys) {
            $infoRows.Add(@(([string]$statusLabel).ToLowerInvariant(), [string]$StatusLines[$statusLabel]))
        }
        $infoRows.Add(@("", ""))
    }
    $infoRows.Add(@("host", [Environment]::MachineName))
    $infoRows.Add(@("user", [Environment]::UserName))
    $infoRows.Add(@("shell", "PS $($PSVersionTable.PSVersion)"))

    $reservedWidth = $script:logoWidth + 5   # 2 indent + logo + 3 gap
    $rowCount = [Math]::Max($script:logoLines.Count, $infoRows.Count)
    for ($row = 0; $row -lt $rowCount; $row++) {
        Write-Host "  " -NoNewline
        if ($row -lt $script:logoLines.Count) { Write-LogoLine -Line $script:logoLines[$row].PadRight($script:logoWidth) }
        else { Write-Host (" " * $script:logoWidth) -NoNewline }
        Write-Host "   " -NoNewline

        if ($row -ge $infoRows.Count) { Write-Host ""; continue }
        $label = $infoRows[$row][0]
        $value = $infoRows[$row][1]
        if (-not $label -and -not $value) { Write-Host ""; continue }
        if (-not $label) { Write-UiText -Text $value -Key "fg"; continue }
        Write-InfoRow -Label $label -Value $value -ReservedWidth $reservedWidth
    }

    Write-Host ""
    Write-UiText -Text ("  " + ("-" * $script:ruleWidth)) -Key "muted"
    Write-Host ""
}

function Write-BladeLegend {
    param([string[]]$Keys = @(), [switch]$AllowBack)

    $parts = @($Keys)
    if ($AllowBack) { $parts += "Backspace back" }
    $parts += "Esc cancel"
    Write-UiText -Text ("  " + ("-" * $script:ruleWidth)) -Key "muted"
    Write-UiText -Text ("  " + ($parts -join "   ")) -Key "muted"
    Write-Host ""
}

function Write-BladeHeading {
    param([string]$Heading, [string]$HeadingHint)

    if (-not $Heading) { return }
    Write-UiText -Text "  $Heading" -Key "fg"
    if ($HeadingHint) { Write-UiText -Text "  $HeadingHint" -Key "muted" }
    Write-Host ""
}

# ---------------------------[ Flicker-free repaint ]---------------------------
# Header and heading are drawn once; each keypress rewinds the cursor to the anchor
# below them, erases downwards (ESC[0J) and redraws only the rows. Any host that cannot
# place the cursor, or a buffer that scrolled, falls back to a full redraw.

function New-MenuFrame {
    return @{ Anchor = $null; WindowTop = $null }
}

function Restore-MenuFrame {
    # Returns $true when the rows can be redrawn in place under the existing header.
    param([hashtable]$Frame)

    if ($null -eq $Frame.Anchor -or -not (Test-AnsiSupported)) { return $false }
    try {
        if ($Host.UI.RawUI.WindowPosition.Y -ne $Frame.WindowTop) { return $false }
        $Host.UI.RawUI.CursorPosition = $Frame.Anchor
        Write-Host ("{0}[0J" -f [char]27) -NoNewline
        return $true
    }
    catch {
        return $false
    }
}

function Save-MenuAnchor {
    param([hashtable]$Frame)
    try { $Frame.Anchor = $Host.UI.RawUI.CursorPosition }
    catch { $Frame.Anchor = $null }
}

function Save-MenuWindowTop {
    # Measured once the frame is complete, so a frame taller than the window settles
    # after the first paint instead of forcing a full redraw on every key.
    param([hashtable]$Frame)
    try { $Frame.WindowTop = [int]$Host.UI.RawUI.WindowPosition.Y }
    catch { $Frame.WindowTop = $null }
}

function Get-VisibleWindowStart {
    param([int]$Index, [int]$ItemCount)

    if ($ItemCount -le $script:maxVisibleRows) { return 0 }
    $windowStart = $Index - [Math]::Floor($script:maxVisibleRows / 2)
    $windowStart = [Math]::Max(0, $windowStart)
    return [Math]::Min($windowStart, $ItemCount - $script:maxVisibleRows)
}

function Write-MenuRow {
    # One row: caret + label in fg when current, indented muted label otherwise,
    # optional muted detail after the label.
    param([string]$Label, [string]$Detail, [bool]$IsCurrent)

    if ($IsCurrent) { Write-UiText -Text "  > " -Key "accent" -NoNewline }
    else { Write-Host "    " -NoNewline }

    $labelKey = "muted"
    if ($IsCurrent) { $labelKey = "fg" }
    if (-not $Detail) {
        Write-UiText -Text $Label -Key $labelKey
        return
    }
    Write-UiText -Text $Label -Key $labelKey -NoNewline
    $detailRoom = (Get-ConsoleWidth) - 1 - 4 - $Label.Length - 3
    Write-UiText -Text ("   " + (Get-TruncatedText -Text $Detail -MaxLength $detailRoom)) -Key "muted"
}

function Get-NextSelectableIndex {
    # Steps from $Index in direction $Step, wrapping, over Separator rows. Bounded by the
    # row count so a list of separators only cannot spin.
    param([object[]]$Items, [int]$Index, [int]$Step)

    $candidate = $Index
    for ($hop = 0; $hop -lt $Items.Count; $hop++) {
        $candidate = Get-WrappedIndex -Index $candidate -Step $Step -ItemCount $Items.Count
        if (-not $Items[$candidate].Separator) { return $candidate }
    }
    return $Index
}

function Get-WrappedIndex {
    param([int]$Index, [int]$Step, [int]$ItemCount)
    return (($Index + $Step) % $ItemCount + $ItemCount) % $ItemCount
}

# ---------------------------[ Blades ]---------------------------

function Test-MenuBack {
    param($Value)
    return ($Value -is [string] -and $Value -eq $script:menuBackId)
}

function Read-BladeText {
    # Typed answer read key by key: Enter answers, Esc returns $null, Backspace on an
    # empty field returns the back marker (only after a pause, so a held key that
    # empties the field does not also step back).
    param([string]$Prompt, [switch]$AllowBack)

    Write-UiText -Text "  ${Prompt}: " -Key "fg" -NoNewline
    $buffer = New-Object System.Text.StringBuilder
    $sinceBackspace = $null
    $backspaceRepeatMs = 400

    while ($true) {
        $key = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        $virtualKey = [int]$key.VirtualKeyCode

        if ($virtualKey -eq $keyEnter)  { Write-Host ""; return $buffer.ToString() }
        if ($virtualKey -eq $keyEscape) { Write-Host ""; return $null }
        if ($virtualKey -eq $keyBackspace) {
            $isRepeat = ($null -ne $sinceBackspace -and $sinceBackspace.ElapsedMilliseconds -lt $backspaceRepeatMs)
            if ($buffer.Length -gt 0) {
                [void]$buffer.Remove($buffer.Length - 1, 1)
                Write-Host ("{0} {0}" -f [char]8) -NoNewline
            }
            elseif ($AllowBack -and -not $isRepeat) {
                Write-Host ""
                return $script:menuBackId
            }
            $sinceBackspace = [System.Diagnostics.Stopwatch]::StartNew()
            continue
        }
        if ([int]$key.Character -ge $keySpace) {
            [void]$buffer.Append($key.Character)
            Write-Host $key.Character -NoNewline
        }
    }
}

function Show-Menu {
    # Single choice. $Items: objects with Id, Label and optional Detail. Returns the Id.
    # An item with Separator = $true is a section heading (its Label, accent) or, with an
    # empty Label, a blank line - drawn, never selectable.
    param(
        [string]$Toolkit,
        [string]$Title,
        [object[]]$Items,
        [System.Collections.IDictionary]$StatusLines,
        [string]$Heading,
        [string]$HeadingHint,
        [switch]$AllowBack
    )

    if (-not $Items -or $Items.Count -eq 0) { throw "Show-Menu requires at least one item." }

    $index = 0
    if ($Items[0].Separator) { $index = Get-NextSelectableIndex -Items $Items -Index 0 -Step 1 }
    $frame = New-MenuFrame
    while ($true) {
        if (-not (Restore-MenuFrame -Frame $frame)) {
            Show-MenuHeader -Toolkit $Toolkit -Title $Title -StatusLines $StatusLines
            Write-BladeHeading -Heading $Heading -HeadingHint $HeadingHint
            Save-MenuAnchor -Frame $frame
        }

        $windowStart = Get-VisibleWindowStart -Index $index -ItemCount $Items.Count
        $windowEnd   = [Math]::Min($windowStart + $script:maxVisibleRows, $Items.Count) - 1
        if ($windowStart -gt 0) { Write-UiText -Text "    ..." -Key "muted" }
        for ($row = $windowStart; $row -le $windowEnd; $row++) {
            if ($Items[$row].Separator) {
                if ($Items[$row].Label) { Write-UiText -Text "  $($Items[$row].Label)" -Key "accent" }
                else { Write-Host "" }
                continue
            }
            Write-MenuRow -Label $Items[$row].Label -Detail $Items[$row].Detail -IsCurrent ($row -eq $index)
        }
        if ($windowEnd -lt $Items.Count - 1) { Write-UiText -Text "    ..." -Key "muted" }

        Write-Host ""
        Write-BladeLegend -Keys @("Up/Down move", "Enter select") -AllowBack:$AllowBack
        Save-MenuWindowTop -Frame $frame

        $virtualKey = [int]$Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown").VirtualKeyCode
        switch ($virtualKey) {
            $keyUp        { $index = Get-NextSelectableIndex -Items $Items -Index $index -Step (-1) }
            $keyDown      { $index = Get-NextSelectableIndex -Items $Items -Index $index -Step 1 }
            $keyEnter     { return $Items[$index].Id }
            $keyEscape    { return $null }
            $keyBackspace { if ($AllowBack) { return $script:menuBackId } }
        }
    }
}

function Show-MultiSelectMenu {
    # Checkbox list. $Items: objects with Id, Label, optional Detail and Selected.
    # Returns the selected Ids (possibly empty with -AllowEmpty), $null, or the back marker.
    param(
        [string]$Toolkit,
        [string]$Title,
        [object[]]$Items,
        [System.Collections.IDictionary]$StatusLines,
        [string]$Heading,
        [string]$HeadingHint,
        [switch]$AllowEmpty,
        [switch]$AllowBack
    )

    if (-not $Items -or $Items.Count -eq 0) { throw "Show-MultiSelectMenu requires at least one item." }

    $isChecked = @{}
    foreach ($item in $Items) { $isChecked[[string]$item.Id] = [bool]$item.Selected }

    $index = 0
    $frame = New-MenuFrame
    while ($true) {
        if (-not (Restore-MenuFrame -Frame $frame)) {
            Show-MenuHeader -Toolkit $Toolkit -Title $Title -StatusLines $StatusLines
            Write-BladeHeading -Heading $Heading -HeadingHint $HeadingHint
            Save-MenuAnchor -Frame $frame
        }

        $windowStart = Get-VisibleWindowStart -Index $index -ItemCount $Items.Count
        $windowEnd   = [Math]::Min($windowStart + $script:maxVisibleRows, $Items.Count) - 1
        if ($windowStart -gt 0) { Write-UiText -Text "    ..." -Key "muted" }
        for ($row = $windowStart; $row -le $windowEnd; $row++) {
            $mark = "[ ]"
            if ($isChecked[[string]$Items[$row].Id]) { $mark = "[x]" }
            Write-MenuRow -Label "$mark  $($Items[$row].Label)" -Detail $Items[$row].Detail -IsCurrent ($row -eq $index)
        }
        if ($windowEnd -lt $Items.Count - 1) { Write-UiText -Text "    ..." -Key "muted" }

        $checkedCount = @($isChecked.Values | Where-Object { $_ }).Count
        Write-Host ""
        Write-UiText -Text "  $checkedCount of $($Items.Count) selected" -Key "muted"
        Write-BladeLegend -Keys @("Up/Down move", "Space toggle", "Enter continue") -AllowBack:$AllowBack
        Save-MenuWindowTop -Frame $frame

        $virtualKey = [int]$Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown").VirtualKeyCode
        switch ($virtualKey) {
            $keyUp    { $index = Get-WrappedIndex -Index $index -Step (-1) -ItemCount $Items.Count }
            $keyDown  { $index = Get-WrappedIndex -Index $index -Step 1 -ItemCount $Items.Count }
            $keySpace {
                $currentId = [string]$Items[$index].Id
                $isChecked[$currentId] = -not $isChecked[$currentId]
            }
            $keyEnter {
                $chosenIds = @($Items | Where-Object { $isChecked[[string]$_.Id] } | ForEach-Object { [string]$_.Id })
                if ($chosenIds.Count -gt 0 -or $AllowEmpty) {
                    # Comma: a bare empty array would unroll to $null, which reads as "cancelled".
                    return , $chosenIds
                }
            }
            $keyEscape    { return $null }
            $keyBackspace { if ($AllowBack) { return $script:menuBackId } }
        }
    }
}

Export-ModuleMember -Function Test-InteractiveConsole, Write-UiText, Show-MenuHeader, Read-BladeText, Show-Menu, Show-MultiSelectMenu, Test-MenuBack

# PowerShell Script Development Guidelines

> Rules for any AI coding assistant (Claude Code, Cursor, etc.) generating or editing PowerShell scripts in this repo. Follow every rule below — there are no exceptions unless explicitly noted.

---

## 1. Version Compatibility — PowerShell 5.1 & 7

**All scripts must run unmodified on Windows PowerShell 5.1 *and* PowerShell 7.** Compatible means "not exclusive" — a script written for 5.1 must also execute cleanly on 7. Never use a 7-only feature unless the script is explicitly out of scope for 5.1.

### 1.1 Language features that only exist in PowerShell 7 — do not use

| Feature | Example (forbidden) | 5.1-safe replacement |
|---|---|---|
| Ternary operator | `$x = $cond ? "a" : "b"` | `if ($cond) { $x = "a" } else { $x = "b" }` |
| Null-coalescing operator | `$x = $a ?? $b` | `$x = if ($null -ne $a) { $a } else { $b }` |
| Null-coalescing assignment | `$x ??= $b` | `if ($null -eq $x) { $x = $b }` |
| Null-conditional member access | `$obj?.Property` | `if ($null -ne $obj) { $obj.Property }` |
| Pipeline chain operators | `Get-Thing \|\| Write-Host "fail"` | `if (-not (Get-Thing)) { Write-Host "fail" }` |
| `ForEach-Object -Parallel` | `... \| ForEach-Object -Parallel {...}` | Sequential `ForEach-Object` or PowerShell jobs |
| `-ErrorVariable`/`$PSNativeCommandUseErrorActionPreference` type 7.x switches | — | Standard `try/catch` + `$ErrorActionPreference` |
| New operators added in 7.x (`&&`, `\|\|` as statement separators) | `cmd1 && cmd2` | `if ((cmd1)) { cmd2 }` |

### 1.2 Cmdlets removed in PowerShell 7 — do not use

These exist in 5.1 but were removed from PowerShell 7, so using them breaks cross-version compatibility in the *other* direction:

- `Get-WmiObject` → use `Get-CimInstance` instead (works on both 5.1 and 7)
- `Get-EventLog` → use `Get-WinEvent` instead
- `Add-Computer`, `Checkpoint-Computer`, `Enable-ComputerRestore`, `Disable-ComputerRestore`
- `Add-PSSnapin`, `Get-PSSnapin`, `Remove-PSSnapin`, `Export-Console`
- PowerShell Workflow (`workflow { }` blocks) — not supported at all in PS7

**Rule of thumb:** if a cmdlet is Windows-only *and* has a `Cim`-based or otherwise modern equivalent, always use the modern equivalent.

### 1.3 "No special characters" — encoding rules

This is the most common way a script silently breaks on 5.1 while working fine on 7:

- **Save every script file as UTF-8 with BOM.** Windows PowerShell 5.1 assumes the system's ANSI code page when a script has no BOM, so any non-ASCII character (curly quotes `’ “ ”`, em dashes `—`, accented letters, emoji) can be misread or throw a parse error. PowerShell 7 defaults to UTF-8 and doesn't have this problem — but the script still has to work on 5.1.
- **Use plain ASCII punctuation only:** straight quotes `'` `"`, regular hyphens `-`, and `...` instead of `…`.
- **No emoji, no box-drawing characters, no smart/curly quotes** anywhere in code, comments, or output strings.
- Be careful with `Out-File` / `Set-Content -Encoding UTF8`: in 5.1 this **writes a BOM**, in 7 it does **not**. If a downstream tool cares about BOM presence, pin the encoding explicitly (e.g. `[System.Text.UTF8Encoding]::new($false)`) rather than relying on the cmdlet default.
- Console output encoding also differs between hosts — never assume a specific code page is active; stick to ASCII in anything written to the console or log file.

### 1.4 Practical compatibility checklist

Before considering a script done, verify:

- [ ] No ternary, null-coalescing, or null-conditional operators
- [ ] No `ForEach-Object -Parallel`
- [ ] No removed-in-7 cmdlets (`Get-WmiObject`, `Get-EventLog`, PSSnapins, Workflow)
- [ ] File saved as UTF-8 with BOM
- [ ] No smart quotes, em dashes, emoji, or other non-ASCII characters anywhere
- [ ] `#Requires -Version 5.1` at the top (never `#Requires -Version 7.0` unless the script is intentionally 7-only and documented as such)
- [ ] Manually reasoned through: "would this line behave identically on `powershell.exe` and `pwsh.exe`?"

---

## 2. Naming Conventions

### 2.1 Functions and cmdlet-style names
Must strictly follow the official **[PowerShell Approved Verbs](https://learn.microsoft.com/en-us/powershell/scripting/developer/cmdlet/approved-verbs-for-windows-powershell-commands?view=powershell-7.5)** (`Get-`, `Set-`, `New-`, `Remove-`, `Test-`, etc.). No exceptions.

### 2.2 Variables
All variables must use camelCase in this exact form: **`$lowerUpperCases`** (e.g. `$userName`, `$logFilePath`, `$isEnabled`). No exceptions.

---

## 3. Clean Code Practices

- **Meaningful names.** Descriptive names for variables, functions, and parameters. No single-letter names or cryptic abbreviations.
- **Short, focused functions.** One responsibility per function (SRP). Break up anything that's grown too long or is doing more than one thing.
- **Comments used sparingly, and only when meaningful.** Code should explain itself. Reserve comments for intent, non-obvious decisions, warnings of consequences, and public API documentation.
- **DRY.** No duplicated logic — extract shared behavior into functions.
- **Meaningful whitespace.** Format consistently; use blank lines to separate logical sections.
- **Real error handling.** Use `try/catch` around anything that can fail. Never silently swallow or "log and ignore" an error — respond to it appropriately (retry, fail the script, alert, etc.).

### General rules
- Follow standard conventions.
- Keep it simple. Simpler is always better — minimize complexity.
- Boy Scout Rule: leave the code cleaner than you found it.
- Always find the root cause of a problem — don't patch symptoms.

### Design rules
- Keep configurable data at high levels (top of script / config block), not buried in logic.
- Prefer polymorphism over long `if/elseif` or `switch` chains where practical.
- Separate multi-threading / parallel code from core logic.
- Prevent over-configurability — don't add knobs nobody needs.
- Use dependency injection where it makes testing/reuse easier.
- Follow the Law of Demeter — a function/class should only know about its direct dependencies.

### Understandability
- Be consistent — do similar things the same way everywhere.
- Use explanatory intermediate variables instead of dense one-liners.
- Encapsulate boundary conditions in one place.
- Prefer dedicated, well-named values over bare primitives standing in for a concept.
- Avoid logical dependency between unrelated parts of the same function/class.
- Avoid negative conditionals (`if (-not $notReady)` → prefer `if ($isReady)`).

### Naming
- Descriptive, unambiguous names.
- Make meaningful distinctions between similarly-named things.
- Use pronounceable, searchable names.
- Replace magic numbers with named constants.
- Avoid Hungarian-style encodings or type prefixes in names.

### Functions
- Small, single-purpose.
- Descriptive names, few arguments.
- No side effects hidden inside a function that looks like a getter.
- No boolean flag arguments — split into separate functions instead of branching on a flag.

### Comments
- Explain yourself in code first.
- Don't be redundant or state the obvious.
- Never leave commented-out code — delete it (source control remembers it).
- Use comments only for intent, clarification, or warnings.

### Objects and data structures
- Hide internal structure; expose behavior, not internals.
- Prefer plain data structures over "hybrid" half-object/half-data structures.
- Keep objects small, focused, with few instance variables.
- Base logic should never know about specific derived types.
- Prefer non-static (instance) methods where object-oriented behavior applies.

---

## 4. Logging

All scripts **must** use the standardized logging function below — do not roll a custom one-off logger per script.

### Logging rules
- Every log entry must be meaningful and clearly understandable — no vague or generic messages.
- Each entry should communicate: **what** is happening, **why** (if relevant), and the **result**.
- Each log message must be short, precise and should not sound like an answer from a llm.
- The `Debug` tag is reserved for verbose troubleshooting detail aimed at developers/admins, and must never interfere with normal operational log output.

### Standard script header / logging block

Every script starts with this exact scaffold:

```powershell
# ---------------------------[ Script Start Timestamp ]---------------------------
$scriptStartTime = Get-Date

# ---------------------------[ Script Name ]---------------------------
$scriptName  = "__NAME__"
$logFileName = "example.log"

# ---------------------------[ Logging Setup ]---------------------------
# Logging configuration
$log           = $true
$logDebug      = $false   # Set to $true for verbose DEBUG logging
$logGet        = $true    # enable/disable all [Get] logs
$logRun        = $true    # enable/disable all [Run] logs
$enableLogFile = $true

$logFileDirectory = "$env:ProgramData\IntuneLogs\Scripts\$scriptName"
$logFile          = "$logFileDirectory\$logFileName"

if ($enableLogFile -and -not (Test-Path -Path $logFileDirectory)) {
    New-Item -ItemType Directory -Path $logFileDirectory -Force | Out-Null
}

# ---------------------------[ Logging Function ]---------------------------
function Write-Log {
    [CmdletBinding()]
    param (
        [string]$Message,
        [string]$Tag = "Info"
    )

    if (-not $log) { return }

    if (($Tag -eq "Debug") -and (-not $logDebug)) { return }
    if (($Tag -eq "Get")   -and (-not $logGet))   { return }
    if (($Tag -eq "Run")   -and (-not $logRun))   { return }

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

    # Lower case, and five characters wide - 'error', 'debug' and 'start' are the longest
    # tags there are, so the message column starts in the same place on every line and the
    # eye reads down the text rather than down a ragged edge. 'ok' renders as 'o.k.' and
    # 'warn' is the word in full: the two that used to be 'Success' and 'Warning' were what
    # forced a seven-wide column, and neither said anything the short form does not.
    #
    # Both old spellings still map, on purpose, and the lookup is case-insensitive: a
    # -Tag "Success" or -Tag "Warning" call site keeps working rather than rendering red.
    $tagMap = @{
        "start"   = "start"
        "get"     = "get"
        "run"     = "run"
        "info"    = "info"
        "warn"    = "warn"
        "warning" = "warn"
        "ok"      = "o.k."
        "success" = "o.k."
        "error"   = "error"
        "debug"   = "debug"
        "end"     = "end"
    }

    $key = $Tag.Trim().ToLowerInvariant()
    # A tag outside the map renders as an error rather than being dropped, so a typo is
    # loud instead of invisible.
    $shown = $tagMap[$key]
    if ([string]::IsNullOrWhiteSpace($shown)) { $shown = "error" }
    $rawTag = $shown.PadRight(5)

    $color = switch ($shown) {
        "start" { "Cyan" }
        "get"   { "Blue" }
        "run"   { "Magenta" }
        "info"  { "Yellow" }
        # There is no orange in ConsoleColor. DarkYellow is ANSI 3, which every current
        # scheme renders orange-brown, against info's Yellow = ANSI 11, the pale bright
        # one - so warn reads as the louder of the two, not the dimmer. That colour used
        # to belong to debug, which is now DarkGray, where a diagnostic tag belongs.
        "warn"  { "DarkYellow" }
        "o.k."  { "Green" }
        "error" { "Red" }
        "debug" { "DarkGray" }
        "end"   { "Cyan" }
        default { "White" }
    }

    $logMessage = "$timestamp [ $rawTag ] $Message"

    if ($enableLogFile) {
        # -ErrorAction Stop is what makes the catch below a catch. Without it Add-Content
        # reports a locked file as a NON-TERMINATING error, which walks straight past
        # try/catch and prints the whole red block to the console - from nothing worse
        # than somebody tailing the log in another window.
        #
        # A lock on a log file is transient by nature, so it is retried rather than simply
        # swallowed: catching it alone would drop the line silently, which is a worse
        # failure than the noise it replaced. Three attempts, briefly spaced; after that
        # the line is lost and the run carries on, because logging must never block it.
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                Add-Content -Path $logFile -Value $logMessage -Encoding UTF8 -ErrorAction Stop
                break
            }
            catch {
                if ($attempt -eq 3) { break }
                Start-Sleep -Milliseconds 120
            }
        }
    }

    Write-Host "$timestamp " -NoNewline
    Write-Host "[ " -NoNewline -ForegroundColor White
    Write-Host "$rawTag" -NoNewline -ForegroundColor $color
    Write-Host " ] " -NoNewline -ForegroundColor White
    Write-Host "$Message"
}

# ---------------------------[ Exit Function ]---------------------------
function Complete-Script {
    param([int]$ExitCode)

    $scriptEndTime = Get-Date
    $duration      = $scriptEndTime - $scriptStartTime

    Write-Log "Runtime $($duration.ToString('hh\:mm\:ss\.ff'))" -Tag "Info"
    Write-Log "Exit $ExitCode" -Tag "Info"
    Write-Log "==================== End ====================" -Tag "End"

    exit $ExitCode
}

# ---------------------------[ Script Start ]---------------------------
Write-Log "==================== Start ====================" -Tag "Start"
Write-Log "$env:COMPUTERNAME | $env:USERNAME | $applicationName" -Tag "Info"
```

Always call `Complete-Script -ExitCode <n>` to exit — never a bare `exit`, so the runtime/exit are always logged.

---

## 5. Quick Reference for AI Assistants

When generating or editing a PowerShell script in this repo:

1. Start from the standard header/logging block in Section 4 — don't invent a new logging approach.
2. Name every function with an Approved Verb (Section 2.1).
3. Name every variable `$lowerUpperCases` (Section 2.2).
4. Run every line mentally against the Section 1 compatibility checklist before finalizing.
5. Wrap risky operations in `try/catch` and log the result via `Write-Log`, not `Write-Host` alone.
6. Keep functions small and single-purpose; no flag arguments.
7. Save the file as UTF-8 with BOM, ASCII-only content.

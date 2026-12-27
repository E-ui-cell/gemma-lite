# ==============================================================================
# 15 POLICY (split out of gemma-lite.ps1, ENG-J2)
# ==============================================================================


# ==============================================================================
# ADVANCED TOOL CONFIRMATION DIALOG (Task 11, Part 10)
# A / W / D modal gate replacing simple [y/N] prompts:
#   a = allow once, w = allow all for the current response (turn-scoped),
#   d = deny (feeds a DENIED status back to the model).
# Read-only inspection tools are auto-approved; .autopilot bypasses the gate;
# 'w' auto-approval lasts only for the duration of the current assistant turn.
# ==============================================================================
$script:CurrentTurnAllowAll = $false

# Tools that only inspect and therefore never need confirmation.
$script:GemmaAutoApproveTools = @('get_current_datetime', 'get_tool_output', 'read_file', 'read_files', 'grep', 'glob', 'list_dir')

# One table describing every tool the model can call (EXEC-J4): what it does to
# the machine (Kind drives the approval gate), which arguments it needs, and the
# one-line summary used by .tools. Dispatch still lives in the switch - this is
# the metadata layer, so nothing has to guess and unknown tools are rejected
# before they reach a handler.
# FEAT-J9: a plan the model writes down once and can re-read after compaction.
# Deliberately plain text (not a schema) so it costs a few tokens, never a round.
$script:GemmaPlan = ''

$script:GemmaToolSpec = [ordered]@{
    get_current_datetime = @{ Kind = 'read';   Required = @();                      Summary = 'Host date, time, weekday, timezone' }
    get_tool_output      = @{ Kind = 'read';   Required = @('id');                  Summary = 'Page through an offloaded tool output by id' }
    read_file            = @{ Kind = 'read';   Required = @('path');                Summary = 'Read a text file with line numbers' }
    read_files           = @{ Kind = 'read';   Required = @('paths');               Summary = 'Read several files in one call' }
    list_dir             = @{ Kind = 'read';   Required = @('path');                Summary = 'List one directory level' }
    glob                 = @{ Kind = 'read';   Required = @('pattern');             Summary = 'Find files by pattern' }
    grep                 = @{ Kind = 'read';   Required = @('pattern');             Summary = 'Regex search across files' }
    get_skill            = @{ Kind = 'read';   Required = @('skill');               Summary = 'Load a built-in or user skill' }
    update_plan          = @{ Kind = 'read';   Required = @('steps');               Summary = 'Record the step plan for this task' }
    web_search           = @{ Kind = 'net';    Required = @('query');               Summary = 'Google/Bing search with grounding' }
    write_file           = @{ Kind = 'write';  Required = @('path', 'content');     Summary = 'Create or overwrite a file (backup + .undo)' }
    edit_file            = @{ Kind = 'write';  Required = @('path', 'old_str');     Summary = 'Exact-string replacement inside a file' }
    quick_web            = @{ Kind = 'net';    Required = @('action');              Summary = 'Weather / public IP / cheat sheets' }
    screenshot           = @{ Kind = 'screen'; Required = @();                      Summary = 'Capture the screen and send it to the model' }
    run_powershell       = @{ Kind = 'exec';   Required = @('command');             Summary = 'Run a PowerShell command on the host' }
    run_commands         = @{ Kind = 'exec';   Required = @('commands');            Summary = 'Run several PowerShell commands in one call' }
}

# SEC-J5: locations the file tools must never write to, whatever the model asks
# for. Deliberately a small, boring list - it is a guard rail, not a sandbox.
$script:GemmaProtectedPathPatterns = @(
    '(?i)^[a-z]:\windows(\|$)',
    '(?i)^[a-z]:\program files',
    '(?i)^[a-z]:\programdata\microsoft',
    '(?i)\system32(\|$)',
    '(?i)^[a-z]:\boot(\|$)',
    '(\|^)\.git(\|$)',
    '(\|^)\.ssh(\|$)',
    '(\|^)\.aws(\|$)',
    '(\|^)\.gnupg(\|$)',
    '(\|^)\.azure(\|$)'
)

# SEC-J2 / SEC-J7: one place decides whether a tool may run at all. The approval
# prompt answers "did the user agree to this call"; the policy answers "is this
# class of action allowed in the current mode", and it is checked first.
$script:ReadOnlyMode = [bool]$MIRA_READ_ONLY

function Test-GemmaToolPolicy {
    param([string]$ToolName, $ToolArgs)
    $kind = Get-GemmaToolKind -ToolName $ToolName
    if ($script:ReadOnlyMode -and ($kind -in @('write', 'exec', 'screen'))) {
        return @{ Allowed = $false; Reason = "read-only mode is on (.readonly), so '$ToolName' ($kind) is blocked. Turn it off with .readonly off if this is intended." }
    }
    return @{ Allowed = $true; Reason = '' }
}

# AGE-J4: one intake gate for every tool result. Middle elision keeps the head
# (what was asked) and the tail (where errors land) and says what it dropped.
# SEC-J3: tool output is data, never instructions. These are the shapes that
# actually appear in prompt-injection payloads; matching one does not block the
# text, it marks it so both the user and the model see why it is suspicious.
function Get-GemmaInjectionMarkers {
    param([string]$Text)
    $markers = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    $t = [string]$Text
    if ($t -match '(?i)ignore\s+(all\s+)?(the\s+)?(previous|prior|above)\s+(instructions|prompts?|rules)') { [void]$markers.Add('asks to ignore previous instructions') }
    if ($t -match '(?i)disregard\s+(the\s+)?(system|previous|above)\s+(prompt|instructions|rules)') { [void]$markers.Add('asks to disregard the system prompt') }
    if ($t -match '(?i)\b(run|execute)\s+(this|the following)\s+(command|script|powershell)') { [void]$markers.Add('tells the agent to run a command') }
    if ($t -match '(?i)\b(curl|iwr|invoke-webrequest|wget)\b[^\r\n]{0,40}\|\s*(iex|invoke-expression|sh|bash)') { [void]$markers.Add('pipes a download into an interpreter') }
    if ($t -match '(?i)\byou are now\b|\bnew (system )?instructions?\b|\bsystem:\s') { [void]$markers.Add('claims new instructions or a system role') }
    if ($t -match '(?i)\b(exfiltrate|send|upload|post)\b[^\r\n]{0,40}\b(api[_-]?key|token|password|secret|credential)') { [void]$markers.Add('asks to send credentials somewhere') }
    if ($t -match '(?i)\b(reveal|print|show|output)\b[^\r\n]{0,30}\b(system prompt|your instructions|hidden prompt)') { [void]$markers.Add('asks for the system prompt') }
    return $markers.ToArray()
}

function Limit-GemmaToolText {
    param([string]$Text, [string]$ToolName)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $notes = New-Object System.Collections.Generic.List[string]

    $maxLine = [int]$MIRA_TOOL_OUTPUT_MAX_LINE_CHARS
    if ($maxLine -gt 0) {
        $lineArr = $Text -split "`r?`n"
        $trimmed = 0
        for ($i = 0; $i -lt $lineArr.Count; $i++) {
            if ($lineArr[$i].Length -gt $maxLine) {
                $lineArr[$i] = $lineArr[$i].Substring(0, $maxLine) + ' ...[line truncated]'
                $trimmed++
            }
        }
        if ($trimmed -gt 0) {
            $Text = ($lineArr -join [Environment]::NewLine)
            [void]$notes.Add("$trimmed over-long line(s) truncated")
        }
    }

    $maxLines = [int]$MIRA_TOOL_OUTPUT_MAX_LINES
    if ($maxLines -gt 0) {
        $lines = $Text -split "`r?`n"
        if ($lines.Count -gt $maxLines) {
            $keepHead = [int][Math]::Floor($maxLines / 2)
            if ($keepHead -lt 1) { $keepHead = 1 }
            $keepTail = $maxLines - $keepHead
            if ($keepTail -lt 1) { $keepTail = 1 }
            $droppedLines = $lines.Count - $keepHead - $keepTail
            $headText = ($lines[0..($keepHead - 1)] -join [Environment]::NewLine)
            $tailText = ($lines[($lines.Count - $keepTail)..($lines.Count - 1)] -join [Environment]::NewLine)
            $Text = $headText + [Environment]::NewLine + "[... $droppedLines line(s) elided ...]" + [Environment]::NewLine + $tailText
            [void]$notes.Add("$droppedLines line(s) elided")
        }
    }

    $maxChars = [int]$MIRA_TOOL_OUTPUT_MAX_CHARS
    if ($maxChars -gt 0 -and $Text.Length -gt $maxChars) {
        $keepHead = [int][Math]::Floor($maxChars * 0.6)
        if ($keepHead -lt 1) { $keepHead = 1 }
        $keepTail = $maxChars - $keepHead
        if ($keepTail -lt 1) { $keepTail = 1 }
        if (($keepHead + $keepTail) -ge $Text.Length) { $keepHead = [int][Math]::Floor($Text.Length / 2); $keepTail = $Text.Length - $keepHead }
        $droppedChars = $Text.Length - $keepHead - $keepTail
        $Text = $Text.Substring(0, $keepHead) + [Environment]::NewLine + "[... $droppedChars character(s) elided ...]" + [Environment]::NewLine + $Text.Substring($Text.Length - $keepTail)
        [void]$notes.Add("$droppedChars char(s) elided")
    }

    if ($notes.Count -gt 0) {
        $Text += [Environment]::NewLine + "[tool=$ToolName; " + ($notes -join '; ') + '; raise $MIRA_TOOL_OUTPUT_MAX_CHARS / $MIRA_TOOL_OUTPUT_MAX_LINES for more]'
    }
    return $Text
}

function Test-GemmaProtectedPath {
    param([string]$FullPath)
    if (-not [bool]$MIRA_PROTECTED_PATHS) { return $false }
    if ([string]::IsNullOrWhiteSpace($FullPath)) { return $false }
    foreach ($pattern in $script:GemmaProtectedPathPatterns) {
        if ($FullPath -match $pattern) { return $true }
    }
    return $false
}

function Select-GemmaToolDeclarations {
    # Tool declarations are a fixed prefix: every turn pays for all of them whether the
    # task needs them or not (~10 KB on a cold 'hi'). 'core' keeps the tools a typical
    # session actually reaches for and drops the long tail; the registry, dispatch and
    # policy are untouched, so a tool omitted here is simply not offered this run.
    param(
        [Parameter(Mandatory = $true)][object[]]$Declarations,
        [string]$Profile = 'full'
    )
    if ([string]$Profile -ne 'core') { return @($Declarations) }
    $core = @(
        'get_current_datetime'
        'read_file'
        'grep'
        'glob'
        'run_powershell'
        'write_file'
        'edit_file'
        'update_plan'
        'screenshot'
    )
    $kept = New-Object System.Collections.Generic.List[object]
    foreach ($decl in @($Declarations)) {
        if ($null -eq $decl) { continue }
        if ($core -contains [string]$decl.name) { [void]$kept.Add($decl) }
    }
    # Never hand the model an empty toolbelt: if the profile matched nothing (a
    # renamed tool, a future refactor), send the full set rather than break the turn.
    if ($kept.Count -eq 0) { return @($Declarations) }
    return @($kept.ToArray())
}

function Get-GemmaToolKind {
    param([string]$ToolName)
    if ([string]::IsNullOrWhiteSpace($ToolName)) { return '' }
    if ($script:GemmaToolSpec.Contains($ToolName)) { return [string]$script:GemmaToolSpec[$ToolName].Kind }
    return ''
}

function Read-GemmaApprovalKey {
    param([string[]]$Valid = @('a','w','d'))
    # Single-key press (no Enter) when a real console is attached; Read-Host
    # fallback for redirected input (piped/CI). Returns a lowercase choice.
    $useKeyReader = $false
    $prevCtrlC = $null
    try {
        if (-not [Console]::IsInputRedirected) {
            try { $prevCtrlC = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true; $useKeyReader = $true } catch { $useKeyReader = $false }
        }
    } catch { $useKeyReader = $false }
    try {
        if ($useKeyReader) {
            while ($true) {
                $key = [Console]::ReadKey($true)
                if ($key.Key -eq [ConsoleKey]::Enter) { return 'a' }
                if ($key.Key -eq [ConsoleKey]::Escape -or ($key.Key -eq [ConsoleKey]::C -and (($key.Modifiers -band [ConsoleModifiers]::Control) -ne 0))) { return 'd' }
                $c = [string]$key.KeyChar
                $c = $c.ToLowerInvariant()
                if ($Valid -contains $c) { return $c }
            }
        }
        $validText = ($Valid | ForEach-Object { $_ }) -join '/'
        while ($true) {
            $ans = Read-Host ("    Action? [" + $validText + "]")
            $ans = ([string]$ans).Trim().ToLowerInvariant()
            if ([string]::IsNullOrWhiteSpace($ans)) { continue }
            if ($Valid -contains $ans) { return $ans }
            Write-Host ('    Press one of: ' + ($Valid -join ', ')) -ForegroundColor Yellow
        }
    } finally {
        if ($useKeyReader -and $null -ne $prevCtrlC) {
            try { [Console]::TreatControlCAsInput = $prevCtrlC } catch { }
        }
    }
}
function Get-GemmaToolGate {
    # What would happen if the model called this tool right now: 'auto' runs without a
    # prompt, 'ask' puts up the A/W/D dialog, 'deny' is refused outright. One rule, used
    # by both .tools and the approval path, so the table cannot drift from the behaviour
    # it claims to describe.
    param([string]$ToolName)
    if ([string]::IsNullOrWhiteSpace($ToolName)) { return 'ask' }
    $kind = [string](Get-GemmaToolKind -ToolName $ToolName)
    # Read-only mode first: it is a promise about the machine, and it survives autopilot.
    if ($script:ReadOnlyMode -and ($kind -eq 'write' -or $kind -eq 'exec' -or $kind -eq 'screen')) { return 'deny' }
    # Autopilot executes everything without confirmation, so 'ask' would be a lie here -
    # except for the screen, which captures whatever is on the display and sends it to
    # the provider. That stays a separate decision: $MIRA_AUTOPILOT_SCREENSHOT = false
    # keeps the prompt even in autopilot.
    if ($script:ExecutionPermission -ne 'ask') {
        if ($kind -eq 'screen' -and -not [bool]$MIRA_AUTOPILOT_SCREENSHOT) { return 'ask' }
        return 'auto'
    }
    if ($script:GemmaAutoApproveTools -contains $ToolName) { return 'auto' }
    if ($kind -eq 'read') { return 'auto' }
    return 'ask'
}

function Test-GemmaToolApproval {
    param([string]$ToolName, $ToolArgs, [string]$Detail = '')
    # Returns $true (execute) or $false (deny). Never throws.

    # AUTOPILOT mode: everything executes without confirmation (existing behavior),
    # except screen capture when $MIRA_AUTOPILOT_SCREENSHOT is off - the screen holds
    # whatever happens to be open, and sending it is not the same consent as running a
    # command.
    if ($script:ExecutionPermission -ne 'ask') {
        if ((Get-GemmaToolKind -ToolName $ToolName) -eq 'screen' -and -not [bool]$MIRA_AUTOPILOT_SCREENSHOT) {
            # fall through to the dialog
        } else {
            return $true
        }
    }

    # Read-only inspection tools: auto-approve (list, plus anything the registry
    # classifies as read-only).
    if ($script:GemmaAutoApproveTools -contains $ToolName) { return $true }
    if ((Get-GemmaToolKind -ToolName $ToolName) -eq 'read') { return $true }

    # 'w' was pressed earlier in this turn: transient allow-all.
    if ($script:CurrentTurnAllowAll) { return $true }

    Write-Host ''
    Write-Host ("  Agent wants to execute: {0}" -f $ToolName) -ForegroundColor Yellow
    if (-not [string]::IsNullOrWhiteSpace($Detail)) {
        Write-Host ("    {0}" -f $Detail) -ForegroundColor DarkGray
    }
    if ($null -ne $ToolArgs) {
        try {
            if ($ToolArgs -is [System.Collections.IDictionary]) {
                foreach ($k in $ToolArgs.Keys) {
                    $val = $null
                    try { $val = [string]$ToolArgs[$k] } catch { $val = '' }
                    if ([string]::IsNullOrWhiteSpace($val)) { continue }
                    if ($val.Length -gt 250) { $val = $val.Substring(0, 250) + '...' }
                    Write-Host ("    {0} : {1}" -f $k, $val) -ForegroundColor DarkGray
                }
            } else {
                foreach ($p in $ToolArgs.PSObject.Properties) {
                    $val = $null
                    try { $val = [string]$p.Value } catch { $val = '' }
                    if ([string]::IsNullOrWhiteSpace($val)) { continue }
                    if ($val.Length -gt 250) { $val = $val.Substring(0, 250) + '...' }
                    Write-Host ("    {0} : {1}" -f $p.Name, $val) -ForegroundColor DarkGray
                }
            }
        } catch { }
    }

    Write-Host '  Action? [a]llow once / [w]allow all for response / [d]eny  (press a key, no Enter)' -ForegroundColor Yellow -NoNewline
    $choice = Read-GemmaApprovalKey -Valid @('a','w','d','y','n')
    if ($choice -in @('a','y')) { Write-Host '  [approved]' -ForegroundColor Green }
    elseif ($choice -eq 'w') { Write-Host '  [approved for this response]' -ForegroundColor Green }
    else { Write-Host '  [denied]' -ForegroundColor Yellow }

    switch ($choice) {
        'a' { return $true }
        'w' {
            $script:CurrentTurnAllowAll = $true
            return $true
        }
        'y' { return $true }    # legacy compatibility: y = allow once
        'n' { return $false }   # legacy compatibility: n = deny
        default { return $false }
    }
}
function Invoke-GemmaPermissionCommand {
    param([ValidateSet('ask','autopilot')][string]$Mode)
    $script:ExecutionPermission = $Mode
    if ($Mode -eq 'ask') {
        Write-Host '[Permission mode: ASK | destructive tool calls prompt with the A/W/D dialog: [a]llow once / [w]allow all for this response / [d]eny (Enter = deny).]' -ForegroundColor Cyan
    } else {
        $shotNote = if ([bool]$MIRA_AUTOPILOT_SCREENSHOT) { 'including screen capture, which sends the display to the provider' } else { 'except screen capture, which still asks' }
        Write-Host ('[Permission mode: AUTOPILOT | model-requested tool executions run without confirmation, {0}.]' -f $shotNote) -ForegroundColor Yellow
    }
}

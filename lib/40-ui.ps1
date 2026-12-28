# ==============================================================================
# 40 UI (split out of gemma-lite.ps1, ENG-J2)
# ==============================================================================


# PSReadLine is not the Mira input reader.
# Mira owns the console input buffer through Read-GemLineFallback.
$script:UsePSReadLine = $false

$script:GemCommands = @('.help','.q','.cd','.clear','.diff','.file','.text','.save','.undo','.tools','.retry','.edit','.history','.debug','.last','.copy','.usage','.stats','.plan','.models','.sessions','.exportsession','.loadsession','.shot','.model','.effort','.verbose','.sse','.auth','.grounding','.ask','.autopilot','.readonly','.skills','.skill')

function Get-GemCommands([string]$p) {
    @(
        Get-Command -CommandType Cmdlet,Function,Alias,Filter,ExternalScript,Application `
            -ErrorAction SilentlyContinue |
        Sort-Object Name -Unique |
        Where-Object { $_.Name.StartsWith($p,[StringComparison]::OrdinalIgnoreCase) } |
        Select-Object -ExpandProperty Name
    )
}

# Command reference (.help). Grouped by what the user is trying to do, because that
# is how people look for a command - not alphabetically, and not as one long line.
# Every entry here is also in $script:GemCommands; the contract test checks that each
# listed command has a handler, so a stale entry cannot hide.
$script:GemCommandHelp = [ordered]@{
    'Session'     = @(
        @('.q',                  'quit'),
        @('.clear',              'reset the conversation history'),
        @('.retry',              'resend the previous prompt'),
        @('.edit',               'edit the last prompt and resend it'),
        @('.last',               'print the last answer'),
        @('.copy',               'copy the last answer to the clipboard'),
        @('.save',               'save code blocks from the last answer to files'),
        @('.undo',               'revert the last file write')
    )
    'Context'     = @(
        @('.history [n|clear|path]', 'prompt history'),
        @('.tools',                 'tools with kind, gate and arguments'),
        @('.plan [clear]',          'show or clear the task plan'),
        @('.stats',                 'turns, tokens, cache hits, estimate calibration'),
        @('.usage',                 'token usage for this session'),
        @('.debug on|off|trace|history|status', 'diagnostics panel'),
        @('.cd <path>',             'change directory'),
        @('.file [path] [prompt]',  'attach a file'),
        @('.text [path] [prompt]',  'attach a text or code file'),
        @('.shot [prompt]',         'attach the screenshot on the clipboard'),
        @('.diff "a" "b" [prompt]', 'compare two files, optionally through the model')
    )
    'Model'       = @(
        @('.model [provider:]id',   'switch model (aliases and "list" work)'),
        @('.models [refresh]',      'provider and model catalogue (cached)'),
        @('.effort off|low|medium|high|xhigh|max', 'reasoning effort'),
        @('.verbose [on|off]',      'stream reasoning live, show full commands'),
        @('.sse [on|off|status]',   'streaming transport'),
        @('.grounding on|off|status', 'Google Search grounding')
    )
    'Permissions' = @(
        @('.ask',                   'confirm destructive tool calls (default)'),
        @('.autopilot',             'run tool calls without confirmation'),
        @('.readonly [on|off]',     'deny write, exec and screen tools'),
        @('.skills',                'list skill playbooks'),
        @('.skill <name>',          'load a skill playbook')
    )
    'Sessions'    = @(
        @('.sessions',              'list saved sessions'),
        @('.exportsession [path]',  'write this session to JSON'),
        @('.loadsession <file>',    'load a session (validated and repaired)')
    )
    'Account'     = @(
        @('.auth login|status|logout', 'Google Antigravity sign-in')
    )
    'Help'        = @(
        @('.help [command]',        'this list, or one command in detail')
    )
}

function Get-GemmaCommandOptionList {
    # The argument words for a command, read out of its .help usage string. That string is the
    # only place the list is written, so completion and help cannot drift apart - which is
    # exactly what happened when '.models refresh' was added and Tab never learned about it.
    param([string]$Command)
    if ([string]::IsNullOrWhiteSpace($Command)) { return @() }
    $want = $Command.Trim()
    if (-not $want.StartsWith('.')) { $want = '.' + $want }
    $placeholders = @('path', 'name', 'id', 'n', 'command', 'prompt', 'file', 'level', 'request', 'provider', 'model', 'project', 'a', 'b')
    foreach ($group in $script:GemCommandHelp.Keys) {
        foreach ($entry in $script:GemCommandHelp[$group]) {
            $usage = [string]$entry[0]
            $bare = ($usage -split '\s+')[0]
            if ($bare -ne $want) { continue }
            $rest = $usage.Substring($bare.Length).Trim()
            if ([string]::IsNullOrWhiteSpace($rest)) { return @() }
            $options = New-Object System.Collections.Generic.List[string]
            foreach ($token in ($rest -split '\s+')) {
                $clean = $token.Trim('[', ']', '<', '>', '(', ')')
                if ([string]::IsNullOrWhiteSpace($clean)) { continue }
                foreach ($alt in ($clean -split '\|')) {
                    $word = $alt.Trim().Trim('[', ']', '<', '>', '(', ')')
                    if ([string]::IsNullOrWhiteSpace($word)) { continue }
                    if ($word -notmatch '^[a-z][a-z0-9-]*$') { continue }
                    if ($placeholders -contains $word) { continue }
                    [void]$options.Add($word)
                }
            }
            return @($options | Select-Object -Unique)
        }
    }
    return @()
}

function Get-GemmaCompletionCandidates {
    # Every candidate word for the token under the cursor. Pure apart from the dynamic sources
    # (commands, skills, cached models), which is why it can be tested directly.
    param([string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line)) { return @() }
    $trimmed = $Line.TrimStart()
    if (-not $trimmed.StartsWith('.')) { return @() }
    $parts = @($trimmed -split '\s+')
    if ($parts.Count -lt 2) {
        $prefix = [string]$parts[0]
        return @($script:GemCommands | Where-Object { $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
    }
    $command = [string]$parts[0]
    $partial = [string]$parts[$parts.Count - 1]
    switch ($command.ToLowerInvariant()) {
        '.help' {
            return @($script:GemCommands | Where-Object { $_.StartsWith($partial, [StringComparison]::OrdinalIgnoreCase) })
        }
        '.skill' {
            return @(Get-GemmaSkillCompletions $partial)
        }
        '.model' {
            return @(Get-GemmaModelCompletions $partial)
        }
        default {
            $options = @(Get-GemmaCommandOptionList -Command $command)
            return @($options | Where-Object { $_.StartsWith($partial, [StringComparison]::OrdinalIgnoreCase) })
        }
    }
}

function Show-GemmaHelp {
    param([string]$Command = '')
    if (-not [string]::IsNullOrWhiteSpace($Command)) {
        $want = $Command.Trim()
        if (-not $want.StartsWith('.')) { $want = '.' + $want }
        foreach ($group in $script:GemCommandHelp.Keys) {
            foreach ($entry in $script:GemCommandHelp[$group]) {
                $usage = [string]$entry[0]
                $bare = ($usage -split ' ')[0]
                if ($bare -eq $want -or $usage -eq $want) {
                    Write-Host ''
                    Write-Host ('  ' + $usage) -ForegroundColor Cyan
                    Write-Host ('      ' + [string]$entry[1]) -ForegroundColor Gray
                    Write-Host ('      group: ' + [string]$group) -ForegroundColor DarkGray
                    Write-Host ''
                    return
                }
            }
        }
        Write-Host ("`n[No help for '" + $Command + "'. Type .help for the full list.]") -ForegroundColor Yellow
        return
    }
    Write-Host ''
    Write-Host '  Commands' -ForegroundColor DarkCyan
    foreach ($group in $script:GemCommandHelp.Keys) {
        Write-Host ''
        Write-Host ('  ' + [string]$group) -ForegroundColor DarkCyan
        foreach ($entry in $script:GemCommandHelp[$group]) {
            Write-Host ('    {0,-26} {1}' -f [string]$entry[0], [string]$entry[1]) -ForegroundColor Gray
        }
    }
    Write-Host ''
    Write-Host '  Anything else is a prompt. .help <command> explains one of them.' -ForegroundColor DarkGray
    Write-Host '  !<command> runs a local command directly; -p one-shot, -e generate a command.' -ForegroundColor DarkGray
    Write-Host ''
}

function Get-GemFiles([string]$p) {
    # No filename after ".file " means: do NOT run completion.
    # Press Enter instead and the normal .file command opens the file dialog.
    if ([String]::IsNullOrWhiteSpace($p)) {
        return @()
    }

    $q = if ($p.StartsWith('"') -or $p.StartsWith("'")) { $p[0] } else { '' }
    $x = if ($q) { $p.Substring(1) } else { $p }
    if ([String]::IsNullOrWhiteSpace($x)) {
        return @()
    }

    if ($x.StartsWith('~')) { $x = $env:USERPROFILE + $x.Substring(1) }

    try {
        $dir = [IO.Path]::GetDirectoryName($x)
        $leaf = [IO.Path]::GetFileName($x)
    }
    catch {
        return @()
    }

    if ([String]::IsNullOrEmpty($dir)) { $dir = (Get-Location).Path }

    @(
        Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name.StartsWith($leaf,[StringComparison]::OrdinalIgnoreCase) } |
        Sort-Object Name
    )
}

# --- Multi-line cursor helpers for the line editor (absolute-position math) ---
function Get-GemmaCursorLineCol([string]$text, [int]$pos) {
    # Returns @(lineIndex, column) for absolute position $pos within $text.
    $lineIndex = 0; $lineStart = 0
    $max = [Math]::Min($pos, $text.Length)
    for ($i = 0; $i -lt $max; $i++) {
        if ($text[$i] -eq "`n") { $lineIndex++; $lineStart = $i + 1 }
    }
    return @($lineIndex, ($max - $lineStart))
}

function Get-GemmaLineNumberStart([string]$text, [int]$lineIndex) {
    if ($lineIndex -le 0) { return 0 }
    $found = 0
    for ($i = 0; $i -lt $text.Length; $i++) {
        if ($text[$i] -eq "`n") {
            $found++
            if ($found -eq $lineIndex) { return [Math]::Min($i + 1, $text.Length) }
        }
    }
    return $text.Length
}

function Get-GemmaLineNumberEnd([string]$text, [int]$lineIndex) {
    $start = Get-GemmaLineNumberStart $text $lineIndex
    $nl = $text.IndexOf("`n", $start)
    if ($nl -lt 0) { return $text.Length }
    return $nl
}

function Move-GemmaWordLeft([string]$text, [int]$pos) {
    while ($pos -gt 0 -and [char]::IsWhiteSpace($text[$pos - 1])) { $pos-- }
    while ($pos -gt 0 -and -not [char]::IsWhiteSpace($text[$pos - 1])) { $pos-- }
    return $pos
}

function Move-GemmaWordRight([string]$text, [int]$pos) {
    while ($pos -lt $text.Length -and -not [char]::IsWhiteSpace($text[$pos])) { $pos++ }
    while ($pos -lt $text.Length -and [char]::IsWhiteSpace($text[$pos])) { $pos++ }
    return $pos
}

function Get-GemmaModelCompletions([string]$typed) {
    # ".model <TAB>": provider prefixes. ".model <provider>:<TAB>": model IDs
    # from the catalogue cache (filled by the .model picker; Tab never hits the network).
    if ($typed -notmatch ':') {
        return @('antigravity','gemini','nvidia' | ForEach-Object { $_ + ':' } | Where-Object { $_.StartsWith($typed,[StringComparison]::OrdinalIgnoreCase) })
    }
    $colon = $typed.IndexOf(':')
    $prov = $typed.Substring(0, $colon).ToLowerInvariant()
    $partial = $typed.Substring($colon + 1)
    $cache = if ($script:GemmaModelCache -and $script:GemmaModelCache.Contains($prov)) { @($script:GemmaModelCache[$prov]) } else { @() }
    return @($cache | Where-Object { $_.StartsWith($partial,[StringComparison]::OrdinalIgnoreCase) } | ForEach-Object { $prov + ':' + $_ })
}

function Get-GemmaSkillCompletions([string]$typed) {
    # ".skill <TAB>": built-in and user skill names (local disk lookup, no network).
    try {
        # Direct member access: Select-Object -ExpandProperty throws on a
        # hashtable in Windows PowerShell 5.1 and would silently yield nothing.
        $all = @((Get-GemmaSkill -Name 'list').skills)
    } catch { $all = @() }
    return @($all | Where-Object { ([string]$_).StartsWith($typed,[StringComparison]::OrdinalIgnoreCase) })
}

function Read-GemLineConsole {
    $oldTreatControlCAsInput = [Console]::TreatControlCAsInput
    [Console]::TreatControlCAsInput = $true

    $b = ''; $c = 0; $prompt = 2
    $row = [Console]::CursorTop
    [Console]::Write('> ')

    $renderedRows = 1
    function Redraw($old,$new,$pos) {
        $w = [Math]::Max(12,[Console]::WindowWidth)
        $usable = $w - 1
        $lines = @(([string]$new) -split [string][char]10,-1)
        $rowOffsets = New-Object 'System.Collections.Generic.List[int]'
        $totalRows = 0

        for ($i = 0; $i -lt $lines.Count; $i++) {
            $rowOffsets.Add($totalRows)
            $startColumn = if ($i -eq 0) { $prompt } else { 0 }
            $firstCapacity = [Math]::Max(1,$usable - $startColumn)
            $length = ([string]$lines[$i]).Length
            $rowsForLine = if ($length -le $firstCapacity) { 1 } else { 1 + [int][Math]::Ceiling(($length - $firstCapacity) / [double]$usable) }
            $totalRows += $rowsForLine
        }

        # Clear the previous and new physical rows, including wrapped long lines.
        $clearRows = [Math]::Max($renderedRows,$totalRows)
        for ($i = 0; $i -lt $clearRows; $i++) {
            $targetRow = $row + $i
            if ($targetRow -ge [Console]::BufferHeight) { break }
            [Console]::SetCursorPosition(0,$targetRow)
            [Console]::Write((' ' * $usable))
        }

        # Draw bounded chunks rather than relying on implicit console wrapping.
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $value = [string]$lines[$i]
            $startColumn = if ($i -eq 0) { $prompt } else { 0 }
            $firstCapacity = [Math]::Max(1,$usable - $startColumn)
            $offset = 0
            $physicalRow = $row + $rowOffsets[$i]
            if ($i -eq 0 -and $physicalRow -lt [Console]::BufferHeight) {
                [Console]::SetCursorPosition(0,$physicalRow)
                [Console]::Write('> ')
            }
            while ($offset -lt $value.Length) {
                $column = if ($offset -eq 0) { $startColumn } else { 0 }
                $capacity = if ($offset -eq 0) { $firstCapacity } else { $usable }
                $count = [Math]::Min($capacity,$value.Length - $offset)
                if ($physicalRow -lt [Console]::BufferHeight) {
                    [Console]::SetCursorPosition($column,$physicalRow)
                    [Console]::Write($value.Substring($offset,$count))
                }
                $offset += $count
                if ($offset -lt $value.Length) { ++$physicalRow }
            }
        }

        $lineIndex = 0
        $column = 0
        if ($pos -gt 0) {
            $prefix = ([string]$new).Substring(0,[Math]::Min($pos,([string]$new).Length))
            $lineIndex = ([regex]::Matches($prefix,[string][char]10)).Count
            $lastBreak = $prefix.LastIndexOf([char]10)
            $column = if ($lastBreak -ge 0) { $prefix.Length - $lastBreak - 1 } else { $prefix.Length }
        }
        $startColumn = if ($lineIndex -eq 0) { $prompt } else { 0 }
        $firstCapacity = [Math]::Max(1,$usable - $startColumn)
        if ($column -lt $firstCapacity) {
            $cursorRowOffset = 0
            $cursorColumn = $startColumn + $column
        } else {
            $afterFirst = $column - $firstCapacity
            $cursorRowOffset = 1 + [int][Math]::Floor($afterFirst / [double]$usable)
            $cursorColumn = $afterFirst % $usable
        }
        $cursorRow = [Math]::Min($row + $rowOffsets[$lineIndex] + $cursorRowOffset,[Console]::BufferHeight - 1)
        [Console]::SetCursorPosition([Math]::Min($cursorColumn,$usable - 1),$cursorRow)
        $renderedRows = [Math]::Max(1,$totalRows)
    }
    function ShowChoices($choices,$current) {
        [Console]::SetCursorPosition(0,[Console]::CursorTop)
        [Console]::Write("`r`n" + ($choices -join '  ') + "`r`n> ")
        $script:dummy = $null
    }

    while ($true) {
        $k = [Console]::ReadKey($true)

        # --- Ctrl combos the generic handlers below would miss ---
        $ctrl = (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)
        if ($ctrl) {
            # Ctrl+J / Ctrl+M: insert a newline (multi-line input; Enter submits).
            if ($k.KeyChar -eq [char]10 -or ($k.KeyChar -eq [char]13 -and $k.Key -eq [ConsoleKey]::M) -or $k.Key -eq [ConsoleKey]::J) {
                $old = $b
                if ($c -ge $b.Length) { $b += "`n" } else { $b = $b.Insert($c, "`n") }
                ++$c
                Redraw $old $b $c
                continue
            }
            # Ctrl+Backspace / Ctrl+Delete: delete the word around the cursor.
            if ($k.Key -eq [ConsoleKey]::Backspace -or $k.KeyChar -eq [char]8) {
                $np = Move-GemmaWordLeft $b $c
                if ($np -ne $c) { $old = $b; $b = $b.Remove($np, $c - $np); $c = $np; Redraw $old $b $c }
                continue
            }
            if ($k.Key -eq [ConsoleKey]::Delete) {
                $np = Move-GemmaWordRight $b $c
                if ($np -ne $c) { $old = $b; $b = $b.Remove($c, $np - $c); Redraw $old $b $c }
                continue
            }
            # Ctrl+Left/Right: word-wise movement across lines.
            if ($k.Key -eq [ConsoleKey]::LeftArrow) {
                $np = Move-GemmaWordLeft $b $c
                if ($np -ne $c) { $c = $np; Redraw $b $b $c }
                continue
            }
            if ($k.Key -eq [ConsoleKey]::RightArrow) {
                $np = Move-GemmaWordRight $b $c
                if ($np -ne $c) { $c = $np; Redraw $b $b $c }
                continue
            }
            # Ctrl+Home/End: buffer extremes (plain Home/End are per-line below).
            if ($k.Key -eq [ConsoleKey]::Home) { $c = 0; Redraw $b $b $c; continue }
            if ($k.Key -eq [ConsoleKey]::End) { $c = $b.Length; Redraw $b $b $c; continue }
            # Ctrl+K: delete to end of line. Ctrl+U: delete from line start to cursor.
            if ($k.Key -eq [ConsoleKey]::K) {
                $lc = Get-GemmaCursorLineCol $b $c
                $lineEnd = Get-GemmaLineNumberEnd $b $lc[0]
                if ($lineEnd -gt $c) { $old = $b; $b = $b.Remove($c, $lineEnd - $c); Redraw $old $b $c }
                continue
            }
            if ($k.Key -eq [ConsoleKey]::U) {
                $lc = Get-GemmaCursorLineCol $b $c
                $lineStart = Get-GemmaLineNumberStart $b $lc[0]
                if ($c -gt $lineStart) { $old = $b; $b = $b.Remove($lineStart, $c - $lineStart); $c = $lineStart; Redraw $old $b $c }
                continue
            }
        }
        if ($k.Key -eq [ConsoleKey]::C -and
            (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) {
            # Clear every physical row the buffer occupies, not just the prompt
            # row (multi-line buffers wrap over several rows).
            $clearRows = [Math]::Max(1, $renderedRows)
            for ($ri = 0; $ri -lt $clearRows; $ri++) {
                $targetRow = $row + $ri
                if ($targetRow -ge [Console]::BufferHeight) { break }
                [Console]::SetCursorPosition(0, $targetRow)
                [Console]::Write((' ' * [Math]::Max(10, [Console]::WindowWidth - 1)))
            }
            $b = ''
            $c = 0
            $renderedRows = 1
            [Console]::SetCursorPosition($prompt, $row)
            continue
        }

        if ($k.Key -eq [ConsoleKey]::Enter) {
            # Shift+Enter (where the host reports the modifier) inserts a newline
            # instead of submitting, same as Ctrl+J.
            if (($k.Modifiers -band [ConsoleModifiers]::Shift) -ne 0) {
                $old = $b
                if ($c -ge $b.Length) { $b += "`n" } else { $b = $b.Insert($c, "`n") }
                ++$c
                Redraw $old $b $c
                continue
            }
            [Console]::Write("`r`n")
            [Console]::TreatControlCAsInput = $oldTreatControlCAsInput
            return $b
        }

        if ($k.Key -eq [ConsoleKey]::Backspace) {
            if ($c -gt 0) {
                $old = $b
                $b = $b.Remove($c-1,1)
                --$c
                Redraw $old $b $c
            }
            continue
        }

        if ($k.Key -eq [ConsoleKey]::Delete) {
            if ($c -lt $b.Length) {
                $old = $b
                $b = $b.Remove($c,1)
                Redraw $old $b $c
            }
            continue
        }

        if ($k.Key -eq [ConsoleKey]::LeftArrow) {
            if ($c -gt 0) { --$c; Redraw $b $b $c }
            continue
        }

        if ($k.Key -eq [ConsoleKey]::RightArrow) {
            if ($c -lt $b.Length) { ++$c; Redraw $b $b $c }
            continue
        }

        if ($k.Key -eq [ConsoleKey]::Home) {
            $lc = Get-GemmaCursorLineCol $b $c
            $c = Get-GemmaLineNumberStart $b $lc[0]; Redraw $b $b $c; continue
        }

        if ($k.Key -eq [ConsoleKey]::End) {
            $lc = Get-GemmaCursorLineCol $b $c
            $c = Get-GemmaLineNumberEnd $b $lc[0]; Redraw $b $b $c; continue
        }
        # MIRA INPUT HISTORY - fallback Up/Down. In a multi-line buffer the
        # arrows move the cursor first; history recall only at the first/last
        # line boundary (single-line behavior is unchanged).
        if ($k.Key -eq [ConsoleKey]::UpArrow) {
            $lc = Get-GemmaCursorLineCol $b $c
            if ($lc[0] -gt 0) {
                $prevStart = Get-GemmaLineNumberStart $b ($lc[0] - 1)
                $prevEnd = Get-GemmaLineNumberEnd $b ($lc[0] - 1)
                $targetCol = [Math]::Min($lc[1], $prevEnd - $prevStart)
                $c = $prevStart + $targetCol
                Redraw $b $b $c
                continue
            }
            if ($script:MiraInputHistory.Count -eq 0) {
                [Console]::Beep(700,60)
                continue
            }

            if ($script:MiraHistoryIndex -eq -1) {
                $script:MiraHistoryDraft = $b
                $script:MiraHistoryIndex = $script:MiraInputHistory.Count - 1
            }
            elseif ($script:MiraHistoryIndex -gt 0) {
                --$script:MiraHistoryIndex
            }

            $old = $b
            $b = $script:MiraInputHistory[$script:MiraHistoryIndex]
            $c = $b.Length
            Redraw $old $b $c
            continue
        }

        if ($k.Key -eq [ConsoleKey]::DownArrow) {
            $lc = Get-GemmaCursorLineCol $b $c
            $lineCount = ([regex]::Matches($b, "`n")).Count + 1
            if ($lc[0] -lt ($lineCount - 1)) {
                $nextStart = Get-GemmaLineNumberStart $b ($lc[0] + 1)
                $nextEnd = Get-GemmaLineNumberEnd $b ($lc[0] + 1)
                $targetCol = [Math]::Min($lc[1], $nextEnd - $nextStart)
                $c = $nextStart + $targetCol
                Redraw $b $b $c
                continue
            }
            if ($script:MiraHistoryIndex -eq -1) {
                [Console]::Beep(700,60)
                continue
            }

            if ($script:MiraHistoryIndex -lt ($script:MiraInputHistory.Count - 1)) {
                ++$script:MiraHistoryIndex
                $old = $b
                $b = $script:MiraInputHistory[$script:MiraHistoryIndex]
                $c = $b.Length
                Redraw $old $b $c
            }
            else {
                $old = $b
                $b = $script:MiraHistoryDraft
                $c = $b.Length
                $script:MiraHistoryIndex = -1
                Redraw $old $b $c
            }
            continue
        }

        if ($k.Key -eq [ConsoleKey]::Tab) {
            if ($c -ne $b.Length) { continue }

            # !<TAB> / !get-<TAB>
            if ($b -match '^!(.*)$') {
                $p = $matches[1]
                $m = @(Get-GemCommands $p)
                if ($m.Count -eq 1) {
                    $old=$b; $b='!'+$m[0]; $c=$b.Length; Redraw $old $b $c
                } elseif ($m.Count -gt 1) {
                    [Console]::Write("`r`n" + ($m -join '  ') + "`r`n>  ")
                    $row=[Console]::CursorTop; Redraw '' $b $c
                } else { [Console]::Beep(700,60) }
                continue
            }

            # .<TAB> / .f<TAB> / .file<TAB>
            if ($b -match '^\.[^\s]*$') {
                $m = @($script:GemCommands | Where-Object {
                    $_.StartsWith($b,[StringComparison]::OrdinalIgnoreCase)
                })
                if ($m.Count -eq 1) {
                    $old=$b; $b=$m[0]; $c=$b.Length; Redraw $old $b $c
                } elseif ($m.Count -gt 1) {
                    [Console]::Write("`r`n" + ($m -join '  ') + "`r`nYou: ")
                    $row=[Console]::CursorTop; Redraw '' $b $c
                } else { [Console]::Beep(700,60) }
                continue
            }

            # .model <TAB> completes provider prefixes; ".model <provider>:<TAB>"
            # completes model IDs from the cached catalogue (Tab never hits the network).
            if ($b -match '^\.model\s+(\S*)$') {
                $m = @(Get-GemmaModelCompletions $matches[1])
                if ($m.Count -eq 1) { $old=$b; $b='.model '+$m[0]; $c=$b.Length; Redraw $old $b $c }
                elseif ($m.Count -gt 1) { [Console]::Write("`r`n"+($m -join '  ')+ "`r`n> "); $row=[Console]::CursorTop; Redraw '' $b $c }
                elseif ($matches[1] -match ':') {
                    # Provider typed but its catalogue is not cached yet: say so instead of a bare beep.
                    [Console]::Write("`r`n[no cached models for '$($matches[1])' yet - run .model to browse the catalogue, then Tab again]")
                    [Console]::Write("`r`n> "); $row=[Console]::CursorTop; Redraw '' $b $c
                }
                else { [Console]::Beep(700,60) }
                continue
            }

            # .skill <TAB> completes built-in and user skill names.
            if ($b -match '^\.skill\s+(\S*)$') {
                $m = @(Get-GemmaSkillCompletions $matches[1])
                if ($m.Count -eq 1) { $old=$b; $b='.skill '+$m[0]; $c=$b.Length; Redraw $old $b $c }
                elseif ($m.Count -gt 1) { [Console]::Write("`r`n"+($m -join '  ')+ "`r`n> "); $row=[Console]::CursorTop; Redraw '' $b $c }
                else { [Console]::Beep(700,60) }
                continue
            }
            # Everything else: argument words come from the .help usage string, so any command
            # that documents its options is completable by construction.
            if ($b -match '^\.[^\s]+\s+\S*$') {
                $m = @(Get-GemmaCompletionCandidates -Line $b)
                if ($m.Count -eq 1) {
                    $head = ([regex]::Match($b, '^(\.[^\s]+\s+)[^\s]*$')).Groups[1].Value
                    $old=$b; $b=$head+$m[0]; $c=$b.Length; Redraw $old $b $c
                } elseif ($m.Count -gt 1) {
                    [Console]::Write("`r`n"+($m -join '  ')+"`r`n> "); $row=[Console]::CursorTop; Redraw '' $b $c
                } else { [Console]::Beep(700,60) }
                continue
            }

            # .file <TAB> / .text <TAB> / session filename <TAB>
            if ($b -match '^(\.(?:file|text|exportsession|loadsession))(\s+)(.*)$') {
                $head = $matches[1] + $matches[2]
                $typed = $matches[3]
                $items = @(Get-GemFiles $typed)

                if ($items.Count -eq 1) {
                    $clean=$typed.Trim('"').Trim("'")
                    if ([String]::IsNullOrEmpty($clean)) {
                        $path=$items[0].Name
                    } else {
                        $dir=[IO.Path]::GetDirectoryName($clean)
                        if ([String]::IsNullOrEmpty($dir)) { $path=$items[0].Name }
                        elseif ($dir.EndsWith('\') -or $dir.EndsWith('/')) { $path=$dir+$items[0].Name }
                        else { $path=$dir+'\'+$items[0].Name }
                    }
                    if ($typed.StartsWith('"') -or $typed.StartsWith("'")) { $path=$typed[0]+$path+$typed[0] }
                    if ($items[0].PSIsContainer) { $path+='\' }
                    $old=$b; $b=$head+$path; $c=$b.Length; Redraw $old $b $c
                } elseif ($items.Count -gt 1) {
                    $show=@($items | ForEach-Object { if($_.PSIsContainer){$_.Name+'\'}else{$_.Name} })
                    [Console]::Write("`r`n"+($show -join '  ')+"`r`nYou: ")
                    $row=[Console]::CursorTop; Redraw '' $b $c
                } else { [Console]::Beep(700,60) }
                continue
            }

            continue
        }

if (-not [Char]::IsControl($k.KeyChar)) {
    $old = $b

    if ($c -eq $b.Length) {
        $b += $k.KeyChar
    }
    else {
        $b = $b.Insert($c,[string]$k.KeyChar)
    }
    ++$c

    # Drain a burst of pasted characters before redrawing.
    while ([Console]::KeyAvailable) {
        $pk = [Console]::ReadKey($true)

        # A multiline paste is delivered as Enter/CR/LF control characters.
        # Preserve those as text line breaks; Enter typed after the paste burst
        # is handled by the outer input loop as submit.
        if ($pk.Key -eq [ConsoleKey]::Enter -or $pk.KeyChar -eq [char]13 -or $pk.KeyChar -eq [char]10) {
            if ($pk.KeyChar -eq [char]10 -and $b.EndsWith("`n")) { continue }
            if ($b.EndsWith("`r")) { $b = $b.TrimEnd([char]13) }
            $b = $b.Insert($c,"`n")
            ++$c
            continue
        }

        if (-not [Char]::IsControl($pk.KeyChar)) {
            if ($c -eq $b.Length) {
                $b += $pk.KeyChar
            }
            else {
                $b = $b.Insert($c,[string]$pk.KeyChar)
            }
            ++$c
        }
    }

    # One redraw for the whole burst instead of one per character.
    Redraw $old $b $c
}
}
}

function Read-GemLineFallback {
    $useConsoleReader = $false
    try {
        $useConsoleReader = ($Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected)
    } catch {
        $useConsoleReader = $false
    }
    if (-not $useConsoleReader) {
        return Read-Host '> '
    }
    try {
        return Read-GemLineConsole
    } catch {
        try { [Console]::TreatControlCAsInput = $false } catch {}
        Write-Host "[Console input fallback] $($_.Exception.Message)" -ForegroundColor Yellow
        return Read-Host '   >'
    }
}

# Only install the PSReadLine handler when PSReadLine really exists.
if ($script:UsePSReadLine) {
    # MIRA INPUT HISTORY - PSReadLine Up/Down
    Set-PSReadLineKeyHandler -Key UpArrow -ScriptBlock {
        $line = ''
        $cursor = 0
        [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line,[ref]$cursor)

        if ($script:MiraInputHistory.Count -eq 0) {
            [Console]::Beep(700,60)
            return
        }

        if ($script:MiraHistoryIndex -eq -1) {
            $script:MiraHistoryDraft = $line
            $script:MiraHistoryIndex = $script:MiraInputHistory.Count - 1
        }
        elseif ($script:MiraHistoryIndex -gt 0) {
            --$script:MiraHistoryIndex
        }

        $replacement = $script:MiraInputHistory[$script:MiraHistoryIndex]
        [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0,$line.Length,$replacement)
    }

    Set-PSReadLineKeyHandler -Key DownArrow -ScriptBlock {
        $line = ''
        $cursor = 0
        [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line,[ref]$cursor)

        if ($script:MiraHistoryIndex -eq -1) {
            [Console]::Beep(700,60)
            return
        }

        if ($script:MiraHistoryIndex -lt ($script:MiraInputHistory.Count - 1)) {
            ++$script:MiraHistoryIndex
            $replacement = $script:MiraInputHistory[$script:MiraHistoryIndex]
        }
        else {
            $replacement = $script:MiraHistoryDraft
            $script:MiraHistoryIndex = -1
        }

        [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0,$line.Length,$replacement)
    }
    Set-PSReadLineKeyHandler -Key Tab -ScriptBlock {
        $b='';$c=0
        [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$b,[ref]$c)
        if ($c -ne $b.Length) { return }

        if ($b -match '^!(.*)$') {
            $m=@(Get-GemCommands $matches[1])
            if ($m.Count -eq 1) { [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0,$b.Length,'!'+$m[0]) }
            elseif ($m.Count -gt 1) { [Console]::Write("`r`n"+($m -join '  ')+"`r`nYou: "+$b) }
            else { [Console]::Beep(700,60) }
            return
        }

        if ($b -match '^\.[^\s]*$') {
            $m=@($script:GemCommands | Where-Object { $_.StartsWith($b,[StringComparison]::OrdinalIgnoreCase) })
            if ($m.Count -eq 1) { [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0,$b.Length,$m[0]) }
            elseif ($m.Count -gt 1) { [Console]::Write("`r`n"+($m -join '  ')+"`r`nYou: "+$b) }
            else { [Console]::Beep(700,60) }
            return
        }

        if ($b -match '^(\.(?:file|text|exportsession|loadsession))(\s+)(.*)$') {
            $items=@(Get-GemFiles $matches[3])
            if ($items.Count -eq 1) {
                $t=$matches[3]; $clean=$t.Trim('"').Trim("'")
                $d=if([String]::IsNullOrEmpty($clean)){''}else{[IO.Path]::GetDirectoryName($clean)}
                $n=$items[0].Name
                $p=if([String]::IsNullOrEmpty($d)){$n}elseif($d.EndsWith('\') -or $d.EndsWith('/')){$d+$n}else{$d+'\'+$n}
                if($t.StartsWith('"') -or $t.StartsWith("'")){$p=$t[0]+$p+$t[0]}
                if($items[0].PSIsContainer){$p+='\'}
                [Microsoft.PowerShell.PSConsoleReadLine]::Replace(0,$b.Length,($matches[1]+$matches[2]+$p))
            } elseif ($items.Count -gt 1) {
                [Console]::Write("`r`n"+(@($items|ForEach-Object {$_.Name}) -join '  ')+"`r`nYou: "+$b)
            } else { [Console]::Beep(700,60) }
            return
        }

        try { [Microsoft.PowerShell.PSConsoleReadLine]::MenuComplete() }
        catch { [Microsoft.PowerShell.PSConsoleReadLine]::Complete() }
    }
}

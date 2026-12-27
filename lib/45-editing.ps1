# ==============================================================================
# 45 EDITING (split out of gemma-lite.ps1, ENG-J2)
# ==============================================================================


# ==============================================================================
# HELPER: EXTRACT AND SAVE CODE BLOCKS (.save)
# ==============================================================================
# Atomic text writer (SESS-J1): write to a sibling temp file and move it into
# place, so an interrupted write never leaves a half-written session or artifact.
function Save-GemmaTextFile {
    param([string]$Path, [string]$Content)
    $full = Resolve-GemmaToolPath -Path $Path
    $dir = Split-Path -Parent $full
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
        [void](New-Item -ItemType Directory -Path $dir -Force)
    }
    $tmp = $full + '.tmp_' + [guid]::NewGuid().ToString('N')
    try {
        [IO.File]::WriteAllText($tmp, [string]$Content, (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Force -ErrorAction SilentlyContinue }
        Move-Item -LiteralPath $tmp -Destination $full -Force -ErrorAction Stop
        return $full
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Save-GeminiCodeBlocks {
    param([string]$Text)

    $pattern = '(?s)```([a-zA-Z0-9_-]*)\r?\n(.*?)\r?\n\s*```'
    $matches = [System.Text.RegularExpressions.Regex]::Matches($Text, $pattern)

    if ($matches.Count -eq 0) {
        Write-Host "`n[No code blocks found in the response]" -ForegroundColor DarkYellow
        return
    }

    $index = 1
    foreach ($match in $matches) {
        $lang = $match.Groups[1].Value.ToLower().Trim()
        $code = $match.Groups[2].Value

        $ext = "txt"
        switch ($lang) {
            { $_ -in @('powershell', 'ps1') } { $ext = 'ps1' }
            { $_ -in @('python', 'py') }     { $ext = 'py' }
            { $_ -in @('javascript', 'js') } { $ext = 'js' }
            { $_ -in @('bash', 'sh') }       { $ext = 'sh' }
            { $_ -in @('batch', 'bat') }     { $ext = 'bat' }
            'json' { $ext = 'json' }
            default { if ($lang) { $ext = $lang } }
        }

        # Timestamped names: the old scheme overwrote gemcode_1.ps1 on every .save
        # and silently destroyed the previous extraction.
        $fileName = "gemcode_$((Get-Date).ToString('yyMMdd_HHmmss'))_$index.$ext"
        [void](Save-GemmaTextFile -Path $fileName -Content $code)
        Write-Host "`n[Saved code block $index to: $fileName ($($code.Length) bytes)]" -ForegroundColor Green
        $index++
    }
}

# ==============================================================================
# SURGICAL FILE EDITING (Task 6) - adapted from coding-shit\lib\Tools.ps1
# Exact-string replacement with EOL normalization, BOM preservation, uniqueness
# validation and an atomic write. Far more reliable than whole-file rewrites
# under function calling (this is what Claude Code / Cline do).
# ==============================================================================
function Invoke-GemmaEditFileTool {
    param([string]$Path, [string]$OldStr, [string]$NewStr, $ReplaceAll)

    if ([string]::IsNullOrWhiteSpace($Path)) { return "ERROR: path is required." }
    $rootFull = [System.IO.Path]::GetFullPath((Get-Location).Path)
    if ($Path.StartsWith('\')) { return "ERROR: absolute paths are not allowed." }
    try {
        $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($rootFull, $Path))
    } catch { return "ERROR: invalid path: $Path" }
    $withinRoot =
        $full.Equals($rootFull, [System.StringComparison]::OrdinalIgnoreCase) -or
        $full.StartsWith($rootFull + '\', [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $withinRoot) { return "ERROR: path is outside the workspace: $Path" }
    if ($full.Length -gt 2 -and $full.Substring(2).Contains(':')) { return "ERROR: path contains an alternate data stream: $Path" }
    if ($full -match '\.git(\\|$)') { return "ERROR: editing inside .git is not allowed." }
    if (Get-Command Test-GemmaProtectedPath -ErrorAction SilentlyContinue) {
        if (Test-GemmaProtectedPath -FullPath $full) { return "ERROR: editing a protected location is not allowed: $Path" }
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return "ERROR: file not found: $Path" }
    if ([string]::IsNullOrEmpty($OldStr)) { return "ERROR: old_str is required and must be non-empty." }
    if ($null -eq $NewStr) { $NewStr = "" }

    # Read raw bytes to detect a BOM and preserve the exact content.
    $bytes = [System.IO.File]::ReadAllBytes($full)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($hasBom -and $text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }

    # Detect newline style; normalize everything to LF so matching is exact.
    $eol = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $normText = $text -replace "`r`n", "`n"
    $normOld = $OldStr -replace "`r`n", "`n"
    $normNew = $NewStr -replace "`r`n", "`n"

    $count = ([regex]::Matches($normText, [regex]::Escape($normOld))).Count
    if ($count -eq 0) {
        return "ERROR: old_str was not found in $Path. Re-read the file and match it EXACTLY (whitespace/indentation matter)."
    }

    $doAll = $false
    if ($ReplaceAll -is [bool]) { $doAll = $ReplaceAll }
    elseif ($ReplaceAll -is [string]) { $doAll = $ReplaceAll -match '^(?i)(true|1|yes)$' }
    if ($count -gt 1 -and -not $doAll) {
        return "ERROR: old_str matches $count places in $Path. Add surrounding context to make it unique, or set replace_all=true."
    }

    if ($doAll) {
        $newText = $normText.Replace($normOld, $normNew)
    } else {
        $idx = $normText.IndexOf($normOld, [StringComparison]::Ordinal)
        $newText = $normText.Substring(0, $idx) + $normNew + $normText.Substring($idx + $normOld.Length)
    }

    # Restore the original newline style; write atomically preserving the BOM.
    # A backup is taken first so the edit can be reverted with .undo (EXEC-J3).
    if ($eol -eq "`r`n") { $newText = $newText -replace "`n", "`r`n" }
    $enc = New-Object System.Text.UTF8Encoding($hasBom)
    $editBackup = ''
    if (Get-Command Get-GemmaBackupPath -ErrorAction SilentlyContinue) {
        try {
            $editBackup = Get-GemmaBackupPath -FullPath $full
            Copy-Item -LiteralPath $full -Destination $editBackup -Force -ErrorAction Stop
        } catch { $editBackup = '' }
    }
    $tmp = "$full.tmp-edit"
    [System.IO.File]::WriteAllText($tmp, $newText, $enc)
    Move-Item -LiteralPath $tmp -Destination $full -Force
    if ($null -ne $script:GemmaWriteStack) {
        [void]$script:GemmaWriteStack.Add([pscustomobject]@{ Path = $full; Backup = $editBackup; Created = $false; When = (Get-Date) })
    }

    return "Edited $Path ($count replacement(s)). Backup: $(if ($editBackup) { $editBackup } else { 'none' }) - revert with .undo."
}

# Message history repair (Task 8): guarantee the tool-call/response pairing stays
# valid. Any functionResponse without a matching functionCall in the repaired
# range is dropped; any functionCall without a response gets a CANCELLED stub.
# Adapted from Repair-AgentMessages in coding-shit\lib\Agent.ps1.
# HIST-J1 (diagnostic half): the transcript is still Gemini-shaped at rest, but
# these are the invariants it is supposed to hold. Checking them beats guessing
# when a turn goes incoherent: a violation names the turn index and the rule.
function Assert-GemmaHistory {
    param($History, [switch]$AtRequest)
    $problems = New-Object System.Collections.Generic.List[string]
    $turns = @($History)
    if ($turns.Count -eq 0) { return @() }

    for ($i = 0; $i -lt $turns.Count; $i++) {
        $turn = $turns[$i]
        if ($null -eq $turn) { [void]$problems.Add("turn $i is null"); continue }
        $role = [string]$turn.role
        if ([string]::IsNullOrWhiteSpace($role)) { [void]$problems.Add("turn $i has no role") }
        $parts = @($turn.parts)
        if ($parts.Count -eq 0) { [void]$problems.Add("turn $i ($role) has no parts"); continue }

        $callIds = New-Object System.Collections.Generic.List[string]
        $responseIds = New-Object System.Collections.Generic.List[string]
        foreach ($part in $parts) {
            if ($null -eq $part) { [void]$problems.Add("turn $i has a null part"); continue }
            if ($null -ne $part.functionCall) {
                $cid = [string]$part.functionCall.id
                if ([string]::IsNullOrWhiteSpace($cid)) { [void]$problems.Add("turn $i has a functionCall without an id") }
                else { [void]$callIds.Add($cid) }
                if ([string]::IsNullOrWhiteSpace([string]$part.functionCall.name)) { [void]$problems.Add("turn $i has a functionCall without a name") }
            }
            if ($null -ne $part.functionResponse) {
                $rid = [string]$part.functionResponse.id
                if ([string]::IsNullOrWhiteSpace($rid)) { [void]$problems.Add("turn $i has a functionResponse without an id") }
                else { [void]$responseIds.Add($rid) }
            }
        }
        if ($responseIds.Count -gt 0) {
            if ($i -eq 0) { [void]$problems.Add('turn 0 is a functionResponse with no call before it') }
            elseif ([string]$turns[$i - 1].role -ne 'model') { [void]$problems.Add("turn $i has functionResponse(s) but turn " + ($i - 1) + ' is not a model turn') }
        }
        foreach ($cid in $callIds) {
            # Tool results live in the user turn that immediately follows the model
            # turn, so a plain 'stop at the next user turn' rule rejects every valid
            # sequence. A user turn only ends the pairing window when it carries no
            # functionResponse parts of its own.
            $satisfied = $false
            for ($j = $i + 1; $j -lt $turns.Count -and -not $satisfied; $j++) {
                $nextTurn = $turns[$j]
                if ($null -eq $nextTurn) { break }
                $nextHasResponses = $false
                foreach ($p2 in @($nextTurn.parts)) {
                    if ($null -eq $p2 -or $null -eq $p2.functionResponse) { continue }
                    $nextHasResponses = $true
                    if ([string]$p2.functionResponse.id -eq $cid) { $satisfied = $true; break }
                }
                if ($satisfied) { break }
                if ([string]$nextTurn.role -eq 'user' -and -not $nextHasResponses) { break }
            }
            if (-not $satisfied) { [void]$problems.Add("functionCall $cid in turn $i never gets a functionResponse before the next user turn") }
        }
    }

    if ([string]$turns[0].role -ne 'user') { [void]$problems.Add('the transcript does not start with a user turn') }
    # At request time the transcript is *supposed* to end with the newest user
    # message, so the trailing-turn rule only means something for a stored transcript.
    # A user turn made of functionResponse parts is a legitimate pending request
    # (the tool loop appends results and then asks again), so it is not a violation.
    $lastRole = [string]$turns[$turns.Count - 1].role
    if (-not $AtRequest -and $lastRole -ne 'model') {
        $lastHasResponses = $false
        foreach ($lp in @($turns[$turns.Count - 1].parts)) {
            if ($null -ne $lp -and $null -ne $lp.functionResponse) { $lastHasResponses = $true; break }
        }
        if (-not $lastHasResponses) { [void]$problems.Add("the transcript ends with a '$lastRole' turn and no pending tool results") }
    }
    return $problems.ToArray()
}

# After a repair attempt, say what is still wrong instead of pretending it is clean.
function Show-GemmaHistoryProblems {
    param($History, [string]$Label = 'Session')
    $problems = @()
    try { $problems = @(Assert-GemmaHistory -History $History) } catch { return 0 }
    if ($problems.Count -eq 0) { return 0 }
    Write-Host ("[{0}] {1} transcript invariant violation(s) remain after repair:" -f $Label, $problems.Count) -ForegroundColor Yellow
    foreach ($hp in ($problems | Select-Object -First 5)) { Write-Host ('  - ' + [string]$hp) -ForegroundColor DarkYellow }
    return $problems.Count
}

function Repair-GemmaMessages {
    param([System.Collections.ArrayList]$History, [int]$FromIndex = 0)
    if ($History.Count -le 0) { return 0 }
    if ($FromIndex -lt 0) { $FromIndex = 0 }
    $repaired = 0

    # Pass 1: every functionResponse needs a matching functionCall id.
    $callIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    for ($i = $FromIndex; $i -lt $History.Count; $i++) {
        $turn = $History[$i]
        if ($null -eq $turn -or $null -eq $turn.parts) { continue }
        foreach ($part in @($turn.parts)) {
            if ($null -eq $part -or $null -eq $part.functionCall) { continue }
            $fcId = [string]$part.functionCall.id
            if ([string]::IsNullOrWhiteSpace($fcId)) { $fcId = 'call_' + [guid]::NewGuid().ToString('N').Substring(0, 12) }
            $callIds.Add($fcId) | Out-Null
        }
    }
    for ($i = $FromIndex; $i -lt $History.Count; $i++) {
        $turn = $History[$i]
        if ($null -eq $turn -or $turn.role -ne 'user' -or $null -eq $turn.parts) { continue }
        $parts = @($turn.parts)
        $newParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in $parts) {
            $fr = $null
            if ($part -is [System.Collections.IDictionary] -and $part.Contains('functionResponse')) { $fr = $part.functionResponse }
            elseif ($null -ne $part -and $part.PSObject.Properties['functionResponse']) { $fr = $part.functionResponse }
            if ($null -ne $fr) {
                $frId = [string]$fr.id
                if ([string]::IsNullOrWhiteSpace($frId) -or -not $callIds.Contains($frId)) {
                    $repaired++   # orphan reply -> dropped
                    continue
                }
            }
            [void]$newParts.Add($part)
        }
        if ($newParts.Count -ne $parts.Count) {
            if ($newParts.Count -eq 0) {
                $History[$i] = @{ role = 'user'; parts = @(@{ text = '[Tool response discarded: no matching tool call.]' }) }
            } else {
                $History[$i] = @{ role = $turn.role; parts = @($newParts.ToArray()) }
            }
        }
    }

    # Pass 2: every functionCall needs a matching functionResponse.
    $answered = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    for ($i = $FromIndex; $i -lt $History.Count; $i++) {
        $turn = $History[$i]
        if ($null -eq $turn -or $null -eq $turn.parts) { continue }
        foreach ($part in @($turn.parts)) {
            $fr = $null
            if ($part -is [System.Collections.IDictionary] -and $part.Contains('functionResponse')) { $fr = $part.functionResponse }
            elseif ($null -ne $part -and $part.PSObject.Properties['functionResponse']) { $fr = $part.functionResponse }
            if ($null -ne $fr -and -not [string]::IsNullOrWhiteSpace([string]$fr.id)) { $answered.Add([string]$fr.id) | Out-Null }
        }
    }
    for ($i = $FromIndex; $i -lt $History.Count; $i++) {
        $turn = $History[$i]
        if ($null -eq $turn -or $turn.role -ne 'model' -or $null -eq $turn.parts) { continue }
        $missing = New-Object System.Collections.Generic.List[string]
        foreach ($part in @($turn.parts)) {
            if ($null -eq $part -or $null -eq $part.functionCall) { continue }
            $fcId = [string]$part.functionCall.id
            if (-not [string]::IsNullOrWhiteSpace($fcId) -and -not $answered.Contains($fcId)) {
                [void]$missing.Add($fcId)
            }
        }
        if ($missing.Count -gt 0) {
            # The stub must land in a user turn: a functionResponse part inside a
            # model turn is not a transcript the provider accepts, and the previous
            # version wrote exactly that, so repair produced an invalid history.
            $stubParts = New-Object System.Collections.Generic.List[object]
            foreach ($mId in $missing) {
                $callName = 'cancelled'
                foreach ($part in @($turn.parts)) {
                    if ($null -ne $part -and $null -ne $part.functionCall -and [string]$part.functionCall.id -eq $mId -and -not [string]::IsNullOrWhiteSpace([string]$part.functionCall.name)) {
                        $callName = [string]$part.functionCall.name
                        break
                    }
                }
                [void]$stubParts.Add(@{ functionResponse = @{ id = $mId; name = $callName; response = @{ output = '[CANCELLED: no result recorded for this call]' } } })
                $repaired++
            }
            $stubArray = @($stubParts.ToArray())
            $nextIdx = $i + 1
            $mergedIntoNext = $false
            if ($nextIdx -lt $History.Count) {
                $nextTurn = $History[$nextIdx]
                if ($null -ne $nextTurn -and [string]$nextTurn.role -eq 'user') {
                    $nextHasResponses = $false
                    foreach ($np in @($nextTurn.parts)) {
                        if ($null -ne $np -and $null -ne $np.functionResponse) { $nextHasResponses = $true; break }
                    }
                    if ($nextHasResponses) {
                        $History[$nextIdx] = @{ role = 'user'; parts = @(@($nextTurn.parts) + $stubArray) }
                        $mergedIntoNext = $true
                    }
                }
            }
            if (-not $mergedIntoNext) {
                $stubTurn = @{ role = 'user'; parts = $stubArray }
                if ($nextIdx -ge $History.Count) { [void]$History.Add($stubTurn) }
                else { $History.Insert($nextIdx, $stubTurn) }
                $i++
            }
        }
    }

    # Pass 3: a functionResponse part inside a model turn is not a legal transcript,
    # and builds before this one wrote exactly that when repairing. Move any such
    # parts into a user turn so old session files heal on load instead of failing at
    # the provider.
    for ($i = $FromIndex; $i -lt $History.Count; $i++) {
        $turn = $History[$i]
        if ($null -eq $turn -or [string]$turn.role -ne 'model' -or $null -eq $turn.parts) { continue }
        $movedParts = New-Object System.Collections.Generic.List[object]
        $keptParts = New-Object System.Collections.Generic.List[object]
        foreach ($part in @($turn.parts)) {
            if ($null -ne $part -and $null -ne $part.functionResponse) { [void]$movedParts.Add($part) }
            else { [void]$keptParts.Add($part) }
        }
        if ($movedParts.Count -eq 0) { continue }
        $repaired += $movedParts.Count
        if ($keptParts.Count -eq 0) {
            $History.RemoveAt($i)
            $i--
            continue
        }
        $History[$i] = @{ role = 'model'; parts = @($keptParts.ToArray()) }
        $moveIdx = $i + 1
        $moveMerged = $false
        if ($moveIdx -lt $History.Count -and $null -ne $History[$moveIdx] -and [string]$History[$moveIdx].role -eq 'user') {
            $History[$moveIdx] = @{ role = 'user'; parts = @(@($movedParts.ToArray()) + @($History[$moveIdx].parts)) }
            $moveMerged = $true
        }
        if (-not $moveMerged) {
            $moveTurn = @{ role = 'user'; parts = @($movedParts.ToArray()) }
            if ($moveIdx -ge $History.Count) { [void]$History.Add($moveTurn) }
            else { $History.Insert($moveIdx, $moveTurn); $i++ }
        }
    }

    return $repaired
}
# Short interactive entry points: -p asks Mira; -e generates a command without running it.
if (-not $script:OneShot) {
    try { Clear-Host } catch {}
    # Stop the boot clock at the first prompt: everything from process start to here is
    # what the user waits for on a cold Win7 shell.
    try { $script:GemmaBootMs = [int]$script:GemmaBootWatch.Elapsed.TotalMilliseconds } catch { $script:GemmaBootMs = 0 }
    if ([bool]$MIRA_BOOT_TIMING) {
        Write-Host ("[boot {0} ms | modules {1} ms, {2} file(s)]" -f [int]$script:GemmaBootMs, [int]$script:GemmaLibLoadMs, @($script:GemmaLibModules).Count) -ForegroundColor DarkGray
    }
    # The full list lives behind .help now; the first screen names what people reach
    # for first and says where the rest is.
    Write-Host ".help for all commands  |  .q quit  |  .stats usage  |  .tools what the model can do  |  .ask / .autopilot permissions`n" -ForegroundColor DarkGray
}

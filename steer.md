> **Note on cloning:** This environment has no internet access, so I could not run `git clone https://github.com/cline/cline` into the workspace. Instead, I checked the live `cline/cline` source files and changelogs on GitHub (`sdk/packages/agents/src/agent-runtime.ts`, `sdk/ARCHITECTURE.md`, `sdk/CHANGELOG.md`, `apps/cli/CHANGELOG.md`, `apps/examples/desktop-app/CHANGELOG.md`, and `CHANGELOG.md`) and mirrored their exact queue/steering architecture for Win7 PowerShell 5.1.

### What `cline/cline` does (and how this adapts it to Win7 PS 5.1)

| `cline/cline` pattern | Source | Win7 / PS 5.1 implementation |
|---|---|---|
| Consume queued input at **every** request boundary (including retries & continuations) | `sdk/packages/agents/src/agent-runtime.ts` (`consumePendingUserMessage`) | Drained on SSE stream reads, blocking waits, HTTP retry backoff sleeps, and after every tool call / round |
| Atomic single-step promotion of queue head so rapid `Enter` cannot race or double-steer | `sdk/ARCHITECTURE.md` (`pendingPrompts.steerFirst`), `sdk/CHANGELOG.md` | `Claim-GemmaQueuedItemForSteer` removes from `$script:GemmaMessageQueue` and appends to `$script:GemmaPendingSteer` in one synchronous step |
| `Enter` with empty composer steers the first queued message into the running turn | `apps/examples/desktop-app/CHANGELOG.md` (v0.0.29), `apps/cli/CHANGELOG.md` | Live 1-line bottom composer shows `[Q:n] "..." \| Enter:steer Up:browse`; empty `Enter` atomically steers head |
| Messages queued during a turn survive aborts/interruptions instead of dropping | `apps/examples/desktop-app/CHANGELOG.md`, `apps/cli/CHANGELOG.md` | `Ctrl+C` or API failure pauses auto-run (`$script:GemmaQueueAutoRunPaused = $true`) and keeps queued prompts intact |
| Deleting a queued prompt removes it completely (never executes / leaves stale state) | `apps/examples/desktop-app/CHANGELOG.md` (v0.0.26) | `Del` in queue browser or `/queue rm <n>` removes only from `$script:GemmaMessageQueue` |
| Queue visible while streaming; edit/send-now/delete individually; steer on already-gone item surfaces a notice | `CHANGELOG.md`, `apps/examples/desktop-app/CHANGELOG.md` | `Up`/`Down` browses, `Tab` edits, `Enter` steers, `Del` removes; race-dequeued edits/steers show explicit notices |
| Win7 `conhost.exe` safety | This script | Zero ANSI/VT codes, zero runspaces/background threads, pure `[Console]::SetCursorPosition` + `WindowTop` + `WindowHeight` + `BufferWidth - 1`; live bar hides when inactive; pure ASCII (preserves UTF-8 BOM & LF/CRLF) |

### Key behaviors added
- **Default mid-turn mode (`$MIRA_DEFAULT_MIDTURN_MODE = 'queue'`, cap `20`):**
  - **Queue mode:** `Enter` queues (FIFO), `Ctrl+Enter` steers immediately.
  - **Steer mode (`/queue mode steer`):** `Enter` steers immediately, `Ctrl+Enter` queues.
  - **Explicit overrides inside live bar:** `/steer <msg>` always steers, `/queue <msg>` always queues.
  - **Empty `Enter` when queue non-empty:** atomically claims and steers the queue head.
  - **Queue browser (when draft is empty):** `Up`/`Down` select, `Tab` loads into live composer (`Enter` saves, `Ctrl+Enter` saves & steers, `Esc` cancels edit), `Del` deletes, `Enter` steers selected.
  - **`Esc`:** cancels edit -> exits queue browser -> clears draft (never aborts the turn).
  - **`Ctrl+C`:** cancels request/turn and pauses queue auto-run so pending messages don't fire unexpectedly.
- **Provider & tool-loop safety (Antigravity, Gemini API, NVIDIA NIM):**
  - Aborts active SSE or blocking request via `Request.Abort()`, preserves streamed `PartialAnswer` (`[interrupted by user steering]`), and keeps alternating `user`/`model`/`user` roles.
  - Deduplicates all 4 async-wait loops into `Wait-GemmaAsyncResult` and drains keys even when fast SSE reads finish with `$task.IsCompleted` already `true`.
  - In multi-tool rounds, pending steer/cancel marks remaining tools `SKIPPED` with matching `functionResponse` entries so `Repair-GemmaMessages` parity stays clean, then injects steering text right after tool results.
  - Tool approval prompts (`Test-GemmaToolApproval` / `Read-GemmaApprovalKey`) drain buffered keys with `-AllowSteer:$false -NoDraw` so drafts are preserved and queued instead of accidentally approving/denying.
  - Late steer arriving on the final `[DONE]` packet is promoted to index `0` of the queue so it runs immediately next turn.
  - Unsubmitted drafts carry over into `Read-GemLineConsole -InitialText` when a turn ends.
  - `/new` and `/clear` clear the queue, pending steers, and live composer.
- **Idle slash commands (with Tab completion & status bar `Q:n` badge):**
  - `/queue [list|add|run|steer|edit|rm|clear|mode]` (aliases: `next`, `resume`, `del`, `delete`, `remove`; bare `/queue <msg>` adds paused)
  - `/steer <msg>` (or bare `/steer` to immediately run the queue head)

### Apply script (`Apply-QueueSteer.ps1`)

Save as `Apply-QueueSteer.ps1` next to your script (e.g. `gemma.ps1`) and run:

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\Apply-QueueSteer.ps1 -Path .\gemma.ps1
```

It creates a timestamped `.bak-yyMMddHHmmss` backup, verifies every anchor is unique, preserves UTF-8 BOM and LF/CRLF line endings, and contains only pure ASCII.

```powershell
# Apply-QueueSteer.ps1 (Windows PowerShell 5.1 / Win7 compatible, pure ASCII)
# Usage: powershell.exe -ExecutionPolicy Bypass -File .\Apply-QueueSteer.ps1 -Path .\gemma.ps1
param([Parameter(Mandatory = $true)][string]$Path)
$ErrorActionPreference = 'Stop'

$fullPath = (Resolve-Path -LiteralPath $Path).Path
$rawBytes = [System.IO.File]::ReadAllBytes($fullPath)
$hasBom = ($rawBytes.Length -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF)
$bomLen = if ($hasBom) { 3 } else { 0 }
$src = [System.Text.Encoding]::UTF8.GetString($rawBytes, $bomLen, $rawBytes.Length - $bomLen)
$useCrlf = ($src.IndexOf("`r`n") -ge 0)
$text = $src.Replace("`r`n", "`n")

function Replace-Once([string]$Doc, [string]$Old, [string]$New, [string]$Label) {
    $o = $Old.Replace("`r`n", "`n"); $n = $New.Replace("`r`n", "`n")
    $i = $Doc.IndexOf($o, [StringComparison]::Ordinal)
    if ($i -lt 0) { throw "Patch [$Label] anchor not found." }
    if ($Doc.IndexOf($o, $i + 1, [StringComparison]::Ordinal) -ge 0) { throw "Patch [$Label] anchor matched >1 time." }
    return $Doc.Substring(0, $i) + $n + $Doc.Substring($i + $o.Length)
}

function Replace-Span([string]$Doc, [string]$Start, [string]$End, [string]$New, [string]$Label) {
    $s = $Start.Replace("`r`n", "`n"); $e = $End.Replace("`r`n", "`n"); $n = $New.Replace("`r`n", "`n")
    $i = $Doc.IndexOf($s, [StringComparison]::Ordinal)
    if ($i -lt 0) { throw "Span [$Label] start not found." }
    if ($Doc.IndexOf($s, $i + 1, [StringComparison]::Ordinal) -ge 0) { throw "Span [$Label] start matched >1 time." }
    $j = $Doc.IndexOf($e, $i, [StringComparison]::Ordinal)
    if ($j -lt 0) { throw "Span [$Label] end not found." }
    # $Start is guaranteed unique; $End matches the first closing boundary after $Start.
    return $Doc.Substring(0, $i) + $n + $Doc.Substring($j + $e.Length)
}

# 1. Config + runtime state
$text = Replace-Once $text "`$MIRA_SPINNER_INTERVAL_MS = 150`n`$MIRA_CONSOLE_TITLE = 'GEMMA CLI'" @'
$MIRA_SPINNER_INTERVAL_MS = 150
$MIRA_DEFAULT_MIDTURN_MODE = 'queue'        # 'queue' (Enter queues, Ctrl+Enter steers) or 'steer'
$MIRA_MAX_QUEUED_MESSAGES = 20              # FIFO queued prompt cap while agent is working
$MIRA_CONSOLE_TITLE = 'GEMMA CLI'
'@ 'cfg'

$text = Replace-Once $text "`$script:HasSkipHeaderValidation = (Get-Command Invoke-RestMethod).Parameters.ContainsKey('SkipHeaderValidation')" @'
$script:HasSkipHeaderValidation = (Get-Command Invoke-RestMethod).Parameters.ContainsKey('SkipHeaderValidation')
$script:MidTurnSendMode = $MIRA_DEFAULT_MIDTURN_MODE
$script:GemmaMessageQueue = [System.Collections.Generic.List[object]]::new()
$script:GemmaPendingSteer = [System.Collections.Generic.List[object]]::new()
$script:GemmaQueueNextId = 1
$script:GemmaQueueAutoRunPaused = $false
$script:GemmaInTurn = $false
$script:GemmaLiveComposer = @{
    Active=$false; Buffer=''; Cursor=0; SelectedQueueIdx=-1
    EditingItemId=$null; EditingBackup=$null; Drawn=$false; DrawnRow=-1
    DrawnWidth=0; Notice=''; NoticeUntilMs=0L; StreamRow=-1; StreamCol=-1
    LastDrawMs=-1000L; Clock=[System.Diagnostics.Stopwatch]::StartNew()
}
'@ 'state'

# 2. Queue, Steering, Live Composer (Win7 conhost safe), Async Wait Helper
$text = Replace-Once $text 'function Test-GemmaSseFallbackEligible {' @'
# ==============================================================================
# QUEUED MESSAGES & MID-TURN STEERING (Cline-style, Win7 Conhost Safe)
# ==============================================================================
function Get-GemmaExceptionWithFlag {
    param([object]$ErrorRecord, [Parameter(Mandatory=$true)][string]$Key)
    if ($null -eq $ErrorRecord) { return $null }
    $cur = if ($ErrorRecord -is [System.Exception]) { $ErrorRecord } else { $ErrorRecord.Exception }
    while ($null -ne $cur) {
        try { if ($cur.Data -and $cur.Data.Contains($Key) -and [bool]$cur.Data[$Key]) { return $cur } } catch {}
        $cur = $cur.InnerException
    }
    return $null
}
function Test-GemmaExceptionFlag {
    param([object]$ErrorRecord, [Parameter(Mandatory=$true)][string]$Key)
    return ($null -ne (Get-GemmaExceptionWithFlag -ErrorRecord $ErrorRecord -Key $Key))
}
function New-GemmaSignalException {
    param([ValidateSet('cancel','steer')][string]$Kind)
    $msg = if ($Kind -eq 'steer') { 'Request steered by user.' } else { 'Request cancelled by user.' }
    $ex = New-Object System.OperationCanceledException($msg)
    $ex.Data[$(if ($Kind -eq 'steer') { 'IsSteer' } else { 'IsCancelled' })] = $true
    return $ex
}
function Format-GemmaQueuePreview {
    param([string]$Text, [int]$MaxLen = 48)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $one = [regex]::Replace([regex]::Replace($Text, '[\r\n\t]+', ' '), '[\x00-\x1F\x7F]', '')
    $one = [regex]::Replace($one, ' {2,}', ' ').Trim()
    if ($MaxLen -lt 4) { $MaxLen = 4 }
    if ($one.Length -gt $MaxLen) { return ($one.Substring(0, $MaxLen - 3) + '...') }
    return $one
}
function Set-GemmaLiveNotice {
    param([string]$Message, [int]$DurationMs = 2600)
    $lc = $script:GemmaLiveComposer
    $lc.Notice = [string]$Message
    $lc.NoticeUntilMs = $lc.Clock.ElapsedMilliseconds + [long]$DurationMs
    $lc.Active = $true
}
function Test-GemmaLiveBarShouldShow {
    $lc = $script:GemmaLiveComposer
    if ($null -eq $lc) { return $false }
    if ($lc.Buffer.Length -gt 0 -or $lc.SelectedQueueIdx -ge 0 -or $null -ne $lc.EditingItemId -or $script:GemmaMessageQueue.Count -gt 0) { return $true }
    if (-not [string]::IsNullOrEmpty($lc.Notice)) {
        if ($lc.Clock.ElapsedMilliseconds -lt $lc.NoticeUntilMs) { return $true }
        $lc.Notice = ''; $lc.NoticeUntilMs = 0L
    }
    return $false
}
function Reset-GemmaLiveComposerState {
    param([switch]$KeepDraft)
    $lc = $script:GemmaLiveComposer
    $lc.Drawn=$false; $lc.DrawnRow=-1; $lc.DrawnWidth=0; $lc.StreamRow=-1; $lc.StreamCol=-1
    $lc.SelectedQueueIdx=-1; $lc.EditingItemId=$null; $lc.EditingBackup=$null; $lc.Notice=''; $lc.NoticeUntilMs=0L
    if (-not $KeepDraft) { $lc.Buffer=''; $lc.Cursor=0; $lc.Active=$false }
    else { $lc.Active = (Test-GemmaLiveBarShouldShow) }
}
function Add-GemmaQueuedMessage {
    param([Parameter(Mandatory=$true)][string]$Text, [ValidateSet('queue','steer')][string]$Mode = 'queue', [switch]$Prepend)
    $clean = ([string]$Text).Replace("`r`n", "`n").Replace("`r", "`n").Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) { return $null }
    if (-not $Prepend -and $script:GemmaMessageQueue.Count -ge $MIRA_MAX_QUEUED_MESSAGES) {
        Set-GemmaLiveNotice "Queue full ($MIRA_MAX_QUEUED_MESSAGES max)"; return $null
    }
    $item = [pscustomobject]@{ Id=$script:GemmaQueueNextId; Text=$clean; Mode=$Mode; CreatedAt=[DateTimeOffset]::Now }
    $script:GemmaQueueNextId++
    if ($Prepend) { $script:GemmaMessageQueue.Insert(0, $item) } else { [void]$script:GemmaMessageQueue.Add($item) }
    return $item
}
function Take-GemmaNextQueuedMessage {
    if ($script:GemmaMessageQueue.Count -le 0) { return $null }
    $it = $script:GemmaMessageQueue[0]; $script:GemmaMessageQueue.RemoveAt(0); return $it
}
function Remove-GemmaQueuedItemAt {
    param([int]$Index)
    if ($Index -lt 0 -or $Index -ge $script:GemmaMessageQueue.Count) { return $null }
    $it = $script:GemmaMessageQueue[$Index]; $script:GemmaMessageQueue.RemoveAt($Index); return $it
}
function Update-GemmaQueuedItemById {
    param([int]$Id, [string]$NewText)
    $clean = ([string]$NewText).Replace("`r`n", "`n").Replace("`r", "`n").Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) { return $false }
    for ($i=0; $i -lt $script:GemmaMessageQueue.Count; $i++) {
        if ([int]$script:GemmaMessageQueue[$i].Id -eq $Id) { $script:GemmaMessageQueue[$i].Text = $clean; return $true }
    }
    return $false
}
function Claim-GemmaQueuedItemForSteer {
    param([int]$Index = 0, [int]$Id = -1)
    $t = -1
    if ($Id -ge 0) {
        for ($i=0; $i -lt $script:GemmaMessageQueue.Count; $i++) { if ([int]$script:GemmaMessageQueue[$i].Id -eq $Id) { $t=$i; break } }
    } elseif ($Index -ge 0 -and $Index -lt $script:GemmaMessageQueue.Count) { $t = $Index }
    if ($t -lt 0) { return $null }
    # Atomic remove-and-enqueue prevents double-steer on rapid Enter.
    $it = $script:GemmaMessageQueue[$t]; $script:GemmaMessageQueue.RemoveAt($t); $it.Mode = 'steer'
    [void]$script:GemmaPendingSteer.Add($it); return $it
}
function Submit-GemmaSteerText {
    param([Parameter(Mandatory=$true)][string]$Text)
    $clean = ([string]$Text).Replace("`r`n", "`n").Replace("`r", "`n").Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) { return $null }
    $it = [pscustomobject]@{ Id=$script:GemmaQueueNextId; Text=$clean; Mode='steer'; CreatedAt=[DateTimeOffset]::Now }
    $script:GemmaQueueNextId++; [void]$script:GemmaPendingSteer.Add($it); return $it
}
function Take-GemmaPendingSteers {
    if ($script:GemmaPendingSteer.Count -le 0) { return @() }
    $out = @($script:GemmaPendingSteer.ToArray()); $script:GemmaPendingSteer.Clear(); return $out
}
function Clear-GemmaLiveBar {
    param([switch]$ResetStreamPos)
    $lc = $script:GemmaLiveComposer; if ($null -eq $lc) { return }
    $canOut = $false
    try { $canOut = (-not [Console]::IsOutputRedirected) -and (-not $script:CommandMode) } catch {}
    if ($lc.Drawn -and $canOut) {
        try {
            $bh=[Console]::BufferHeight; $bw=[Console]::BufferWidth
            if ($lc.DrawnRow -ge 0 -and $lc.DrawnRow -lt $bh) {
                [Console]::SetCursorPosition(0, $lc.DrawnRow)
                [Console]::Write((' ' * [Math]::Max(1, [Math]::Min($lc.DrawnWidth, $bw - 1))))
            }
            if ($lc.StreamRow -ge 0 -and $lc.StreamCol -ge 0) {
                [Console]::SetCursorPosition([Math]::Max(0,[Math]::Min($bw-1,$lc.StreamCol)), [Math]::Max(0,[Math]::Min($bh-1,$lc.StreamRow)))
            }
        } catch {}
    }
    $lc.Drawn=$false; $lc.DrawnRow=-1; $lc.DrawnWidth=0
    if ($ResetStreamPos) { $lc.StreamRow=-1; $lc.StreamCol=-1 }
}
function Format-GemmaLiveBufferSlice {
    param([string]$Buf, [int]$Cursor, [int]$Avail)
    $v = [regex]::Replace($Buf, '[\r\n\t]+', ' ')
    $cp = [Math]::Max(0, [Math]::Min($v.Length, $Cursor))
    $st = if ($cp -ge $Avail) { $cp - $Avail + 1 } else { 0 }
    if ($st + $Avail -gt $v.Length) { $st = [Math]::Max(0, $v.Length - $Avail) }
    $shown = $v.Substring($st, [Math]::Min($Avail, $v.Length - $st))
    return $shown.Insert([Math]::Max(0, [Math]::Min($shown.Length, $cp - $st)), '_')
}
function Show-GemmaLiveBar {
    param([double]$ElapsedSec = -1, [switch]$Force)
    $lc = $script:GemmaLiveComposer
    if ($null -eq $lc -or -not $script:GemmaInTurn -or $script:CommandMode -or $script:OneShot) { return }
    $can = $false
    try { $can = ($Host.Name -eq 'ConsoleHost') -and (-not [Console]::IsOutputRedirected) -and (-not [Console]::IsInputRedirected) } catch {}
    if (-not $can) { return }
    if (-not (Test-GemmaLiveBarShouldShow)) { if ($lc.Drawn) { Clear-GemmaLiveBar }; $lc.Active=$false; return }
    $lc.Active = $true
    $nowMs = $lc.Clock.ElapsedMilliseconds
    if (-not $Force -and $lc.Drawn -and ($nowMs - $lc.LastDrawMs) -lt 45) { return }
    $lc.LastDrawMs = $nowMs
    try {
        $winW=[Console]::WindowWidth; $bufW=[Console]::BufferWidth; $winH=[Console]::WindowHeight; $bufH=[Console]::BufferHeight
        $uw = [Math]::Max(1, [Math]::Min($winW, $bufW) - 1)
        if ($winH -lt 4 -or $uw -lt 20) { return }
        $barRow = [Math]::Min($bufH - 1, [Console]::WindowTop + $winH - 1)
        if (-not $lc.Drawn -or $lc.StreamRow -lt 0 -or $lc.StreamCol -lt 0) {
            $cr=[Console]::CursorTop; $cc=[Console]::CursorLeft
            if ($cr -ge $barRow) {
                [Console]::Write("`r`n")
                $abr = [Math]::Min($bufH - 1, [Console]::WindowTop + $winH - 1)
                $lc.StreamRow = if ($abr -gt $cr) { $cr } else { [Math]::Max(0, $cr - 1) }
                $lc.StreamCol = $cc; $barRow = $abr
            } else { $lc.StreamRow=$cr; $lc.StreamCol=$cc }
        }
        if ($lc.Drawn -and ($lc.DrawnRow -ne $barRow -or $lc.DrawnWidth -ne $uw) -and $lc.DrawnRow -ge 0 -and $lc.DrawnRow -lt $bufH) {
            [Console]::SetCursorPosition(0, $lc.DrawnRow)
            [Console]::Write((' ' * [Math]::Max(1, [Math]::Min($lc.DrawnWidth, $bufW - 1))))
        }
        $qc = $script:GemmaMessageQueue.Count
        $tp = if ($ElapsedSec -ge 0) { ([math]::Round($ElapsedSec,1)).ToString('0.0',[Globalization.CultureInfo]::InvariantCulture) + 's ' } else { '' }
        $isSteer = ($script:MidTurnSendMode -eq 'steer'); $col = 'DarkYellow'
        if ($lc.SelectedQueueIdx -ge $qc) { $lc.SelectedQueueIdx = $qc - 1 }
        if ($lc.SelectedQueueIdx -ge 0 -and $qc -gt 0) {
            $pfx = "[${tp}Q $($lc.SelectedQueueIdx + 1)/$qc] "
            $hint = ' (Enter:steer Tab:edit Del:rm Esc:back)'
            if (($pfx.Length + $hint.Length + 8) -gt $uw) { $hint = ' (Ent:S Tab:Ed Del Esc)' }
            if (($pfx.Length + $hint.Length + 8) -gt $uw) { $hint = '' }
            $txt = $pfx + '"' + (Format-GemmaQueuePreview ([string]$script:GemmaMessageQueue[$lc.SelectedQueueIdx].Text) ([Math]::Max(4, $uw - $pfx.Length - $hint.Length - 2))) + '"' + $hint
            $col = 'Yellow'
        } elseif ($null -ne $lc.EditingItemId) {
            $pfx = "[${tp}EDIT #$($lc.EditingItemId)] "
            $hint = ' (Enter:save ^Enter:steer Esc:cancel)'
            if (($pfx.Length + $hint.Length + 10) -gt $uw) { $hint = '' }
            $txt = $pfx + (Format-GemmaLiveBufferSlice $lc.Buffer $lc.Cursor ([Math]::Max(4, $uw - $pfx.Length - $hint.Length - 1))) + $hint
            $col = 'Yellow'
        } elseif ($lc.Buffer.Length -gt 0) {
            $qt = if ($qc -gt 0) { "Q:$qc " } else { '' }
            $ar = if ($isSteer) { '!> ' } else { '> ' }
            $pfx = if ($tp -eq '' -and $qt -eq '') { $ar } else { "[${tp}${qt}]$ar" }
            $hint = if ($isSteer) { '  (Enter:steer ^Enter:queue)' } else { '  (Enter:queue ^Enter:steer)' }
            if (($pfx.Length + $hint.Length + 12) -gt $uw) { $hint = if ($isSteer) { ' [Ent:S ^Ent:Q]' } else { ' [Ent:Q ^Ent:S]' } }
            if (($pfx.Length + $hint.Length + 12) -gt $uw) { $hint = '' }
            $txt = $pfx + (Format-GemmaLiveBufferSlice $lc.Buffer $lc.Cursor ([Math]::Max(4, $uw - $pfx.Length - $hint.Length - 1))) + $hint
            $col = if ($isSteer) { 'Yellow' } else { 'DarkYellow' }
        } elseif (-not [string]::IsNullOrEmpty($lc.Notice) -and $nowMs -lt $lc.NoticeUntilMs) {
            $qt = if ($qc -gt 0) { "Q:$qc | " } else { '' }
            $txt = "[${tp}${qt}$($lc.Notice)]"; $col = 'DarkCyan'
        } else {
            $hp = Format-GemmaQueuePreview ([string]$script:GemmaMessageQueue[0].Text) ([Math]::Max(8, $uw - 42))
            $txt = "[${tp}Q:$qc] `"$hp`" | Enter:steer Up:browse"
            if ($txt.Length -gt $uw) { $txt = "[${tp}Q:$qc] Enter:steer Up:browse" }
            $col = 'DarkGray'
        }
        if ($txt.Length -gt $uw) { $txt = $txt.Substring(0, $uw) }
        elseif ($txt.Length -lt $uw) { $txt = $txt + (' ' * ($uw - $txt.Length)) }
        $prevVis = $true
        try { $prevVis = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch {}
        try {
            [Console]::SetCursorPosition(0, $barRow); [Console]::ForegroundColor = $col
            [Console]::Write($txt); [Console]::ResetColor()
            $lc.Drawn=$true; $lc.DrawnRow=$barRow; $lc.DrawnWidth=$uw
        } finally { try { [Console]::CursorVisible = $prevVis } catch {} }
    } catch {}
}
function Write-GemmaStreamText {
    param([string]$Text, [string]$Color = 'Cyan')
    if ([string]::IsNullOrEmpty($Text)) { return }
    $lc = $script:GemmaLiveComposer; $canOut = $false
    try { $canOut = -not [Console]::IsOutputRedirected } catch {}
    if (-not $canOut -or $null -eq $lc -or (-not $lc.Drawn)) {
        try { [Console]::ForegroundColor = $Color } catch {}
        [Console]::Write($Text); return
    }
    try {
        $bh=[Console]::BufferHeight; $bw=[Console]::BufferWidth; $wh=[Console]::WindowHeight
        if ($lc.DrawnRow -ge 0 -and $lc.DrawnRow -lt $bh) {
            [Console]::SetCursorPosition(0, $lc.DrawnRow)
            [Console]::Write((' ' * [Math]::Max(1, [Math]::Min($lc.DrawnWidth, $bw - 1))))
        }
        $lc.Drawn = $false
        if ($lc.StreamRow -ge 0 -and $lc.StreamCol -ge 0) {
            [Console]::SetCursorPosition([Math]::Max(0,[Math]::Min($bw-1,$lc.StreamCol)), [Math]::Max(0,[Math]::Min($bh-1,$lc.StreamRow)))
        }
        [Console]::ForegroundColor = $Color; [Console]::Write($Text); [Console]::ResetColor()
        $nr=[Console]::CursorTop; $nc=[Console]::CursorLeft
        $br=[Math]::Min($bh - 1, [Console]::WindowTop + $wh - 1)
        if ($nr -ge $br) {
            [Console]::Write("`r`n")
            $abr=[Math]::Min($bh - 1, [Console]::WindowTop + $wh - 1)
            $lc.StreamRow = if ($abr -gt $nr) { $nr } else { [Math]::Max(0, $nr - 1) }
        } else { $lc.StreamRow = $nr }
        $lc.StreamCol = $nc
        Show-GemmaLiveBar -Force
    } catch {
        try { [Console]::ForegroundColor = $Color } catch {}
        [Console]::Write($Text)
    }
}
function Receive-GemmaLiveKeys {
    param([double]$ElapsedSec = -1, [switch]$AllowSteer = $true, [switch]$NoDraw)
    $can = $false
    try { $can = (-not [Console]::IsInputRedirected) -and [Console]::TreatControlCAsInput } catch {}
    if (-not $can) { return 'none' }
    $lc = $script:GemmaLiveComposer; $changed = $false; $action = 'none'
    while ([Console]::KeyAvailable) {
        $k = [Console]::ReadKey($true)
        $ctrl = (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0) -and (($k.Modifiers -band [ConsoleModifiers]::Alt) -eq 0)
        $alt = (($k.Modifiers -band [ConsoleModifiers]::Alt) -ne 0) -and (($k.Modifiers -band [ConsoleModifiers]::Control) -eq 0)
        if ($alt) { continue }
        if ($ctrl -and $k.Key -eq [ConsoleKey]::C) { return 'cancel' }
        if ($ctrl -and $k.Key -eq [ConsoleKey]::V) {
            $clip = $null; try { Initialize-GemmaNativeWindows; $clip = [GemmaNativeWindows]::ReadText() } catch {}
            if (-not [string]::IsNullOrEmpty($clip)) {
                $clip = [regex]::Replace([regex]::Replace($clip, '[\r\n\t]+', ' '), '[\x00-\x1F\x7F]', '')
                if ($lc.SelectedQueueIdx -ge 0) { $lc.SelectedQueueIdx = -1 }
                $lc.Buffer = $lc.Buffer.Insert($lc.Cursor, $clip); $lc.Cursor += $clip.Length; $changed = $true
            }
            continue
        }
        if ($ctrl -and $k.Key -eq [ConsoleKey]::U) { if ($lc.Cursor -gt 0) { $lc.Buffer = $lc.Buffer.Substring($lc.Cursor); $lc.Cursor = 0; $changed = $true }; continue }
        if ($ctrl -and $k.Key -eq [ConsoleKey]::K) { if ($lc.Cursor -lt $lc.Buffer.Length) { $lc.Buffer = $lc.Buffer.Substring(0, $lc.Cursor); $changed = $true }; continue }
        if ($ctrl -and ($k.Key -eq [ConsoleKey]::Backspace -or $k.KeyChar -eq [char]8)) {
            $np = Move-GemmaWordLeft $lc.Buffer $lc.Cursor
            if ($np -ne $lc.Cursor) { $lc.Buffer = $lc.Buffer.Remove($np, $lc.Cursor - $np); $lc.Cursor = $np; $changed = $true }
            continue
        }
        if ($ctrl -and $k.Key -eq [ConsoleKey]::LeftArrow) { $lc.Cursor = Move-GemmaWordLeft $lc.Buffer $lc.Cursor; $changed = $true; continue }
        if ($ctrl -and $k.Key -eq [ConsoleKey]::RightArrow) { $lc.Cursor = Move-GemmaWordRight $lc.Buffer $lc.Cursor; $changed = $true; continue }
        if ($k.Key -eq [ConsoleKey]::Escape) {
            if ($null -ne $lc.EditingItemId) { $lc.EditingItemId=$null; $lc.EditingBackup=$null; $lc.Buffer=''; $lc.Cursor=0; Set-GemmaLiveNotice 'Edit cancelled'; $changed=$true }
            elseif ($lc.SelectedQueueIdx -ge 0) { $lc.SelectedQueueIdx=-1; $changed=$true }
            elseif ($lc.Buffer.Length -gt 0) { $lc.Buffer=''; $lc.Cursor=0; Set-GemmaLiveNotice 'Draft cleared'; $changed=$true }
            continue
        }
        if ($k.Key -eq [ConsoleKey]::UpArrow -and $null -eq $lc.EditingItemId) {
            if ($lc.Buffer.Length -eq 0 -and $script:GemmaMessageQueue.Count -gt 0) {
                if ($lc.SelectedQueueIdx -lt 0) { $lc.SelectedQueueIdx = 0 }
                elseif ($lc.SelectedQueueIdx -lt ($script:GemmaMessageQueue.Count - 1)) { $lc.SelectedQueueIdx++ }
                $changed = $true
            }
            continue
        }
        if ($k.Key -eq [ConsoleKey]::DownArrow -and $lc.SelectedQueueIdx -ge 0) {
            $lc.SelectedQueueIdx = if ($lc.SelectedQueueIdx -gt 0) { $lc.SelectedQueueIdx - 1 } else { -1 }; $changed = $true; continue
        }
        if ($k.Key -eq [ConsoleKey]::Tab -and $lc.SelectedQueueIdx -ge 0) {
            $idx = $lc.SelectedQueueIdx
            if ($idx -ge 0 -and $idx -lt $script:GemmaMessageQueue.Count) {
                $sel = $script:GemmaMessageQueue[$idx]
                $lc.EditingItemId=[int]$sel.Id; $lc.EditingBackup=[string]$sel.Text; $lc.Buffer=[string]$sel.Text; $lc.Cursor=$lc.Buffer.Length; $lc.SelectedQueueIdx=-1; $changed=$true
            }
            continue
        }
        if ($k.Key -eq [ConsoleKey]::Delete -and $lc.SelectedQueueIdx -ge 0) {
            $rm = Remove-GemmaQueuedItemAt $lc.SelectedQueueIdx
            if ($null -ne $rm) { Set-GemmaLiveNotice ("Removed queued #$($rm.Id)") }
            if ($script:GemmaMessageQueue.Count -eq 0) { $lc.SelectedQueueIdx = -1 }
            elseif ($lc.SelectedQueueIdx -ge $script:GemmaMessageQueue.Count) { $lc.SelectedQueueIdx = $script:GemmaMessageQueue.Count - 1 }
            $changed = $true; continue
        }
        if ($k.Key -eq [ConsoleKey]::Enter) {
            $isCtrlEnter = $ctrl
            if (($k.Modifiers -band [ConsoleModifiers]::Shift) -ne 0 -or (-not $isCtrlEnter -and [Console]::KeyAvailable -and $lc.SelectedQueueIdx -lt 0)) {
                $lc.Buffer = $lc.Buffer.Insert($lc.Cursor, ' '); $lc.Cursor++; $changed = $true; continue
            }
            if ($lc.SelectedQueueIdx -ge 0) {
                if ($AllowSteer) {
                    $cl = Claim-GemmaQueuedItemForSteer -Index $lc.SelectedQueueIdx; $lc.SelectedQueueIdx = -1
                    if ($null -ne $cl) { Set-GemmaLiveNotice ('Steering: "' + (Format-GemmaQueuePreview $cl.Text 36) + '"'); $action='steer'; $changed=$true; break }
                    Set-GemmaLiveNotice 'Queue item already sent or removed'
                } else { Set-GemmaLiveNotice 'Approve/deny tool first; item kept in queue' }
                $changed = $true; continue
            }
            if ($null -ne $lc.EditingItemId) {
                $eid = [int]$lc.EditingItemId; $te = $lc.Buffer.Trim()
                $lc.EditingItemId=$null; $lc.EditingBackup=$null; $lc.Buffer=''; $lc.Cursor=0
                if ([string]::IsNullOrWhiteSpace($te)) { Set-GemmaLiveNotice 'Empty edit cancelled (Del removes)'; $changed=$true; continue }
                $upd = Update-GemmaQueuedItemById -Id $eid -NewText $te
                if ($isCtrlEnter -and $AllowSteer) {
                    if ($upd) { [void](Claim-GemmaQueuedItemForSteer -Id $eid) } else { [void](Submit-GemmaSteerText -Text $te) }
                    Set-GemmaLiveNotice ('Steering: "' + (Format-GemmaQueuePreview $te 32) + '"'); $action='steer'; $changed=$true; break
                } elseif ($upd) { Set-GemmaLiveNotice "Updated queued #$eid" }
                else { $ni = Add-GemmaQueuedMessage -Text $te -Mode 'queue'; if ($ni) { Set-GemmaLiveNotice "Original ran; re-queued #$($ni.Id)" } }
                $changed = $true; continue
            }
            $tr = $lc.Buffer.Trim()
            if ([string]::IsNullOrWhiteSpace($tr)) {
                if ($script:GemmaMessageQueue.Count -gt 0 -and $AllowSteer) {
                    $cl = Claim-GemmaQueuedItemForSteer -Index 0
                    if ($null -ne $cl) { Set-GemmaLiveNotice ('Steering head: "' + (Format-GemmaQueuePreview $cl.Text 32) + '"'); $action='steer'; $changed=$true; break }
                }
                continue
            }
            $wantSteer = if ($script:MidTurnSendMode -eq 'steer') { -not $isCtrlEnter } else { $isCtrlEnter }
            $pt = $tr
            if ($tr -match '^(?i)/steer\s+(.+)$') { $wantSteer = $true; $pt = $matches[1].Trim() }
            elseif ($tr -match '^(?i)/queue\s+(.+)$') { $wantSteer = $false; $pt = $matches[1].Trim() }
            $lc.Buffer=''; $lc.Cursor=0
            if ($wantSteer -and $AllowSteer) {
                [void](Submit-GemmaSteerText -Text $pt)
                Set-GemmaLiveNotice ('Steering: "' + (Format-GemmaQueuePreview $pt 34) + '"'); $action='steer'; $changed=$true; break
            }
            $ad = Add-GemmaQueuedMessage -Text $pt -Mode 'queue'
            if ($null -ne $ad) {
                $note = if ($AllowSteer) { ' (Enter empty=steer)' } else { ' (tool prompt)' }
                Set-GemmaLiveNotice ("Queued #$($ad.Id): " + (Format-GemmaQueuePreview $ad.Text 26) + $note)
            }
            $changed = $true; continue
        }
        if ($k.Key -eq [ConsoleKey]::Backspace) { if ($lc.Cursor -gt 0) { $lc.Buffer = $lc.Buffer.Remove($lc.Cursor - 1, 1); $lc.Cursor--; $changed = $true }; continue }
        if ($k.Key -eq [ConsoleKey]::Delete) { if ($lc.Cursor -lt $lc.Buffer.Length) { $lc.Buffer = $lc.Buffer.Remove($lc.Cursor, 1); $changed = $true }; continue }
        if ($k.Key -eq [ConsoleKey]::LeftArrow) { if ($lc.Cursor -gt 0) { $lc.Cursor--; $changed = $true }; continue }
        if ($k.Key -eq [ConsoleKey]::RightArrow) { if ($lc.Cursor -lt $lc.Buffer.Length) { $lc.Cursor++; $changed = $true }; continue }
        if ($k.Key -eq [ConsoleKey]::Home) { $lc.Cursor=0; $changed=$true; continue }
        if ($k.Key -eq [ConsoleKey]::End) { $lc.Cursor=$lc.Buffer.Length; $changed=$true; continue }
        if (-not $ctrl -and -not [char]::IsControl($k.KeyChar) -and $k.KeyChar -ne [char]0) {
            if ($lc.SelectedQueueIdx -ge 0) { $lc.SelectedQueueIdx = -1 }
            $lc.Buffer = $lc.Buffer.Insert($lc.Cursor, [string]$k.KeyChar); $lc.Cursor++; $changed = $true
        }
    }
    if (-not $NoDraw -and $script:GemmaInTurn) {
        if ($changed -or (Test-GemmaLiveBarShouldShow)) { Show-GemmaLiveBar -ElapsedSec $ElapsedSec -Force:$changed }
        elseif ($lc.Drawn) { Clear-GemmaLiveBar }
    }
    return $action
}
function Wait-GemmaAsyncResult {
    param(
        [Parameter(Mandatory=$true)][System.IAsyncResult]$Async,
        [Parameter(Mandatory=$true)][System.Net.HttpWebRequest]$Request,
        [Parameter(Mandatory=$true)][System.Diagnostics.Stopwatch]$Stopwatch,
        [ref]$FrameIdx, [ref]$LastSpinMs, [ref]$SpinnerDrawn,
        [bool]$ShowSpinner, [bool]$PollKeys, [int]$IntervalMs = 120
    )
    $frames = @('.  ','.. ','...','   ')
    while (-not $Async.IsCompleted) {
        if ($PollKeys -and [Console]::KeyAvailable) {
            if ($SpinnerDrawn.Value -and (Test-GemmaLiveBarShouldShow)) {
                try { $w=[Math]::Max(1,[Console]::WindowWidth-1); [Console]::Write("`r"+(' '*$w)+"`r"); [Console]::ResetColor() } catch {}
                $SpinnerDrawn.Value = $false
            }
            $act = Receive-GemmaLiveKeys -ElapsedSec ($Stopwatch.ElapsedMilliseconds / 1000.0)
            if ($act -eq 'cancel' -or $act -eq 'steer') { try { $Request.Abort() } catch {}; return $act }
        }
        if ($ShowSpinner) {
            $nowMs = $Stopwatch.ElapsedMilliseconds
            if (($nowMs - $LastSpinMs.Value) -ge $IntervalMs) {
                if ($script:GemmaLiveComposer.Drawn -or (Test-GemmaLiveBarShouldShow)) {
                    if ($SpinnerDrawn.Value) {
                        try { $w=[Math]::Max(1,[Console]::WindowWidth-1); [Console]::Write("`r"+(' '*$w)+"`r"); [Console]::ResetColor() } catch {}
                        $SpinnerDrawn.Value = $false
                    }
                    Show-GemmaLiveBar -ElapsedSec ($nowMs / 1000.0)
                } else {
                    try { [Console]::ForegroundColor='DarkGray'; [Console]::Write("`r"+$frames[$FrameIdx.Value%4]+'  '+[math]::Round($nowMs/1000.0,1)+'s ') } catch {}
                    $SpinnerDrawn.Value = $true
                }
                $FrameIdx.Value++; $LastSpinMs.Value = $nowMs
            }
        }
        try { [void]$Async.AsyncWaitHandle.WaitOne(40) } catch { Start-Sleep -Milliseconds 40 }
    }
    return 'ok'
}
function Show-GemmaQueueList {
    if ($script:GemmaMessageQueue.Count -eq 0) {
        Write-Host "[Queue empty | mid-turn mode: $script:MidTurnSendMode]" -ForegroundColor DarkGray; return
    }
    $p = if ($script:GemmaQueueAutoRunPaused) { ' | PAUSED' } else { '' }
    Write-Host "`n[Message queue: $($script:GemmaMessageQueue.Count) pending | mode: $script:MidTurnSendMode$p]" -ForegroundColor Cyan
    for ($i=0; $i -lt $script:GemmaMessageQueue.Count; $i++) {
        $it = $script:GemmaMessageQueue[$i]
        Write-Host ("  {0}. [#{1} {2}] {3}" -f ($i+1), $it.Id, $it.Mode, (Format-GemmaQueuePreview ([string]$it.Text) 96)) -ForegroundColor Gray
    }
    Write-Host '  Use: /queue run | /queue steer [n] | /queue edit <n> [text] | /queue rm <n> | /queue clear | /queue mode [queue|steer]' -ForegroundColor DarkGray
}

function Test-GemmaSseFallbackEligible {
'@ 'helpers'

# 3. SSE fallback & stream-line polling
$text = Replace-Once $text `
    "if (`$excCursor.Data -and `$excCursor.Data.Contains('IsCancelled') -and [bool]`$excCursor.Data['IsCancelled']) { return `$false }" `
    "if (`$excCursor.Data -and `$excCursor.Data.Contains('IsCancelled') -and [bool]`$excCursor.Data['IsCancelled']) { return `$false }`n            if (`$excCursor.Data -and `$excCursor.Data.Contains('IsSteer') -and [bool]`$excCursor.Data['IsSteer']) { return `$false }" 'fallback'

$text = Replace-Span $text "if (`$canReadKeys -and [Console]::KeyAvailable) {" "        if (`$task.IsFaulted) {`n            `$inner =" @'
if ($canReadKeys -and [Console]::KeyAvailable) {
                if ($spinnerActive -and $canConsoleOut -and (Test-GemmaLiveBarShouldShow)) {
                    try { $w=[Math]::Max(1,[Console]::WindowWidth-1); [Console]::Write("`r"+(' '*$w)+"`r"); [Console]::ResetColor() } catch {}
                    $spinnerActive = $false
                }
                $act = Receive-GemmaLiveKeys -ElapsedSec $(if ($GotFirstLine.Value) { -1 } else { $Stopwatch.ElapsedMilliseconds / 1000.0 })
                if ($act -eq 'cancel' -or $act -eq 'steer') {
                    try { $Request.Abort() } catch {}
                    try { [void]$task.Wait(500) } catch {}
                    if ($task.IsFaulted) { $null = $task.Exception }
                    if ($spinnerActive -and $canConsoleOut) {
                        try { $w=[Math]::Max(1,[Console]::WindowWidth-1); [Console]::Write("`r"+(' '*$w)+"`r"); [Console]::ResetColor() } catch {}
                        $spinnerActive = $false
                    }
                    Clear-GemmaLiveBar -ResetStreamPos
                    throw (New-GemmaSignalException -Kind $act)
                }
            }
            if (-not $GotFirstLine.Value -and $canConsoleOut) {
                $nowMs = $Stopwatch.ElapsedMilliseconds
                if (($nowMs - $lastSpinMs) -ge 120) {
                    if ($script:GemmaLiveComposer.Drawn -or (Test-GemmaLiveBarShouldShow)) {
                        if ($spinnerActive) {
                            try { $w=[Math]::Max(1,[Console]::WindowWidth-1); [Console]::Write("`r"+(' '*$w)+"`r"); [Console]::ResetColor() } catch {}
                            $spinnerActive = $false
                        }
                        Show-GemmaLiveBar -ElapsedSec ($nowMs / 1000.0)
                    } else {
                        try { [Console]::ForegroundColor='DarkGray'; [Console]::Write("`r"+$frames[$SpinnerIndex.Value%4]+'  '+[math]::Round($nowMs/1000.0,1)+'s ') } catch {}
                        $spinnerActive = $true
                    }
                    $SpinnerIndex.Value++; $lastSpinMs = $nowMs
                }
            }
            try { [void]$task.Wait(40) } catch {}
        }
        if ($canReadKeys -and [Console]::KeyAvailable) {
            $act = Receive-GemmaLiveKeys -ElapsedSec $(if ($GotFirstLine.Value) { -1 } else { $Stopwatch.ElapsedMilliseconds / 1000.0 })
            if ($act -eq 'cancel' -or $act -eq 'steer') {
                try { $Request.Abort() } catch {}
                if ($spinnerActive -and $canConsoleOut) {
                    try { $w=[Math]::Max(1,[Console]::WindowWidth-1); [Console]::Write("`r"+(' '*$w)+"`r"); [Console]::ResetColor() } catch {}
                    $spinnerActive = $false
                }
                Clear-GemmaLiveBar -ResetStreamPos
                throw (New-GemmaSignalException -Kind $act)
            }
        }
        if ($task.IsFaulted) {
            $inner =
'@ 'stream-line'

# 4. Async wait loops in blocking JSON + SSE HTTP
$text = Replace-Span $text "while (-not `$reqAsync.IsCompleted) {`n                    if (`$ctrlCHooked" "`$response = `$request.EndGetResponse(`$async)" @'
$lastSpinMs = -1000L; $spinnerShown = $false
                $act = Wait-GemmaAsyncResult -Async $reqAsync -Request $request -Stopwatch $sw -FrameIdx ([ref]$frameIdx) -LastSpinMs ([ref]$lastSpinMs) -SpinnerDrawn ([ref]$spinnerShown) -ShowSpinner $showSpinner -PollKeys $ctrlCHooked -IntervalMs $MIRA_SPINNER_INTERVAL_MS
                if ($act -ne 'ok') {
                    $sw.Stop()
                    if ($spinnerShown) { Write-Host ("`r" + (' ' * 40) + "`r") -NoNewline; $spinnerShown = $false }
                    Clear-GemmaLiveBar -ResetStreamPos; throw (New-GemmaSignalException -Kind $act)
                }
                $requestStream = $request.EndGetRequestStream($reqAsync)
                try { $requestStream.Write($BodyBytes, 0, $BodyBytes.Length) } finally { $requestStream.Dispose() }
                $async = $request.BeginGetResponse($null, $null)
                $act = Wait-GemmaAsyncResult -Async $async -Request $request -Stopwatch $sw -FrameIdx ([ref]$frameIdx) -LastSpinMs ([ref]$lastSpinMs) -SpinnerDrawn ([ref]$spinnerShown) -ShowSpinner $showSpinner -PollKeys $ctrlCHooked -IntervalMs $MIRA_SPINNER_INTERVAL_MS
                $sw.Stop()
                if ($spinnerShown) { Write-Host ("`r" + (' ' * 40) + "`r") -NoNewline; $spinnerShown = $false }
                Clear-GemmaLiveBar -ResetStreamPos
                if ($act -ne 'ok') { throw (New-GemmaSignalException -Kind $act) }
                $response = $request.EndGetResponse($async)
'@ 'blocking-wait'

$text = Replace-Span $text "while (-not `$reqAsync.IsCompleted) {`n                if (`$ctrlCHooked" "return `$Request.EndGetResponse(`$async)" @'
$act = Wait-GemmaAsyncResult -Async $reqAsync -Request $Request -Stopwatch $sw -FrameIdx ([ref]$frameIdx) -LastSpinMs ([ref]$lastSpinMs) -SpinnerDrawn ([ref]$spinnerDrawn) -ShowSpinner $showSpinner -PollKeys $ctrlCHooked
            if ($act -ne 'ok') {
                try { [void]$reqAsync.AsyncWaitHandle.WaitOne(500) } catch {}
                Clear-GemmaLiveBar -ResetStreamPos; throw (New-GemmaSignalException -Kind $act)
            }
            $requestStream = $Request.EndGetRequestStream($reqAsync)
            try { $requestStream.Write($BodyBytes, 0, $BodyBytes.Length) } finally { $requestStream.Dispose() }
            $async = $Request.BeginGetResponse($null, $null)
            $act = Wait-GemmaAsyncResult -Async $async -Request $Request -Stopwatch $sw -FrameIdx ([ref]$frameIdx) -LastSpinMs ([ref]$lastSpinMs) -SpinnerDrawn ([ref]$spinnerDrawn) -ShowSpinner $showSpinner -PollKeys $ctrlCHooked
            $sw.Stop()
            if ($spinnerDrawn) { try { $w=[Math]::Max(1,[Console]::WindowWidth-1); [Console]::Write("`r"+(' '*$w)+"`r"); [Console]::ResetColor() } catch {}; $spinnerDrawn = $false }
            if ($act -ne 'ok') {
                try { [void]$async.AsyncWaitHandle.WaitOne(500) } catch {}
                Clear-GemmaLiveBar -ResetStreamPos; throw (New-GemmaSignalException -Kind $act)
            }
            return $Request.EndGetResponse($async)
'@ 'sse-http-wait'

$rethrowOld = "if (`$fex -is [System.OperationCanceledException] -or (`$fex.Data -and `$fex.Data.Contains('IsCancelled') -and [bool]`$fex.Data['IsCancelled'])) { throw }"
$rethrowNew = "if (`$fex -is [System.OperationCanceledException] -or (Test-GemmaExceptionFlag `$failure 'IsCancelled') -or (Test-GemmaExceptionFlag `$failure 'IsSteer')) { throw }"
if (([regex]::Matches($text, [regex]::Escape($rethrowOld))).Count -ne 2) { throw "Expected 2 cancel rethrow guards." }
$text = $text.Replace($rethrowOld, $rethrowNew)

$text = Replace-Span $text "while ([DateTimeOffset]::UtcNow -lt `$sleepEnd) {" "Start-Sleep -Milliseconds 100`n                    }" @'
while ([DateTimeOffset]::UtcNow -lt $sleepEnd) {
                        if ($ctrlCHooked -and [Console]::KeyAvailable) {
                            $act = Receive-GemmaLiveKeys -ElapsedSec ($sw.ElapsedMilliseconds / 1000.0)
                            if ($act -eq 'cancel' -or $act -eq 'steer') { Clear-GemmaLiveBar -ResetStreamPos; throw (New-GemmaSignalException -Kind $act) }
                        }
                        Start-Sleep -Milliseconds 50
                    }
'@ 'blocking-retry'

$text = Replace-Once $text "        if (`$ctrlCHooked) { try { [Console]::TreatControlCAsInput = `$oldCtrlC } catch {} }`n        try { [Console]::ResetColor() } catch {}" @'
        Clear-GemmaLiveBar -ResetStreamPos
        if ($ctrlCHooked) { try { [Console]::TreatControlCAsInput = $oldCtrlC } catch {} }
        try { [Console]::ResetColor() } catch {}
'@ 'blocking-finally'

# 5. Stream writers + PartialAnswer capture
$text = Replace-Once $text "try { [Console]::ForegroundColor = `"Cyan`" } catch {}`n                [Console]::Write(`$contentDelta)" "Write-GemmaStreamText -Text `$contentDelta -Color 'Cyan'" 'nv-write'
$text = Replace-Once $text "try { [Console]::ForegroundColor = `"Cyan`" } catch {}`n                [Console]::Write(`$partText)" "Write-GemmaStreamText -Text `$partText -Color 'Cyan'" 'gm-write'

$text = Replace-Once $text "    } finally {`n        if (`$ctrlCHooked) { try { [Console]::TreatControlCAsInput = `$oldCtrlC } catch {} }`n        if (`$script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }`n        try { [Console]::ResetColor() } catch {}`n        if (`$null -ne `$reader) { try { `$reader.Dispose() } catch {} }`n        try { `$response.Close() } catch {}`n    }" @'
    } catch {
        $sx = Get-GemmaExceptionWithFlag $_ 'IsSteer'
        if ($null -ne $sx) { try { $sx.Data['PartialAnswer'] = $answerBuilder.ToString() } catch {} }
        throw
    } finally {
        Clear-GemmaLiveBar -ResetStreamPos
        if ($ctrlCHooked) { try { [Console]::TreatControlCAsInput = $oldCtrlC } catch {} }
        if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
        try { [Console]::ResetColor() } catch {}
        if ($null -ne $reader) { try { $reader.Dispose() } catch {} }
        try { $response.Close() } catch {}
    }
'@ 'nv-finally'

$text = Replace-Once $text "        `$finalToolCallCount = `$script:_agyCalls.Count`n    } finally {" @'
        $finalToolCallCount = $script:_agyCalls.Count
    } catch {
        $sx = Get-GemmaExceptionWithFlag $_ 'IsSteer'
        if ($null -ne $sx) { try { $sx.Data['PartialAnswer'] = $script:_agyAnswer.ToString() } catch {} }
        throw
    } finally {
        Clear-GemmaLiveBar -ResetStreamPos
'@ 'gm-finally'

# 6. Approval prompt, Thought ticker, Tools, Session reset
$text = Replace-Once $text "if (`$useKeyReader) {`n            try { while ([Console]::KeyAvailable) { [void][Console]::ReadKey(`$true) } } catch {}" @'
if ($useKeyReader) {
            try {
                if ($script:GemmaInTurn) { [void](Receive-GemmaLiveKeys -AllowSteer:$false -NoDraw) }
                else { while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) } }
            } catch {}
'@ 'approval-key'

$text = Replace-Once $text "Write-Host (`"  Agent wants to execute: {0}`" -f `$ToolName) -ForegroundColor Yellow" @'
Clear-GemmaLiveBar -ResetStreamPos
    Write-Host ("  Agent wants to execute: {0}" -f $ToolName) -ForegroundColor Yellow
    if ($script:GemmaLiveComposer.Buffer.Length -gt 0) { Write-Host '    [Composer draft preserved; answer this approval prompt first]' -ForegroundColor DarkCyan }
'@ 'approval-ui'

$text = Replace-Once $text "`$script:GemmaTickerLastDrawMs = `$script:GemmaTickerClock.ElapsedMilliseconds" "`$script:GemmaTickerLastDrawMs = `$script:GemmaTickerClock.ElapsedMilliseconds`n    `$barWasDrawn = [bool]`$script:GemmaLiveComposer.Drawn`n    if (`$barWasDrawn) { Clear-GemmaLiveBar }" 'ticker-top'
$text = Replace-Once $text "`$script:GemmaTickerActive = `$false`n        `$script:GemmaTickerBuf = ''`n    }`n}" @'
$script:GemmaTickerActive = $false
        $script:GemmaTickerBuf = ''
    }
    if ($barWasDrawn) { try { $script:GemmaLiveComposer.StreamRow=[Console]::CursorTop; $script:GemmaLiveComposer.StreamCol=[Console]::CursorLeft; Show-GemmaLiveBar -Force } catch {} }
}
'@ 'ticker-bot'

$text = Replace-Once $text 'Write-Host "`n[PowerShell requested by model]:"' @'
Clear-GemmaLiveBar -ResetStreamPos
    Write-Host "`n[PowerShell requested by model]:"
'@ 'ps-tool'
$text = Replace-Once $text "Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop`n        Add-Type -AssemblyName System.Drawing -ErrorAction Stop" "Clear-GemmaLiveBar -ResetStreamPos`n        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop`n        Add-Type -AssemblyName System.Drawing -ErrorAction Stop" 'shot-tool'
$text = Replace-Once $text "`$script:GemmaTickerActive = `$false`n    `$script:GemmaTickerBuf = ''`n    try { Clear-Host } catch {}" @'
$script:GemmaTickerActive = $false
    $script:GemmaTickerBuf = ''
    $script:GemmaMessageQueue.Clear()
    $script:GemmaPendingSteer.Clear()
    $script:GemmaQueueAutoRunPaused = $false
    $script:GemmaInTurn = $false
    Reset-GemmaLiveComposerState
    try { Clear-Host } catch {}
'@ 'reset'

# 7. Editor commands, status badge, Tab completion, InitialText
$text = Replace-Once $text "'/ask','/autopilot','/skills'" "'/ask','/autopilot','/queue','/steer','/skills'" 'gemcmds'
$text = Replace-Once $text "`$right = `" | `$(`$script:MODEL) | `$(`$script:ExecutionPermission) | `$(`$script:Effort) | `$sseTag`$lineTag`"" @'
$qTag = if ($script:GemmaMessageQueue.Count -gt 0) { if ($script:GemmaQueueAutoRunPaused) { " | Q:$($script:GemmaMessageQueue.Count)(paused)" } else { " | Q:$($script:GemmaMessageQueue.Count)" } } else { '' }
    $right = " | $($script:MODEL) | $($script:ExecutionPermission) | $($script:Effort) | $sseTag$qTag$lineTag"
'@ 'ed-status'
$text = Replace-Once $text "function Read-GemLineConsole {`n    `$oldTreatControlCAsInput" "function Read-GemLineConsole {`n    param([string]`$InitialText = '')`n    `$oldTreatControlCAsInput" 'ed-param'
$text = Replace-Once $text "    `$b = ''`n    `$c = 0" "    `$b = if ([string]::IsNullOrEmpty(`$InitialText)) { '' } else { [string]`$InitialText }`n    `$c = `$b.Length" 'ed-init'
$text = Replace-Once $text "if (`$b -match '^/(?:grounding|auth|effort|verbose|sse|context)\s+(\S*)$') {" @'
if ($b -match '^/queue\s+mode\s+(\S*)$') {
                    $m = @(@('queue','steer') | Where-Object { $_.StartsWith($matches[1], [StringComparison]::OrdinalIgnoreCase) })
                    if ($m.Count -eq 1) { $b = '/queue mode ' + $m[0]; $c = $b.Length }
                    elseif ($m.Count -gt 1) { $edState.hintLines = Format-GemmaHintRows -Items $m -Width $usable }
                    else { [Console]::Beep(700, 60) }
                    RedrawEditor $b $c; continue
                }
                if ($b -match '^/(?:grounding|auth|effort|verbose|sse|context|queue)\s+(\S*)$') {
'@ 'ed-tab1'
$text = Replace-Once $text "elseif (`$cmdRoot -ieq '/context') { @('auto','reset') }" "elseif (`$cmdRoot -ieq '/context') { @('auto','reset') }`n                               elseif (`$cmdRoot -ieq '/queue') { @('list','add','run','steer','edit','rm','clear','mode') }" 'ed-tab2'
$text = Replace-Once $text "function Read-GemLineFallback {`n    `$useConsoleReader" "function Read-GemLineFallback {`n    param([string]`$InitialText = '')`n    `$useConsoleReader" 'ed-fb1'
$text = Replace-Once $text "return Read-GemLineConsole`n    } catch {" "return Read-GemLineConsole -InitialText `$InitialText`n    } catch {" 'ed-fb2'
$text = Replace-Once $text "if (-not `$useConsoleReader) {`n        return Read-Host '> '" "if (-not `$useConsoleReader) {`n        if (-not [string]::IsNullOrEmpty(`$InitialText)) { Write-Host `"[Preserved draft]: `$InitialText`" -ForegroundColor DarkGray }`n        return Read-Host '> '" 'ed-fb3'

# 8. Banner, dequeue, /queue & /steer, /help, /status
$text = Replace-Once $text "win7-static-editor+gemini-ticker" "win7-static-editor+gemini-ticker+queue-steer" 'banner-tag'
$text = Replace-Once $text '| /ask | /autopilot | /skills | /skill <name> | /status | /help | !<cmd>`n"' @'
| /ask | /autopilot | /queue [list|add|run|steer|edit|rm|clear|mode] | /steer <msg> | /skills | /skill <name> | /status | /help | !<cmd>" -ForegroundColor DarkGray
    Write-Host "Mid-turn: Enter queues | Ctrl+Enter steers | Enter(empty) steers head | Up browses (Tab edit, Del rm, Esc back) | Ctrl+C cancels & pauses queue`n"
'@ 'banner-line'

$text = Replace-Once $text "`$firstLine = if (`$script:OneShot) { `$script:OneShotCompleted = `$true; `$Prompt; `$Prompt = `$null } else { Read-GemLineFallback }" @'
if ($script:OneShot) {
        $script:OneShotCompleted = $true; $firstLine = $Prompt; $Prompt = $null
    } elseif (-not $script:GemmaQueueAutoRunPaused -and $script:GemmaMessageQueue.Count -gt 0) {
        $qi = Take-GemmaNextQueuedMessage
        if ($null -ne $qi) {
            $firstLine = [string]$qi.Text
            $qt = if ($qi.Mode -eq 'steer') { 'Steering' } else { 'Queued' }
            Write-Host ("`n[>> $qt ({0} remaining)]: {1}" -f $script:GemmaMessageQueue.Count, (Format-GemmaQueuePreview $firstLine 120)) -ForegroundColor Green
        } else { $firstLine = Read-GemLineFallback }
    } else {
        $carry = [string]$script:GemmaLiveComposer.Buffer
        if (-not [string]::IsNullOrEmpty($carry)) { $script:GemmaLiveComposer.Buffer=''; $script:GemmaLiveComposer.Cursor=0 }
        $firstLine = Read-GemLineFallback -InitialText $carry
    }
'@ 'dequeue'

$text = Replace-Once $text "            'help' {" @'
            'queue' {
                if ([string]::IsNullOrWhiteSpace($cmdArg) -or $cmdArg -ieq 'list') { Show-GemmaQueueList; continue }
                $qp = $cmdArg -split '\s+', 2; $qs = $qp[0].ToLowerInvariant(); $qr = if ($qp.Count -gt 1) { [string]$qp[1].Trim() } else { '' }
                switch ($qs) {
                    'add' {
                        if ([string]::IsNullOrWhiteSpace($qr)) { Write-Host 'Usage: /queue add <message>' -ForegroundColor Yellow; break }
                        $ad = Add-GemmaQueuedMessage -Text $qr -Mode 'queue'
                        if ($ad) { $script:GemmaQueueAutoRunPaused=$true; Write-Host ("[Queued #$($ad.Id) ({0} pending, paused - /queue run to start)]" -f $script:GemmaMessageQueue.Count) -ForegroundColor Green }
                    }
                    { $_ -in @('run','next','resume') } {
                        if ($script:GemmaMessageQueue.Count -eq 0) { Write-Host '[Queue is empty]' -ForegroundColor DarkGray } else { $script:GemmaQueueAutoRunPaused = $false }
                    }
                    'steer' {
                        $idx = 0
                        if (-not [string]::IsNullOrWhiteSpace($qr)) {
                            $n = 0; if (-not [int]::TryParse($qr, [ref]$n) -or $n -lt 1 -or $n -gt $script:GemmaMessageQueue.Count) { Write-Host "Usage: /queue steer [1..$($script:GemmaMessageQueue.Count)]" -ForegroundColor Yellow; break }
                            $idx = $n - 1
                        }
                        if ($script:GemmaMessageQueue.Count -eq 0) { Write-Host '[Queue is empty]' -ForegroundColor DarkGray; break }
                        $ch = Remove-GemmaQueuedItemAt $idx
                        if ($ch) { $ch.Mode='steer'; $script:GemmaMessageQueue.Insert(0, $ch); $script:GemmaQueueAutoRunPaused=$false }
                    }
                    'edit' {
                        $ep = $qr -split '\s+', 2; $n = 0
                        if ($ep.Count -lt 1 -or -not [int]::TryParse($ep[0], [ref]$n) -or $n -lt 1 -or $n -gt $script:GemmaMessageQueue.Count) { Write-Host 'Usage: /queue edit <number> [new text]' -ForegroundColor Yellow; break }
                        $ti = $script:GemmaMessageQueue[$n - 1]
                        $nt = if ($ep.Count -gt 1) { [string]$ep[1].Trim() } else { Read-GemLineFallback -InitialText ([string]$ti.Text) }
                        if ([string]::IsNullOrWhiteSpace($nt)) { Write-Host '[Edit cancelled]' -ForegroundColor Yellow }
                        elseif (Update-GemmaQueuedItemById ([int]$ti.Id) $nt) { Write-Host "[Updated queued #$($ti.Id)]" -ForegroundColor Green }
                    }
                    { $_ -in @('rm','del','delete','remove') } {
                        $n = 0; if (-not [int]::TryParse($qr, [ref]$n) -or $n -lt 1 -or $n -gt $script:GemmaMessageQueue.Count) { Write-Host 'Usage: /queue rm <number>' -ForegroundColor Yellow; break }
                        $rm = Remove-GemmaQueuedItemAt ($n - 1)
                        if ($rm) { Write-Host ("[Removed queued #$($rm.Id): {0}]" -f (Format-GemmaQueuePreview $rm.Text 72)) -ForegroundColor Yellow }
                    }
                    'clear' {
                        $cnt = $script:GemmaMessageQueue.Count; $script:GemmaMessageQueue.Clear(); $script:GemmaPendingSteer.Clear(); $script:GemmaQueueAutoRunPaused=$false
                        Write-Host "[Cleared $cnt queued message(s)]" -ForegroundColor Yellow
                    }
                    'mode' {
                        $ma = $qr.ToLowerInvariant()
                        if (-not $ma) { Write-Host "[Mid-turn Enter mode: $script:MidTurnSendMode]" -ForegroundColor Cyan }
                        elseif ($ma -in @('queue','steer')) { $script:MidTurnSendMode = $ma; Write-Host "[Mid-turn Enter mode set to: $ma]" -ForegroundColor Green }
                        else { Write-Host 'Usage: /queue mode [queue|steer]' -ForegroundColor Yellow }
                    }
                    default {
                        $ad = Add-GemmaQueuedMessage -Text $cmdArg -Mode 'queue'
                        if ($ad) { $script:GemmaQueueAutoRunPaused=$true; Write-Host ("[Queued #$($ad.Id) ({0} pending, paused - /queue run to start)]" -f $script:GemmaMessageQueue.Count) -ForegroundColor Green }
                    }
                }
                continue
            }
            'steer' {
                if ([string]::IsNullOrWhiteSpace($cmdArg)) {
                    if ($script:GemmaMessageQueue.Count -gt 0) { $script:GemmaMessageQueue[0].Mode='steer'; $script:GemmaQueueAutoRunPaused=$false; continue }
                    Write-Host 'Usage: /steer <message>' -ForegroundColor Yellow; continue
                }
                $rawInput = $cmdArg; $trimmedInput = $cmdArg; $commandHandled = $false
            }
            'help' {
'@ 'cmd-queue'

$text = Replace-Once $text "Write-Host `"Last prompt tokens: `$script:LastPromptTokens" "Write-Host `"Queue    : `$(`$script:GemmaMessageQueue.Count) pending | mode: `$script:MidTurnSendMode | paused: `$(if (`$script:GemmaQueueAutoRunPaused) { 'yes' } else { 'no' })`" -ForegroundColor Cyan`n                Write-Host `"Last prompt tokens: `$script:LastPromptTokens" 'cmd-status'

# 9. Main turn loop: live steer catch, retry sleep steer, multi-tool skip, late promotion, pause on cancel/error
$text = Replace-Once $text "`$nvidiaOmitReasoningEffort = `$false`n`n    try {`n        while (`$toolLoop) {" @'
$nvidiaOmitReasoningEffort = $false
    $turnCancelled = $false
    $script:GemmaInTurn = $true
    Reset-GemmaLiveComposerState -KeepDraft

    try {
        while ($toolLoop) {
'@ 'turn-start'

$text = Replace-Span $text "if (`$streamErr.Exception.Data -and `$streamErr.Exception.Data.Contains('IsCancelled')" "break`n                        }" @'
$sx = Get-GemmaExceptionWithFlag $streamErr 'IsSteer'
                        if ($null -ne $sx) {
                            Clear-GemmaLiveBar -ResetStreamPos
                            if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
                            $pa = ''; try { if ($sx.Data.Contains('PartialAnswer')) { $pa = [string]$sx.Data['PartialAnswer'] } } catch {}
                            $st = @(Take-GemmaPendingSteers)
                            if ($st.Count -gt 0) {
                                $sc = (@($st | ForEach-Object { [string]$_.Text }) -join "`n`n")
                                Write-Host ("`n[>> Steered mid-response]: " + (Format-GemmaQueuePreview $sc 96)) -ForegroundColor Yellow
                                $sb = "[User steering message - prioritize this instruction now]:`n$sc"
                                if (-not [string]::IsNullOrWhiteSpace($pa)) {
                                    [void]$turnContents.Add(@{ role='model'; parts=@(@{ text=($pa.TrimEnd() + "`n[interrupted by user steering]") }) })
                                    [void]$turnContents.Add(@{ role='user'; parts=@(@{ text=$sb }) })
                                } elseif ($turnContents.Count -gt 0 -and [string]$turnContents[$turnContents.Count - 1].role -eq 'user') {
                                    $lt = $turnContents[$turnContents.Count - 1]
                                    $turnContents[$turnContents.Count - 1] = @{ role='user'; parts=(@($lt.parts) + @(@{ text=$sb })) }
                                } else { [void]$turnContents.Add(@{ role='user'; parts=@(@{ text=$sb }) }) }
                                $committedUserStub = "$committedUserStub`n[Steered]: $sc"
                                $sseTransientRetries = 0; if ($toolRounds -gt 0) { $toolRounds-- }
                            }
                            continue
                        }
                        if (Test-GemmaExceptionFlag $streamErr 'IsCancelled') {
                            Clear-GemmaLiveBar -ResetStreamPos
                            Write-Host "`r[Request cancelled]" -ForegroundColor Yellow
                            $cancelled = $true; $turnCancelled = $true; $toolLoop = $false; break
                        }
'@ 'stream-catch'

$text = Replace-Once $text "Write-Host `"[SSE] HTTP `$hStatus; retrying in `${delay}s (`$sseTransientRetries/2)...`" -ForegroundColor DarkYellow`n                                Start-Sleep -Seconds `$delay" @'
Write-Host "[SSE] HTTP $hStatus; retrying in ${delay}s ($sseTransientRetries/2)..." -ForegroundColor DarkYellow
                                $rEnd = [DateTimeOffset]::UtcNow.AddSeconds([int]$delay); $rAct = 'none'; $rOld = $false; $rHook = $false
                                try { if (-not [Console]::IsInputRedirected) { $rOld=[Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput=$true; $rHook=$true } } catch {}
                                try {
                                    while ([DateTimeOffset]::UtcNow -lt $rEnd) {
                                        if ($rHook -and [Console]::KeyAvailable) { $rAct = Receive-GemmaLiveKeys; if ($rAct -eq 'cancel' -or $rAct -eq 'steer') { break } }
                                        Start-Sleep -Milliseconds 50
                                    }
                                } finally { Clear-GemmaLiveBar -ResetStreamPos; if ($rHook) { try { [Console]::TreatControlCAsInput = $rOld } catch {} } }
                                if ($rAct -eq 'cancel') { Write-Host "`r[Request cancelled]" -ForegroundColor Yellow; $cancelled=$true; $turnCancelled=$true; $toolLoop=$false; break }
                                if ($rAct -eq 'steer') {
                                    $st = @(Take-GemmaPendingSteers)
                                    if ($st.Count -gt 0) {
                                        $sc = (@($st | ForEach-Object { [string]$_.Text }) -join "`n`n")
                                        Write-Host ("`n[>> Steered during retry]: " + (Format-GemmaQueuePreview $sc 96)) -ForegroundColor Yellow
                                        $sb = "[User steering message - prioritize this instruction now]:`n$sc"
                                        if ($turnContents.Count -gt 0 -and [string]$turnContents[$turnContents.Count - 1].role -eq 'user') {
                                            $lt = $turnContents[$turnContents.Count - 1]; $turnContents[$turnContents.Count - 1] = @{ role='user'; parts=(@($lt.parts) + @(@{ text=$sb })) }
                                        } else { [void]$turnContents.Add(@{ role='user'; parts=@(@{ text=$sb }) }) }
                                        $committedUserStub = "$committedUserStub`n[Steered]: $sc"
                                    }
                                    $sseTransientRetries = 0; if ($toolRounds -gt 0) { $toolRounds-- }
                                }
'@ 'retry-sleep'

$text = Replace-Span $text "if (`$null -ne `$bData -and `$bData.Contains('IsCancelled')" "break`n                        }" @'
if (Test-GemmaExceptionFlag $blockingException 'IsSteer') {
                            Clear-GemmaLiveBar -ResetStreamPos
                            if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
                            $st = @(Take-GemmaPendingSteers)
                            if ($st.Count -gt 0) {
                                $sc = (@($st | ForEach-Object { [string]$_.Text }) -join "`n`n")
                                Write-Host ("`n[>> Steered mid-request]: " + (Format-GemmaQueuePreview $sc 96)) -ForegroundColor Yellow
                                $sb = "[User steering message - prioritize this instruction now]:`n$sc"
                                if ($turnContents.Count -gt 0 -and [string]$turnContents[$turnContents.Count - 1].role -eq 'user') {
                                    $lt = $turnContents[$turnContents.Count - 1]; $turnContents[$turnContents.Count - 1] = @{ role='user'; parts=(@($lt.parts) + @(@{ text=$sb })) }
                                } else { [void]$turnContents.Add(@{ role='user'; parts=@(@{ text=$sb }) }) }
                                $committedUserStub = "$committedUserStub`n[Steered]: $sc"
                                if ($toolRounds -gt 0) { $toolRounds-- }
                            }
                            continue
                        }
                        if (Test-GemmaExceptionFlag $blockingException 'IsCancelled') {
                            Clear-GemmaLiveBar -ResetStreamPos
                            Write-Host "`r[Request cancelled]" -ForegroundColor Yellow
                            $toolLoop = $false; $cancelled = $true; $turnCancelled = $true; break
                        }
'@ 'blocking-catch'

$text = Replace-Once $text "`$toolResult = `$null`n`n                        switch (`$toolName) {" @'
$toolResult = $null
                        try {
                            if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                                $tp = [Console]::TreatControlCAsInput; [Console]::TreatControlCAsInput = $true
                                try { if ((Receive-GemmaLiveKeys -NoDraw) -eq 'cancel') { $turnCancelled=$true; $cancelled=$true } }
                                finally { [Console]::TreatControlCAsInput = $tp }
                            }
                        } catch {}
                        if ($cancelled -or $script:GemmaPendingSteer.Count -gt 0) {
                            $why = if ($cancelled) { 'cancelled by user' } else { 'interrupted by user steering message' }
                            $toolResult = @{ skipped=$true; output="SKIPPED: $why before this tool executed." }
                        } else {
                            switch ($toolName) {
'@ 'tool-start'

$text = Replace-Once $text "`$toolResult = @{ error = `"Unknown tool: `$toolName`" }`n                            }`n                        }" "`$toolResult = @{ error = `"Unknown tool: `$toolName`" }`n                            }`n                            }`n                        }" 'tool-end'

$text = Replace-Once $text "`$sseTransientRetries = 0`n                    [void]`$turnContents.Add(@{ role = `"user`"; parts = @(`$combinedToolParts.ToArray()) })`n                    [void](Repair-GemmaMessages -History `$turnContents -FromIndex `$currentTurnStart)`n                    continue" @'
$rs = @(Take-GemmaPendingSteers)
                    if ($rs.Count -gt 0) {
                        $sc = (@($rs | ForEach-Object { [string]$_.Text }) -join "`n`n")
                        Write-Host ("`n[>> Steered after tool round]: " + (Format-GemmaQueuePreview $sc 96)) -ForegroundColor Yellow
                        [void]$combinedToolParts.Add(@{ text="[User steering message - prioritize this instruction now]:`n$sc" })
                        $committedUserStub = "$committedUserStub`n[Steered]: $sc"
                    }
                    $sseTransientRetries = 0
                    [void]$turnContents.Add(@{ role = "user"; parts = @($combinedToolParts.ToArray()) })
                    [void](Repair-GemmaMessages -History $turnContents -FromIndex $currentTurnStart)
                    if ($cancelled) { Write-Host "`r[Request cancelled]" -ForegroundColor Yellow; $toolLoop=$false; break }
                    continue
'@ 'tool-inject'

$text = Replace-Span $text "if (`$script:OneShot) { `$script:OneShotCompleted = `$true }`n        }`n    }" "if (`$script:OneShot) { `$script:OneShotCompleted = `$true }`n    }`n}" @'
if ($script:OneShot) { $script:OneShotCompleted = $true }
        }
        $ls = @(Take-GemmaPendingSteers)
        for ($li = $ls.Count - 1; $li -ge 0; $li--) { $ls[$li].Mode='steer'; $script:GemmaMessageQueue.Insert(0, $ls[$li]) }
        if ($turnCancelled -and $script:GemmaMessageQueue.Count -gt 0) {
            $script:GemmaQueueAutoRunPaused = $true
            Write-Host "[Queue paused: $($script:GemmaMessageQueue.Count) pending | /queue run to resume]" -ForegroundColor DarkGray
        } elseif (-not $turnCancelled -and $ls.Count -gt 0) { $script:GemmaQueueAutoRunPaused = $false }
    }
    catch {
        Clear-GemmaLiveBar -ResetStreamPos
        if ($script:GemmaTickerActive) { Show-GemmaThoughtTicker -Finalize -NewLine }
        $ls = @(Take-GemmaPendingSteers)
        for ($li = $ls.Count - 1; $li -ge 0; $li--) { $ls[$li].Mode='steer'; $script:GemmaMessageQueue.Insert(0, $ls[$li]) }
        if ($script:GemmaMessageQueue.Count -gt 0) {
            $script:GemmaQueueAutoRunPaused = $true
            Write-Host "[Queue paused after error: $($script:GemmaMessageQueue.Count) pending | /queue run to resume]" -ForegroundColor DarkGray
        }
        Write-Host "`n[API Failure]: $($_.Exception.Message)" -ForegroundColor Red
        if ($script:OneShot) { $script:OneShotCompleted = $true }
    }
    finally {
        Clear-GemmaLiveBar -ResetStreamPos
        $script:GemmaInTurn = $false
        Reset-GemmaLiveComposerState -KeepDraft
    }
}
'@ 'turn-end'

$bak = $fullPath + '.bak-' + (Get-Date -Format 'yyMMddHHmmss')
Copy-Item -LiteralPath $fullPath -Destination $bak -Force
$outText = if ($useCrlf) { $text.Replace("`n", "`r`n") } else { $text }
[System.IO.File]::WriteAllText($fullPath, $outText, (New-Object System.Text.UTF8Encoding($hasBom)))
Write-Host "[OK] Patched $fullPath (backup: $bak)" -ForegroundColor Green
```

### Verification run (offline)
- All `Replace-Once` / `Replace-Span` anchors simulated against `input_file_0.txt` (unique start/match checks passed, 66 clean hunks).
- Both `Apply-QueueSteer.ps1` and patched output passed PowerShell 5.1 lexer/bracket/here-string checks (`0` errors, `0` PS7-only operators `??`/`??=`/`||`/`&&`, `0` duplicate functions, `0` non-ASCII bytes, all 21 new helpers defined).
- Simulated queue/steer state machine passed 11 checks (FIFO order, atomic head steer, no double-steer, `Up`/`Tab`/`Esc` cancel, edit-in-place, race-dequeued edit + `Ctrl+Enter` steer, `Del` without sending, steer-mode toggle, `/queue` override, tool-approval steer blocking, late-steer promotion order, alternating roles on partial answer, multi-tool skip parity).
- **Not tested live on Win7 `conhost.exe`:** since this sandbox has no Windows PowerShell 5.1 binary, do a quick smoke test after patching (`powershell.exe -NoProfile -Command "[void][System.Management.Automation.Language.Parser]::ParseFile('.\gemma.ps1',[ref]`$null,[ref]`$e); `$e"`), then test typing during an SSE reply with `Enter`, `Ctrl+Enter`, `Up`/`Tab`/`Del`/`Esc`, and `Ctrl+C`. (If any legacy terminal maps `Ctrl+Enter` oddly, empty `Enter` and `/steer <msg>` work in every console.)
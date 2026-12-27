# ==============================================================================
# 20 TOOLS (split out of gemma-lite.ps1, ENG-J2)
# ==============================================================================


# ==============================================================================
# THOUGHT TICKER - folded single-line reasoning display ("TV news ticker").
# Thoughts stream into one padded line per thought block; when the block ends
# (answer starts / stream ends) the line is finalized and a newline is emitted.
# ==============================================================================
function Get-GemmaConsoleWidth {
    try { $w = [Console]::WindowWidth } catch { $w = 0 }
    if ($w -le 10) { $w = 80 }
    return $w
}

# ENG-J4: one renderer for the tool transcript, so every call looks the same in
# the console no matter which handler produced it.
function Format-GemmaToolArgsBrief {
    param($ToolArgs, [int]$Max = 90)
    if ($null -eq $ToolArgs) { return '' }
    $pairs = New-Object System.Collections.Generic.List[string]
    if ($ToolArgs -is [System.Collections.IDictionary]) {
        foreach ($k in $ToolArgs.Keys) { [void]$pairs.Add([string]$k + '=' + [string]$ToolArgs[$k]) }
    } else {
        foreach ($prop in @($ToolArgs.PSObject.Properties)) {
            if ($null -eq $prop) { continue }
            try { [void]$pairs.Add([string]$prop.Name + '=' + [string]$prop.Value) } catch { }
        }
    }
    if ($pairs.Count -eq 0) { return '' }
    $brief = [string]::Join(' ', $pairs.ToArray())
    $brief = $brief -replace "[`r`n]+", ' '
    if ($brief.Length -gt $Max) { $brief = $brief.Substring(0, $Max) + '...' }
    return $brief
}

function Show-GemmaToolCall {
    param([string]$Name, $ToolArgs)
    if ([string]$MIRA_TOOL_VERBOSE -eq 'off') { return }
    $brief = Format-GemmaToolArgsBrief -ToolArgs $ToolArgs
    Write-Host ('  > ' + $Name) -NoNewline -ForegroundColor DarkGray
    if ($brief) { Write-Host (' ' + $brief) -NoNewline -ForegroundColor DarkGray }
    Write-Host ''
}

function Show-GemmaToolResult {
    param([string]$Name, $Result, [double]$Seconds = 0)
    if ([string]$MIRA_TOOL_VERBOSE -eq 'off') { return }
    $status = 'ok'
    $note = ''
    $bytes = 0
    if ($Result -is [System.Collections.IDictionary]) {
        if ($Result.Contains('error') -and -not [string]::IsNullOrWhiteSpace([string]$Result['error'])) {
            $status = 'error'
            $note = [string]$Result['error']
        }
        foreach ($outputKey in @('output', 'content', 'text')) {
            if ($Result.Contains($outputKey) -and $null -ne $Result[$outputKey]) { $bytes = ([string]$Result[$outputKey]).Length; break }
        }
        if ($Result.Contains('exit_code') -and $null -ne $Result['exit_code']) { $note = 'exit ' + [string]$Result['exit_code'] }
        if ($Result.Contains('approved') -and -not [bool]$Result['approved']) { $status = 'denied' }
        if ($Result.Contains('timed_out') -and [bool]$Result['timed_out']) { $status = 'timeout' }
    } elseif ($null -ne $Result) {
        try { $bytes = ([string]$Result).Length } catch { }
    }
    if ($note.Length -gt 70) { $note = $note.Substring(0, 70) + '...' }
    $note = $note -replace "[`r`n]+", ' '
    $colour = 'DarkGray'
    if ($status -eq 'error' -or $status -eq 'timeout') { $colour = 'Yellow' }
    elseif ($status -eq 'denied') { $colour = 'DarkCyan' }
    $line = '  < ' + $Name + ' ' + $status
    if ($bytes -gt 0) { $line += (' ' + [string][Math]::Round($bytes / 1KB, 1) + ' KB') }
    if ($Seconds -gt 0) { $line += (' ' + [string][Math]::Round($Seconds, 2) + 's') }
    if ($note) { $line += ('  ' + $note) }
    Write-Host $line -ForegroundColor $colour
}

function Show-GemmaThoughtTicker {
    param([string]$Text, [switch]$Finalize, [switch]$NewLine)
    # Folded single-line reasoning display ("TV news ticker"). Each thought block
    # renders as one padded line: [ latest text ... ]. The buffer is a sliding window,
    # so long thoughts scroll; short thoughts show in full. Finalize closes the bracket
    # and emits the newline (when the answer starts or the stream ends).
    if ([string]::IsNullOrWhiteSpace($Text) -and -not $Finalize) { return }
    if (-not $script:GemmaTickerActive) {
        if ($Finalize -and [string]::IsNullOrWhiteSpace($Text)) { return }
        $script:GemmaTickerActive = $true
        $script:GemmaTickerBuf = ''
        $script:GemmaTickerWidth = [Math]::Max(20, (Get-GemmaConsoleWidth) - 1)
    }
    $width = $script:GemmaTickerWidth
    if (-not [string]::IsNullOrWhiteSpace($Text)) {
        $t = ($Text -replace '\s+', ' ')
        $script:GemmaTickerBuf += $t
        $maxText = $width - 2
        if ($maxText -lt 1) { $maxText = 1 }
        if ($script:GemmaTickerBuf.Length -gt $maxText) {
            $script:GemmaTickerBuf = $script:GemmaTickerBuf.Substring($script:GemmaTickerBuf.Length - $maxText)
        }
    }
    try { [Console]::ForegroundColor = 'DarkGray' } catch { }
    if ($Finalize) {
        $pad = $width - 2 - $script:GemmaTickerBuf.Length
        if ($pad -lt 0) { $pad = 0 }
        [Console]::Write(("`r[" + $script:GemmaTickerBuf + (' ' * $pad) + ']'))
        [Console]::ResetColor()
        if ($NewLine) { [Console]::WriteLine(); [Console]::WriteLine() }
        $script:GemmaTickerActive = $false
        $script:GemmaTickerBuf = ''
    } else {
        $pad = $width - 1 - $script:GemmaTickerBuf.Length
        if ($pad -lt 0) { $pad = 0 }
        [Console]::Write(("`r[" + $script:GemmaTickerBuf + (' ' * $pad)))
    }
}
# ==============================================================================
# READ-ONLY FILE TOOLS (read_file / grep / glob)
# Cheap, bounded, auto-approved inspection so the model stops spending a
# run_powershell round-trip on every file it wants to look at.
# ==============================================================================
function Resolve-GemmaToolPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'a path is required.' }
    $expanded = $Path
    try { $expanded = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path) } catch { $expanded = $Path }
    return $expanded
}

function Test-GemmaProbablyBinary {
    param([string]$FullPath)
    try {
        $stream = [IO.File]::Open($FullPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $buffer = New-Object byte[] 4096
            $read = $stream.Read($buffer, 0, $buffer.Length)
            for ($i = 0; $i -lt $read; $i++) { if ($buffer[$i] -eq 0) { return $true } }
            return $false
        } finally { $stream.Dispose() }
    } catch { return $false }
}

function Invoke-GemmaReadFileTool {
    param([string]$Path, [int]$StartLine = 1, [int]$LineCount = 0)
    if ([string]::IsNullOrWhiteSpace($Path)) { return @{ error = 'read_file requires a path.' } }
    try {
        $full = Resolve-GemmaToolPath -Path $Path
        if (-not (Test-Path -LiteralPath $full)) { return @{ error = "Path not found: $full" } }
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return @{ error = "Not a file: $full (use glob or run_powershell to list a directory)" } }
        $info = Get-Item -LiteralPath $full
        if ($info.Length -gt $MIRA_READ_FILE_MAX_BYTES) {
            return @{ error = "File is $([math]::Round($info.Length / 1MB, 1)) MB, larger than the $([math]::Round($MIRA_READ_FILE_MAX_BYTES / 1MB, 0)) MB read_file limit. Use run_powershell with Get-Content -TotalCount / -Tail for a slice." }
        }
        if (Test-GemmaProbablyBinary -FullPath $full) {
            return @{ error = "Refusing to dump a binary file into the transcript: $full" }
        }
        $lines = [IO.File]::ReadAllLines($full)
        $total = $lines.Length
        if ($StartLine -lt 1) { $StartLine = 1 }
        if ($total -eq 0) { return @{ output = "[$full is empty]"; line_count = 0 } }
        if ($StartLine -gt $total) { return @{ output = "[$full has $total line(s); start_line $StartLine is past the end]" ; line_count = $total } }
        if ($LineCount -le 0) { $LineCount = [int]$MIRA_READ_FILE_MAX_LINES }
        if ($LineCount -gt [int]$MIRA_READ_FILE_MAX_LINES) { $LineCount = [int]$MIRA_READ_FILE_MAX_LINES }
        $end = [Math]::Min($total, $StartLine + $LineCount - 1)
        $sb = New-Object System.Text.StringBuilder
        $shownTo = $StartLine - 1
        for ($i = $StartLine; $i -le $end; $i++) {
            [void]$sb.AppendLine(('{0,6}: {1}' -f $i, $lines[$i - 1]))
            $shownTo = $i
            if ($sb.Length -ge [int]$MIRA_FILE_TOOL_MAX_CHARS) {
                [void]$sb.AppendLine("[... char budget of $($MIRA_FILE_TOOL_MAX_CHARS) reached; raise `$MIRA_FILE_TOOL_MAX_CHARS or read a smaller range ...]")
                break
            }
        }
        [void]$sb.Append(("[{0}: {1} line(s) total; showing {2}-{3}]" -f $full, $total, $StartLine, $shownTo))
        return @{ output = $sb.ToString(); line_count = $total }
    } catch {
        return @{ error = "read_file failed: $($_.Exception.Message)" }
    }
}

# AGE-J5: read several files in one round-trip. Per-file budget shrinks so the
# whole answer still fits one context window.
function Invoke-GemmaReadFilesTool {
    param([string[]]$Paths, [int]$StartLine = 1, [int]$LineCount = 0)
    $real = @($Paths | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($real.Count -eq 0) { return @{ error = 'read_files requires at least one path.' } }
    if ($real.Count -gt [int]$MIRA_BATCH_MAX_ITEMS) {
        $real = @($real | Select-Object -First ([int]$MIRA_BATCH_MAX_ITEMS))
    }
    $perFile = [int][Math]::Floor([int]$MIRA_FILE_TOOL_MAX_CHARS / [Math]::Max(1, $real.Count))
    if ($perFile -lt 2000) { $perFile = 2000 }
    $sb = New-Object System.Text.StringBuilder
    $read = 0
    $failed = 0
    foreach ($pathItem in $real) {
        $one = Invoke-GemmaReadFileTool -Path ([string]$pathItem) -StartLine $StartLine -LineCount $LineCount
        [void]$sb.AppendLine(('===== {0} =====' -f [string]$pathItem))
        if ($null -ne $one.error) {
            [void]$sb.AppendLine([string]$one.error)
            $failed++
        } else {
            $text = [string]$one.output
            if ($text.Length -gt $perFile) {
                $head = [int][Math]::Floor($perFile * 0.7)
                $tail = $perFile - $head
                $text = $text.Substring(0, $head) + [Environment]::NewLine + "[... $($text.Length - $perFile) char(s) elided; read this file on its own for the rest ...]" + [Environment]::NewLine + $text.Substring($text.Length - $tail)
            }
            [void]$sb.AppendLine($text)
            $read++
        }
        if ($sb.Length -ge ([int]$MIRA_FILE_TOOL_MAX_CHARS * 2)) {
            [void]$sb.AppendLine('[read_files stopped early: character budget reached - read the remaining files separately]')
            break
        }
    }
    [void]$sb.Append(("[read_files: {0} read, {1} failed]" -f $read, $failed))
    return @{ output = $sb.ToString(); files_read = $read; files_failed = $failed }
}

function Invoke-GemmaGrepTool {
    param([string]$Pattern, [string]$Path = '.', [string]$Glob = '', [int]$MaxResults = 0)
    if ([string]::IsNullOrWhiteSpace($Pattern)) { return @{ error = 'grep requires a pattern.' } }
    try {
        $root = Resolve-GemmaToolPath -Path $(if ([string]::IsNullOrWhiteSpace($Path)) { '.' } else { $Path })
        if (-not (Test-Path -LiteralPath $root)) { return @{ error = "Path not found: $root" } }
        if ($MaxResults -le 0 -or $MaxResults -gt [int]$MIRA_GREP_MAX_HITS) { $MaxResults = [int]$MIRA_GREP_MAX_HITS }
        $item = Get-Item -LiteralPath $root
        $files = @()
        if ($item.PSIsContainer) {
            $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue)
        } else {
            $files = @($item)
        }
        $binaryExt = @('.exe', '.dll', '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.ico', '.zip', '.7z', '.gz', '.pdf', '.mp3', '.mp4', '.wav', '.nupkg', '.pdb', '.so', '.dylib')
        $hits = New-Object System.Collections.Generic.List[string]
        $scanned = 0
        $skippedLarge = 0
        $truncated = $false
        foreach ($f in $files) {
            if ($hits.Count -ge $MaxResults) { $truncated = $true; break }
            if ($scanned -ge [int]$MIRA_GREP_MAX_FILES) { $truncated = $true; break }
            if ($binaryExt -contains $f.Extension.ToLowerInvariant()) { continue }
            if ($Glob -and -not ($f.Name -like $Glob)) { continue }
            if ($f.Length -gt 4MB) { $skippedLarge++; continue }
            $scanned++
            $lineNo = 0
            try {
                foreach ($line in [IO.File]::ReadLines($f.FullName)) {
                    $lineNo++
                    if ($line -imatch $Pattern) {
                        $text = $line.Trim()
                        if ($text.Length -gt 300) { $text = $text.Substring(0, 300) + '...' }
                        [void]$hits.Add(('{0}:{1}: {2}' -f $f.FullName, $lineNo, $text))
                        if ($hits.Count -ge $MaxResults) { $truncated = $true; break }
                    }
                }
            } catch { }
        }
        $sb = New-Object System.Text.StringBuilder
        if ($hits.Count -eq 0) {
            [void]$sb.Append(("No matches for '{0}' in {1} ({2} file(s) scanned)." -f $Pattern, $root, $scanned))
        } else {
            foreach ($h in $hits) {
                [void]$sb.AppendLine($h)
                if ($sb.Length -ge [int]$MIRA_FILE_TOOL_MAX_CHARS) { $truncated = $true; break }
            }
            [void]$sb.Append(("[{0} match(es); {1} file(s) scanned{2}]" -f $hits.Count, $scanned, $(if ($truncated) { '; result list truncated' } else { '' })))
        }
        if ($skippedLarge -gt 0) { [void]$sb.Append((" [{0} file(s) over 4 MB skipped]" -f $skippedLarge)) }
        return @{ output = $sb.ToString(); matches = $hits.Count }
    } catch {
        return @{ error = "grep failed: $($_.Exception.Message)" }
    }
}

# FEAT-J9: the model's own checklist. Kept outside the transcript so it survives
# compaction; the tool result tells the model it was stored.
function Invoke-GemmaPlanTool {
    param([string]$Steps)
    if ([string]::IsNullOrWhiteSpace($Steps)) { return @{ error = 'update_plan requires the current step list.' } }
    $script:GemmaPlan = $Steps
    Write-Host "`n[Plan updated - $(@(($Steps -split "`r?`n") | Where-Object { $_.Trim() }).Count) line(s)]" -ForegroundColor DarkCyan
    return @{ saved = $true; note = 'Plan stored. Re-read it with .plan or the model may restate it; it survives context compaction.'; steps = $Steps }
}

function Invoke-GemmaListDirTool {
    param([string]$Path = '.', [int]$MaxEntries = 200)
    try {
        $root = Resolve-GemmaToolPath -Path $(if ([string]::IsNullOrWhiteSpace($Path)) { '.' } else { $Path })
        if (-not (Test-Path -LiteralPath $root)) { return @{ error = "Path not found: $root" } }
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { return @{ error = "Not a directory: $root (use read_file for file contents)" } }
        if ($MaxEntries -le 0) { $MaxEntries = 200 }
        if ($MaxEntries -gt [int]$MIRA_GLOB_MAX_RESULTS) { $MaxEntries = [int]$MIRA_GLOB_MAX_RESULTS }
        $items = @(Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue |
            Sort-Object @{ Expression = { -not $_.PSIsContainer } }, Name |
            Select-Object -First ($MaxEntries + 1))
        $truncated = $items.Count -gt $MaxEntries
        if ($truncated) { $items = @($items | Select-Object -First $MaxEntries) }
        if ($items.Count -eq 0) { return @{ output = "[$root is empty]"; count = 0 } }
        $sb = New-Object System.Text.StringBuilder
        foreach ($it in $items) {
            if ($it.PSIsContainer) {
                [void]$sb.AppendLine(('{0}/' -f $it.Name))
            } elseif ($null -ne $it.Length) {
                [void]$sb.AppendLine(('{0}  ({1} bytes, {2:yyyy-MM-dd HH:mm})' -f $it.Name, $it.Length, $it.LastWriteTime))
            } else {
                [void]$sb.AppendLine(('{0}' -f $it.Name))
            }
            if ($sb.Length -ge [int]$MIRA_FILE_TOOL_MAX_CHARS) { $truncated = $true; break }
        }
        [void]$sb.Append(("[{0} entr(ies) in {1}{2}]" -f $items.Count, $root, $(if ($truncated) { '; truncated' } else { '' })))
        return @{ output = $sb.ToString(); count = $items.Count }
    } catch {
        return @{ error = "list_dir failed: $($_.Exception.Message)" }
    }
}

function Invoke-GemmaGlobTool {
    param([string]$Pattern = '*', [string]$Path = '.')
    try {
        $root = Resolve-GemmaToolPath -Path $(if ([string]::IsNullOrWhiteSpace($Path)) { '.' } else { $Path })
        if (-not (Test-Path -LiteralPath $root)) { return @{ error = "Path not found: $root" } }
        if ([string]::IsNullOrWhiteSpace($Pattern)) { $Pattern = '*' }
        $needle = ($Pattern -replace '\*\*/', '') -replace '/', [IO.Path]::DirectorySeparatorChar
        $files = @(Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -like ("*" + $needle + "*") } |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First ([int]$MIRA_GLOB_MAX_RESULTS + 1))
        $truncated = $files.Count -gt [int]$MIRA_GLOB_MAX_RESULTS
        if ($truncated) { $files = @($files | Select-Object -First ([int]$MIRA_GLOB_MAX_RESULTS)) }
        if ($files.Count -eq 0) { return @{ output = ("No files matching '{0}' under {1}." -f $Pattern, $root); count = 0 } }
        $sb = New-Object System.Text.StringBuilder
        foreach ($f in $files) {
            $rel = $f.FullName
            if ($rel.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { $rel = $rel.Substring($root.Length).TrimStart([IO.Path]::DirectorySeparatorChar) }
            [void]$sb.AppendLine(('{0}  ({1} bytes, {2:yyyy-MM-dd HH:mm})' -f $rel, $f.Length, $f.LastWriteTime))
            if ($sb.Length -ge [int]$MIRA_FILE_TOOL_MAX_CHARS) { $truncated = $true; break }
        }
        [void]$sb.Append(("[{0} path(s){1}]" -f $files.Count, $(if ($truncated) { '; truncated - narrow the pattern' } else { '' })))
        return @{ output = $sb.ToString(); count = $files.Count }
    } catch {
        return @{ error = "glob failed: $($_.Exception.Message)" }
    }
}

# ==============================================================================
# SESSION SNAPSHOTS (SESS-J4)
# One function used by autosave so every snapshot has the same shape as
# .exportsession (Version 2 + ExportedAt + Contents) and is written atomically.
# ==============================================================================
function Save-GemmaSession {
    param([string]$Path, [object]$History, [string]$Plan = '')
    # Inline images are megabytes of base64 each; a snapshot keeps a placeholder
    # instead so autosave cannot grow without bound (SESS-J5 groundwork).
    $sanitised = New-Object System.Collections.Generic.List[object]
    foreach ($t in @($History)) {
        if ($null -eq $t) { continue }
        $parts = New-Object System.Collections.Generic.List[object]
        foreach ($part in @($t.parts)) {
            if ($null -eq $part) { continue }
            $media = $null
            try { $media = $part.inline_data } catch { $media = $null }
            if ($null -ne $media) { [void]$parts.Add(@{ text = '[image omitted from snapshot]' }); continue }
            [void]$parts.Add($part)
        }
        [void]$sanitised.Add([pscustomobject]@{ role = $t.role; parts = @($parts.ToArray()) })
    }
    $doc = [ordered]@{
        Version     = 2
        ExportedAt  = (Get-Date).ToString('o')
        SessionName = 'Mira'
        Plan        = [string]$Plan
        Contents    = @($sanitised.ToArray())
    }
    $full = Save-GemmaTextFile -Path $Path -Content ($doc | ConvertTo-Json -Depth 10)
    return $full
}

# ==============================================================================
# WRITE TOOL + UNDO (FEAT-J2)
# write_file backs up whatever it is about to destroy and records the change on a
# stack that .undo pops, so a bad rewrite by the model is a one-command rollback.
# ==============================================================================
$script:GemmaWriteStack = New-Object System.Collections.ArrayList

function Get-GemmaBackupPath {
    param([string]$FullPath)
    $stamp = (Get-Date).ToString('yyyyMMdd_HHmmss_fff')
    $leaf = Split-Path -Leaf $FullPath
    if (-not [string]::IsNullOrWhiteSpace([string]$MIRA_BACKUP_DIR)) {
        $dir = [string]$MIRA_BACKUP_DIR
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        return (Join-Path $dir ($leaf + '.bak_' + $stamp))
    }
    return ($FullPath + '.bak_' + $stamp)
}

function Invoke-GemmaWriteFileTool {
    param([string]$Path, [string]$Content, [bool]$Append = $false)
    if ([string]::IsNullOrWhiteSpace($Path)) { return @{ error = 'write_file requires a path.' } }
    try {
        $full = Resolve-GemmaToolPath -Path $Path
        if (Test-Path -LiteralPath $full -PathType Container) { return @{ error = "Refusing to write over a directory: $full" } }
        if (Test-GemmaProtectedPath -FullPath $full) {
            return @{ error = "Refusing to write to a protected location: $full (system directory, .git, or a credential store). Set `$MIRA_PROTECTED_PATHS = `$false only if you really mean it." }
        }
        $existed = Test-Path -LiteralPath $full -PathType Leaf
        if (-not (Test-GemmaToolApproval -ToolName 'write_file' -ToolArgs @{ path = $full; bytes = ([string]$Content).Length } -Detail $(if ($existed) { 'Overwrite an existing file (a backup is kept)' } else { 'Create a new file' }))) {
            return @{ approved = $false; output = 'DENIED: the user did not approve write_file.' }
        }
        $backup = ''
        if ($existed) {
            $backup = Get-GemmaBackupPath -FullPath $full
            Copy-Item -LiteralPath $full -Destination $backup -Force -ErrorAction Stop
        }
        $payload = [string]$Content
        if ($Append -and $existed) {
            $existing = [IO.File]::ReadAllText($full)
            $payload = $existing + $payload
        }
        [void](Save-GemmaTextFile -Path $full -Content $payload)
        [void]$script:GemmaWriteStack.Add([pscustomobject]@{ Path = $full; Backup = $backup; Created = (-not $existed); When = (Get-Date) })
        $outLines = New-Object System.Collections.Generic.List[string]
        [void]$outLines.Add($(if ($existed) { "[overwritten] $full" } else { "[created] $full" }))
        [void]$outLines.Add("bytes: $([Text.Encoding]::UTF8.GetByteCount($payload))")
        if ($backup) { [void]$outLines.Add("backup: $backup (revert with .undo)") }
        return @{ approved = $true; output = ($outLines -join [Environment]::NewLine); bytes = ([Text.Encoding]::UTF8.GetByteCount($payload)); backup = $backup }
    } catch {
        return @{ error = "write_file failed: $($_.Exception.Message)" }
    }
}

function Invoke-GemmaUndoLastWrite {
    if ($script:GemmaWriteStack.Count -eq 0) {
        Write-Host "`n[Nothing to undo in this session]" -ForegroundColor Yellow
        return
    }
    $entry = $script:GemmaWriteStack[$script:GemmaWriteStack.Count - 1]
    try {
        if ($entry.Created) {
            if (Test-Path -LiteralPath $entry.Path) { Remove-Item -LiteralPath $entry.Path -Force -ErrorAction Stop }
            Write-Host "`n[Undo] removed the file this session created: $($entry.Path)" -ForegroundColor Green
        } elseif ($entry.Backup -and (Test-Path -LiteralPath $entry.Backup)) {
            [void](Save-GemmaTextFile -Path $entry.Path -Content ([IO.File]::ReadAllText($entry.Backup)))
            Write-Host "`n[Undo] restored $($entry.Path) from $($entry.Backup)" -ForegroundColor Green
        } else {
            Write-Host "`n[Undo] no backup for $($entry.Path); nothing was changed" -ForegroundColor Yellow
            return
        }
        [void]$script:GemmaWriteStack.RemoveAt($script:GemmaWriteStack.Count - 1)
        Write-Host ("[Undo] {0} write(s) still revertible" -f $script:GemmaWriteStack.Count) -ForegroundColor DarkGray
    } catch {
        Write-Host "`n[Undo] failed: $($_.Exception.Message)" -ForegroundColor Red
    }
}

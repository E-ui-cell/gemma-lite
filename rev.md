Below is a review  (4,628 lines, PowerShell 5.1 / Win7-compatible), followed by speedup recommendations, turn-efficiency upgrades, a Win7-safe interactive TUI completion-menu design, and a concrete **prioritized job list with code examples** ready to hand directly to a coding agent.

---

## 1. Review Summary — Concrete Bugs & Dead Code

| Severity | Line(s) | Issue |
|---|---|---|
| **Bug** | `204–206` vs `211` | `Get-GeminiModels` is called at startup **before it is defined** on line `211`. PowerShell does not hoist functions, so the call always throws and is silently swallowed by `catch {}`. Model context windows are never preloaded. |
| **Bug** | `2779`, `3471–3493` | `Get-GemFiles` returns `@()` on empty input (`IsNullOrWhiteSpace($p)`). Pressing `Tab` after `.file `, `.text `, `.loadsession `, or `.exportsession ` fails instead of listing the current directory (unlike `Get-GemDirectories` on line `2800`). |
| **Bug** | `2780–2781`, `2797–2798` | Both `Get-GemFiles` and `Get-GemDirectories` strip only the **leading** quote (`$p.Substring(1)`), leaving the trailing `"` in `$x`. Pressing `Tab` a second time after completing `"C:\Program Files\"` breaks. |
| **Bug** | `3484` | `.file`/`.text`/`.loadsession`/`.exportsession` completion does not quote paths containing spaces unless the user already typed a quote (unlike `.dir` on line `3458`). |
| **Bug** | `3766` | `$trimmedInput.StartsWith(".loadsession", ...)` matches `.loadsessionfoo` (missing space/`-ieq` guard that `.exportsession` has on line `3753`). `.exportsession` (lines `3754–3761`) also omits `Expand-GemmaUserPath`, quote-trimming, case-insensitive `.json` check, and `-LiteralPath` / `WriteAllText`. |
| **Bug** | `3386` | `if ($c -ne $b.Length) { continue }` disables `Tab` completion whenever the cursor is not at the very end of the buffer. |
| **Bug** | `2860–2869` | `Get-GemmaModelCompletions` only suggests `antigravity:`, `gemini:`, `nvidia:` when no `:` is typed—it omits cached model IDs from the **current** provider, even though `.model <id>` accepts them directly. |
| **Bug** | `1238–1242`, `595–600` | `$request.GetResponse()` is synchronous in both SSE functions. The spinner never appears and `Ctrl+C` is blocked during DNS/TLS/TTFB (often the longest wait of the turn). |
| **Bug** | `1275–1281` | `Invoke-GemmaGeminiStream` stores per-request state in `$script:_agy*` globals instead of a local hashtable. |
| **Bug** | `1769–1774`, `4416–4418` | In `ask` mode, `run_powershell` and `edit_file` print their request summary and then `Test-GemmaToolApproval` (`1621–1635`) prints the arguments a second time. |
| **Bug** | `1783` | `run_powershell` has no execution timeout; interactive/stalled commands hang the CLI permanently. |
| **Dead** | `26`, `91`, `299`, `2615/2656` | `$script:RemainingCliArgs` (`26`), `$MIRA_CONTEXT_TOKEN_BUDGET` (`91`), `$script:MODEL_ALIAS` (`299`), and `$answeredIds` (`2615, 2656`) are written/declared and never read. |
| **Gap** | `3385–3495` | Missing completions for `.diff` (both paths), `.context` (`auto`/`default`/`reset`), `.exportsession`/`.loadsession` (`*.json` filter), and inline `@path` file mentions anywhere in a prompt. |
| **Gap** | `165`, `4358` | `$script:LastPromptTokens` is tracked and cleared on `.new` (`2748`), but never displayed. The status bar (`4552`) only shows cumulative `$turnPromptTokens`, not current context-window fill. |

---

## 2. Speedups (Highest Impact First)

1. **`.NET 4.x` / Win7 HTTP defaults** (startup):
   - Set `[Net.ServicePointManager]::Expect100Continue = $false` (eliminates up to 1,000 ms stall per POST on .NET 4.x).
   - Set `UseNagleAlgorithm = $false`, `DefaultConnectionLimit = 16`, and `AutomaticDecompression = GZip | Deflate` on `HttpWebRequest` (lines `583`, `1223`).
2. **Cache `Get-GemCommands` & `Get-GemmaSkill -Name list`** (lines `2768`, `2871`):
   - `Get-GemCommands` currently enumerates **every** cmdlet/function/alias/script/exe in `$env:PATH`, sorts all of them, and *then* filters with `StartsWith`. That takes ~200–1,500 ms per `Tab` on PS 5.1. Lazily cache once (or warm in background) and filter before sorting.
3. **Cache Antigravity OAuth token in memory** (lines `933–953`, `4074`):
   - Currently reads and `ConvertFrom-Json`s the token file from disk on **every tool round**. Keep `$script:AntigravityTokenCache` in memory until `expiry - 2 min` (invalidate on logout/login or file `LastWriteTimeUtc` change).
4. **Eliminate repeated `ConvertTo-Json` passes for token estimation** (lines `4036–4048`, `2507`, `2546–2568`):
   - Currently calls `ConvertTo-Json -Depth 20 -Compress` on every `functionCall`/`functionResponse` during pre-estimation, again inside compaction, twice per dropped turn inside history trim, and again at `Depth 30` for the actual request payload. Track approximate char length on each turn/part when appended (or use a fast recursive length walker without JSON serialization).
5. **Reuse one persistent blocking-HTTP Runspace** (lines `4190–4232`):
   - `RunspaceFactory::CreateRunspace()` costs ~50–150 ms per fallback call. Create lazily once or replace with async `HttpWebRequest.BeginGetResponse` (removes the runspace entirely).
6. **Non-blocking `BeginGetResponse` in SSE callers** (lines `595–600`, `1238–1242`):
   - Starts the spinner immediately at 0 ms and makes `Ctrl+C` cancel during TTFB/thinking.
7. **Fast SSE line loop** (lines `512–574`):
   - Hoist `$canReadKeys`/`$canConsoleOut`/`$frames` out of `Read-GemmaStreamLineWithSpinner`. Don't allocate `try { [Console]::IsInputRedirected } catch {}` on every single SSE line.
8. **Dirty-row diffing + `StringBuilder` paste in `Read-GemLineConsole`** (lines `3014–3155`, `3260–3270`, `3500–3512`):
   - Currently redraws every row and calls `(Get-Location).Path` on every keypress, and pastes using O(N²) `$b = $b.Insert(...)`. Track previous rendered rows (`$edState.lastRows`), cache `$cwd`, and batch pastes via `StringBuilder`.

---

## 3. Better & More Efficient Turns (Fewer Round-Trips & Tokens)

1. **Stop burning Turn 1 on `get_skill` for simple built-in tasks** (`62`, `1799–1898`, `4465`):
   - The system prompt tells the model: *"Load the matching built-in or user skill before Windows file, settings, desktop, clipboard or system tasks."* That forces an extra full LLM round-trip (~1.5 KB input + latency) before the model even inspects anything.
   - **Fix**: Inline a ~120-token summary of the core rules for `file-management`, `system-inspection`, and `quick-web-tools` directly in `$MIRA_DEFAULT_SYSTEM_PROMPT`; keep `get_skill` for heavy/niche playbooks (`desktop-gui` UI Automation, `clipboard` Win32 details, `windows-settings` allowlist) and user-authored `~/.gemma/skills/*.md` files.
2. **Add dedicated `read_file`, `write_file`, and `search_text` tools** (extracting lines `2145–2158` into `Resolve-GemmaWorkspaceFile`):
   - Right now `edit_file` (`3994`) tells the model *"Re-read the file and match it EXACTLY"*, yet there is no `read_file` tool! Every edit currently burns `run_powershell` + user approval + slow PowerShell formatting + `edit_file` + another approval.
   - Auto-approve read-only workspace tools (`read_file`, `search_text`, `list_dir`) in `ask` mode (configurable via `$script:GemmaAutoApproveTools`, line `1569`), while keeping `write_file` / `edit_file` / `run_powershell` gated.
3. **Strip trailing padding & cap noise in `run_powershell` output** (line `1783`):
   - `Out-String -Width 240` pads table rows with dozens of trailing spaces per line, wasting 20–50% of tool tokens. Trim trailing spaces and collapse excess blank lines.
4. **Add a soft timeout / cancellable job runner for `run_powershell`** (`1783`):
   - Default e.g. `120s` (with optional `timeout_sec` parameter capped at `600s`) so hung commands return an actionable timeout error instead of freezing the session.
5. **Parallelize safe read-only tool calls in one turn** (`4402–4499`):
   - When the model emits e.g. 3 `web_search` or `quick_web` calls in one response, they currently run sequentially. Run independent read-only HTTP calls concurrently with runspace pool / `HttpWebRequest.BeginGetResponse`.
6. **Show both context fill and billed turn tokens in the status bar** (`4358–4363`, `4552–4575`):
   - E.g. `3.2s ──── gemini-3.5-flash-lite  ctx 18k/1048k  ↑ 42k ↓ 1.4k` (uses the already-tracked `$script:LastPromptTokens` + `Get-GemmaContextWindow`).
7. **Auto-fallback from `web_search` (Antigravity) to Bing fallback when capacity/metadata errors occur** (`4442–4445`), or expose `Invoke-GemmaWebSearch` retry note clearly so the model doesn't retry the same failing query 3 times.
8. **Preserve `Build-GeminiPayload` immutability** (`4076–4077`):
   - Pass `-Provider $script:Provider` into `Build-GeminiPayload` so provider-specific mutations (`systemInstruction.role`, removing `safetySettings`) happen inside one place and retry/fallback reuses `$jsonPayload`/`$utf8Bytes` cleanly.

---

## 4. Fast Interactive TUI Tab-Completion Menu (Win7 / PS 5.1 Safe)

Instead of static `hintLines` that vanish on the next keystroke, build a **persistent, anchored completion popup** rendered directly below the editor status bar (or above the top rule if near the bottom of the buffer) using only `[Console]::SetCursorPosition`, `ForegroundColor`, and `BackgroundColor` (zero ANSI/VT required—works on Win7 `cmd.exe`, conhost, and Windows Terminal alike).

### UX Behavior (matching Gemini CLI / Claude Code / Cline / Antigravity)
- **Triggers**:
  - Leading `.` → dot-commands with 1-line description (e.g. `.model   Switch provider/model`, `.diff    Compare two files`).
  - `@` anywhere in buffer (even mid-line!) → fuzzy workspace file/dir picker (skips `.git`, `node_modules`, `bin`, `obj` by default), auto-quotes spaces.
  - Leading `!` → cached PowerShell commands/executables.
  - Contextual args: `.model `, `.skill `, `.dir `, `.file `, `.text `, `.diff ` (arg 1 **and** arg 2), `.loadsession ` / `.exportsession ` (`*.json` prioritized), `.grounding `, `.effort `, `.verbose `, `.sse `, `.auth `, `.context `.
- **Keys while menu is open**:
  - `Tab` / `Down`: next item (first `Tab` jumps longest common prefix if LCP extends typed token; next `Tab` enters/cycles menu).
  - `Shift+Tab` / `Up`: previous item.
  - `Enter`: accept highlighted item (stays open without submitting if accepting a directory ending in `\`, otherwise closes menu and lets user continue editing).
  - `Esc`: dismiss popup without modifying input.
  - Any printable char / `Backspace`: live-filters items against the current token without closing the popup (closes automatically when 0 matches or whitespace ends the token).
- **Rendering**:
  - Scrollable viewport (`MaxVisible = 7`, clamped to `$winH - 7`).
  - Highlighted row uses inverted colors (`Black` on `Cyan` or `Gray` on `DarkCyan`) + `>` marker.
  - Scroll indicator in header/footer: `matches 1–7 / 42  [Tab/↑↓ select · Enter accept · Esc close]`.
  - Left column = item (padded to max width in viewport, capped); right column = dim kind/description tag (`[cmd]`, `[dir]`, `[file]`, `[model]`, `[skill]`).
  - Uses **dirty-row diffing** so moving selection redraws only the **2 changed rows** (old row + new row) → instantaneous even on Win7 conhost.

---

## 5. Detailed Coding-Agent Job List (with Code Examples)

Execute in order. Every snippet is **PowerShell 5.1 / Win7 compatible** (no PS7 operators, no ANSI/VT escapes).

---

### Job 1 — Fix Startup Model Preload Order & Dead Code Cleanup
- **Files/lines**: `26`, `91`, `202–211`, `299`, `2615`, `2656`
- **Do**:
  1. Move the startup preload block (`202–206`) **below** `Get-AntigravityModels` / `Get-GeminiModels` / `Get-GemmaNvidiaModels` (after line `1123`), OR run it on-demand on first `.model` / `Build-GeminiPayload` so startup stays instant. If kept at startup, also populate `$script:GemmaModelCache[$script:Provider]` from the result.
  2. Remove unused `$MIRA_CONTEXT_TOKEN_BUDGET` (`91`), `$script:MODEL_ALIAS` (`299`), and `$answeredIds` (`2615`, `2656`). Either wire `$script:RemainingCliArgs` (`26`) into `$Prompt` fallback (when `-p`/`-e` omitted) or remove it.
  3. Add Win7/.NET 4.x HTTP defaults right after line `34`.
- **Code**:
```powershell
# After line 34 (TLS 1.2)
[Net.ServicePointManager]::Expect100Continue = $false
[Net.ServicePointManager]::UseNagleAlgorithm = $false
[Net.ServicePointManager]::DefaultConnectionLimit = 16

# After line 1123 (after all Get-*Models functions are defined)
if (Test-GemmaAnyCredentialPresent) {
    try {
        $startupModels = @(Get-GeminiModels)
        $startupIds = @($startupModels | ForEach-Object { [string]$_.name -replace '^models/', '' })
        if ($startupIds.Count -gt 0) {
            $script:GemmaModelCache[$script:Provider] = $startupIds
        }
    } catch {}
}
```
- **Accept**: Startup caches model IDs and context limits into `$script:GemmaModelCache` and `$script:GemmaModelContextWindows` with zero silent `CommandNotFoundException`.

---

### Job 2 — Cache Antigravity OAuth Token in Memory
- **Files/lines**: `933–953`, `955–960`
- **Do**: Cache parsed token + file `LastWriteTimeUtc` in `$script:AntigravityTokenCache`. Invalidate in `Save-AntigravityToken` and `Invoke-AntigravityLogout`.
- **Code**:
```powershell
$script:AntigravityTokenCache = $null

function Get-AntigravityAccessToken {
    $path = Get-AntigravityTokenPath
    if (-not (Test-Path -LiteralPath $path)) {
        $script:AntigravityTokenCache = $null
        throw "Not signed in to Google Antigravity. Run .auth login. Token path: $path"
    }
    $mtime = [System.IO.File]::GetLastWriteTimeUtc($path)
    if ($null -ne $script:AntigravityTokenCache -and
        $script:AntigravityTokenCache.MtimeUtc -eq $mtime -and
        $script:AntigravityTokenCache.Expiry -gt [DateTimeOffset]::UtcNow.AddMinutes(2)) {
        return $script:AntigravityTokenCache.AccessToken
    }
    $data = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($null -eq $data.token) { throw 'Antigravity token file has an invalid format.' }
    $token = $data.token
    $expiry = [DateTimeOffset]::MinValue
    if ($token.expiry) { [void][DateTimeOffset]::TryParse([string]$token.expiry, [ref]$expiry) }
    if (-not [string]::IsNullOrWhiteSpace([string]$token.access_token) -and $expiry -gt [DateTimeOffset]::UtcNow.AddMinutes(2)) {
        $script:AntigravityTokenCache = @{ AccessToken = [string]$token.access_token; Expiry = $expiry; MtimeUtc = $mtime }
        return $script:AntigravityTokenCache.AccessToken
    }
    # ... existing refresh logic ...
    Save-AntigravityToken -TokenData @{ auth_method = 'consumer'; token = $token }
    $newExpiry = [DateTimeOffset]::UtcNow.AddSeconds([int]$refreshed.expires_in)
    $script:AntigravityTokenCache = @{
        AccessToken = [string]$token.access_token
        Expiry      = $newExpiry
        MtimeUtc    = [System.IO.File]::GetLastWriteTimeUtc($path)
    }
    return $script:AntigravityTokenCache.AccessToken
}
```
- **Accept**: Multi-round tool loops perform 0 disk reads / `ConvertFrom-Json` calls after round 1 unless the token file changes or nears expiry.

---

### Job 3 — Async `BeginGetResponse` + Faster SSE Line Reading + GZip
- **Files/lines**: `512–574`, `583–615`, `1223–1273`, `1275–1281`
- **Do**:
  1. Enable `AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate` and `KeepAlive = $true` on both `HttpWebRequest` objects.
  2. Replace synchronous `$request.GetResponse()` with `$request.BeginGetResponse($null, $null)` polled every 40 ms with spinner + `Ctrl+C` (`$request.Abort()`).
  3. Extract a shared `Invoke-GemmaHttpStreamOpen` helper so `Invoke-GemmaSseStream` and `Invoke-GemmaGeminiStream` share one copy of request creation, async wait, spinner, and HTTP error extraction.
  4. Replace `$script:_agy*` globals (`1275–1281`) with a local `$st = @{ Reason = ...; Answer = ...; Calls = ...; Usage = $null; Finish = ''; Grounding = $null; TrailingSig = $null }`.
  5. In `Read-GemmaStreamLineWithSpinner`, pass `$CanReadKeys` and `$CanConsoleOut` once from the caller instead of probing `[Console]` on every line.
- **Code** (async `BeginGetResponse` helper):
```powershell
function Get-GemmaHttpResponseWithSpinner {
    param(
        [Parameter(Mandatory = $true)][System.Net.HttpWebRequest]$Request,
        [Parameter(Mandatory = $true)][System.Diagnostics.Stopwatch]$Stopwatch,
        [bool]$CanReadKeys,
        [bool]$CanConsoleOut,
        [ref]$SpinnerIndex
    )
    $frames = @('.  ', '.. ', '...', '   ')
    $lastSpinMs = -120L
    $spinnerActive = $false
    $iar = $Request.BeginGetResponse($null, $null)
    try {
        while (-not $iar.AsyncWaitHandle.WaitOne(40)) {
            if ($CanReadKeys -and [Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq [ConsoleKey]::C -and (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) {
                    try { $Request.Abort() } catch {}
                    $ex = New-Object System.OperationCanceledException('Request cancelled by user.')
                    $ex.Data['IsCancelled'] = $true
                    throw $ex
                }
            }
            if ($CanConsoleOut) {
                $nowMs = $Stopwatch.ElapsedMilliseconds
                if (($nowMs - $lastSpinMs) -ge 120) {
                    try {
                        [Console]::ForegroundColor = 'DarkGray'
                        [Console]::Write("`r" + $frames[$SpinnerIndex.Value % 4] + '  ' + [math]::Round($nowMs / 1000.0, 1) + 's ')
                    } catch {}
                    $spinnerActive = $true
                    $SpinnerIndex.Value++
                    $lastSpinMs = $nowMs
                }
            }
        }
        return $Request.EndGetResponse($iar)
    } finally {
        if ($spinnerActive -and $CanConsoleOut) {
            try { $w = [Math]::Max(1, [Console]::WindowWidth - 1); [Console]::Write("`r" + (' ' * $w) + "`r"); [Console]::ResetColor() } catch {}
        }
    }
}
```
- **Accept**: Spinner appears within 120 ms of hitting `Enter`, `Ctrl+C` aborts during TTFB within 50 ms, responses accept GZip/Deflate, and no `$script:_agy*` globals remain.

---

### Job 4 — Fast Token Estimator (No `ConvertTo-Json` Per Round) + Persistent Fallback Runspace
- **Files/lines**: `2493–2580`, `4036–4060`, `4190–4232`
- **Do**:
  1. Add `Measure-GemmaValueChars` (fast recursive length estimator over strings, dictionaries, lists, scalars) and use it in pre-estimation (`4036–4048`), `Invoke-GemmaContextCompaction` (`2507`), and `Invoke-GemmaHistoryTrim` (`2546–2568`).
  2. Cache a single reusable blocking-HTTP Runspace in `$script:HttpRunspace` (recreate only if closed/broken) instead of calling `RunspaceFactory::CreateRunspace()` on every fallback request.
- **Code**:
```powershell
function Measure-GemmaValueChars {
    param([object]$Value, [int]$Depth = 0)
    if ($null -eq $Value -or $Depth -gt 12) { return 4 }
    if ($Value -is [string]) { return $Value.Length + 2 }
    if ($Value -is [System.Collections.IDictionary]) {
        $sum = 2
        foreach ($k in $Value.Keys) {
            $sum += ([string]$k).Length + 4 + (Measure-GemmaValueChars -Value $Value[$k] -Depth ($Depth + 1))
        }
        return $sum
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $sum = 2
        foreach ($item in $Value) {
            $sum += 1 + (Measure-GemmaValueChars -Value $item -Depth ($Depth + 1))
        }
        return $sum
    }
    return ([string]$Value).Length
}
```
- **Accept**: Zero `ConvertTo-Json` calls inside token estimation/compaction/trim; fallback HTTP latency drops by ~50–150 ms.

---

### Job 5 — Shared Workspace Path Helper + `read_file` / `write_file` / `search_text` Tools
- **Files/lines**: `1569`, `2142–2199`, `3970–4019`, `4406–4480`
- **Do**:
  1. Extract workspace-boundary validation from `Invoke-GemmaEditFileTool` (`2145–2158`) into `Resolve-GemmaWorkspaceFile -Path <string> [-MustExist]`.
  2. Replace line `2173` regex match count with a simple `IndexOf` loop, and line `2196` `Move-Item` with `[System.IO.File]::Replace` (matching `Save-AntigravityToken` at line `854`).
  3. Add three fast tools:
     - `read_file(path, start_line=1, end_line=400)` — returns numbered lines, capped at 20 KB / 500 lines, handles BOM/CRLF.
     - `write_file(path, content, create_dirs=true)` — atomic UTF-8 write within workspace (gated by `ask`).
     - `search_text(pattern, path='.', include='', max_results=100, ignore_case=true)` — uses `rg.exe` if on `PATH`, else fast `.NET` `File.ReadLines` scanner skipping `.git`/`node_modules`.
  4. Update `$script:GemmaAutoApproveTools` (`1569`) to `@('get_current_datetime', 'get_tool_output', 'read_file', 'search_text')`.
- **Code** (`read_file` + shared validator):
```powershell
function Resolve-GemmaWorkspaceFile {
    param([string]$Path, [switch]$MustExist)
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'path is required.' }
    $p = Expand-GemmaUserPath $Path
    $rootFull = [System.IO.Path]::GetFullPath((Get-Location).Path)
    if ($p.StartsWith('\')) { throw "root-relative paths starting with '\' are not allowed." }
    $full = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($rootFull, $p))
    $rootPrefix = if ($rootFull.EndsWith('\')) { $rootFull } else { $rootFull + '\' }
    if (-not ($full.Equals($rootFull, [StringComparison]::OrdinalIgnoreCase) -or $full.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase))) {
        throw "path is outside the workspace: $Path"
    }
    if ($full.Length -gt 2 -and $full.Substring(2).Contains(':')) { throw "path contains an alternate data stream: $Path" }
    if ($full -match '\.git(\\|$)') { throw 'access inside .git is not allowed.' }
    if ($MustExist -and -not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "file not found: $Path" }
    return $full
}

function Invoke-GemmaReadFileTool {
    param([string]$Path, [int]$StartLine = 1, [int]$EndLine = 400)
    $full = Resolve-GemmaWorkspaceFile -Path $Path -MustExist
    if ($StartLine -lt 1) { $StartLine = 1 }
    if ($EndLine -lt $StartLine) { $EndLine = $StartLine }
    if (($EndLine - $StartLine) -gt 500) { $EndLine = $StartLine + 500 }

    $sb = New-Object System.Text.StringBuilder
    $lineNo = 0
    $totalLines = 0
    foreach ($line in [System.IO.File]::ReadLines($full, [System.Text.Encoding]::UTF8)) {
        $totalLines++
        $lineNo++
        if ($lineNo -lt $StartLine) { continue }
        if ($lineNo -gt $EndLine) { continue }
        [void]$sb.Append($lineNo).Append(': ').AppendLine($line)
        if ($sb.Length -gt 20000) {
            [void]$sb.AppendLine("[Truncated at 20 KB; pass higher start_line to continue.]")
            break
        }
    }
    return @{ path = $Path; start_line = $StartLine; end_line = [Math]::Min($EndLine, $totalLines); total_lines = $totalLines; content = $sb.ToString() }
}
```
- **Accept**: Editing an existing file takes 2 rounds (`read_file` → `edit_file`) with 1 approval prompt instead of 2–3 PowerShell rounds and multiple prompts.

---

### Job 6 — Turn Efficiency: Compact System Prompt, Output Trimming, `run_powershell` Timeout, Status Bar & Approval De-dup
- **Files/lines**: `61–64`, `1621–1635`, `1769–1790`, `4358–4363`, `4552–4575`
- **Do**:
  1. Compact `$MIRA_DEFAULT_SYSTEM_PROMPT` (`61–64`): inline 1-line rules for `read_file`/`edit_file`/`write_file`/`search_text`, `file-management`, `system-inspection`, and `quick-web-tools` so the model skips unnecessary `get_skill` calls; keep `get_skill` for `desktop-gui`, `windows-settings`, `clipboard`, and user skills.
  2. Trim trailing spaces and excess blank lines from `Invoke-GemmaPowerShellTool` output (`1783`):
     ```powershell
     $output = Invoke-Expression $Command *>&1 | Out-String -Width $MIRA_POWERSHELL_OUTPUT_WIDTH
     $output = [regex]::Replace($output, '[ \t]+(?=\r?\n)', '')
     $output = [regex]::Replace($output, '(\r?\n){3,}', "`r`n`r`n")
     ```
  3. Add optional `timeout_sec` (default `120`, max `600`) to `run_powershell` by running the command in a background PowerShell runspace with `BeginInvoke` + wait/stop (sharing the session working directory via `Set-Location -LiteralPath (Get-Location).Path`).
  4. Remove duplicate command/path printing in `Invoke-GemmaPowerShellTool` (`1769–1771`) and `edit_file` (`4416–4418`) when `$script:ExecutionPermission -eq 'ask'` (let `Test-GemmaToolApproval` print it once cleanly, with full command preview when verbose).
  5. Update the status bar (`4552–4575`) to display current context fill using `$script:LastPromptTokens` + `Get-GemmaContextWindow`:
     ```powershell
     $ctxWin = Get-GemmaContextWindow
     $ctxK = [math]::Round($script:LastPromptTokens / 1000.0, 0)
     $winK = [math]::Round($ctxWin / 1000.0, 0)
     $rightStatus = "ctx ${ctxK}k/${winK}k  " + $uiGlyphs.Up + ' ' + $turnPromptTokens + '  ' + $uiGlyphs.Down + ' ' + $turnCompletionTokens
     ```
- **Accept**: Simple file/system tasks complete in 1 fewer LLM turn; table output token usage drops 20–50%; hung commands return a clean timeout error; status bar shows context fill.

---

### Job 7 — Fix `.exportsession` / `.loadsession` Consistency
- **Files/lines**: `3753–3786`
- **Do**:
  1. Change `.loadsession` line `3766` to `($trimmedInput -ieq '.loadsession' -or $trimmedInput.StartsWith('.loadsession ', [StringComparison]::OrdinalIgnoreCase))`.
  2. In `.exportsession`, trim quotes, call `Expand-GemmaUserPath`, use case-insensitive `.EndsWith('.json', [StringComparison]::OrdinalIgnoreCase)`, and write via `[System.IO.File]::WriteAllText` (UTF-8) so paths with `[` `]` work.
- **Accept**: `.exportsession "~/my [1]"`, `.loadsession "~/my [1].json"`, and `.loadsessionfoo` (rejected as normal chat, not a broken load) all behave properly.

---

### Job 8 — Fast Completion Providers (Cache + Quotes + Empty Args + `@path` + `.diff` + `.context`)
- **Files/lines**: `2760–2875`
- **Do**:
  1. Add `$script:GemCommandCache` (lazily populated once, sorted once, filtered with `StartsWith`).
  2. Add `$script:GemSkillListCache` (TTL 30 s so newly added `~/.gemma/skills/*.md` files appear without restarting).
  3. Add `$script:GemCommandMeta` hashtable mapping every command in `$script:GemCommands` to a short description (used in the popup menu).
  4. Fix quote-stripping in `Get-GemFiles` and `Get-GemDirectories` (`Trim('"').Trim("'")`), handle empty input in `Get-GemFiles` (list cwd), and add `-ExtensionFilter` (used for `.json` on `.loadsession`/`.exportsession`).
  5. Upgrade `Get-GemmaModelCompletions` to return **both** provider prefixes (`antigravity:`, `gemini:`, `nvidia:`) **and** cached model IDs from `$script:Provider` (substring-matched if no prefix match).
  6. Add `Get-GemmaContextCompletions` (`.context auto|default|reset`), `.diff` arg 1 & 2 path completions, and `Get-GemmaAtMentionCompletions` (fast workspace-relative file/dir list skipping `.git`, `node_modules`, `bin`, `obj`, capped at 80 items).
- **Code**:
```powershell
$script:GemCommandCache = $null
$script:GemSkillCache = @{ Items = @(); BuiltAt = [DateTime]::MinValue }

$script:GemCommandMeta = [ordered]@{
    '.q'             = 'Quit CLI'
    '.new'           = 'Reset session & clear screen'
    '.clear'         = 'Alias for .new'
    '.dir'           = 'Show or change directory (- for prev)'
    '.diff'          = 'Compare two files'
    '.file'          = 'Attach binary/media file'
    '.text'          = 'Attach UTF-8 text/code file'
    '.save'          = 'Save fenced code blocks from last reply'
    '.exportsession' = 'Save conversation to JSON'
    '.loadsession'   = 'Load conversation from JSON'
    '.shot'          = 'Attach clipboard screenshot'
    '.model'         = 'Switch [provider:]model'
    '.effort'        = 'Set reasoning effort'
    '.context'       = 'Show/override compaction budget'
    '.verbose'       = 'Toggle thought ticker'
    '.sse'           = 'Toggle SSE streaming'
    '.auth'          = 'Antigravity OAuth login/status/logout'
    '.grounding'     = 'Toggle Google Search grounding'
    '.ask'           = 'Confirm tool calls (default)'
    '.autopilot'     = 'Auto-approve tool calls'
    '.skills'        = 'List built-in and user skills'
    '.skill'         = 'Print a named skill playbook'
}

function Get-GemCommands([string]$p) {
    if ($null -eq $script:GemCommandCache) {
        $script:GemCommandCache = @(
            Get-Command -CommandType Cmdlet,Function,Alias,Filter,ExternalScript,Application -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty Name |
                Sort-Object -Unique
        )
    }
    if ([string]::IsNullOrEmpty($p)) { return @($script:GemCommandCache | Select-Object -First 80) }
    $prefix = New-Object System.Collections.Generic.List[string]
    foreach ($name in $script:GemCommandCache) {
        if ($name.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)) {
            [void]$prefix.Add($name)
            if ($prefix.Count -ge 80) { break }
        }
    }
    return @($prefix.ToArray())
}

function Get-GemmaModelCompletions([string]$typed) {
    $out = New-Object System.Collections.Generic.List[object]
    if ($typed -notmatch ':') {
        foreach ($prov in @('antigravity','gemini','nvidia')) {
            $item = $prov + ':'
            if ($item.StartsWith($typed, [StringComparison]::OrdinalIgnoreCase)) {
                [void]$out.Add([pscustomobject]@{ Text = $item; Display = $item; Desc = 'provider'; Kind = 'prov'; IsDir = $false })
            }
        }
        $curCache = if ($script:GemmaModelCache.ContainsKey($script:Provider)) { @($script:GemmaModelCache[$script:Provider]) } else { @() }
        foreach ($m in $curCache) {
            if ($m.StartsWith($typed, [StringComparison]::OrdinalIgnoreCase) -or ($typed.Length -ge 2 -and $m.IndexOf($typed, [StringComparison]::OrdinalIgnoreCase) -ge 0)) {
                [void]$out.Add([pscustomobject]@{ Text = $m; Display = $m; Desc = $script:Provider; Kind = 'model'; IsDir = $false })
            }
        }
        return @($out.ToArray())
    }
    $colon = $typed.IndexOf(':')
    $prov = $typed.Substring(0, $colon).ToLowerInvariant()
    $partial = $typed.Substring($colon + 1)
    $cache = if ($script:GemmaModelCache.ContainsKey($prov)) { @($script:GemmaModelCache[$prov]) } else { @() }
    foreach ($m in $cache) {
        if ($m.StartsWith($partial, [StringComparison]::OrdinalIgnoreCase) -or ($partial.Length -ge 2 -and $m.IndexOf($partial, [StringComparison]::OrdinalIgnoreCase) -ge 0)) {
            $full = $prov + ':' + $m
            [void]$out.Add([pscustomobject]@{ Text = $full; Display = $m; Desc = $prov; Kind = 'model'; IsDir = $false })
        }
    }
    return @($out.ToArray())
}

function Get-GemPathItems {
    param([string]$Typed, [switch]$DirsOnly, [string]$ExtFilter = '')
    $clean = $Typed.Trim().Trim('"').Trim("'")
    $expanded = Expand-GemmaUserPath $clean
    $dir = ''; $leaf = ''; $displayPrefix = ''
    if ([string]::IsNullOrWhiteSpace($expanded)) {
        $dir = (Get-Location).Path
    } elseif ($expanded.EndsWith('\') -or $expanded.EndsWith('/')) {
        $dir = $expanded
        $displayPrefix = $clean
    } else {
        try {
            $dir = [IO.Path]::GetDirectoryName($expanded)
            $leaf = [IO.Path]::GetFileName($expanded)
            $rawDir = [IO.Path]::GetDirectoryName($clean)
            if (-not [string]::IsNullOrEmpty($rawDir)) {
                $displayPrefix = if ($rawDir.EndsWith('\') -or $rawDir.EndsWith('/')) { $rawDir } else { $rawDir + '\' }
            }
        } catch { return @() }
        if ([string]::IsNullOrEmpty($dir)) { $dir = (Get-Location).Path }
    }
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return @() }

    $items = New-Object System.Collections.Generic.List[object]
    $entries = Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue |
        Where-Object {
            (-not $DirsOnly -or $_.PSIsContainer) -and
            ($_.Name.StartsWith($leaf, [StringComparison]::OrdinalIgnoreCase)) -and
            ($_.PSIsContainer -or -not $ExtFilter -or $_.Extension -ieq $ExtFilter)
        } |
        Sort-Object @{ Expression = { -not $_.PSIsContainer } }, Name

    foreach ($e in @($entries | Select-Object -First 80)) {
        $rel = $displayPrefix + $e.Name + $(if ($e.PSIsContainer) { '\' } else { '' })
        $ins = if ($rel.Contains(' ') -or $Typed.StartsWith('"')) { '"' + $rel + '"' } else { $rel }
        [void]$items.Add([pscustomobject]@{
            Text    = $ins
            Display = $e.Name + $(if ($e.PSIsContainer) { '\' } else { '' })
            Desc    = $(if ($e.PSIsContainer) { 'dir' } else { "$([math]::Round($e.Length / 1KB, 1)) KB" })
            Kind    = $(if ($e.PSIsContainer) { 'dir' } else { 'file' })
            IsDir   = [bool]$e.PSIsContainer
        })
    }
    return @($items.ToArray())
}
```
- **Accept**: Second `Tab` on quoted paths works; `.file `, `.loadsession `, `.diff "a" `, `@src/`, and `.model flash` all return clean typed candidate objects in <10 ms after cache warm.

---

### Job 9 — Interactive TUI Completion Menu + Dirty-Row Diffing + `StringBuilder` Paste in `Read-GemLineConsole`
- **Files/lines**: `2980–3522`
- **Do**:
  1. Add a structured completion-resolver function `Get-GemmaCompletionsAtCursor -Text $b -CursorPos $c` returning `@{ ReplaceStart; ReplaceEnd; Items; KeepOpenOnDir; Query }` (works **mid-line**, not only when `$c -eq $b.Length`!).
  2. Add completion-menu state to `$edState`:
     ```powershell
     menuOpen     = $false
     menuItems    = @()
     menuIndex    = 0
     menuScroll   = 0
     menuStart    = 0
     menuEnd      = 0
     menuQuery    = ''
     lastRows     = @()   # per-row string cache for dirty-row diffing
     lastSelRow   = -1
     cachedCwd    = (Get-Location).Path
     ```
  3. Add longest-common-prefix helper `Get-GemmaCommonPrefix`. On first `Tab`:
     - If 1 match → insert immediately.
     - If >1 match and LCP is longer than typed token → extend token to LCP and open the menu.
     - Else → open menu (or cycle `menuIndex` forward on subsequent `Tab`; `Shift+Tab` backward).
  4. Handle menu keys **before** normal editor keys:
     - `DownArrow` / `Tab`: advance `menuIndex` (wrap around), update `menuScroll`.
     - `UpArrow` / `Shift+Tab`: retreat `menuIndex` (wrap around), update `menuScroll`.
     - `Enter`: accept selected item (`$b = $b.Substring(0,$menuStart) + $item.Text + $b.Substring($menuEnd)`). If `$item.IsDir`, strip trailing quote only if continuing inside dir, refresh menu immediately; otherwise close menu.
     - `Escape`: close menu without editing `$b`.
     - Printable char / `Backspace`: update `$b`/`$c`, then re-run `Get-GemmaCompletionsAtCursor` to live-filter; close if 0 matches.
  5. Render up to `MaxMenuRows = 7` rows below the status bar using **only** `ForegroundColor` / `BackgroundColor` (Win7 safe):
     - Normal row: `DarkGray` / default bg.
     - Selected row: `Black` on `Cyan` (`> item        desc`).
     - Footer row: `DarkGray` (` 1-7/24  Tab/Up/Down select  Enter accept  Esc close`).
  6. Use `$edState.lastRows` in `RedrawEditor` to write only rows whose text or highlight state changed.
  7. Replace `Insert` inside `while ([Console]::KeyAvailable)` (`3260–3270`, `3500–3512`) with a `System.Text.StringBuilder` so multi-KB pastes are O(N).
- **Code** (core LCP + menu render + acceptance):
```powershell
function Get-GemmaCommonPrefix([string[]]$Strings) {
    if ($null -eq $Strings -or $Strings.Count -eq 0) { return '' }
    $prefix = [string]$Strings[0]
    for ($i = 1; $i -lt $Strings.Count; $i++) {
        $s = [string]$Strings[$i]
        $max = [Math]::Min($prefix.Length, $s.Length)
        $j = 0
        while ($j -lt $max -and [char]::ToLowerInvariant($prefix[$j]) -eq [char]::ToLowerInvariant($s[$j])) { $j++ }
        $prefix = $prefix.Substring(0, $j)
        if ($prefix.Length -eq 0) { break }
    }
    return $prefix
}

function Get-GemmaCompletionsAtCursor {
    param([string]$Text, [int]$CursorPos)
    $left = $Text.Substring(0, [Math]::Min($CursorPos, $Text.Length))

    # 1. Inline @path mention anywhere before cursor
    if ($left -match '(?:^|\s)@([^\s]*)$') {
        $tok = $matches[1]
        $start = $CursorPos - $tok.Length
        $items = @(Get-GemPathItems -Typed $tok)
        $mapped = @($items | ForEach-Object {
            [pscustomobject]@{ Text = $_.Text; Display = $_.Display; Desc = $_.Desc; Kind = $_.Kind; IsDir = $_.IsDir }
        })
        return @{ ReplaceStart = $start; ReplaceEnd = $CursorPos; Items = $mapped; Query = $tok }
    }

    # 2. Only match command-line completions on single-line/line-0 prefixes
    if ($left -match '^!(.*)$') {
        $tok = $matches[1]
        $items = @(Get-GemCommands $tok | ForEach-Object {
            [pscustomobject]@{ Text = $_; Display = $_; Desc = 'cmd'; Kind = 'cmd'; IsDir = $false }
        })
        return @{ ReplaceStart = 1; ReplaceEnd = $CursorPos; Items = $items; Query = $tok }
    }
    if ($left -match '^\.[^\s]*$') {
        $items = @($script:GemCommands | Where-Object { $_.StartsWith($left, [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object {
            $d = if ($script:GemCommandMeta.ContainsKey($_)) { [string]$script:GemCommandMeta[$_] } else { '' }
            [pscustomobject]@{ Text = $_; Display = $_; Desc = $d; Kind = 'dot'; IsDir = $false }
        })
        return @{ ReplaceStart = 0; ReplaceEnd = $CursorPos; Items = $items; Query = $left }
    }
    if ($left -match '^\.model\s+(\S*)$') {
        $tok = $matches[1]
        return @{ ReplaceStart = $CursorPos - $tok.Length; ReplaceEnd = $CursorPos; Items = @(Get-GemmaModelCompletions $tok); Query = $tok }
    }
    if ($left -match '^\.skill\s+(\S*)$') {
        $tok = $matches[1]
        $items = @(Get-GemmaSkillCompletions $tok | ForEach-Object {
            [pscustomobject]@{ Text = $_; Display = $_; Desc = 'skill'; Kind = 'skill'; IsDir = $false }
        })
        return @{ ReplaceStart = $CursorPos - $tok.Length; ReplaceEnd = $CursorPos; Items = $items; Query = $tok }
    }
    if ($left -match '^\.(grounding|auth|effort|verbose|sse|context)\s+(\S*)$') {
        $cmd = $matches[1].ToLowerInvariant()
        $tok = $matches[2]
        $opts = switch ($cmd) {
            'grounding' { @('on','off','status') }
            'auth'      { @('login','status','logout') }
            'effort'    { @('off','low','medium','high','xhigh','max') }
            'verbose'   { @('on','off') }
            'sse'       { @('on','off','status') }
            'context'   { @('auto','default','reset') }
        }
        $items = @($opts | Where-Object { $_.StartsWith($tok, [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object {
            [pscustomobject]@{ Text = $_; Display = $_; Desc = ".$cmd option"; Kind = 'opt'; IsDir = $false }
        })
        return @{ ReplaceStart = $CursorPos - $tok.Length; ReplaceEnd = $CursorPos; Items = $items; Query = $tok }
    }
    if ($left -match '^(\.dir\s+)(.*)$') {
        $tok = $matches[2]
        return @{ ReplaceStart = $matches[1].Length; ReplaceEnd = $CursorPos; Items = @(Get-GemPathItems -Typed $tok -DirsOnly); Query = $tok }
    }
    if ($left -match '^(\.(?:exportsession|loadsession)\s+)(.*)$') {
        $tok = $matches[2]
        return @{ ReplaceStart = $matches[1].Length; ReplaceEnd = $CursorPos; Items = @(Get-GemPathItems -Typed $tok -ExtFilter '.json'); Query = $tok }
    }
    if ($left -match '^(\.(?:file|text)\s+)(.*)$') {
        $tok = $matches[2]
        return @{ ReplaceStart = $matches[1].Length; ReplaceEnd = $CursorPos; Items = @(Get-GemPathItems -Typed $tok); Query = $tok }
    }
    # .diff arg1 or arg2 (supports quoted paths)
    if ($left -match '^(\.diff\s+(?:"[^"]*"\s+|''[^'']*''\s+|\S+\s+))(.*)$') {
        $tok = $matches[2]
        return @{ ReplaceStart = $matches[1].Length; ReplaceEnd = $CursorPos; Items = @(Get-GemPathItems -Typed $tok); Query = $tok }
    }
    if ($left -match '^(\.diff\s+)([^\s"]*|"[^"]*)$') {
        $tok = $matches[2]
        return @{ ReplaceStart = $matches[1].Length; ReplaceEnd = $CursorPos; Items = @(Get-GemPathItems -Typed $tok); Query = $tok }
    }
    return $null
}

# Win7-safe menu row renderer (call inside RedrawEditor)
function Write-GemmaMenuRow {
    param([int]$Row, [int]$Usable, [object]$Item, [bool]$Selected)
    [Console]::SetCursorPosition(0, $Row)
    $labelW = [Math]::Min(36, [Math]::Max(12, [int]($Usable * 0.45)))
    $disp = [string]$Item.Display
    if ($disp.Length -gt $labelW) { $disp = $disp.Substring(0, $labelW - 3) + '...' }
    $desc = [string]$Item.Desc
    $descMax = [Math]::Max(0, $Usable - 3 - $labelW - 2)
    if ($desc.Length -gt $descMax) { $desc = if ($descMax -gt 3) { $desc.Substring(0, $descMax - 3) + '...' } else { '' } }
    $line = $(if ($Selected) { ' > ' } else { '   ' }) + $disp.PadRight($labelW) + '  ' + $desc
    if ($line.Length -lt $Usable) { $line = $line.PadRight($Usable) }
    elseif ($line.Length -gt $Usable) { $line = $line.Substring(0, $Usable) }

    if ($Selected) {
        [Console]::BackgroundColor = 'Cyan'
        [Console]::ForegroundColor = 'Black'
        [Console]::Write($line)
        [Console]::ResetColor()
    } else {
        [Console]::ForegroundColor = $(if ($Item.IsDir) { 'Yellow' } else { 'Gray' })
        [Console]::Write($line)
        [Console]::ResetColor()
    }
}
```
- **Accept**: In Win7 `cmd.exe` and Windows Terminal, typing `.` + `Tab`, `@` + `Tab`, `.model ` + `Tab`, or `.diff ` + `Tab` opens a smooth, scrollable, live-filtering highlight menu with zero flicker, working mid-line, and handling `Enter`/`Esc`/`Tab`/`Shift+Tab`/`Up`/`Down` cleanly.

---

### Job 10 — Expand `@path` Inline Mentions on Submit
- **Files/lines**: `3952–3957` (standard chat input block)
- **Do**: Before adding `$rawInput` to `$userParts`, scan for `@path` tokens (e.g. `@"src/my file.ps1"` or `@file.txt`) that exist inside the workspace via `Resolve-GemmaWorkspaceFile -MustExist`, attach their UTF-8 contents in a structured `[File: <path>]` block (respecting a cap, e.g. 64 KB total), and commit only the clean stub (`$rawInput`) to `$Contents` so long-term history stays compact.
- **Accept**: Typing `explain @script.ps1 and compare with @old.ps1` works in **1 turn** without `.file`/`.text` or any tool calls.

---

### Job 11 — Parallel Execution for Independent Read-Only Tool Calls
- **Files/lines**: `4400–4500`
- **Do**: When `$functionCalls.Count -gt 1`, partition calls into read-only parallelizable (`web_search`, `quick_web`, `read_file`, `search_text`) vs sequential (`run_powershell`, `edit_file`, `write_file`, `screenshot`, `get_skill`, `get_tool_output`, `get_current_datetime`). Execute the read-only batch concurrently (preserving result order matching `$functionCalls`) via a runspace pool sized `[Math]::Min($batch.Count, 4)`.
- **Accept**: A turn requesting 3 `web_search` or 4 `read_file` calls executes in ~1× wall time instead of 3–4×.

---

### Job 12 — Verification Pass
- Run PowerShell 5.1 syntax check:
  ```powershell
  $errs = $null; $toks = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$toks, [ref]$errs)
  $errs
  ```
- Smoke-test:
  1. Startup loads model cache + context windows with no errors.
  2. `Tab` popup for `.`, `!`, `.model `, `.model antigravity:`, `.dir "C:\Program Fi` (press `Tab` twice!), `.file `, `.diff a b`, `.loadsession `, `.context `, and mid-line `@`.
  3. Large 50 KB paste into editor finishes instantaneously.
  4. `Ctrl+C` during TTFT (before first SSE byte) cancels within 50 ms.
  5. `read_file` → `edit_file` completes in 2 rounds with 1 approval prompt.
  6. `run_powershell "Start-Sleep 5"` with 2 s timeout returns a clean timeout error.
  7. Status bar displays `ctx Xk/Yk  ↑ A  ↓ B`.

---

### Suggested Execution Order
1. **Quick Wins (low risk, immediate payoff)**: `J1` → `J2` → `J7` → `J6`
2. **Speed & Cancellation**: `J3` → `J4`
3. **Agent Efficiency**: `J5` → `J10` → `J11`
4. **Interactive TUI Completion Menu**: `J8` → `J9` → `J12`
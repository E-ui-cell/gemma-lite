### 1. Code Review

Overall, this is an ambitious, remarkably capable single-file PowerShell 5.1 agentic CLI (`4,630` lines) with strong engineering instincts in key places:
- **Good foundations**: Turn isolation (`$turnContents` vs. `$Contents` only storing clean stubs/answers), atomic OAuth token file replacement (`File.Replace`), Win7/cmd.exe-aware static bottom TUI editor (`Read-GemLineConsole`), thought-signature preservation for Gemini 3 function calling, `Invoke-GemmaEditFileTool` workspace confinement + LF/CRLF preservation, and tool-output offloading (`Save-GemmaToolOutput`).
- **Main architectural pain points**:
  1. **Duplicated plumbing**: HTTP/SSE setup, Ctrl+C handling, context-recovery retries, model-catalog field extraction, and grounding displays are copy-pasted across blocks instead of shared helpers.
  2. **Monolithic main loop**: Lines `3609–4630` (`~1,020` lines) mix command parsing, file/diff/clipboard I/O, tool schema creation, streaming, blocking runspace management, and UI rendering.
  3. **PowerShell 5.1 / Win7 traps**: Several spots leak PS 5.1 encoding quirks (ISO-8859-1 default POST body), UTF-16 file encoding assumptions, Win8+ cmdlets inside Win7 helpers, and `ConvertFrom-Json` / `Invoke-Expression` scoping pitfalls.

---

### 2. Bugs Found

#### Critical Bugs
1. **`screenshot` tool sends the full base64 image TWICE (once as giant raw text inside `functionResponse`, once as `inline_data`)**
   - **Where**: `Invoke-GemmaScreenshotTool` (`L2222`) + main tool loop (`L4487–L4500`).
   - **Cause**: `Invoke-GemmaScreenshotTool` returns `@{ image = @{ mime_type = ...; data = $base64 }; ... }`. Line `4487` assigns `$toolResponseValue = $toolResult` **without stripping `.image`**, so `functionResponse.response.image.data` serializes the entire base64 PNG as raw JSON text tokens (hundreds of thousands of tokens!), AND `L4499` attaches it a second time as `inline_data`. Meanwhile `ConvertTo-GemmaRequestContents` (`L2245`) and `ConvertTo-GemmaBoundedToolOutputs` (`L2342`) never strip/truncate `.image` inside `functionResponse`.
   - **Fix**: For `screenshot`, pass only metadata (`width`, `height`, `bytes`, `captured = $true` or `error`) into `$toolResponseValue` while keeping the image exclusively in `inline_data`.

2. **Non-SSE JSON array stream parser corrupts all JSON containing `[` or `]` (`Invoke-GemmaGeminiStream`)**
   - **Where**: `L1406–L1410`.
   - **Cause**: `if ($ch -eq '[' -or $ch -eq ']') { continue }` runs **before** checking `if ($depth -eq 0)`. When `$depth -gt 0` (inside a JSON object), it strips every `[` and `]` from `"candidates": [...]`, `"parts": [...]`, and even model text like `arr[0]`, silently breaking `ConvertFrom-Json` on every chunk.
   - **Fix**: Only skip `[`, `]`, and `,` when `$depth -eq 0` (`!$inString`).

3. **`Build-GeminiPayload` sends invalid `thinkingLevel = 'NONE'` for Gemini 3.x / 3.5 Flash-Lite**
   - **Where**: `L2410–L2418`.
   - **Cause**: When `$script:Effort -eq 'off'`, `$level` is set to `'NONE'`. Gemini 3 / 3.5 Flash-Lite only accept `MINIMAL`, `LOW`, `MEDIUM`, `HIGH` (`XHIGH` on some models; Pro models only `LOW`/`MEDIUM`/`HIGH` or `LOW`/`HIGH`) — `'NONE'` causes HTTP 400 `INVALID_ARGUMENT`. Also `includeThoughts = $true` is sent even when `off`, and Gemini 4 models (`gemini-4-*`) aren't matched by `gemini[-.]?3`.
   - **Fix**: Map `'off'` -> `'MINIMAL'` (Flash/Flash-Lite) or `'LOW'` (Pro, which cannot disable thinking), set `includeThoughts = ($script:Effort -ne 'off')`, and only send `thinkingLevel = 'XHIGH'` on models that support it (falling back to `'HIGH'` otherwise).

4. **`Invoke-AntigravityPost` sends POST body as string without UTF-8 encoding in PS 5.1**
   - **Where**: `L980–L981`.
   - **Cause**: `ContentType = 'application/json'` + string `Body = ($Body | ConvertTo-Json -Depth 30)`. In Windows PowerShell 5.1, string `-Body` without `; charset=utf-8` / byte array defaults to ISO-8859-1, turning any non-ASCII text in `web_search` queries into `?`.
   - **Fix**: Set `ContentType = 'application/json; charset=utf-8'` and `Body = [System.Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 30))` (matching `L4116`/`L4204`).

5. **`ConvertTo-GemmaRequestContents` can drop ALL images (even the newest screenshot)**
   - **Where**: `L2268–L2278`.
   - **Cause**: When `$total -gt $trigger` (`8 MB`) and a single large image (e.g., 4K screenshot > `6 MB` base64) exceeds `$target` (`6 MB`), the `while ($kept -gt $target ...)` loop has `if ($cut -gt $i) { break }`, which allows `$cut` to advance to `$i + 1` and drop the current image `i` itself—resulting in **zero images** sent to the model.
   - **Fix**: Change guard to `if ($cut -ge $i) { break }` so the newest image in the current step is always retained.

#### High-Severity Bugs
6. **`Sync-GemmaAfterHistoryTrim` can wipe out the active turn's user prompt and leave an orphaned `functionResponse`**
   - **Where**: `L2582–L2605`, `L4054–L4060`.
   - **Cause**: If `Invoke-GemmaHistoryTrim` trims into the active tool loop, `Sync-GemmaAfterHistoryTrim` strips leading `model` / `functionResponse` turns with `while ($History.Count -gt 1)`. If only 1 turn remains (`user` containing `functionResponse`), the loop stops, `Repair-GemmaMessages` discards the orphaned `functionResponse`, and the active user prompt is completely gone.
   - **Fix**: Never drop below `$CurrentTurnStart` (preserve the active turn's initial `user` prompt), or trim completed prior turns first (`0 .. $CurrentTurnStart - 1`) before touching active tool rounds.

7. **`Invoke-GemmaPowerShellTool` runs `Invoke-Expression $Command` directly in tool function scope**
   - **Where**: `L1783`.
   - **Cause**: Model-generated PowerShell runs in `Invoke-GemmaPowerShellTool`'s local scope. If the command defines variables like `$output`, `$offloaded`, `$previousApprovedToolState`, or uses top-level `return` / `break`, it overwrites tool locals, corrupts `finally` state (`$script:InApprovedPowerShellTool`), exits `while ($toolLoop)`, or returns a raw string instead of a hashtable.
   - **Fix**: Execute inside a child scriptblock `& ([scriptblock]::Create($Command)) *>&1` (keeping session-level `Set-Location` working and keeping script functions like `Invoke-GemmaDirectCommand` visible, while isolating locals and catching `return`). Also wrap `L4450` and `L4465` in `try/catch` so an empty-command tool call returns `@{ error = ... }` to the model instead of aborting the whole turn.

8. **Buffered `Enter` auto-approves `run_powershell` / `edit_file` in `Read-GemmaApprovalKey`**
   - **Where**: `L1581–L1588`.
   - **Cause**: If the user presses `Enter` (or types anything) while waiting for the API, that key remains in the console input buffer and is immediately consumed by `[Console]::ReadKey($true)` as `'a'` (`allow once`), silently executing the tool without confirmation.
   - **Fix**: Drain `[Console]::KeyAvailable` (`while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }`) right before displaying the approval prompt (and in `Confirm-GemmaDirectAction`).

9. **`CommandMode` (`-e`) and `OneShot` (`-p`) output & exit bugs**
   - **Where**: `L37`, `L205`, `L3611`, `L3629–L3952`, `L4249`.
   - **Cause**:
     1. `L37` prints the `[gemma-lite build ...]` banner even in `-e` (`CommandMode`), polluting captured command output.
     2. `L4249` prints `.  0.2s` spinner frames via `Write-Host` during `-e` (since `-e` disables streaming and uses the blocking path); when stdout is redirected/captured in `cmd.exe` or PowerShell, `Write-Host` pollutes stdout.
     3. In `-p` (`OneShot`), if `$Prompt` is a slash command that hits `continue` (e.g., `/dir`, `/file missing`), `$Prompt` is nulled on `L3611` while `$script:OneShotCompleted` stays `$false`, dropping the user into the interactive TUI instead of exiting!
   - **Fix**: Suppress banner and spinner when `$script:CommandMode` or `[Console]::IsOutputRedirected` is true; in `OneShot`, set `$script:OneShotCompleted = $true` immediately after reading `$Prompt` on `L3611`.

10. **`.exportsession` crashes on rooted or `~/` paths**
    - **Where**: `L3763`.
    - **Cause**: `(Resolve-Path -LiteralPath .).Path + '\' + $fileName` blindly prepends CWD even when `$fileName` is already rooted (e.g. `C:\temp\s.json` or `~/s.json`), throwing `NotSupportedException`.
    - **Fix**: Use `[System.IO.Path]::Combine((Get-Location).Path, $fileName)` (and ensure parent directory exists).

11. **`screenshot` tool bypasses `Test-GemmaToolApproval` in `.ask` mode**
    - **Where**: `L4471–L4478`.
    - **Cause**: Even in `.ask` mode, the model can silently capture the user's screen and upload it to the cloud API without asking (violating the `desktop-gui` skill's own policy at `L1850`).
    - **Fix**: Gate `screenshot` behind `Test-GemmaToolApproval` (or add a dedicated flag if intentional).

#### Medium-Severity Bugs
12. **`Invoke-GeminiModelSwitcher` sets invalid/ambiguous model names** (`L295–L308`): When `Resolve-GemmaModelShorthand` returns `$null` (including on ambiguous matches after printing `[Shorthand '...' is ambiguous]`), `L298` and `L307` still assign `$script:MODEL` to the unresolved string. Also `L269` (`$q -like "*$_*"`) can false-match short model IDs.
13. **`Invoke-GemmaEditFileTool` corrupts UTF-16 files & leaves orphan `.tmp-edit` files** (`L2163–L2197`): Unconditionally decodes bytes as UTF-8 (`UTF8.GetString`), breaking UTF-16 LE/BE files (the default output encoding of PS 5.1 `>` / `Out-File`). Also doesn't clean up `$tmp` (`$full.tmp-edit`) on move failure.
14. **Mid-stream SSE disconnect causes duplicate response** (`L4162–L4172`): If a stream fails *after* tokens were already printed live to the console, `Test-GemmaSseFallbackEligible` falls back to a blocking request and prints a second full response. Only fall back if **0** tokens/tool calls were received.
15. **`Get-AntigravityAccessToken` drops `email` and fails if JSON lacks properties** (`L947–L951`): Re-saving `@{ auth_method = 'consumer'; token = $token }` drops `$data.email` (causing `.auth status` at `L1140` to always show `(account email not recorded)`), and mutating properties directly on `ConvertFrom-Json` `PSCustomObject` throws if a property wasn't originally present.
16. **NVIDIA SSE stream ignores `.verbose off`** (`L676`): `Invoke-GemmaSseStream` calls `Show-GemmaThoughtTicker` without checking `$script:VerboseOutput` (unlike `L1331`). Also `ConvertTo-GemmaNvidiaPayload` sends `reasoning_effort` unconditionally (`L493`), which triggers HTTP 400 on non-reasoning NIM models.
17. **Tab completion bugs in `Read-GemLineConsole`**:
    - `Get-GemFiles` (`L2779`) returns `@()` if `$p` is empty, so `/file <Tab>` beeps instead of listing CWD files (unlike `Get-GemDirectories`). Also `[IO.Path]::GetDirectoryName("C:\")` returns `$null`, misrouting `C:\` to CWD.
    - `L3484–L3485` appends `\` **after** the closing quote (`"Folder"\` instead of `"Folder\"`), breaking nested completion; also fails to auto-quote paths with spaces.
    - `.diff` (`L3888`) has no Tab completion at all.
    - Paste handler (`L3265`, `L3508`) silently drops `\t` characters because `[Char]::IsControl([char]9)` is `$true`.
18. **`Get-GemmaEditorStatusLine` home prefix bug** (`L2912`): `StartsWith($homeDir)` without checking directory separator turns `C:\Users\Alice` into `~ice` if profile is `C:\Users\Al`.
19. **`Save-GeminiCodeBlocks` overwrites files, uses UTF-8 BOM, and misses `c++`/`c#` tags** (`L3548–L3571`): `Set-Content -Encoding UTF8` writes a BOM; `[a-zA-Z0-9_-]*` misses `c++`/`c#`; `L3740` only reads `$lastModelTurn.parts[0].text` instead of joining text parts; overwrites `gemcode_N.*` silently.
20. **`Invoke-GemmaDirectCommand` Win7/runtime bugs**:
    - `network-check` (`L2044–L2045`) uses `Get-DnsClientServerAddress` and `Test-NetConnection` (Win8+/Server 2012+ only — absent on Win7).
    - `app-launch` (`L2041`) crashes on `$p.Id` when `Start-Process -PassThru` returns `$null` (common for apps delegating to an existing instance).
    - `window-activate` / `ui-tree` / `ui-action` (`L2025`, `L2058`, `L2080`) check `.StartsWith('0x')` case-sensitively after a case-insensitive regex, failing on `0X...`.
    - `GemmaNativeWindows.Activate` (`L1983`) calls `ShowWindow(h, 9)` unconditionally, un-maximizing maximized windows instead of checking `IsIconic(h)` first.

#### Low-Severity / Cleanup Bugs
21. **PowerShell tool truncation gap** (`L1784–L1789`): Outputs between `20,000` chars and `200,000` bytes are truncated permanently instead of offloaded to tool memory.
22. **Tool memory cleanup on disk** (`L2457–L2461`) never sweeps stale `tm_*.txt` files from prior sessions; `Get-GemmaToolOutput` (`L2488`) throws if `$Length <= 0`.
23. **`ConvertTo-GemmaBoundedToolOutputs` (`L2341–L2342`)** skips `pscustomobject` responses and misses `'instructions'` (from `get_skill`, up to 32 KB).
24. **Stream `HttpWebRequest` leaks/hangs**:
    - `ReadLineAsync()` (`L528`) ignores `HttpWebRequest.ReadWriteTimeout` in .NET 4.x; an idle stalled TCP socket hangs until manual Ctrl+C.
    - `GetRequestStream()` / `GetResponse()` (`L596–L600`, `L1238–L1242`) run *before* `TreatControlCAsInput = $true` and have no spinner, so Ctrl+C during connect/TLS handshake kills the whole CLI.
    - `$script:_agy*` (`L1275–L1281`) are never cleared in `finally`, retaining full responses in script scope.
25. **Dead / stale variables**: `$script:RemainingCliArgs` (`L26`), `$MODEL` (`L100`), `$MIRA_CONTEXT_TOKEN_BUDGET` (`L91`), `$script:MODEL_ALIAS` (`L299`), `$script:LastPromptTokens` (`L165`, `L4360`—written, never displayed).
26. **`Invoke-GemmaQuickWeb` on Win7** (`L1924`): Win7 lacks `curl.exe`, so it falls back to `Invoke-WebRequest` with `WindowsPowerShell` `User-Agent`, causing `cht.sh` and `wttr.in` to return full HTML/ANSI instead of plain text (`-UserAgent 'curl/8.0'` fixes this).
27. **`.diff` directory check** (`L3904–L3905`): `Test-Path` lacks `-PathType Leaf` and `Get-Content` fails cleanly only on files; `Compare-Object` loses line numbers/ordering.
28. **`.file` binary fallback** (`L3873`): Unknown extensions default to `"text/plain"`, sending arbitrary binary files as `text/plain` inline data; NVIDIA NIM (`L407`) treats all `inline_data` (even PDF/audio) as `image_url`.

---

### 3. Suggested Improvements

1. **Gemini 3.5 Flash-Lite API compliance** (`Build-GeminiPayload` + config):
   - Gemini 3.5 Flash-Lite ignores `temperature`/`topP`/`topK` and **throws an error if `frequencyPenalty` or `presencePenalty` are set**, and **throws if the last turn in `contents` has `role: 'model'`**. Guard `Build-GeminiPayload` so penalties are omitted for `gemini-3.5-flash-lite` (and check `/loadsession` so a loaded history ending in `user`/`model` stays valid).
   - Add `'minimal'` to `/effort` (`minimal | low | medium | high | xhigh | max | off`, explaining `off` -> `MINIMAL` on Flash/Flash-Lite).
2. **Add `/help` (and `/cd`, `/exit`, `/quit`, `/status`)**:
   - Currently the command list only prints once at startup (and disappears after `/new` or scrolling). Adding `/help` + `/status` (showing provider, model, token window/last prompt tokens, grounding, SSE, permission mode) makes the CLI far easier to discover.
3. **DPI-aware screenshot capture & proper resource disposal**:
   - Wrap `Bitmap` / `Graphics` / `MemoryStream` in `try/finally` (`L2210–L2220` and `L3940–L3944`). Optionally call `SetProcessDPIAware()` in C# (or document scaling) so high-DPI displays don't crop screenshots.
4. **Unified contextual diff in `/diff`**:
   - Instead of `Compare-Object` (which reorders lines and hides line numbers), compute a simple LCS/context diff or include line numbers so the LLM sees exact line locations.
5. **Preserve error details on blocking HTTP failures** (`L4291–L4343`):
   - Check `$re.ErrorDetails.Message` when `GetResponseStream()` returns empty (PS 5.1 often stores the JSON error body there).
6. **Clean up `MiraInputHistory`**:
   - Skip pushing consecutive identical entries (`L3620`) and empty/whitespace entries, and normalize `\r\n` -> `\n` when recalling history.
7. **Token-file security & email capture**:
   - When `Invoke-AntigravityLogin` succeeds, optionally decode the JWT `id_token` (or call userinfo) to save `$data.email` so `/auth status` displays the signed-in account.

---

### 4. Changing Dot Commands (`.cmd`) to Classic Slash Commands (`/cmd`)

#### Command Mapping
| Old | New | Notes / Suggested Aliases |
|---|---|---|
| `.q` (and `quit`) | `/q` | Add `/quit`, `/exit`; consider dropping bare `quit` (or keep if desired) |
| `.new`, `.clear` (and `clear`) | `/new`, `/clear` | Drop bare `clear` if you want pure `/cmd`, or keep carefully |
| `.dir` | `/dir` | Optional alias `/cd` |
| `.diff` | `/diff` | Add Tab completion for both path arguments |
| `.file` | `/file` | Fix quote + directory trailing `\` Tab completion |
| `.text` | `/text` | Fix quote + directory trailing `\` Tab completion |
| `.save` (and `save`) | `/save` | Drop bare `save` so normal English `"save"` isn't intercepted |
| `.exportsession` | `/exportsession` | Fix rooted/`~/` path handling |
| `.loadsession` | `/loadsession` | — |
| `.shot` | `/shot` | — |
| `.model` | `/model` | Suggest current provider models on Tab without needing `provider:` |
| `.effort` | `/effort` | Add `minimal` to Tab completions |
| `.context` | `/context` | Add `auto`, `reset` to Tab completions |
| `.verbose` | `/verbose` | — |
| `.sse` | `/sse` | — |
| `.auth` | `/auth` | — |
| `.grounding` | `/grounding` | — |
| `.ask` | `/ask` | — |
| `.autopilot` | `/autopilot` | — |
| `.skills` | `/skills` | — |
| `.skill` | `/skill` | — |

#### Exact Locations to Update & Regex Pitfalls
- **All `.cmd` references in the file**:
  - Comments/strings: `L61`, `L64`, `L199`, `L215`, `L292`, `L912`, `L935`, `L942`, `L1008`, `L1011`, `L1146`, `L1150`, `L1211`, `L1495`, `L2104`, `L2108`, `L2123–L2125`, `L2138`, `L3413`, `L3543`, `L3603`, `L3688`, `L3719`, `L3892`, `L3980` (`run_powershell` tool description!).
  - Editor command table (`L2766`): `$script:GemCommands = @('/q','/new','/clear',...)`.
  - Tab completion (`Read-GemLineConsole`, `L3399–L3472`):
    - Use `^/[^/\s]*$` on `L3399` so Unix-style paths like `/etc/hosts` don't trigger command completion, while `/mo<Tab>` completes `/model`.
    - Update `^\.model`, `^\.skill`, `^\.(?:grounding|auth|effort|verbose|sse)`, `^(\.dir)`, `^(\.(?:file|text|exportsession|loadsession))` (plus `.StartsWith('/grounding', ...)` etc.) to `/`.
  - Main command router (`L3629–L3931`):
    - **Eliminate hardcoded `.Substring(5)` / `.Substring(6)` / `.Substring(12)` / `.Substring(14)`**! Parse with `^/([a-zA-Z]+)(?:\s+(.*))?$` and `switch ($cmdName.ToLowerInvariant())`. That guarantees any alias (`/cd`, `/quit`, etc.) and tabs/newlines after commands never slice wrong offsets, while `/unknown` cleanly falls through to normal chat.

---

### 5. Optimizations

1. **Eliminate blocking startup network delay (`L204–L206`)**:
   - Currently runs `Get-GeminiModels` synchronously before the prompt (2 sequential HTTPS calls on Antigravity; slow/blocking in `-e` and `-p`).
   - **Optimization**: Skip startup catalog fetch completely in `$script:OneShot` / `$script:CommandMode`, and in interactive mode either lazy-fetch on first `/model` / `/context` / `web_search` or cache model catalog + `inputTokenLimit` to `$env:LOCALAPPDATA\MiraToolMemory\model-catalog.json` (e.g., 24h TTL).
2. **Eliminate per-request Runspace creation (`L4192–L4235`) & repeated `Get-Command` (`L984`, `L4208`)**:
   - Check `$script:HasSkipHeaderValidation` **once** at startup.
   - Replace `RunspaceFactory::CreateRunspace()` per blocking request with `HttpWebRequest.BeginGetResponse()` + polling loop (using the same `WaitHandle` / `IsCompleted` pattern as streaming, or a single persistent reused runspace). Saves `~100–200ms` and heavy object churn per blocking request.
3. **Replace repeated `ConvertTo-Json` token counting with a lightweight char-estimator (`L2543–L2574`, `L4039–L4049`)**:
   - Currently, every tool round serializes the entire conversation history with `ConvertTo-Json -Depth 20 -Compress` multiple times just to estimate length!
   - **Optimization**: Add `Measure-GemmaJsonChars` (a fast recursive PS function summing `.Length` on strings, keys, arrays) and estimate total once per round instead of 3–4 full JSON serializations.
4. **Fix $O(N^2)$ string concatenation in SSE tool-call assembly & throttle thought ticker (`L706`, `L1695`)**:
   - Use `[System.Text.StringBuilder]` for `$entry.args` and `$entry.name` in `Invoke-GemmaSseStream`.
   - Throttle `Show-GemmaThoughtTicker` console redraws to at most once every `~60ms` (while still appending text to `$script:GemmaTickerBuf`), eliminating excessive regex/console writes during fast streaming.
5. **10x–50x faster `!` Tab completion (`L2768–L2776`)**:
   - Currently `Get-GemCommands` enumerates **every command and executable on `$env:PATH`** and sorts them before filtering!
   - **Optimization**: Escape wildcards in `$p` and pass `-Name "$escaped*"` directly to `Get-Command -Name "$escaped*" -CommandType ... | Select-Object -ExpandProperty Name -Unique | Sort-Object`.
6. **Cache `$GeminiTools` declarations (`L3972–L4021`)**:
   - Build tool declarations via a cached helper keyed by `$script:AgenticWebSearchEnabled` instead of rebuilding the nested hashtables every turn.
7. **Consolidate duplicated code (~200+ lines saved)**:
   - Extract `New-GemmaHttpRequest`, `Read-GemmaWebExceptionInfo`, `Invoke-GemmaContextRecovery`, `Show-GemmaGroundingInfo`, and unify context-limit parsing into `Update-GemmaModelContextCache`.

---

### 6. Detailed Job List for Gemini 3.5 Flash-Lite

> **Execution guidance for Gemini 3.5 Flash-Lite** (recommended `thinking_level`: **`MEDIUM`** or **`HIGH`** per Google's 3.5 Flash-Lite guidance for multi-step coding edits):
> - Target runtime is **Windows PowerShell 5.1** on Windows 7+ (`cmd.exe` and standard ConsoleHost). **Never** use PS 7+ syntax (`??`, `?.`, ternary `?:`, `Join-Path` with 3+ positional args, `ConvertFrom-Json -AsHashtable`).
> - Apply jobs **in order**. After each job, run PowerShell syntax validation (`[System.Management.Automation.Language.Parser]::ParseFile(...)`) before moving to the next job.
> - Only edit the specified functions/sections; keep all existing function names and behaviors unless explicitly changed below.

---

#### Job 1 — Startup Hygiene, Dead Variables & Cached Capability Flags (`L1–L207`, `L984`, `L4208`)
- **Tasks**:
  1. Cache `$script:HasSkipHeaderValidation = (Get-Command Invoke-RestMethod).Parameters.ContainsKey('SkipHeaderValidation')` once near `L170`; replace both runtime `Get-Command Invoke-RestMethod` checks (`L984`, `L4208`) with `$script:HasSkipHeaderValidation`.
  2. Guard the startup build banner (`L37`) with `if (-not $script:CommandMode -and -not $script:OneShot)`.
  3. Skip startup catalog fetch (`L204–L206`) when `$script:OneShot` or `$script:CommandMode` is `$true`.
  4. In `Test-GemmaAnyCredentialPresent` (`L189`), replace `Join-Path (Join-Path $HOME '.gemini\antigravity-cli') ...` with `Get-AntigravityTokenPath` (move `Test-GemmaAnyCredentialPresent` after `Get-AntigravityTokenPath` or define `Get-AntigravityTokenPath` earlier).
  5. Remove dead variables `$MIRA_CONTEXT_TOKEN_BUDGET` (`L91`), `$MODEL` (`L100`), `$script:MODEL_ALIAS` (`L299`), `$script:RemainingCliArgs` (`L26` unless wiring CLI flags—remove unused assignment or leave a clear comment).
- **Verify**: Run `[Management.Automation.Language.Parser]::ParseFile` with zero errors; verify `-e "list files"` prints no build banner.

#### Job 2 — Convert All Dot Commands (`.cmd`) to Slash Commands (`/cmd`) & Unify Command Router (`L2766`, `L3399–L3495`, `L3603–L3959`, `L3980`)
- **Tasks**:
  1. Update `$script:GemCommands` (`L2766`) to: `@('/q','/quit','/exit','/new','/clear','/dir','/cd','/diff','/file','/text','/save','/exportsession','/loadsession','/shot','/model','/effort','/context','/verbose','/sse','/auth','/grounding','/ask','/autopilot','/skills','/skill','/help','/status')`.
  2. Update **all** user-facing messages, comments, usage strings, and `run_powershell` tool description (`L3980`) from `.cmd` to `/cmd` (lines `61, 64, 199, 215, 292, 912, 935, 942, 1008, 1011, 1146, 1150, 1211, 1495, 2104, 2108, 2123–2125, 2138, 3413, 3543, 3603, 3688, 3719, 3892, 3980`).
  3. Replace the `if/elseif` command cascade (`L3629–L3952`) with a clean regex parser:
     `if ($trimmedInput -match '^/([a-zA-Z]+)(?:\s+(.*))?$')` using `switch ($matches[1].ToLowerInvariant())` so **zero hardcoded `.Substring(...)` offsets** remain. Unknown `/words` must NOT `continue`—they fall through to the chat prompt (`else`).
  4. Add `/help` (prints command summary) and `/status` (prints provider, model, context window/budget, grounding, SSE, permission, effort, CWD). Wire `/quit` & `/exit` -> break, `/cd` -> `/dir`. Remove bare `"save"` / `"clear"` / `"quit"` word intercepts (keep only `/save`, `/clear`, `/q`, `/quit`, `/exit`).
  5. Fix `-p` (`$script:OneShot`) exit bug (`L3611`): set `$script:OneShotCompleted = $true` immediately when consuming `$Prompt` in `OneShot` mode so slash commands in `-p` exit after running.
  6. Update `Read-GemLineConsole` Tab completion (`L3399–L3495`) to use `/`:
     - Command completion regex: `^/[^/\s]*$`.
     - Subcommand regexes: `^/model\s+(\S*)$`, `^/skill\s+(\S*)$`, `^/(?:grounding|auth|effort|verbose|sse|context)\s+(\S*)$`, `^/(?:dir|cd)\s+(.*)$`, `^/(?:file|text|diff|exportsession|loadsession)\s+(.*)$`.
- **Verify**: Confirm zero remaining `\.` command literals in script; test parsing `/file`, `/dir -`, `/model`, `/unknown prompt text`.

#### Job 3 — Fix `Read-GemLineConsole` & Completion Bugs (`L2768–L2929`, `L3257–L3516`)
- **Tasks**:
  1. **Optimize `Get-GemCommands` (`L2768`)**: Escape wildcards in `$p` (`[Management.Automation.WildcardPattern]::Escape($p)`) and call `Get-Command -Name "$escaped*" -CommandType Cmdlet,Function,Alias,Filter,ExternalScript,Application -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name -Unique | Sort-Object`.
  2. **Fix `Get-GemFiles` (`L2778`) & `Get-GemDirectories` (`L2796`)**:
     - Allow empty `$p` in `Get-GemFiles` (default `$dir = (Get-Location).Path`, `$leaf = ''`) so `/file <Tab>` lists CWD files.
     - Handle trailing `\` or `/` (including `C:\`) explicitly before calling `GetDirectoryName` (`if ($x.EndsWith('\') -or $x.EndsWith('/')) { $dir = $x; $leaf = '' }`), and check `[string]::IsNullOrEmpty($dir)` only when `$x` has no root/separator.
  3. **Fix `/file`, `/text`, `/diff`, `/exportsession`, `/loadsession` path Tab completion (`L3471–L3493`)**:
     - For `/diff`, extract only the last path argument token (preserving preceding text) for completion.
     - Append `\` to directories **before** wrapping in quotes, and auto-quote with `"` if the resulting path contains spaces.
  4. **Fix `Get-GemmaEditorStatusLine` (`L2912`)**: Only replace `$homeDir` with `~` if `$cwd -ieq $homeDir` or `$cwd.StartsWith($homeDir.TrimEnd('\','/') + '\', [StringComparison]::OrdinalIgnoreCase)`.
  5. **Fix Paste Tab dropping (`L3265`, `L3508`) & History duplicates (`L3620`)**:
     - In both `KeyAvailable` loops, handle `$pk.KeyChar -eq [char]9` by inserting `'    '`.
     - In main loop (`L3620`), skip adding `$rawInput` to `$script:MiraInputHistory` if it equals `$script:MiraInputHistory[-1]`.
- **Verify**: Test Tab on `/file `, `/file "My `, `/diff a.txt b`, `!Get-Ch<Tab>`, and pasting multi-line indented text.

#### Job 4 — Fix Model Discovery, Thinking Config, & Gemini 3.5 Flash-Lite Compatibility (`L211–L350`, `L1013–L1122`, `L2099–L2113`, `L2377–L2438`)
- **Tasks**:
  1. **Fix `Resolve-GemmaModelShorthand` (`L245–L276`) & `Invoke-GeminiModelSwitcher` (`L278–L350`)**:
     - Check cached IDs for shorthand matches first if the cache has `> 1` model; only fetch remotely if no match or cache only has the initial 1-item stub.
     - Remove `-or $q -like "*$_*"` on `L269` (use `$_ -like "*$q*"`).
     - If `$RequestedModel` is ambiguous (or unresolved when `catalogue.Count -gt 0` and user didn't pass an explicit uncached ID—or if ambiguous `matchesList.Count -gt 1`), do **NOT** overwrite `$script:MODEL` with the invalid shorthand! Print an error and keep the previous model.
     - Call `Update-GemmaModelContextCache` from `Get-AntigravityModels` (`L1058`) and `Get-GemmaNvidiaModels` (`L367`) instead of duplicating context-window parsing loops.
  2. **Fix `Build-GeminiPayload` (`L2377–L2438`)**:
     - For `gemini[-.]?(3|4)` models: map `'off'` -> `'MINIMAL'` (for Flash/Flash-Lite/Lite) or `'LOW'` (for Pro models); map `'minimal'` -> `'MINIMAL'` (or `'LOW'` on Pro); map `'xhigh'` / `'max'` -> `'HIGH'` (or `'XHIGH'` if Gemini 4); set `includeThoughts = ($script:Effort -ne 'off')`.
     - For `gemini[-.]?2\.5` models: set `includeThoughts = ($script:Effort -ne 'off')`.
     - For `gemini-3.5-flash-lite` (and `3.x` if unsupported): strip `presencePenalty` and `frequencyPenalty` from `$genClone` if present so the API doesn't reject the request.
  3. **Update `Invoke-GemmaEffortCommand` (`L2099`)**: Accept `'minimal'` alongside `'off','low','medium','high','xhigh','max'` and update usage text.
  4. **Add `-TimeoutSec 30`** to `Invoke-RestMethod` in `Get-GeminiModels` (`L223`) and `Invoke-AntigravityPost` (`L976`).
- **Verify**: Inspect JSON produced by `Build-GeminiPayload` for `gemini-3.5-flash-lite` at `off`, `minimal`, `low`, `high`, and with penalties configured.

#### Job 5 — Fix Antigravity UTF-8 Encoding, Token Preservation, & NVIDIA Provider (`L379–L495`, `L576–L801`, `L933–L989`)
- **Tasks**:
  1. **Fix `Invoke-AntigravityPost` (`L972–L989`)**: Encode `$Body | ConvertTo-Json -Depth 30` as `[System.Text.Encoding]::UTF8.GetBytes(...)` and set `ContentType = 'application/json; charset=utf-8'`.
  2. **Fix `Get-AntigravityAccessToken` (`L933–L953`)**: Preserve `$data.email` and any existing fields when saving refreshed tokens; build a fresh hashtable for `token` instead of mutating `PSCustomObject` properties that might be missing.
  3. **Fix `ConvertTo-GemmaNvidiaPayload` (`L379–L495`)**:
     - Iterate all entries in `$GeminiPayload.tools` for `functionDeclarations` instead of only `tools[0]`.
     - Apply `$MIRA_MAX_OUTPUT_TOKENS` even if `$GeminiPayload.generationConfig` exists without `maxOutputTokens`.
     - Avoid sending `reasoning_effort = 'none'` (omit `reasoning_effort` when `$script:Effort -eq 'off'`).
  4. **Fix `Invoke-GemmaSseStream` (`L576–L755`)**:
     - Respect `[bool]$script:VerboseOutput` before calling `Show-GemmaThoughtTicker` (`L676`).
     - Replace `$entry.name += ...` / `$entry.args += ...` (`L705–L706`) with `[System.Text.StringBuilder]` for `name` and `args`.
     - Normalize `Headers` handling (`User-Agent`, `Accept`, `Content-Type`) matching `Invoke-GemmaGeminiStream` (`L1231–L1236`).

#### Job 6 — Fix Streaming Parser, Cancellation, Blocking Request Overhead & Mid-Stream Fallback (`L497–L575`, `L1215–L1480`, `L4118–L4355`)
- **Tasks**:
  1. **Fix `Invoke-GemmaGeminiStream` JSON-array parser (`L1406–L1410`)**: Move `if ($ch -eq '[' -or $ch -eq ']') { continue }` (and comma `,`) **inside** `if ($depth -eq 0)` so nested arrays and string literals like `a[0]` are never stripped when `$depth -gt 0`.
  2. **Clean up `$script:_agy*` (`L1275–L1281`)**: Null out `$script:_agyReason`, `$script:_agyAnswer`, `$script:_agyCalls`, etc. in `Invoke-GemmaGeminiStream`'s `finally` block.
  3. **Prevent duplicate output on mid-stream SSE failure (`L4121–L4173`)**: Track a flag or check whether any text/thoughts were already written to console during streaming; if output was already printed to console, do **not** fall back to blocking mode (surface the partial stream error instead).
  4. **Read `ReadLineAsync` with idle timeout + hook `Ctrl+C` before `GetResponse()` (`L512–L655`, `L1238–L1389`)**:
     - Enable `TreatControlCAsInput` before `GetRequestStream()` / `GetResponse()` (or wrap them cleanly with `BeginGetResponse` polling + spinner) so Ctrl+C works during connection/TLS wait.
     - Enforce a per-line read timeout in `Read-GemmaStreamLineWithSpinner` (e.g. 120s idle timeout -> abort request cleanly) so silent socket stalls don't hang forever.
  5. **Throttle `Show-GemmaThoughtTicker` (`L1695–L1760`)**: Track last console write timestamp (`[Diagnostics.Stopwatch]` or `[Environment]::TickCount`) and skip intermediate console writes closer than `60ms` (always write on `-Finalize`).
  6. **Suppress spinner in `CommandMode` / redirected output (`L4249`, `L4264`)** and check `$re.ErrorDetails.Message` in blocking HTTP error extraction (`L4291–L4343`).
  7. *(Optimization)* Replace per-round `RunspaceFactory::CreateRunspace()` (`L4192`) with an async `HttpWebRequest` helper (`Invoke-GemmaBlockingJsonRequest` using `BeginGetResponse` + spinner + Ctrl+C + retry) so blocking calls share the exact same lightweight HTTP path as streaming.

#### Job 7 — Fix Tools (`screenshot`, `run_powershell`, `edit_file`, `quick_web`, `DirectCommand`, `ToolMemory`) (`L1571–L2226`, `L2443–L2491`, `L4404–L4505`)
- **Tasks**:
  1. **Fix `screenshot` double-image token explosion + add approval (`L2201–L2226`, `L4471–L4500`)**:
     - Wrap `screenshot` in `Test-GemmaToolApproval`.
     - Strip `.image` from `$toolResponseValue` so `functionResponse.response` only contains `@{ captured = $true; width = ...; height = ...; bytes = ... }` (or `@{ error = ... }`), while `inline_data` carries the image bytes.
     - Wrap `Bitmap`, `Graphics`, `MemoryStream` in `try/finally` for disposal.
  2. **Fix `Read-GemmaApprovalKey` (`L1581`) & `Confirm-GemmaDirectAction` (`L1989`)**: Drain `[Console]::KeyAvailable` before reading key input so buffered `Enter` keys cannot auto-approve tools. Fix newline formatting when falling back to `Read-Host`.
  3. **Fix `Invoke-GemmaPowerShellTool` (`L1765–L1797`) & tool-dispatch error handling (`L4450`, `L4465`)**:
     - Execute `$Command` via `& ([scriptblock]::Create($Command)) *>&1` to isolate function locals and prevent `return`/`break` from hijacking tool return values.
     - Offload output to `Save-GemmaToolOutput` before truncating at `$MIRA_MAX_POWERSHELL_OUTPUT_CHARS` (or align `$MIRA_TOOL_MEMORY_MAX_BYTES` / offload threshold so outputs `> $MIRA_MAX_POWERSHELL_OUTPUT_CHARS` are saved to tool memory instead of permanently truncated).
     - Wrap `run_powershell` and `get_tool_output` dispatch in `try/catch` returning `@{ error = ... }`.
  4. **Fix `Get-GemmaToolOutput` (`L2480`) & `Save-GemmaToolOutput` (`L2457`)**: Clamp `$Length` to `[1..64000]`; sweep old `tm_*.txt` files older than 24h in `$MIRA_TOOL_MEMORY_DIR` on first offload/startup.
  5. **Fix `Invoke-GemmaEditFileTool` (`L2142–L2199`)**: Detect BOMs (`UTF-8`, `UTF-16 LE`, `UTF-16 BE`, `UTF-32`) and preserve original encoding when writing; clean up `$tmp` in `finally`; tighten `.git` check to `(?:^|\\)\.git(?:\\|$)`.
  6. **Fix `Invoke-GemmaQuickWeb` (`L1924`)**: Pass `-UserAgent 'curl/8.0'` to `Invoke-WebRequest` fallback so `wttr.in` and `cht.sh` return plain text on Windows 7.
  7. **Fix `Invoke-GemmaDirectCommand` & `GemmaNativeWindows` (`L1983–L2096`)**:
     - Use `IsIconic(h)` in `Activate` so maximized windows stay maximized.
     - Use case-insensitive `StartsWith('0x', [StringComparison]::OrdinalIgnoreCase)`.
     - Handle `$null -eq $p` in `app-launch`.
     - Guard `Get-DnsClientServerAddress` / `Test-NetConnection` with `Get-Command ... -ErrorAction SilentlyContinue` (fallback to `[System.Net.Sockets.TcpClient]` + WMI/CIM DNS on Win7).

#### Job 8 — Fix Media/Tool Bounding, History Trimming, Session Save/Load, & Diff/Save (`L2245–L2736`, `L3545–L3575`, `L3736–L3952`, `L4038–L4062`)
- **Tasks**:
  1. **Fix `ConvertTo-GemmaRequestContents` (`L2272`)**: Change `if ($cut -gt $i)` to `if ($cut -ge $i)` so the newest image is never evicted even if a single screenshot exceeds `$target`.
  2. **Fix `ConvertTo-GemmaBoundedToolOutputs` (`L2341–L2342`)**: Support `PSCustomObject` responses and include `'instructions'` in the truncatable field list.
  3. **Fix `Invoke-GemmaHistoryTrim` & `Sync-GemmaAfterHistoryTrim` (`L2535–L2605`)**:
     - Add `Measure-GemmaObjectChars` helper and replace the redundant `ConvertTo-Json` loops at `L2549`, `L2552`, `L2567`, `L2570`, `L4045`, `L4046`.
     - In `Sync-GemmaAfterHistoryTrim`, prevent dropping past `$CurrentTurnStart` (only drop completed prior turns before trimming active-turn pairs, or keep at least the active turn's opening `user` prompt).
  4. **Fix `/exportsession` (`L3763`) & `/save` (`L3548`, `L3571`, `L3740`)**:
     - Use `[System.IO.Path]::Combine((Get-Location).Path, $fileName)` and ensure parent dir exists in `/exportsession`.
     - In `/save`, join all non-thought text parts from `$lastModelTurn.parts`; expand fence language regex to `([^\r\n\s`]*)`; write BOM-less UTF-8 (`[IO.File]::WriteAllText(..., [Text.UTF8Encoding]::new($false))`).
  5. **Fix `/diff` (`L3904`) & `/shot` (`L3940`) & `/file` (`L3873`)**:
     - Check `-PathType Leaf` in `/diff`.
     - Wrap `/shot` `MemoryStream`/`clipImage` in `try/finally`.
     - In `/file`, reject or warn on unsupported binary extensions instead of labeling them `"text/plain"`, and handle empty 0-byte files cleanly in `/text`.
  6. **Guard empty model responses (`L4610`)**: If `$answerDisplay` is empty after a non-cancelled turn, print `[Model returned empty response (finishReason: ...)]` in Yellow so the CLI never silently swallows a failure.

---

### Final Verification Checklist (After All 8 Jobs)
1. **PS 5.1 AST Check**:
   ```powershell
   $errs = $null; $tok = $null
   [void][System.Management.Automation.Language.Parser]::ParseFile('.\script.ps1', [ref]$tok, [ref]$errs)
   $errs # must be empty
   ```
2. **Command-Mode (`-e`) Clean Output Test**: Run `powershell -NoProfile -File .\script.ps1 -e "list *.log files"` redirected to a file — confirm output contains **only** the PowerShell command (no build banner, no spinner `. 0.2s`).
3. **OneShot (`-p`) Slash Command Test**: Run `powershell -NoProfile -File .\script.ps1 -p "/skills"` — confirm it prints skills and exits immediately without opening the TUI.
4. **Slash Command & Tab Completion Smoke Test**: Test `/help`, `/status`, `/dir`, `/file <Tab>`, `/diff`, `/model`, `/effort minimal`, `/effort off`, `/exportsession C:\Temp\test_session.json`, `/loadsession C:\Temp\test_session.json`.
5. **Tool Loop & Screenshot Payload Check**: Verify `screenshot` prompts for approval in `/ask` mode and does **not** duplicate base64 strings inside `functionResponse.response`.
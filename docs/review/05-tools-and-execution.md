# 05 — Tools and execution

**Scope:** the tool dispatcher (`:4230-4340`), `Invoke-GemmaPowerShellTool` (`:1562-1586`), `Test-GemmaToolApproval` (`:1446-1530`), `Invoke-GemmaEditFileTool` (`:3128-3190`), `Invoke-GemmaScreenshotTool` (`:3687-3712`), `Invoke-GemmaQuickWeb` (`:1701-1722`), `Invoke-GemmaFallbackWebSearch` (`:2242-2270`), `Get-GemmaSkill` (`:1729-1755`), `Get-GemmaToolOutput` (`:2320-2350`), the tool schema (`:3726-3775`), and the `!` command path (`:3510-3520`).
**Findings:** 11 (2 S0, 5 S1, 2 S2, 2 S3) · **Jobs:** 6
**Read first:** `00-INDEX.md` §2; `ISSUE-stability-review.md` EXEC-01/02.

---

## 1. Verdict

The execution layer is the product. It is also the weakest code in the file.

`run_powershell` — the one tool that does anything real — is **`Invoke-Expression` in the agent's own runspace**, with no timeout, no cancellation, no exit code, stderr merged into stdout, output hard-truncated *from the head* at 20 000 characters after being formatted into a fixed 240-column text table. A model that runs `dotnet build` gets the first 20 000 characters of the build log and **no way to know whether it succeeded** — the single most important bit of information in the output is the one that gets thrown away.

Around it: `edit_file` is careful about line endings and BOMs but will corrupt any non-UTF-8 file it touches and cannot undo; `screenshot` only exists in one branch of the input dispatcher; a tool that throws aborts the whole turn and leaves dangling tool calls; and the approval dialog truncates the command to 250 characters, which is exactly the length at which a destructive command hides its destructive part.

---

## 2. What exists today

### 2.1 Tool schema (as advertised to the model, `:3726-3775`)

| Tool | Args | Approval |
|---|---|---|
| `get_current_datetime` | — | auto (`:1408`) |
| `run_powershell` | `command` | A/W/D (`:1572`) |
| `quick_web` | `action` ∈ {weather, public-ip, cheatsheet}, `query` | **none** |
| `web_search` | `query` | **none** |
| `get_skill` | `skill` | **none** |
| `edit_file` | `path`, `old_str`, `new_str`, `replace_all` | A/W/D (`:4259`) |
| `screenshot` | `width`, `height`, `x`, `y` | **none** |
| `get_tool_output` | `id`, `start`, `length` | auto (`:1408`) |

There is **no** `read_file`, no `glob`, no `grep`, no `list_dir`, no `write_file`, no `apply_patch`, no `run_tests`, no `todo`, no `fetch_url`. A coding agent is expected to read files through `Get-Content` inside `run_powershell`.

### 2.2 `run_powershell` mechanics (`:1562-1586`)

```powershell
$output = Invoke-Expression $Command *>&1 | Out-String -Width 240
if ($output.Length -gt 20000) { $output = $output.Substring(0,20000) + "`n[PowerShell output truncated]" }
return @{ approved=$true; output=$output; current_location=(Get-Location).Path }
```

* runs in-process, in the CLI's runspace, with the CLI's variables, `$ErrorActionPreference`, aliases, functions and console;
* `*>&1` merges every stream (including native stderr) into one text blob;
* `Out-String` re-formats objects into a fixed-width table — after which nothing can be parsed;
* truncation keeps the **head**;
* `$LASTEXITCODE` and `$?` are never read;
* the `catch` (`:1585`) returns `@{approved=$true; error=…}` and **drops whatever output was produced before the exception**;
* no timeout, no `Stop()`, no job, no child process.

### 2.3 Approval (`:1446-1530`)

```
AUTOPILOT                     → $true (no dialog)
GemmaAutoApproveTools         → $true (datetime, get_tool_output)
CurrentTurnAllowAll           → $true (after one "w")
otherwise                     → print ToolName + Detail + each arg truncated to 250 chars
                                Read-GemmaApprovalKey ['a','w','d','y','n']
```

Only `run_powershell` and `edit_file` ever call it.

---

## 3. Findings

### EXEC-F1 · S0 · `run_powershell` cannot be interrupted and cannot time out · `verified`

`Invoke-Expression` (`:1582`) executes synchronously in the CLI's own runspace. While a command runs:

* the whole CLI is blocked — no streaming ticker, no key handling;
* Ctrl+C does not reach the tool (it is consumed by the request/watchdog layer or swallowed by the host);
* there is no watchdog: `Start-Sleep 9999`, `Get-ChildItem -Recurse C:\`, an interactive prompt (`Read-Host` inside the tool, `cmd /c pause`, `git commit` opening an editor) all freeze the process indefinitely.

The only way out is closing the window — which loses the session (SESS-F3).

**Standard approach:** run the command in a **separate process** (see §4.1) with a wall-clock budget, kill the whole tree on timeout/cancel, and return a tool result that says `timeout` explicitly.

### EXEC-F2 · S0 · Exit status is lost, stderr is indistinguishable from stdout · `verified`

`:1582-1584`. Consequences the user sees as "the agent is dumb":

* `dotnet build` fails → the model receives a wall of text with the error buried in the middle, no `exit code: 1`, and concludes the build succeeded;
* `git status` on a non-repo returns exit 128 with the message on stderr — merged, invisible;
* a command that outputs nothing (`Set-Content x.txt`) returns an empty string with no indication of success or failure;
* on exception, partial output is discarded entirely (`:1585`).

**Standard approach:** a structured result — `@{ ExitCode; StdOut; StdErr; TimedOut; DurationMs; Cwd }` — with stdout and stderr kept separate, both bounded, and a one-line summary always first (`exit=1 in 3.2s (stdout 12 344 b, stderr 512 b)`).

### EXEC-F3 · S1 · Output is mangled twice and truncated from the wrong end · `verified`

1. `Out-String -Width 240` (`:1582`, `$MIRA_POWERSHELL_OUTPUT_WIDTH = 240`, `:102`) turns objects into fixed-width text with wrapping at 240 columns, ellipsis for wide properties, and no way to recover the values. `Get-Process | Select Name,CPU` becomes a table with rounded numbers.
2. `Substring(0, 20000)` (`:1583`) keeps the **head**. Build logs, `git diff` (huge), `npm install` (huge), test runners that print the summary at the end — all lose their conclusion. The model then reasons from the beginning of a log and gets it wrong.
3. Native-command stderr is interleaved into the same text at arbitrary positions.
4. Progress/ANSI noise is not stripped (`$ProgressPreference` is silenced, but native tools emit `\r`-based progress that survives into the string; the model sees `Downloading 1%\rDownloading 2%…` as one long line).

**Standard approach:** stdout/stderr captured separately and **both** bounded with a head+tail policy (`first 8 000 + "\n…[N bytes elided]…\n" + last 8 000`), `\r`-progress collapsed, ANSI stripped, and the full text offloaded (SESS-J2) so nothing is lost.

### EXEC-F4 · S1 · Tool execution does not share the CLI's working directory, and the model is told otherwise · `verified`

`Invoke-GemmaPowerShellTool` returns `current_location` (`:1584`) which **nothing reads** (single occurrence in the file). So:

* `cd C:\repo; dotnet build` inside a tool call builds in `C:\repo` — fine within that call;
* the *next* tool call starts again in the CLI's original directory, so `cd` does not stick across calls;
* the CLI's own `.file`/`.text`/`.diff`/`edit_file` resolve against `(Get-Location)` (`:3132`), which changes only via `!cd` (`:3354`) — not via tool calls;
* the model sees `current_location` in the result JSON and reasonably assumes it persisted.

**Standard approach:** an explicit, single `$script:ToolCwd` used by every tool and by the CLI's file commands; `run_powershell` executes with `Set-Location -LiteralPath $ToolCwd` as its first statement and reports the resulting cwd; a `cd` at the *end* of the command updates `$ToolCwd` (detect via a trailing `Get-Location`); surface it in the prompt status line (EDIT-J2).

### EXEC-F5 · S1 · `edit_file` corrupts non-UTF-8 files and cannot be undone · `verified`

The security sandboxing is good (root containment, `.git` refusal, ADS refusal — `:3133-3143`). The I/O is not:

* `[Text.Encoding]::UTF8.GetString($bytes)` (`:3155`) decodes **any** file as UTF-8. For UTF-16LE (what `Out-File`, `Export-Csv` and many Windows tools produce) you get `\0`-interleaved garbage; for Windows-1252 you get `U+FFFD` for every non-ASCII byte. In the first case `old_str` never matches (confusing "not found, match EXACTLY" error). In the second case it *can* match, and the rewrite **permanently replaces** every non-ASCII character with `?`/`U+FFFD` (`:3185-3187` writes UTF-8). Silent data loss, no warning.
* No backup and no undo: `.tmp-edit` is deleted by the move. A wrong `replace_all` destroys the file with no recovery path (there is no git requirement in this workflow).
* `$tmp = "$full.tmp-edit"` (`:3185`) is a fixed name → two agents/instances editing the same file collide; a crash leaves `x.ps1.tmp-edit` in the repo (nothing cleans it).
* `Move-Item -Force` (`:3186`) fails on sharing violations (open in an editor, AV scan) with no retry → the edit silently fails while the model is told… actually it throws, aborts the turn (EXEC-F7).
* Returns a bare string (`:3188`) wrapped as `@{result=…}` → no line number, no diff, no byte counts; the model cannot verify placement.
* Files are read fully into memory with no size cap.

**Standard approach:** detect encoding from BOM + a validation pass (`UTF8Encoding($false,$true).GetString()` throwing on invalid bytes) and **refuse** to edit anything not valid UTF-8 (message: "file is not UTF-8; convert it first or use run_powershell"); write `<file>.gemma-backup` (or `.git`-free timestamped backup in the artifact root) before replacing; unique temp via `[IO.Path]::GetRandomFileName()` in the same directory; retry the replace 3× with 100 ms backoff; return `@{path; replacements; line; bytes_before; bytes_after; preview}`.

### EXEC-F6 · S1 · The `screenshot` tool only exists in one branch of the input dispatcher · `verified`

`function Invoke-GemmaScreenshotTool` is defined **inside** the `else { … }` "standard chat input" branch of the command dispatch (`:3676-3712`). Every other input branch — `.file`, `.text`, `.diff`, `.shot`, and the `-p`/`-e` command-mode branch — reaches the tool loop **without** that function defined. When the model then calls `screenshot`, PowerShell raises `CommandNotFoundException`, `$toolResult` stays `$null`, and the dispatcher substitutes `@{}` (`:4330-4332`) — the model receives an empty object and no explanation; the error text goes only to the error stream.

Additional defects in the same function:

* `CopyFromScreen` on the **primary** screen only, no multi-monitor selection, no cursor/active-window targeting (`:3694-3697`);
* the process is not DPI-aware (`Add-Type` on `System.Windows.Forms` without `[DpiAwareness]`/manifest), so on a 150 % display the capture is scaled and blurry, and on mixed-DPI multi-monitor it is clipped;
* `$gfx`/`$bmp` are not disposed on the exception path (`catch` at `:3709` disposes nothing);
* base64 of a 4K screen (~2-6 MB PNG) is embedded inline into the transcript (see SESS-F2/SESS-F5);
* re-`Add-Type`s `System.Windows.Forms`/`System.Drawing` on every call (~100 ms).

**Standard approach:** define the tool at script scope next to the other tools; capture the **active window** by default (`GetForegroundWindow` + `GetWindowRect`) with `-FullScreen`/`-Monitor N` options; declare DPI awareness once at startup; `try/finally` disposal; return `@{bytes; sha256; width; height; capture}` and let the media layer (SESS-J5) decide on inlining.

### EXEC-F7 · S1 · A throwing tool aborts the turn and leaves unanswered tool calls · `verified`

The dispatcher is a `switch` inside `foreach ($call in $functionCalls)` with **no per-call `try/catch`** (`:4230-4326`). Any `throw` — `run_powershell` with an empty command (`:1564`), a `Deny` path returning a non-hashtable, `edit_file` throwing on a locked file, `Invoke-GemmaPowerShellTool` rethrowing a terminating error, or the `CommandNotFoundException` from EXEC-F6 — escapes the `foreach`, so:

* the remaining calls in the same turn never run;
* their `functionResponse` parts are never appended;
* the transcript now has `functionCall`s with no responses → the next request is rejected by the provider (`400 … function_response`) unless `Repair-GemmaMessages` catches it (and it will *delete* the pair, HIST-F8);
* the user sees a generic error and the round dies.

**Standard approach:** wrap each call: `try { … } catch { $toolResult = @{ ok=$false; error=$_.Exception.Message; type=$_.Exception.GetType().Name } }` and always append a response for every call.

### EXEC-F8 · S2 · The approval dialog hides the dangerous half of the command · `verified`

`Test-GemmaToolApproval` prints each argument truncated to 250 characters (`:1476-1489`). A 300-character one-liner whose *second* half is `; Remove-Item -Recurse -Force C:\Users\<me>\Documents` is approved on the strength of its harmless first half. Newlines inside `command` are printed raw, so a 10-line script is one unreadable paragraph. Nothing highlights destructive verbs, nothing shows the resolved cwd, and "w = allow all for response" (`:1512`) then covers every subsequent call in that turn — including calls with different intent.

`quick_web` (network **egress** to `wttr.in`, `api.ipify.org`, `cht.sh`) and `web_search` (Bing scrape) require **no approval at all**, so an injected page can direct the model to fetch arbitrary internal URLs (`http://192.168.1.1/admin`) with no gate. Policy belongs in doc 06; the *mechanics* — showing what is actually going to run, and gating egress — belong here.

**Standard approach:** show the **full** command in a scroll-safe box (line numbers, first N lines + count), compute and show the resolved cwd, mark it `[network]`/`[destructive]` from a verb list, require `a/w/d` for network tools when `.ask`, and make "allow all" scoped to `(tool, target)` rather than to the whole turn.

### EXEC-F9 · S2 · `quick_web` / `web_search` failure handling contradicts their schemas · `verified`

* `quick_web` uses `curl.exe --max-filesize 50000` (`:1714`): exceeding the size makes curl **exit non-zero**, which the code turns into a *thrown* error (`:1716`) → EXEC-F7 abort. A large `cht.sh` page therefore kills the round instead of returning a truncated body.
* The `Invoke-WebRequest` fallback (`:1720`) has no size limit at all.
* `web_search`'s Bing scrape (`:2249`) has no `-ErrorAction Stop`… it does set `-TimeoutSec 30` but has no retry and no HTML-entity/markup cleanup guarantee; on a Bing layout change it returns a page of navigation links that the model treats as results.
* Both return plain strings sometimes and hashtables other times (`:1719` vs `:2260`), and the dispatcher normalises them differently (`:4330-4336`).

**Standard approach:** return a uniform `@{ ok; url; status; text; bytes; truncated }`, treat oversize as truncation not failure, and mark the fallback's provenance (`source='bing-scrape'`) so the model can say it is unverified.

### EXEC-F10 · S3 · Tool results are unstructured prose in a `result` wrapper · `verified`

`:4330-4336` wraps every non-dictionary result as `@{ result = [string]$toolResult }`. So `edit_file` returns `{result: "Edited x.ps1 (1 replacement(s))."}`, `quick_web` returns `{result: "<html-ish text>"}`, and the model must parse prose to decide what happened. Combined with EXEC-F2 there is no consistent `ok` field anywhere.

**Standard approach:** every tool returns `@{ ok=<bool>; <tool-specific fields>; error=<string?> }`; the dispatcher asserts `ok` exists and injects it if missing.

### EXEC-F11 · S3 · The dispatcher has no registry, no schema validation, no timing · `verified`

The eight tools are a `switch` in the main loop (`:4234-4326`), with per-tool argument coercion written by hand (`[string]$call.args.command`, `[int]$call.args.start` inside bare `try/catch {}`, `:4318-4330`). Consequences: a tool cannot be added without editing three places (schema `:3726-3775`, `switch`, prompt text in the system instruction at `:3732`); malformed args are silently coerced to defaults; there is no per-tool duration, no byte counts, no log line. `Test-GemmaToolApproval` is called from inside two tools rather than by the dispatcher, so a new tool is unapproved by default unless its author remembers.

**Standard approach:** a `$script:ToolRegistry` of `@{ Name; Schema; Handler; Approval; Timeout }`; the dispatcher validates required args, applies approval uniformly, times the call, and appends one debug log line.

---

## 4. Target design

### 4.1 Execution engine

```powershell
function Invoke-GemmaProcess {
    param(
        [Parameter(Mandatory)][string]$Command,
        [string]$Cwd = $script:ToolCwd,
        [int]$TimeoutSec = $MIRA_TOOL_TIMEOUT_SEC,       # default 120
        [int]$MaxStdout = 20000,
        [int]$MaxStderr = 8000,
        [scriptblock]$IsCancelled = { Test-GemmaCancelRequested }
    )
    # wrapper script (base64 → -EncodedCommand, so quoting can never break):
    #   $ErrorActionPreference = 'Continue'
    #   Set-Location -LiteralPath '<cwd>'
    #   try { <command> } catch { Write-Error -ErrorRecord $_ }
    #   $code = if ($LASTEXITCODE -ne $null) { $LASTEXITCODE } elseif ($?) { 0 } else { 1 }
    #   [Console]::Out.WriteLine("__GEMMA_EXIT__=$code")
    #   [Console]::Out.WriteLine("__GEMMA_CWD__=" + (Get-Location).Path)
    # child: powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand <b64>
    # redirected StdOut/StdErr, read asynchronously, killed with taskkill /T /F on timeout/cancel
    return @{ ExitCode; StdOut; StdErr; TimedOut; Cancelled; DurationMs; Cwd }
}
```

Rules:

* **Separate process.** Isolation is the point: the tool can set `$ErrorActionPreference`, define functions, `exit`, or crash, and the CLI survives. Cost is ~250 ms per call; a 30-command task pays 7 s, which is the right trade for reliability. (A runspace + `PowerShell.Stop()` fast path is acceptable later, but it cannot separate native stderr cleanly and it shares the runspace's state — not worth it now.)
* **Wall-clock timeout** enforced by the parent (`WaitForExit(timeout)` + `Kill($true)` on PS 5.1 where available, else `taskkill /T /F /PID`), plus the cancellation poll.
* **Exit code and cwd** travel on marker lines that cannot collide with ordinary output (prefix `__GEMMA_`), stripped before returning.
* **Bounded output with head+tail** and offload of the full text (SESS-J2).
* **`-NoLogo -NoProfile`** for determinism; document that the user's profile is *not* loaded (today it silently is).

### 4.2 Tool registry

```powershell
$script:ToolRegistry = [ordered]@{
  read_file = @{ Schema=@{…}; Handler={param($a) Read-GemmaFile @a}; Approval='auto'; Timeout=10 }
  run_powershell = @{ … Approval='ask'; Timeout=$MIRA_TOOL_TIMEOUT_SEC }
  …
}
```

The schema sent to the provider is *generated* from the registry, so the three copies (schema, switch, prompt text) can never drift again.

### 4.3 Result contract

```powershell
@{ ok = $true; exit_code = 0; stdout = '…'; stderr = '…'; timed_out = $false;
   duration_ms = 3120; cwd = 'C:\work\repo'; truncated = @{ stdout=$true; stdout_bytes=184233 } }
```

---

## 5. Jobs

### EXEC-J1 · Replace `Invoke-Expression` with a bounded child process

**Priority:** S0 · **Depends on:** ENG-J1 (`Test-GemmaCancelRequested`) · **Effort:** L

**Files:** `:1562-1586` (replace), `:3510-3520` (`!` command path — route through the same engine), `:78-102` (new knobs: `$MIRA_TOOL_TIMEOUT_SEC = 120`), `:3732` (prompt text about the tool).

**Steps**

1. Implement `Invoke-GemmaProcess` (§4.1). Handle: command contains `'`, `"`, `%`, `!`, newlines, unicode → always `-EncodedCommand`.
2. Stream stdout/stderr via `BeginOutputReadLine`/`BeginErrorReadLine` into `StringBuilder`s with head+tail truncation *during* collection (never hold 500 MB in memory).
3. Enforce `TimeoutSec`; on expiry `taskkill /T /F` the child **and its descendants**, mark `TimedOut = $true`, return the partial output that was already collected (not an empty result).
4. Poll `IsCancelled` every 100 ms in the wait loop; on cancel kill the tree and return `Cancelled = $true`.
5. Return the structured result (§4.3); delete the `Out-String`-based formatting and the `*>&1` merge.
6. `run_powershell` tool: pass `$script:ToolCwd`, update `$script:ToolCwd` from the reported cwd, and include the result fields verbatim (JSON) in the tool response.
7. Route the `!cmd` path through the same engine (it currently does `Invoke-Expression | Out-String`, `:3511`, with the same defects).

**Acceptance**

1. `run_powershell "Start-Sleep 30"` with `$MIRA_TOOL_TIMEOUT_SEC=5` → returns in 5-6 s, `timed_out=true`, the CLI is still responsive, and the child PID is gone (`Get-Process` check).
2. `run_powershell "cmd /c exit 3"` → `exit_code=3`, `ok=false`.
3. `run_powershell "Write-Error 'boom'"` → `stderr` contains `boom`, `stdout` is empty.
4. `run_powershell "1..500|%{ $_ }"` → `stdout` bounded, `truncated.stdout_bytes` correct, full text retrievable via `get_tool_output`.
5. `run_powershell "cd C:\; Get-Location"` → `cwd='C:\'` reported; a following `run_powershell "Get-Location"` reports `C:\` (state persists through `$script:ToolCwd`).
6. Command with quotes/newlines/`$`/`!`/unicode round-trips byte-identically (`'echo "a b"; Write-Output "ü"'`).
7. Ctrl+C during a tool run → `cancelled=true` within 200 ms, CLI alive.
8. `!whoami` uses the same engine and shows the exit code.

**Tests:** `Exec.Tests.ps1` — marker parsing, head+tail bounding, timeout+kill (assert no orphan child), quoting matrix (12 commands), cancel.
**Don't:** use `Start-Job` (slow, no exit code propagation in 5.1, awkward cancellation). Don't keep `Invoke-Expression` anywhere in the tool path.
**Done:** acceptance 1–8; no `Invoke-Expression` in tool execution (grep gate).

### EXEC-J2 · Shared tool cwd + environment

**Priority:** S1 · **Depends on:** EXEC-J1 · **Effort:** S

**Steps:** add `$script:ToolCwd` (initialised from `(Get-Location)`), make `edit_file`, `.file`, `.text`, `.diff`, `.save`, and `run_powershell` all use it; `!cd` updates it; print it in the prompt status line.

**Acceptance:** `cd` in a tool call is visible to the next call and to `.file`; `!cd` updates both; the prompt shows it; nothing uses `(Get-Location)` directly (grep gate: 0 hits outside the initialiser).
**Done:** acceptance + regression on relative `edit_file` paths.

### EXEC-J3 · Harden `edit_file`

**Priority:** S1 · **Depends on:** EXEC-J1 · **Effort:** M

**Files:** `:3131-3190`.

**Steps**

1. Encoding detection: BOM (UTF-8/UTF-16LE/BE) → decode appropriately; no BOM → strict UTF-8 validation (`New-Object Text.UTF8Encoding($false,$true)`); invalid → return `@{ok=$false; error='not UTF-8 (detected …); refusing to edit'}`.
2. Backup before replace: copy to `<artifacts>\backups\<session>\<file>.<ts>.bak`, keep the last 20 per file; print the path in the result.
3. Unique temp (`[IO.Path]::GetRandomFileName()`) in the target directory; retry `File.Replace`/`Move-Item` 3× with 100 ms backoff; on final failure return `ok=false` and **keep** the temp path for inspection.
4. Preserve trailing-newline presence and mode bits.
5. Return `@{ok; path; replacements; line; bytes_before; bytes_after; preview}` where `preview` is ±2 lines around the first replacement.
6. Add `write_file` (`path`, `content`, `overwrite=false`) using the same helpers — the agent currently cannot create files except via `run_powershell` heredocs, which is where quoting bugs come from.

**Acceptance:** a UTF-16LE file returns a refusal and is unchanged (sha256 compare); a UTF-8-BOM file round-trips with its BOM and CRLF preserved; a 0-replacement call reports `ok=false` with the closest-matching line; a locked file returns `ok=false` and leaves no stray `.tmp-edit`; a backup exists for every successful edit; `write_file` refuses to overwrite without `overwrite=true`.
**Tests:** `Edit.Tests.ps1` — 6 encodings, EOL matrix, uniqueness, backup/restore, lock simulation.
**Done:** acceptance + no `.tmp-edit` anywhere.

### EXEC-J4 · Tool registry, per-call isolation, schema validation

**Priority:** S1 · **Depends on:** EXEC-J1 · **Effort:** M

**Files:** `:3726-3775`, `:4230-4340`, `:1408`.

**Steps**

1. Define `$script:ToolRegistry` (§4.2) with `Schema`, `Handler`, `Approval`, `Timeout`.
2. Generate the provider tool schema from the registry; delete the hard-coded block and the duplicated description text in the prompt.
3. Dispatcher: validate required args (return `ok=false` + which arg), apply approval uniformly (including network tools per doc 06), call `try/catch` per call, always append a response, record `duration_ms`.
4. Unknown tool → `ok=false; error='unknown tool: X'` (keep, but structured).
5. Move `Invoke-GemmaScreenshotTool` to script scope (EXEC-F6) and register it.

**Acceptance:** a registry tool added in one place appears in the provider schema and is callable; two calls where the first throws → both responses present, second still runs; missing required arg → structured error, no throw; each dispatch logs `tool=<name> ms=<n>`.
**Tests:** `Dispatch.Tests.ps1` — registry-driven schema snapshot, per-call isolation, arg validation.
**Done:** acceptance + `switch ($toolName)` gone.

### EXEC-J5 · Fix and extend `screenshot`

**Priority:** S2 · **Depends on:** EXEC-J4 · **Effort:** M

**Steps:** move to script scope; DPI-aware at startup (`SetProcessDpiAwarenessContext`/`SetProcessDPIAware` via `Add-Type` once); default to the **foreground window** rect, `full`/`monitor=N` options; `try/finally` dispose; return `@{ok; width; height; sha256; bytes; capture}` and hand the bytes to the media layer instead of embedding base64 directly; cache the assembly load.

**Acceptance:** `screenshot` works from `.file`, `.shot`, `-p` and `-e` turns; on 150 % DPI the capture is sharp (compare with the Windows Snipping Tool); `full=true` captures all monitors; no GDI handle leak over 20 consecutive captures (process handle count stable).
**Done:** acceptance + the tool no longer depends on which input branch ran.

### EXEC-J6 · Approval dialog that shows what will actually run

**Priority:** S2 · **Depends on:** EXEC-J4 · **Effort:** S

**Files:** `:1446-1530`.

**Steps**: show the full command (line-numbered, up to 40 lines + `(+N lines)`), the resolved cwd, and a `[network]`/`[destructive]` tag from a verb list (`Remove-Item`, `Format-`, `Stop-Process`, `Set-ItemProperty`, `git push`, `Invoke-WebRequest`, `curl`, `ssh`); scope "allow all" to `(tool, first line of command)`; keep `d` as the default on Enter.

**Acceptance:** a 400-char command is fully visible before the decision; a destructive verb is tagged; "allow all" does not auto-approve a *different* command; Enter denies.
**Tests:** `Approval.Tests.ps1` — display builder, tag classifier, scope key.
**Done:** acceptance + no 250-char truncation in the approval path (grep).

---

## 6. Block regression checklist

1. `run_powershell`: success, non-zero exit, stderr only, huge output, timeout, cancel, quoted/unicode command, `cd` persistence.
2. `edit_file`: UTF-8, UTF-8-BOM, UTF-16, CRLF/LF, no-match, multi-match, `replace_all`, locked file, backup present.
3. `screenshot` from every input mode; DPI; multi-monitor.
4. Two parallel tool calls where the first fails.
5. Unknown tool name from the model.
6. Approval: `a`, `w`, `d`, Enter; destructive tag; network tool prompt.
7. `!cmd` path parity with `run_powershell`.
8. No orphan child processes after any timeout/cancel (`Get-Process powershell` count returns to baseline).

## 7. Out of scope

* A sandboxed / low-privilege execution mode (AppContainer, job objects with memory caps) — future hardening; note it in `07-missing-features.md`.
* Shell completion for `!cmd` beyond today's `Get-Command` name completion.
* Remote execution (SSH/WinRM).

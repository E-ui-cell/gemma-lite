# 08 — Engineering, structure and tests

**Scope:** the repository and the shape of the code: file layout, error discipline, output streams, duplication, dead code, testability, CI, release hygiene. This is the doc that decides whether the other six blocks can be fixed *once* or have to be fixed again next year.
**Findings:** 8 (3 S1, 3 S2, 2 S3) · **Jobs:** 6
**Read first:** `00-INDEX.md` §2. **This block goes first** — `ENG-J1` is a prerequisite for `NET-J1` and every regression suite.

---

## 1. Verdict

One 4 513-line `.ps1` file: 74 functions, a 700-line interactive dispatcher, the whole tool layer and the whole HTTP layer in one scope, **zero tests, zero CI, no mock server, no modules, no error policy, and a `.gitignore` that blocks the file type you need for fixtures**.

The consequence is not aesthetic. It is causal: every bug in this review survived because there is no way to reproduce it, and every fix will regress because there is no way to check it. The 600-second SSE bug, the offload dead code, the 250-char approval truncation — all of them are one-line defects that a single integration test would have caught on day one.

You cannot test this file as it stands: the endpoints are literals, the input source is `[Console]::ReadKey`, the output is `Write-Host` (uncapturable), the clock/timeouts are implicit, and 48 `catch {}` blocks silently swallow the evidence a test would need.

---

## 2. What exists today (measured)

| Metric | Value | How obtained |
|---|---|---|
| Lines in `gemma-lite.ps1` | 4 513 | `wc -l` |
| `function` definitions | 74 | `grep -c '^function'` |
| `catch` blocks / empty `catch {}` | 98 / **48** | `grep -c 'catch'`, `grep -c 'catch *{ *}'` |
| `$ErrorActionPreference` assignments | **0** | `grep -c` |
| `Write-Host` calls | **133** | `grep -c` |
| `Read-Host` calls | 7 | `grep -c` |
| `Invoke-RestMethod` call sites | 9 (5 without timeout) | `grep -n` |
| `$MIRA_*` configuration knobs | 38 | `grep -c '^\$MIRA_'` |
| Test files | **0** | no `tests/` |
| CI workflows | **0** | no `.github/` |
| Module / dot-sourced files | **0** | single file |
| `.gitignore` | `*.json`, `*.bat` | cat |

---

## 3. Findings

### ENG-F1 · S1 · No tests, no CI, no mock server — and the `.gitignore` prevents adding them · `verified`

* No `tests/` directory, no `*.Tests.ps1`, no Pester anywhere.
* No `.github/workflows`.
* `.gitignore` contains exactly two patterns: `*.json` and `*.bat`. The first blocks **every** fixture, recorded response, config example and schema file; the second blocks Windows launcher/test helpers. Anyone trying to add a fixture set has to fight the ignore file or use a non-JSON format for JSON data.

Consequences: no regression net for any of the 90 findings in this review; no way to demonstrate the SSE bug or the offload bug in CI; no way to know if a fix breaks NVIDIA while fixing Gemini.

**Standard approach:** `ENG-J1` below — Pester 5, an `HttpListener` mock server with failure-injection modes, `tests/fixtures/`, and a `windows-latest` workflow that runs the suite on PS 5.1 **and** PS 7.

### ENG-F2 · S1 · One file, no seams · `verified`

Everything lives in one scope: configuration (`:47-102`), 38 variables, 74 functions, the 700-line interactive dispatch (`:3300-3690`), the 200-line tool dispatcher inside the request loop (`:4230-4340`), a function defined *inside an input branch* (`:3687`), and endpoints inlined at `:3832-3844`.

Seams that a test would need, and their absence:

| Seam needed | Today |
|---|---|
| HTTP endpoint | literal URLs at `:209`, `:358`, `:776`, `:877`, `:3832-3844` |
| key input | `[Console]::ReadKey` (`:2653`) |
| output | `Write-Host` × 133 |
| clock / timeouts | hard-coded 600 000 (`:481`, `:1078`), `-TimeoutSec` literals |
| filesystem root | `(Get-Location)` + `%LOCALAPPDATA%` |
| provider selection | `if/elseif` inside the loop (`:3817-3846`) |

Because there are no seams, "test the SSE parser" means "run the whole CLI against the real API".

### ENG-F3 · S1 · No error discipline: 48 silent catches, string throws, best-effort guards · `verified`

* **48 empty `catch {}`** — e.g. `:2300` (prune), `:2315` (offload failure only prints), `:4042`, `:4180`, `:4220`, `:4300`, `:4498`. Any of them can be hiding the actual cause of a user-visible failure. This is exactly how `Repair-GemmaMessages` could stop running unnoticed (`:4484` `Get-Command … -SilentlyContinue`).
* **`throw 'string'`** everywhere (`:1564`, `:1601`, `:1716`, `:202`, `:359`, …) → no `ErrorRecord`, no error id, no category, no way for a caller to distinguish "auth" from "quota" from "bug". (NET-J3 introduces typed errors; this finding is about the mechanical discipline.)
* **`$ErrorActionPreference` is never set**, so non-terminating errors (`Remove-Item` on a locked file, `Set-Content` on a protected path, `Move-Item` collision) continue silently and the CLI reports success.
* **Exit codes never set**: `exit` is not called; `$host.SetShouldExit` is not used; `-p` failures return 0.
* **No global trap / `trap` block / `finally` at script scope**, so an unhandled terminating error prints a PowerShell stack trace with file/line from inside the script — noise for a user, useless for a bug report.

### ENG-F4 · S2 · Output is `Write-Host` × 133 · `verified`

Every message, status, ticker update and error goes to the host directly (`:37`, `:3274`, `:4388-4460`, `:511`, `:4112`, …). Consequences:

* **untestable**: nothing can capture what was printed without redirecting the whole host;
* **unpipeable**: `gemma-lite.ps1 -p "x" | Out-File out.txt` captures the `Write-Host` output only on some hosts and mixes it with the ticker's `[Console]::Write` calls;
* **uncolourable-off**: `--no-color` is impossible; colour is baked into each call;
* **inconsistent destinations**: errors sometimes `Write-Host … -ForegroundColor Red`, sometimes `throw`, sometimes nothing (silent catch); success sometimes green, sometimes plain.

**Standard approach:** one `Write-GemmaOutput -Kind Human|Json|Quiet -Level info|warn|error -Text` used everywhere, with a renderer that maps `Level` → colour, drops colour when `NO_COLOR`/`--json`/redirected, and can be replaced by a capturing stub in tests.

### ENG-F5 · S2 · Duplicated logic in nine places · `verified`

| Duplicated concern | Copies |
|---|---|
| Provider/URL/payload selection | loop `:3817-3846`, fallback rebuild `:3941-3955`, `Invoke-GemmaAntigravityStream` `:1080-1100` |
| SSE parsing | NVIDIA `:520-649`, Gemini SSE `:1258-1276`, Gemini array `:1277-1295` |
| Token estimate | `:2220-2245` (trim), usage fields `:4188` |
| Input reading | `Read-GemmaLineConsole` `:2567`, `Read-Host` fallback `:2993` |
| Approval dialogs | `Test-GemmaToolApproval` `:1446`, `Confirm-GemmaDirectAction` `:1792` |
| JSON serialisation depth | 10 (`:3480`), 20 (`:3841`), 30 (`:3829`, `:3946`, `:3951`) |
| Model catalogues | `Get-GeminiModels` `:197`, `Get-GemmaNvidiaModels` `:355` |
| Command lists | `:2458`, `:3274`, `:1804` |
| Image handling | `Remove-GemmaConsumedImages` `:2020`, `ConvertTo-GemmaRequestContents` `:1949`, `:4354` |

Each pair is a place where a fix must be applied twice — the exact mechanism by which `NET-F1` (five infinite timeouts) and `SESS-F5` (dead offload) happened.

### ENG-F6 · S2 · Dead code and unused state · `verified`

* PSReadLine handler block, 90 lines, unreachable (`:2998-3086`, gate at `:2456`).
* `ShowChoices` (`:2647`) + `$script:dummy` (`:2650`).
* `$script:LastPromptTokens` (`:4188`) — written, never read.
* `$script:RemainingCliArgs` (`:26`) — computed, never read.
* `$GeminiCachedContent` (`:146`) — assigned, never sent.
* `$script:ToolMemoryCounter`-based offload — dead by construction (SESS-F5).
* `$renderedRows`, `$old` parameter of `Redraw` — computed/threaded, unused inside.

Dead code is not cosmetic here: `$LastPromptTokens` and `$RemainingCliArgs` are *the* two places where a reader would conclude "token accounting works" and "CLI args work". They are lies in the source.

### ENG-F7 · S3 · Release hygiene · `verified`

* The build id is a hand-written string in a banner (`:37`) with no changelog, no tag, no `--version` (FEAT-F13).
* `bakup/` commits a zip of an older build and a `.ps1` copy (`bakup/gemma-lite.zip`, `bakup/gemma-lite_bak_presse.ps1`) into the repo — 2 files of dead weight that Git cannot diff meaningfully and that will drift forever.
* No license header, no author, no link to the docs directory.
* No upgrade path documented (`README.md` predates this review set).

### ENG-F8 · S3 · No performance instrumentation and a few pathological loops · `verified`

* No timing anywhere except the status bar total (`:4433`).
* `Invoke-GemmaHistoryTrim` removes one element at a time and re-estimates each iteration (`:2360-2440`) → O(n²).
* `Get-GemmaToolOutput` reads the whole file per chunk (`:2326`).
* `Add-Type` compiles the native helper on first use (~1 s, `:1802`) and both WinForms assemblies are re-added per screenshot (`:3691-3692`).
* A 4K screenshot (~2-6 MB PNG → 3-8 MB base64) is embedded into the transcript on every tool round until `Remove-GemmaConsumedImages` stubs it (SESS-F2).
* No startup budget: users cannot tell whether the CLI is slow or the model is.

---

## 4. Target structure

```
gemma-lite.ps1                  # entry point: param block, arg parsing, startup, main loop
lib\
  config.ps1                    # defaults table + config.json/env/CLI precedence
  log.ps1                       # Write-GemmaOutput (Human|Json|Quiet), audit, debug
  http.ps1                      # transport (NET-J1)
  providers.ps1                 # adapters + registry (NET-J2)
  history.ps1                   # Turn model, Add/Assert/Repair/Trim (HIST-J1..J3)
  session.ps1                   # save/load/autosave (SESS-J3/J4)
  tools\
    registry.ps1                # tool table + dispatcher (EXEC-J4)
    exec.ps1                    # child-process engine (EXEC-J1)
    files.ps1                   # read_file/write_file/glob/grep/edit_file (FEAT-J1/J2, EXEC-J3)
    system.ps1                  # datetime, process, screenshot, clipboard
    web.ps1                     # quick_web/web_search
  ui\
    input.ps1                   # PSReadLine-backed reader (EDIT-J1)
    render.ps1                  # ticker, status line, colours
    approval.ps1                # A/W/D dialog + policy hook (SEC-J2, EXEC-J6)
tests\
  *.Tests.ps1                   # Pester 5
  fixtures\                     # recorded SSE/JSON bodies (needs .gitignore fix)
  mock\MockServer.ps1           # HttpListener with failure injection
```

`gemma-lite.ps1` dot-sources `lib\*.ps1` in dependency order; nothing else changes for the user (still one file to run).

---

## 5. Jobs

### ENG-J1 · Test harness, mock server, fixtures, CI, `.gitignore`

**Priority:** S1 · **Depends on:** — · **Effort:** L — **do this first**

**Steps**

1. `.gitignore`: keep `*.json`/`*.bat`, add negations `!tests/fixtures/**/*.json`, `!tests/**/*.bat`, `!.github/**`, `!docs/**/*.json`; ignore `artifacts/`, `*.tmp-edit`, `.gemma/`, `sessions/`.
2. `tests/mock/MockServer.ps1`: an `HttpListener` on `http://127.0.0.1:<port>` with switches:
   `-Mode sse|blocking|sse-then-die|stall|-first-byte-delay <s> -keepalive <s> -array-mode -no-blank-lines -status 429 -retry-after <v> -duplicate-tool-names -reasoning-field reasoning|reasoning_content`.
   It records every request (headers, body, timing) to `tests/.last-request.json` and exposes a `-RequestCount` endpoint.
3. `tests/fixtures/`: recorded bodies for NVIDIA stream, Gemini stream, Gemini array, Antigravity envelope, error bodies (400 function_response, 400 thinkingLevel, 429, 401), tool-call deltas with 1/2/3 calls.
4. `run-tests.ps1`: `Invoke-Pester -Path tests -Output Detailed -CI`; fails on 0 tests discovered.
5. `.github/workflows/test.yml`: `windows-latest`, matrix `pwsh` + `powershell` (5.1), installs Pester 5, runs `run-tests.ps1`, uploads `tests/.last-request.json` artifacts on failure.
6. Add the endpoint override plumbing this needs (`GEMMALITE_BASE_URL`, `GEMMALITE_NVIDIA_BASE_URL`, `GEMMALITE_GEMINI_BASE_URL`) — minimal version of NET-J1 step 1, so the harness can exist before the transport rewrite.
7. Write the **first three tests** that would have caught the reported bug: (a) stream that delays the first byte 700 s-equivalent via a fake clock, (b) idle stall, (c) `.sse off` blocking path. It is fine if (a)/(b) are marked `-Skip` until NET-J1 lands — the fixture and the runner are the deliverable.

**Acceptance**

1. `.\run-tests.ps1` on a clean checkout runs the suite (≥ 3 tests) and exits non-zero on failure.
2. `MockServer.ps1 -Mode sse` responds with a well-formed 3-delta stream that the CLI renders end-to-end (`gemma-lite.ps1 -p "hi"` against it, manual step).
3. A committed `tests/fixtures/nvidia-basic.sse` is tracked by git (proves the `.gitignore` negation works).
4. CI runs green on both PowerShell editions on a draft PR.
5. `tests/.last-request.json` contains the request body, headers and timestamps after a run.

**Tests:** the harness itself.
**Done:** acceptance 1–5 + the workflow badge in `README.md`.

### ENG-J2 · Split into modules without changing behaviour

**Priority:** S1 · **Depends on:** ENG-J1 · **Effort:** L

**Steps**

1. Create `lib\` per §4 with **empty** files and a load order in `gemma-lite.ps1` (`foreach ($f in $LoadOrder) { . "$PSScriptRoot\lib\$f" }`).
2. Move code in this order, one file per commit, running the suite after each: config → log → history → session → http → providers → tools → ui → main loop.
3. Use `[scriptblock]::Create()`-free plain dot-sourcing; keep all functions in script scope exactly as today (no behaviour change, no `$script:` rewrites).
4. Move the inline `function Invoke-GemmaScreenshotTool` out of the input branch (`:3687`) — this is the one *behavioural* change in this job; add a test that it is defined after startup.
5. Move the 700-line dispatch from the main loop into `Invoke-GemmaInteractiveCommand` returning an enum (`Continue`/`NotACommand`) so the loop body becomes ~40 lines.
6. Delete `bakup/` from the repo (keep it in a tag or the wiki if wanted).

**Acceptance:** `gemma-lite.ps1` still runs from any cwd; the suite passes before and after each commit; the entry file is under 400 lines; `screenshot` works from `.file` and `-p` modes; no function is defined inside another function or branch (`grep -n '^\s\+function '`).
**Tests:** smoke test that loads all `lib` files and asserts the expected function set exists.
**Done:** acceptance + a short `docs/ARCHITECTURE.md` mapping file → responsibility.

### ENG-J3 · Error discipline

**Priority:** S1 · **Depends on:** ENG-J2 · **Effort:** M

**Steps**

1. Introduce typed errors: `New-GemmaError -Kind auth|quota|param|history|transport|server|internal|usage -Message -Provider -StatusCode -RetryAfter`, thrown as an `ErrorRecord` with an id (`Gemma.<kind>`).
2. Replace all 48 empty `catch {}` with either (a) a rethrow, (b) an explicit `Write-GemmaOutput -Level warn` plus a debug log entry, or (c) a deliberate ignore comment `# ignore: <reason>` — the last one only where genuinely safe (prune, dispose).
3. Set `$ErrorActionPreference = 'Stop'` at the top of each `lib` file **and** `-ErrorAction Stop` on every cmdlet whose failure matters (writes, deletes, network).
4. Add a script-scope `trap`/`try {} catch {}` in the entry point that prints `[error] <kind>: <message>` with the hint and exits with the FEAT-J3 code, and never prints a stack trace unless `--debug`.
5. Make `-p` set a real exit code.

**Acceptance:** `grep -c 'catch *{ *}'` = 0; every `catch` either rethrows or logs at warn+; a forced failure (mock 429) exits 1 with one line and no stack trace; `--debug` adds the stack; a locked-file `Remove-Item` in a tool command surfaces as `ok=false` rather than silence.
**Tests:** `Errors.Tests.ps1` — kind mapping, no-empty-catch lint (a Pester test that greps the source!), exit codes.
**Done:** acceptance + the lint test wired into CI.

### ENG-J4 · One output layer

**Priority:** S2 · **Depends on:** ENG-J2 · **Effort:** M

**Steps**

1. Implement `Write-GemmaOutput` (Human/Json/Quiet; levels info/ok/warn/error/debug; respects `NO_COLOR`, `--json`, redirected stdout).
2. Replace the 133 `Write-Host` calls with it, preserving current colours as the default mapping.
3. The ticker and status line keep writing through `[Console]::Write` (they are position-sensitive) but must be silenced when stdout is redirected or `--json` is set.
4. Add `$script:OutputCapture` scriptblock used by tests.

**Acceptance:** `-p x` redirected to a file contains only the answer and status lines (no escape codes, verified with a byte check); `--json` writes exactly one JSON object to stdout; tests capture output without a host; `NO_COLOR=1` removes colour everywhere.
**Tests:** `Output.Tests.ps1` (capture, levels, json mode).
**Done:** acceptance + `grep -c 'Write-Host'` ≤ 10 (ticker/status only).

### ENG-J5 · Dead code, lint and naming

**Priority:** S2 · **Depends on:** ENG-J2 · **Effort:** S

**Steps**

1. Delete: PSReadLine block (`:2998-3086`), `ShowChoices`/`$script:dummy`, `$script:LastPromptTokens` (or wire it per HIST-J4), `$script:RemainingCliArgs` (or wire it per FEAT-J3), `$GeminiCachedContent`, `$renderedRows`/`$old` leftovers.
2. Add `PSScriptAnalyzerSettings.psd1` (enable `PSAvoidUsingWriteHost` warning-only at first, `PSUseApprovedVerbs`, `PSAvoidUsingEmptyCatchBlock`, `PSUseDeclaredVarsMoreThanAssignments`) and run it in CI with a ratcheting baseline file.
3. Rename the two non-Verb-Noun functions and align `$script:` capitalisation.

**Acceptance:** dead symbols gone (grep); analyzer runs in CI and reports ≤ baseline; no new analyzer warnings in a PR (ratchet enforced).
**Tests:** analyzer step in CI.
**Done:** acceptance + baseline committed.

### ENG-J6 · Performance instrumentation + startup budget

**Priority:** S3 · **Depends on:** ENG-J2 · **Effort:** S

**Steps:** wrap the main phases (startup, request, tool) in `Measure-GemmaPhase`, log to the debug log (NET-J4), and print a `[timing] startup 380 ms | request 2.4 s | tool 1.1 s` line in `.debug on`; fix the O(n²) trim (HIST-J3), the whole-file read in `get_tool_output` (SESS-J2), and cache the `Add-Type`/assembly loads; set a startup budget (e.g. < 1.5 s) as a CI assertion on a smoke run.

**Acceptance:** startup under 1.5 s on a cold cache (measured in CI smoke); `.debug on` prints the timing line; tool and request timings visible per round.
**Tests:** smoke timing test with a generous threshold.
**Done:** acceptance + numbers recorded in `docs/ARCHITECTURE.md`.

---

## 6. Program-level definition of done (restated, so this block can own it)

The program is done when, on a clean checkout:

1. `.\run-tests.ps1` is green on PS 5.1 and PS 7 with **no skips**.
2. `.sse on` and `.sse off` both work for all three providers against the mock and against the real API.
3. Ctrl+C aborts a request or a tool within 200 ms, every time, and the CLI stays alive.
4. A 30-round tool task on a real repo completes with a clean `Assert-GemmaHistory`, no orphan child processes, and a session file that reloads.
5. `gemma-lite.ps1 -p "x" --json` emits valid JSON and a correct exit code.
6. `grep` shows: 0 empty catches, 0 `Invoke-Expression` in tool paths, 0 unbounded `Invoke-RestMethod`, ≤ 10 `Write-Host`, 1 command table, 1 JSON depth helper.
7. The entry file is under 400 lines; `lib\` holds the rest; `tests\` holds ≥ 40 tests.

## 7. Out of scope

* Rewriting in C#/Python/Node. The PS 5.1 constraint is a product decision (zero-install on Windows); the structure fixes above are enough.
* Packaging as a PowerShell module with a manifest (nice-to-have after this program).
* Code signing.

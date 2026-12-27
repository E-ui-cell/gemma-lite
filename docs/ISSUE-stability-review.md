# Deep review: making `gemma-lite` a stable coding-agent CLI

**File:** `gemma-lite.ps1` (4513 LOC, single-script PowerShell 5.1 / 7 CLI)
**Reviewed at:** `199938f` on `main`
**Method:** full static read of the file. No PowerShell runtime in the review sandbox, so every claim carries `file:line` evidence; §6 gives the harness to prove each one on Windows.
**Deliverable:** 32 findings + a target architecture + a 16-job plan (J0–J15) with acceptance criteria.

**Deliberately out of scope:** secret/token hardening (token storage, redaction, DPAPI, embedded client credentials). The owner has decided the Antigravity token is short-lived and self-protected; do not reintroduce that work.

---

## 1. Executive summary

You reported one bug. It is real, and while chasing it I found the same *class* of defect in four other places: **the script has almost no notion of "a request that can be bounded, watched, and cancelled"**, and it has no notion of "a tool result that can be trusted". Everything below follows from those two gaps.

Reporting the timeout alone would have been a bad review. Here is what actually makes the CLI feel unstable:

| # | Problem | User-visible symptom | Findings |
|---|---|---|---|
| 1 | **Nothing long-running is bounded.** Streaming has one crude 600 s timer; blocking calls and tool execution have none. | Streaming dies at exactly 600 s on slow-thinking models; a network hiccup hangs forever; a long `run_powershell` hangs forever | `STREAM-01`, `STREAM-07`, `EXEC-01` |
| 2 | **Nothing long-running is cancellable.** `TreatControlCAsInput = $true` is set for the whole turn, and only the blocking waiter ever polls the keyboard. | Ctrl+C does nothing while a model thinks *or* while a tool runs. You must kill the terminal. | `STREAM-02`, `EXEC-01` |
| 3 | **The fallback path is a fake.** It can never be told apart from a hard API error, is never remembered, and can re-send `stream: true` to the blocking client. | Double generations: 2× latency, 2× tokens billed, duplicated answer text on screen | `STREAM-03`, `STREAM-04`, `STREAM-05` |
| 4 | **Tool results are lossy and uninformative.** No exit code, stderr merged into stdout, output buffered entirely in memory then cut at 20 KB, and the "tool memory / `get_tool_output`" offload can never trigger. Tools also run **inside the agent's own runspace**. | The model cannot tell success from failure, invents causes; large outputs blow up RAM then arrive truncated with nothing recoverable; a model command can rewrite the agent's own variables (e.g. flip itself to autopilot) | `EXEC-02`, `EXEC-03`, `EXEC-04`, `HIST-05` |
| 5 | **Conversation state is provider-shaped, not neutral.** Reasoning text is replayed as answer content; id-less tool pairs break the OpenAI conversion; `.loadsession` restores a different object type than the live loop. | `400`s after a provider switch or session reload; wasted prompt tokens; occasional silent history corruption | `HIST-01`, `HIST-02`, `HIST-04` |

Plus the "it looks hung" layer: the wait indicator **renders one frame and freezes** (`STREAM-08`), and there is no way at all to dump the last request/response when something fails (`CLI-06`).

The good news: this is a 4.5 k-line single file. A focused 16-job pass gets you a CLI where every network call is bounded and cancellable, every tool result is structured, and every provider shares one parser and one assembler.

---

## 2. The reported bug: root cause

### 2.1 Two facts that together explain it

```powershell
# gemma-lite.ps1:481-482  (NVIDIA streamer)   and   :1078-1079  (Gemini/Antigravity streamer)
$request.Timeout = 600000
$request.ReadWriteTimeout = 600000
```

1. `HttpWebRequest.Timeout` is a **wall-clock cap on the wait for the response headers**, and it cannot distinguish "TCP connect" from "the provider is holding the headers back until the model's first token". A 600 s thinking model on a buffering gateway hits it exactly.
2. The blocking path passes **no** `-TimeoutSec` to `Invoke-RestMethod` (`:3971-3985`), which in PS 5.1 means *infinite*. That is the entire reason `.sse off` "works".

After the headers arrive, reads are `$reader.ReadLineAsync()` (`:525`, `:1227`) and `ReadWriteTimeout` is documented for **synchronous** reads — so in practice there is no per-read timeout after the first byte, i.e. the opposite failure mode (`STREAM-07`).

### 2.2 What the user actually experiences

```
t=0       POST …:streamGenerateContent?alt=sse
t=0..600  headers withheld (xhigh-effort model emits no token)
          → the wait indicator draws ONE frame and freezes (STREAM-08)
          → Ctrl+C is swallowed (STREAM-02)
t=600     GetResponse() → WebException "The operation has timed out"
          → "[SSE] Streaming failed: …" / "[SSE] Falling back to blocking …"
t=600     the whole prompt is re-sent with stream=false, the model thinks again
t=1200    answer appears — 2× latency, 2× prompt tokens
```

Aggravating: `$script:SseStreamFailedOnce` is declared (`:185`) and **never read**, so inside a tool loop the 600 s SSE timeout is repaid on *every* round; and `Test-GemmaSseFallbackEligible` can never return `$false`, so a 401 is "retried" by re-sending an invalid request (`STREAM-03`).

### 2.3 Why it is systematic, not bad luck

* `$MIRA_MAX_OUTPUT_TOKENS = $null` (`:55`) → no `max_tokens` is ever sent. `docs/NIM-QUIRKS.md` §2 says reasoning models need ≥ 8192 to avoid truncation; when reasoning eats the budget you get `finish_reason=length` and an **empty answer**, which the streaming path reports as `"SSE stream produced no output."` (`:3925`) — a misleading message for a completely different problem (`PAY-02`).
* `.effort xhigh` is downgraded to `high` for NVIDIA (`:443`), so the CLI cannot even reach the level you asked for (`PAY-01`).

---

## 3. Findings

Severity: **P0** blocks the report · **P1** wrong result or silent double cost · **P2** robustness/UX · **P3** hygiene. "verify" = needs one empirical check, reasoning is in the text.

### 3.1 Streaming transport

| ID | Sev | Finding | Evidence |
|---|---|---|---|
| **STREAM-01** | P0 | Hard-coded 600 s `Timeout` + `ReadWriteTimeout`, no separation of first-byte / idle / total budgets, no config knobs. First byte after 600 s ⇒ `WebException`; blocking path has no timeout at all. | `:481-482`, `:1078-1079`, `:3971-3985` |
| **STREAM-02** | P0 | Ctrl+C is dead during a stream: `TreatControlCAsInput = $true` covers the whole request block, and the only keyboard poll lives in the *blocking* waiter. | `:3860-3866`, `:4009-4020`, `:4490` |
| **STREAM-03** | P0 | Fallback logic is non-functional in three ways: (a) streamers `throw "<string>"`, so `Test-GemmaSseFallbackEligible`'s `.Response` probe always yields `$null` ⇒ always "eligible"; (b) `$streamFallback` (`:3907`,`:3937`) and `$script:SseStreamFailedOnce` (`:185`) are write-only; (c) the "no fallback attempted" branch (`:3956-3958`) still falls into the blocking block (`:3960`) **with the un-rebuilt `stream: true` payload** ⇒ NVIDIA returns SSE text to `Invoke-RestMethod` ⇒ *"No candidates returned. Possible safety filter block or malformed context."* | `:448-462`, `:511`, `:1114`, `:3906-3960`, `:4202-4206` |
| **STREAM-04** | P1 | A response that consists only of `tool_calls` (normal for fast instruct models) is classified as an empty stream ⇒ the whole generation is silently re-run in blocking mode. | `:3923-3925` |
| **STREAM-05** | P1 | No "output already emitted" guard: when a stream dies mid-answer the fallback re-runs the prompt and the console shows the old fragment plus a fresh full answer. `$printedAnswer`/`$printedReason` are computed and never read. | `:519-520`, `:577-580` |
| **STREAM-06** | P1 | NVIDIA usage is never requested (no `stream_options = @{ include_usage = $true }`), so `$usage` stays `$null` ⇒ `usageMetadata` null ⇒ status bar always `↑ 0 ↓ 0` and the context-budget logic loses its only ground truth. | `:432`, `:555`, `:651-700`, `:4433` |
| **STREAM-07** | P1 | Pending `ReadLineAsync()` is not cancelled before `$reader.Dispose()`; `$request.Abort()` is never called on any exit path; `$streamSpinnerTask.Result` surfaces a raw `AggregateException` ("One or more errors occurred") instead of the real cause. Also: after the first byte there is effectively **no read timeout** (async reads ignore `ReadWriteTimeout`). | `:525-550`, `:610`, `:1242-1256`, `:1300` |
| **STREAM-08** | P2 | The wait indicator is broken, not just weak: `$streamSpinnerActive` latches `$true` at `:535` while the render guard requires `-not $streamSpinnerActive` (`:533`) ⇒ exactly one frame is drawn and the elapsed seconds never tick. It also stops at the first *line* (even a `:` keep-alive) and there is no liveness counter while tokens flow. `Start-Sleep -Milliseconds 150` is hard-coded and ignores `$MIRA_SPINNER_INTERVAL_MS`. | `:525-550`, `:1227-1250` |
| **STREAM-09** | P2 | Streamed tool-call assembly is naive: `$entry.name += …` duplicates the name if a gateway repeats it per delta; entries keyed by `[string]$tcDelta.index` are later `Sort-Object`-ed as strings (`"10" < "2"`); a bad argument JSON silently becomes `@{}` so the tool executes with no arguments. | `:590-606`, `:626`, `:671-674` |
| **STREAM-10** | P2 | Gemini/Antigravity SSE dispatch waits for a blank line; a proxy that omits it buffers the whole answer. `data: [DONE]` is checked inside `$processChunk` instead of terminating the loop. The no-`alt=sse` "pretty JSON array" parser is a second, untested code path (brace-depth state machine) that exists only for one endpoint. | `:1255-1276`, `:1152`, `:1277-1295` |
| **STREAM-11** | P2 | Per-call stream state is parked in **script scope** (`$script:_agyReason`, `_agyAnswer`, `_agyCalls`, `_agyUsage`, `_agyFinish`, `_agyGrounding`, `_agySig`, `_agyPrinted*`) so the streamer is not re-entrant and the error path (`throw` from inside `$processChunk`) bypasses the caller's structure. | `:1119-1135`, `:1287-1330` |
| **STREAM-12** | P2 | Machine-readable modes still stream: `-e`/`-p` get the DarkGray ticker, the spinner and Cyan answer written to the console while the *cleaned* reply (`$reply`, fence-stripped at `:4420`) is never printed in the streamed branch. `-e "…" \| clip` therefore receives ticker/spinner text instead of a command. | `:4420`, `:4454-4460` |

### 3.2 Tool execution

| ID | Sev | Finding | Evidence |
|---|---|---|---|
| **EXEC-01** | P0 | Tool execution is uninterruptible, unbounded and runs **in the agent's own runspace**: (a) `TreatControlCAsInput = $true` covers the tool switch, so Ctrl+C cannot break a hung command; (b) there is no command timeout; (c) output is fully materialised by `Out-String` *before* truncation, so `Get-ChildItem C:\ -Recurse` can allocate GBs; (d) `Invoke-Expression` runs in the script's session state, so a model-issued command can read or rewrite the agent's own variables (`$script:ExecutionPermission = 'autopilot'`, `$script:CurrentTurnAllowAll = $true`, `$Contents.Clear()`), i.e. bypass its own approval gate. | `:1579-1584`, `:3860-3866`, `:4200-4340`, `:4490` |
| **EXEC-02** | P1 | Tool results carry no exit code and no stream separation: `Invoke-Expression $Command *>&1 \| Out-String` merges stderr into stdout and drops `$LASTEXITCODE`, so the model cannot distinguish success from failure and routinely hallucinates the cause. Standard shape is `@{ ok; exit_code; stdout; stderr }`. | `:1582-1583` |
| **EXEC-03** | P1 | The whole tool-memory feature is unreachable: the offload threshold is 200 000 bytes (`:91`) but `run_powershell` output is hard-truncated to 20 000 chars first (`:82`, `:1583`), so `Save-GemmaToolOutput` never fires for it; `quick_web` returns a bare string, so its `.output` probe is always `$null` (`:4301`). Net: `get_tool_output` has nothing to page through, and `$MIRA_MAX_COMMAND_OUTPUT_CHARS` (`:83`) is defined and never used. | `:82-83`, `:91`, `:1583`, `:2283-2318`, `:4294-4305` |
| **EXEC-04** | P2 | Approval gate: **Enter = allow** (`:1425`) while the hint text says "(press a key, no Enter)" and Enter is the REPL submit key — a reflexive Enter executes a destructive `run_powershell`/`edit_file`. `Escape`/Ctrl+C = deny. | `:1410-1445`, `:1462-1500` |
| **EXEC-05** | P3 | `edit_file`: temp file `"$full.tmp-edit"` is left behind when the move fails, `Move-Item -Force` is not atomic on Windows, and "workspace boundary = current directory" is not stated to the model, so edits outside the launch dir fail with a confusing message. | `:3128-3190` |

### 3.3 History, context and provider mapping

| ID | Sev | Finding | Evidence |
|---|---|---|---|
| **HIST-01** | P1 | Reasoning text is replayed to providers. The stored model turn is `thought + answer` joined (`:4388`, `:4477`); `ConvertTo-GemmaNvidiaPayload` turns every text part into assistant `content` (`:388`, `:411-414`), so chain-of-thought is re-sent on every following round (wasted tokens, and some gateways reject `reasoning_content` echoed as content). For Gemini, `thoughtSignature` is captured only for `functionCall` parts (`:1180-1190`) — replaying thought parts without their signature is a known 400 source on Gemini 3 ("verify"). Standard: never replay reasoning; replay provider signatures only. | `:388`, `:411-414`, `:4388`, `:4477`, `:1180-1190` |
| **HIST-02** | P1 | Id-less tool pairs break the OpenAI conversion and the repair pass: (a) `tool_call_id = [string]$fr.id` (`:408`) becomes `""` when the Gemini call had no id — OpenAI-compatible APIs reject an empty `tool_call_id`; (b) ids minted as `call_<n>` (`:396-397`) are **never written back** to the matching `functionResponse`; (c) `Repair-GemmaMessages` mints GUIDs into a local set (`:3206-3207`) and then treats the id-less response as an orphan and **drops it** (`:3220-3223`). Consequence: `.model antigravity:…` → tool rounds → `.model nvidia:…` (or a `.loadsession` of such a session) 400s, and repaired history loses results. | `:396-408`, `:3192-3282`, `:4346-4347` |
| **HIST-03** | P1 | Tool-output bounding can drop data the model just asked for: only the newest 6 `functionResponse`s are sent verbatim and the rest are cut to 2 000 chars (`:88-89`, `:2103-2172`). With parallel tool calls, a result from the *current* round is truncated before the model has read it. Token estimation is `chars/4` everywhere (`:2418`, `:2406-2445`) which over-counts base64 image data and under-counts CJK; and because usage is missing in streaming (`STREAM-06`) there is no correction signal. | `:88-89`, `:2103-2172`, `:2418-2445` |
| **HIST-04** | P2 | `.loadsession` restores `PSCustomObject` graphs into code that expects `IDictionary` in places (guards are inconsistent, e.g. `:2361-2372` vs `:3210-3224`), so behaviour depends on whether the session was loaded or typed; `ConvertTo-Json -Depth 10` (`:3476`) can silently flatten nested tool payloads. | `:3464-3485`, `:2361-2372` |
| **HIST-05** | P2 | Session/history duplication: `.save` writes code blocks to `gemcode_N.<ext>` in the cwd (silently overwriting previous ones) while `.exportsession` writes the whole history; there is no single "session file" concept, no schema version field, and no size guard, so a screenshot-heavy session exports tens of MB of base64. | `:3088-3126`, `:3464-3485` |

### 3.4 Payloads and provider parameters

| ID | Sev | Finding | Evidence |
|---|---|---|---|
| **PAY-01** | P1 | `.effort xhigh` and `max` are silently downgraded to `high` for NVIDIA, although `.effort` advertises them and `docs/NIM-QUIRKS.md` §2 lists them as valid. The requested reasoning depth is unreachable. | `:443-445`, `:1904-1916` |
| **PAY-02** | P1 | No default `max_tokens` for reasoning runs and **no handling of `finish_reason = length` / `finishReason = MAX_TOKENS`** anywhere; the resulting empty answer is reported as "SSE stream produced no output" / "No candidates returned". | `:55`, `:440`, `:651-660`, `:4202-4212` |
| **PAY-03** | P2 (verify) | Gemini-3 `thinkingLevel` is fed `MEDIUM` (`.effort medium`) and `NONE` (`.effort off`) by the `default`/`off` arms; the Gemini 3 enum is `LOW`/`HIGH` only, so these likely 400. Verify once against the live API, then clamp. | `:2213-2222` |
| **PAY-04** | P3 | No capability fallback: a gateway that rejects `reasoning_effort` / `stream_options` / `chat_template_kwargs` with 400 gets no retry without the offending field. | `:3960-3995` |

### 3.5 CLI surface, config and input

| ID | Sev | Finding | Evidence |
|---|---|---|---|
| **CLI-01** | P1 | One-shot `-p` is not scriptable: the answer is printed with `Write-Host` (`:4468`) — the host stream, not stdout — while `-e` correctly uses `[Console]::Out.WriteLine` (`:4462`). There is no `exit`/`$LASTEXITCODE` anywhere, so `$r = & .\gemma-lite.ps1 -p "hi"` is always `$null` and every failure still exits 0. | `:4454-4470`, `:4487`, `:4506` |
| **CLI-02** | P2 | `.model <text>` performs a **full network catalogue fetch** to resolve a shorthand (`:233-253` → `Get-GeminiModels`/`Get-GemmaNvidiaModels`), with no timeout on the Gemini path (`:209`) — so `.model 3f` can block for minutes and fails entirely offline. | `:209`, `:233-253` |
| **CLI-03** | P2 | No per-model capability registry: reasoning parameters are chosen by regex on the model id (`gemini[-.]?3`, `gemini[-.]?2.5`, `:2211-2232`), tool support is assumed, and unknown models get no params at all. Adding a model means editing control flow. | `:2211-2232`, `:3767-3790` |
| **CLI-04** | P2 | Hand-rolled line editor (`Read-GemLineConsole`, ~400 lines) replaces PSReadLine (`$script:UsePSReadLine = $false`, `:2456`; the PSReadLine handler block at `:2998+` is dead). It captures `$row = [Console]::CursorTop` once (`:2572`) and recomputes rows from `String.Length` (UTF-16 units), so console resize, scrollback, wrap and any wide/CJK/emoji input corrupt the display; there is no Ctrl+D/EOF, no Ctrl+L, no history persistence. | `:2456`, `:2567-2980`, `:2998+` |
| **CLI-05** | P3 | Dead/contradictory config: `$MIRA_MAX_COMMAND_OUTPUT_CHARS` never used; `$MIRA_MAX_TOOL_ROUNDS = 9932` effectively disables the loop guard (`:81`, `:3804-3806`); 20+ `$MIRA_*` knobs are never validated and there is no way to print the effective configuration. | `:81`, `:83`, `:88-91`, `:3804` |
| **CLI-06** | P2 | No observability: no `.debug` command, no request/response dump, no timings, no error log. This is precisely why the 600 s bug needed source reading instead of a 10-second look at the last request. | whole file |

---

## 4. Target architecture (proposal — you are free to replace the current one)

The current file interleaves transport, provider quirks, rendering, tool execution, approval and history mutation in one 1 000-line loop. That is why one timeout bug has eight cousins. Six separations fix it, each one independently shippable.

### 4.1 One neutral request, one neutral result

```powershell
# What the rest of the script talks to. Nothing here knows about providers.
$Request = @{
    System    = 'string'
    Messages  = @( @{ role='user'|'assistant'|'tool'|'system'
                      text=''; reasoning=''      # reasoning is NEVER sent back (HIST-01)
                      toolCalls=@(@{ id; name; arguments }); toolCallId=''; name=''
                      images=@(@{ mime; data }); signature='' } )   # signature: Gemini only
    Tools     = @(@{ name; description; parameters })
    Sampling  = @{ temperature; maxTokens; topP; stop }
    Reasoning = @{ effort='off'|'low'|'medium'|'high'|'xhigh'|'max' }
}
$Result = @{ Text=''; Reasoning=''; ToolCalls=@(…); FinishReason='stop'|'length'|'tool_calls'|…;
             Usage=@{ prompt; completion; total }; Raw=$null }
```

Adapters: `ConvertTo-NvidiaBody`, `ConvertTo-GeminiBody`, `ConvertTo-AntigravityEnvelope`, `ConvertFrom-*Events`. One rule: **provider→IR on the way in, IR→provider on the way out, nothing else.**

### 4.2 One transport with explicit budgets

Replace `HttpWebRequest` with `HttpClient` + `HttpCompletionOption.ResponseHeadersRead` (PS 5.1: `Add-Type -AssemblyName System.Net.Http`), one reused client, `Timeout = InfiniteTimeSpan`, and per-request `CancellationTokenSource`:

```powershell
$MIRA_HTTP = @{
    FirstByteSec = 900   # headers + first streamed byte (thinking models)
    IdleSec      = 600   # max silence between chunks, reset by every chunk incl. ": keep-alive"
    TotalSec     = 0     # 0 = no cap
    BlockingSec  = 1800  # non-stream calls were unbounded (STREAM-01, CLI-02)
}
```

Semantics to implement, in this order: `FirstByteSec` until the first byte, then `IdleSec` reset on every read, then optional `TotalSec`; a dead socket is still reported by the OS/DNS long before those budgets. **Never** rely on `HttpWebRequest.Timeout` or `ReadWriteTimeout` again.

### 4.3 One cancellable operation, used everywhere

A single `$script:Cancel = @{ Requested=$false; Reason='' }` + `Test-CancelRequested` that polls `[Console]::KeyAvailable` for Ctrl+C. The stream reader, the blocking waiter **and the tool runner** all call it in their wait loops. Ctrl+C semantics: cancel the current operation, roll back the turn, print `[cancelled]`, back to the prompt (not exit).

Consequence: `[Console]::TreatControlCAsInput` must be scoped to the *input prompt only* (`Read-GemLine` / approval dialog), never around request/tool execution (`STREAM-02`, `EXEC-01`).

### 4.4 One SSE parser

`Read-SseEvents -Stream -OnEvent -Cancel` — byte-buffered, spec-correct, provider-agnostic: handles `CRLF|LF|CR`, multi-line `data:`, `event:`, `id:`, comments (keep-alives reset the idle timer), `[DONE]`, a max event size, and chunk boundaries splitting a line. Adapters only decode the JSON payload. Delete the brace-depth JSON-array fallback (`STREAM-10`); if one endpoint really needs it, wrap it as a *second event source* that yields the same events.

### 4.5 One tool pipeline

```powershell
$script:ToolRegistry = @{
    run_powershell = @{
        Mutating = $true
        Run = {
            param($args, $Cancel)
            Invoke-ChildPowerShell -Command $args.command -TimeoutSec 120 `
                -MaxOutputChars 200000 -Cancel $Cancel -Cwd (Get-Location).Path
        }
    }
    # …
}
```

* Tools run in a **child runspace/process** → they cannot touch agent state (`EXEC-01d`), they can be `Stop()`-ed (cancellation), and they can be time-bounded.
* Every result is `@{ ok; exit_code; stdout; stderr; truncated; artifact_id; cwd }` (`EXEC-02`).
* The cap is enforced **while reading** (append line by line, stop at the cap and set `truncated`), not after `Out-String` (`EXEC-01c`).
* Offload threshold strictly below the hard cap, e.g. cap 200 KB / offload above 32 KB, so `get_tool_output` always has something to page (`EXEC-03`).
* Approval derives from registry metadata (`Mutating`), so read-only tools never prompt and the gate cannot drift.

### 4.6 One history owner

`$History` (the neutral `Messages` array) is the only source of truth. Turns are appended/trimmed through `Add-Turn`, `Repair-History`, `Compact-History`, `Save-Session`, `Load-Session`, all of which operate on the neutral shape:

* reasoning stored, **never replayed**; provider `signature` kept alongside for Gemini (`HIST-01`);
* tool pairing by id when present, by order otherwise, **and ids written back** when minted (`HIST-02`);
* one session file with `schemaVersion`, size-guarded, `.save` = session file (`HIST-04`, `HIST-05`);
* budget from real usage when available (`STREAM-06`) and a language-aware estimator otherwise (`HIST-03`).

### 4.7 CLI contract (make it behave like a tool)

```
-p, --prompt   answer to STDOUT (single Write-Output/Console::Out), never streamed to console
-e, --command  command to STDOUT, fences stripped, tools disabled, never streamed
    --json     one JSON envelope on stdout: { text, usage, model, tool_calls, error }
exit codes     0 ok · 1 API/transport error · 2 tool denied · 130 cancelled
```

This is what makes it usable from another agent, a test, or a pipeline (`CLI-01`, `STREAM-12`).

---

## 5. Job list

Order = dependency order. Each job is independently shippable and verifiable with §6 (no API credits required once J0 lands).

### J0 — P0 — Test harness (do this first)

**Why** nothing in the repo can be verified without spending tokens, and every job below needs it.
**Do**

1. Add endpoint overrides read from env, defaulting to production: `MIRA_NVIDIA_BASE_URL`, `MIRA_GEMINI_BASE_URL`, `MIRA_ANTIGRAVITY_BASE_URL` (used at `:3832`, `:3839`, `:3844`).
2. Add `tools/mock-sse.ps1` (§6.1) and `tests/` with Pester 5.
3. Add `.github/workflows/test.yml` (or a `run-tests.ps1`) that runs Pester — the repo currently has no CI at all.

**Done when** `Invoke-Pester` passes the three placeholder tests and a manual run against the mock produces a streamed answer.

### J1 — P0 — Bounded, observable streaming (`STREAM-01`, `STREAM-07`, `STREAM-08`)

**Do** implement §4.2 and §4.3 for streaming. Minimum patch if you keep `HttpWebRequest` for now:

```powershell
$request.Timeout = if ($MIRA_HTTP.FirstByteSec -gt 0) { [int]($MIRA_HTTP.FirstByteSec * 1000) } else { 3600000 }
$request.ReadWriteTimeout = 2147483647      # off; the watchdog below owns all limits
$request.AllowReadStreamBuffering = $false  # missing in the NVIDIA path, present in the other
$request.KeepAlive = $false
```

then replace the `Start-Sleep 150` spin (`:532-539`, `:1234-1241`) with a sliced wait that (i) enforces first-byte → idle → total, (ii) resets the idle timer on **every** line including `:` keep-alives, (iii) renders a status line that keeps ticking (`· 182.4s · last data 3.1s · 412 KiB`), (iv) unwraps `AggregateException`, (v) calls `$request.Abort()` on any exit, (vi) cancels the pending read before disposing. Keep the status line running until the first *content/reasoning* delta, not the first line.

**Done when** (all four against the mock)
1. 700 s silence before the first byte with defaults → no failure, status line ticking.
2. `FirstByteSec = 5` → explicit first-byte error, no bare `WebException`.
3. `IdleSec = 5` while the server sends `: keep-alive` every 2 s → no timeout.
4. Stall after the first frame → terminates within `IdleSec + 1 s` (today: hangs forever).

### J2 — P0 — Cancellation everywhere (`STREAM-02`, `EXEC-01a`)

**Do** implement `$script:Cancel` (§4.3). Poll it in the stream wait loop, the blocking waiter, and the tool runner. Scope `TreatControlCAsInput` to input prompts only (`:2569`, `:1421`) and delete the request-scoped pair at `:3863`/`:4490`. On cancel: `$request.Abort()` / child `Stop()`, `Rollback-MiraTurn`, print `[Request cancelled]`, `$toolLoop = $false`, no fallback.
**Done when** Ctrl+C during a stream aborts in <200 ms with rollback; Ctrl+C during a 60 s `run_powershell` aborts the command and returns `{ ok=false; error='cancelled by user' }` to the model; `Get-Content` at the prompt still behaves as today (regression).

### J3 — P0 — Honest fallback, no duplicate generation (`STREAM-03`, `STREAM-04`, `STREAM-05`)

**Do**

1. Stop throwing strings. Declare one failure type and give the router a `Kind`:

```powershell
class GemmaRequestException : System.Exception {
    [string]$Kind        # 'http' | 'transport' | 'cancel' | 'empty'
    [int]$StatusCode
    [bool]$OutputEmitted
    GemmaRequestException([string]$kind, [string]$message) : base($message) { $this.Kind = $kind }
}
```

2. Router rules: `cancel` → rollback, no retry. `http` → print status+body, **no** retry (a blocking request fails identically). `transport` **and** nothing printed → rebuild payload with `stream = $false`, retry once. `transport` **and** text printed → do not re-send; append `[stream interrupted]` and end the round.
3. Rebuild the blocking payload on **every** path (`:3941-3955` currently guards only one branch) and assert `stream = $false` before serialising.
4. Wire `$script:SseStreamFailedOnce`: set on the first `transport` failure, print `[SSE] streaming disabled for this session (.sse on to re-arm)`, skip streaming while set, reset in the `.sse on` handler (`:3426`).
5. "Empty" = no text **and** no reasoning **and** no tool calls.

**Done when** mock server request-counter shows: 401 → 1 request · reset before output → 2 requests, one answer · reset mid-answer → 1 request, partial text + notice · tool-only response → 1 request, tool executed · failure in tool round 1 → round 2 goes straight to blocking, notice printed once.

### J4 — P1 — Tool execution: child runspace, exit codes, streamed cap, timeout (`EXEC-01`, `EXEC-02`)

**Do** run tools via `[PowerShell]::Create()` + `BeginInvoke()` in a fresh runspace with its own `SessionState` (no access to script variables), `Stop()` on cancel or timeout, and results as `@{ ok; exit_code; stdout; stderr; truncated; cwd }`. Enforce `MaxOutputChars` while reading (data-added handler or a line loop), keep `stderr` separate, and report `$LASTEXITCODE` for native commands.
**Done when** `Get-ChildItem C:\ -Recurse` returns within the cap and TimeoutSec without exploding memory; `cmd /c exit 3` reports `ok=false, exit_code=3`; `Write-Error 'x'` lands in `stderr`, not `stdout`; a command that sets `$script:ExecutionPermission='autopilot'` has no effect on the agent.

### J5 — P1 — Make tool memory real (`EXEC-03`, `HIST-05`)

**Do** offload above `OffloadAboveBytes` (suggest 32 KB) to disk with an `artifact_id`, return a summary + `get_tool_output` hint; cut the in-context copy to ~4 KB head + 2 KB tail. Keep only the newest `KeepCount` responses verbatim **per round** so a parallel round is never truncated before the model reads it. Delete `$MIRA_MAX_COMMAND_OUTPUT_CHARS` or use it as the hard cap.
**Done when** a 5 MB `run_powershell` output produces a summary whose `get_tool_output` round-trip returns the middle bytes; parallel 8-tool round keeps all 8 results intact.

### J6 — P1 — Usage and budget signal (`STREAM-06`, `HIST-03`)

**Do** add `stream_options = @{ include_usage = $true }` to the NVIDIA payload when streaming; capture the final usage frame (already handled at `:555`); cache a `stream_options`-unsupported flag on 400 and retry once without it. Show `↑ / ↓` in streaming mode. Feed observed usage into the budget estimator (scale factor), and count image base64 as `bytes/3` tokens rather than `chars/4`.
**Done when** streamed and blocking runs of the same prompt report the same `↑ / ↓` (±2 %); status bar is non-zero while streaming; budget warning fires at the right order of magnitude for a 100 KB image.

### J7 — P1 — Reasoning fidelity (`PAY-01`, `PAY-02`, `PAY-03`)

**Do** map `xhigh → 'xhigh'`, `max → 'max'` for NVIDIA; keep `off → 'none'`. Clamp Gemini-3 `thinkingLevel` to `LOW`/`HIGH` (verify `MEDIUM`/`NONE` first, record the result in a comment). Default `maxTokens` to 32768 when effort ≥ high and the user left it null. Handle `finish_reason = 'length'` / `finishReason = 'MAX_TOKENS'` in all three paths with a dedicated message: `[Output budget exhausted while thinking — raise $MIRA_MAX_OUTPUT_TOKENS or lower .effort]`.
**Done when** a captured payload shows `"xhigh"`; a length-truncated run gives that message instead of "empty stream"; `.effort medium` on a Gemini-3 model either works or names the clamped value it sent.

### J8 — P1 — History hygiene (`HIST-01`, `HIST-02`)

**Do** store reasoning separately and never replay it (`ConvertTo-GemmaNvidiaPayload` must skip `thought` parts, `:388`); keep Gemini `thoughtSignature` next to thought parts and replay it only when present. Pair tool calls/responses by id, else by order, and **write minted ids back** into both sides (`Repair-GemmaMessages` `:3192-3282`, `ConvertTo-GemmaNvidiaPayload` `:396-408`); never emit an empty `tool_call_id`.
**Done when** a Pester test over a synthetic Antigravity history (2 id-less calls + 2 id-less responses) survives repair + NVIDIA conversion with zero drops and no empty ids; a live 2-round tool conversation switched antigravity→nvidia returns 200.

### J9 — P1 — Scriptable CLI (`CLI-01`, `STREAM-12`)

**Do** implement §4.7: `-p`/`-e` write exactly one thing to stdout via `[Console]::Out` / `Write-Output`, never stream-render, never print the ticker/spinner; `--json` envelope; exit codes 0/1/2/130.
**Done when** `$r = & .\gemma-lite.ps1 -p "say hi"; $LASTEXITCODE` returns text and 0; a 401 returns 1 with the error on stderr; `-e "open settings" | Set-Clipboard` yields one clean command.

### J10 — P2 — One SSE parser, one assembler (`STREAM-09`, `STREAM-10`, `STREAM-11`)

**Do** implement §4.4 + tool-delta accumulation per spec: index-keyed, name set once (append only genuine continuations), numeric ordering, arguments JSON validated before execution (invalid → feed a `error` tool result back to the model, never execute with `@{}`). Delete the brace-depth array parser or wrap it as an event source. Replace the `$script:_agy*` state with a per-call `$state` hashtable passed into the decoder.
**Done when** the mock's `-NoBlankLines`, `-RepeatName`, `-BadArgs`, `-ArrayMode` variants all render live and assemble correctly; two nested stream calls do not share buffers.

### J11 — P2 — Provider adapter + capability registry (`CLI-02`, `CLI-03`, `PAY-04`)

**Do** introduce §4.1's IR and per-provider converters; delete provider branching from the main loop. Add a small model table (`context`, `tools`, `reasoningParam`, `thinkingLevels`, `supportsStreamUsage`) consumed by payload builders, with a `$null` entry meaning "unknown — send nothing". Resolve `.model` shorthands against a **cached** catalogue (TTL, no network when the cache is warm) and add timeouts to the catalogue fetches (`:209`). One-shot capability retry: on 400 naming a param, drop it and retry once.
**Done when** adding a model requires only a table row; `.model 3f` works offline from cache; a 400 mentioning `reasoning_effort` produces one retry and then a normal answer.

### J12 — P2 — Input that does not corrupt itself (`CLI-04`)

**Do** either (a) delete the custom editor and use PSReadLine (`[Microsoft.PowerShell.PSConsoleReadLine]::ReadLine($Host,$null,[ref]$buff)` with the existing key handlers at `:2998+`), or (b) keep it and fix: relative cursor math instead of a captured `$row` (`:2572`), display width for CJK/emoji, redraw on `Console.WindowWidth` change, Ctrl+D/EOF, Ctrl+L, history file. Option (a) is one afternoon and removes ~400 lines; it is the standard approach for a PowerShell CLI.
**Done when** pasting a 3-line UTF-8 block with Cyrillic and an emoji, resizing the window mid-line, and pressing Home/End/Up/Down never leaves artefacts; Ctrl+D exits cleanly.

### J13 — P2 — Observability (`CLI-06`)

**Do** add `.debug on|off` and `--debug` that log to `%LOCALAPPDATA%\GemmaLite\debug.log`: request URL + body (API key fields masked as `***` — masking, not "security work"), response status + first/last frame, phase timings (`connect`, `first-byte`, `stream-end`, `tools`), and the exception chain. Add `.config` printing the effective configuration (§CLI-05).
**Done when** the 600 s scenario can be diagnosed from the log alone, and `.config` shows every knob with its source (default/env/command).

### J14 — P2 — Approval gate correctness (`EXEC-04`)

**Do** Enter = deny, `a` = allow once, `w` = allow all for this turn, `d`/Escape = deny; rewrite the hint text to match. Reset `CurrentTurnAllowAll` at the start of every turn (already done at `:3681` — keep) and **never** auto-approve a `Mutating` tool.
**Done when** Enter denies, `a` allows exactly one call, `w` allows the rest of the turn and the next turn prompts again.

### J15 — P3 — Cleanup and dead code (`CLI-05`, `EXEC-05`, `HIST-04`, `HIST-05`)

**Do** delete/gate dead knobs (`$MIRA_MAX_COMMAND_OUTPUT_CHARS`), lower `$MIRA_MAX_TOOL_ROUNDS` to something like 24, drop the bare `save` alias and the unused PSReadLine branch, make `edit_file` write to a unique temp + `File.Replace` and state the workspace boundary in the tool description, add `schemaVersion` + size guard to session files, and fix `Save-GeminiCodeBlocks` clobbering the automatic `$matches` variable (`:3092`).
**Done when** `Select-String` finds no unreferenced `$MIRA_*` knob, an aborted `edit_file` leaves no `.tmp-edit`, and `.exportsession` on a screenshot-heavy session stays under the guard (with a clear message).

---

## 6. Test harness

### 6.1 `tools/mock-sse.ps1`

Dev-only `HttpListener` that speaks both OpenAI-style and Gemini-style SSE, so nothing below needs a real key. Copy-paste ready:

```powershell
param(
    [int]$Port = 8787,
    [int]$FirstByteDelaySec = 0,      # simulate a long-thinking model (the 600 s case)
    [int]$FrameDelaySec = 1,
    [int]$Frames = 5,
    [int]$KeepAliveEverySec = 0,      # emit ": keep-alive" comments while "thinking"
    [switch]$NoBlankLines,            # SSE frames without the terminating blank line
    [switch]$ToolOnly,                # response carries only a tool call
    [switch]$RepeatName,              # repeat function.name in every delta
    [switch]$BadArgs,                 # stream invalid JSON arguments
    [switch]$ResetAfterFirstFrame,    # connection reset mid-answer
    [switch]$ArrayMode,               # Gemini pretty-printed JSON array (no alt=sse)
    [switch]$RequireUsageOption,      # 400 unless stream_options.include_usage is present
    [int]$Status = 200                # any non-200 to simulate a rejected request
)
$l = New-Object System.Net.HttpListener
$l.Prefixes.Add("http://127.0.0.1:$Port/"); $l.Start()
Write-Host "[mock-sse] http://127.0.0.1:$Port/"
$n = 0
while ($true) {
    $ctx = $l.GetContext(); $n++
    $body = (New-Object System.IO.StreamReader($ctx.Request.InputStream)).ReadToEnd()
    Write-Host "[mock-sse] #$n $($ctx.Request.HttpMethod) $($ctx.Request.Url.PathAndQuery) $($body.Length)B"
    if ($Status -ne 200) {
        $ctx.Response.StatusCode = $Status
        $ctx.Response.ContentType = 'application/json'
        $b = [Text.Encoding]::UTF8.GetBytes((@{ error = @{ code = $Status; message = "mock $Status" } } | ConvertTo-Json -Depth 5))
        $ctx.Response.OutputStream.Write($b, 0, $b.Length); $ctx.Response.Close(); continue
    }
    if ($RequireUsageOption -and $body -notmatch 'include_usage') { $ctx.Response.StatusCode = 400; $ctx.Response.Close(); continue }
    $ctx.Response.ContentType = if ($ArrayMode) { 'application/json' } else { 'text/event-stream' }
    $ctx.Response.SendChunked = $true
    $w = New-Object System.IO.StreamWriter($ctx.Response.OutputStream); $w.AutoFlush = $true; $w.NewLine = "`n"
    $waited = 0
    while ($waited -lt $FirstByteDelaySec) {
        $slice = if ($KeepAliveEverySec -gt 0) { [Math]::Min($KeepAliveEverySec, $FirstByteDelaySec - $waited) } else { $FirstByteDelaySec - $waited }
        Start-Sleep -Seconds $slice; $waited += $slice
        if ($KeepAliveEverySec -gt 0 -and $waited -lt $FirstByteDelaySec) { $w.WriteLine(': keep-alive') }
    }
    if ($ArrayMode) { $w.WriteLine('[') ; $w.WriteLine('  {') }
    for ($i = 0; $i -lt $Frames; $i++) {
        if ($ToolOnly) {
            # name arrives once; -RepeatName simulates gateways that resend it in every delta
            $fn = @{ arguments = if ($BadArgs) { '{"broken": ' } else { '{}' } }
            if ($i -eq 0 -or $RepeatName) { $fn.name = 'get_current_datetime' }
            $delta = @{ tool_calls = @(@{ index = 0; id = 'call_1'; type = 'function'; function = $fn }) }
        } else { $delta = @{ content = "tok$i " } }
        $frame = @{ id = 'mock'; choices = @(@{ index = 0; delta = $delta }) } | ConvertTo-Json -Depth 8 -Compress
        if ($ArrayMode) { $w.WriteLine('    ' + $frame + $(if ($i -lt $Frames - 1) { ',' } else { '' })) }
        else {
            $w.WriteLine("data: $frame")
            if (-not $NoBlankLines) { $w.WriteLine('') }
            if ($KeepAliveEverySec -gt 0) { $w.WriteLine(': keep-alive') }
        }
        if ($i -eq 0 -and $ResetAfterFirstFrame) { $ctx.Response.Abort(); break }
        Start-Sleep -Seconds $FrameDelaySec
    }
    if (-not $ResetAfterFirstFrame) {
        $final = @{ choices = @(@{ index = 0; delta = @{}; finish_reason = 'stop' })
                    usage = @{ prompt_tokens = 11; completion_tokens = 22; total_tokens = 33 } } | ConvertTo-Json -Depth 8 -Compress
        if ($ArrayMode) { $w.WriteLine('    ' + $final); $w.WriteLine('  }'); $w.WriteLine(']') }
        else { $w.WriteLine("data: $final"); $w.WriteLine(''); $w.WriteLine('data: [DONE]'); $w.WriteLine('') }
    }
    $w.Flush(); try { $ctx.Response.Close() } catch { }
}
```

Run: `powershell -File tools\mock-sse.ps1 -FirstByteDelaySec 700`
Point the CLI: `$env:MIRA_NVIDIA_BASE_URL='http://127.0.0.1:8787/v1/chat/completions'; .\gemma-lite.ps1 -p 'hello'`

### 6.2 Pester suite (`tests/`)

Unit-testable once the seams exist (that is the point of §4):

| Test | Covers |
|---|---|
| `Sse.Tests.ps1` — parser over fixture byte streams: CRLF/CR, chunk split mid-line, multi-line `data:`, comments, `[DONE]`, oversize event | J10 |
| `Timeouts.Tests.ps1` — first-byte / idle / total budgets with a fake clock (`-Fast` timers), keep-alive resets idle | J1 |
| `Cancel.Tests.ps1` — cancel flag honoured by stream reader, blocking waiter and tool runner | J2 |
| `Fallback.Tests.ps1` — request-counter assertions for the five scenarios in J3 | J3 |
| `Tools.Tests.ps1` — exit codes, stderr separation, output cap, child-runspace isolation, timeout, cancel | J4, J5 |
| `History.Tests.ps1` — id-less pairing, no reasoning replay, signature passthrough, `.save`/`.loadsession` round-trip | J8, J15 |
| `Payload.Tests.ps1` — effort mapping per provider, `maxTokens` default, `stream_options`, thinking-level clamp | J6, J7, J11 |
| `Cli.Tests.ps1` — `-p`/`-e`/`--json` stdout+exit codes | J9 |

### 6.3 Manual regression checklist

`.sse off` blocking flow · image turn (`.shot`, `.file`) · `.model` picker and `provider:model` switch · `.auth status` · approval `a`/`w`/`d` · `.exportsession`/`.loadsession` · multi-line paste · window resize mid-input · a 2-round tool conversation.

---

## 7. Rollout

1. **J0 + J1 + J2 + J3** in one PR series: this is the reported bug plus the two reasons it hurt (unbounded, uncancellable). Ship and ask the user to retest the 600 s model.
2. **J4 + J5 + J9**: tool trust and scriptability. After this the CLI can be driven by a test.
3. **J6 + J7 + J8**: correctness of what is sent back to providers.
4. **J10 + J11 + J12 + J13**: architecture consolidation and debug tooling.
5. **J14 + J15**: gates and cleanup.

Each PR: one job, its Pester tests, and the mock-server scenario used, quoted in the commit body. Line numbers here are anchored to `199938f` and will drift — re-grep the anchors.

---

## 8. Hotfix if you need relief before J1 ships

Two lines per streamer (`:481-482` and `:1078-1079`) remove the reported cliff:

```diff
-    $request.Timeout = 600000
-    $request.ReadWriteTimeout = 600000
+    # Reasoning models can be silent for many minutes before the first token.
+    # Timeout only covers connect + response headers, so make it generous.
+    $request.Timeout = 3600000
+    $request.ReadWriteTimeout = 3600000
```

It also makes a stalled stream hang for an hour, so pair it with J2 (cancellation) if you can. It does nothing for `STREAM-03`/`STREAM-04`/`STREAM-05`, i.e. a stream that dies will still silently re-run the whole generation.

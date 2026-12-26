# ISSUE: SSE streaming dies at exactly 600 s (long-thinking models), plus 30 defects found in a deep review of the streaming / payload / tool-loop paths

| Field | Value |
|---|---|
| **Repo / file** | `E-ui-cell/gemma-lite` — `gemma-lite.ps1` (4513 LOC, single-script PS 5.1 CLI) |
| **Base commit reviewed** | `199938f` ("Apply architecture review fixes: proactive trim index adjustment, robust .save, and complete .clear reset") |
| **Review type** | Static deep review (whole file). No PowerShell runtime available in the review sandbox — every finding is a code-reading claim with file:line evidence; the test plan tells the coding agent how to confirm each one on Windows. |
| **Reported symptom** | With `.sse on`, a reasoning model that thinks ~600 s (Gemini/Antigravity provider, `.effort xhigh`) fails; with `.sse off` (blocking `Invoke-RestMethod`) the same request succeeds. |
| **Verdict** | The report is **correct and reproducible by inspection**. Root cause is `STREAM-01`. While auditing it I found **12 further defects in the SSE path alone** (§3.1) — 6 of them P0/P1, several of which cause *silent duplicate generations* (double token cost, double latency) or corrupt conversation history — plus 17 more across the payload, tool-loop, context and security paths. |

---

## 1. TL;DR for the coding agent

1. **`STREAM-01` (P0)** — both streamers hard-code `HttpWebRequest.Timeout = 600000` and `ReadWriteTimeout = 600000` (`gemma-lite.ps1:481-482`, `1078-1079`). `Timeout` is a *wall-clock cap on the wait for response headers / first byte*; a provider (or buffering proxy) that emits nothing until the model finishes thinking hits it at exactly 600 s. The blocking path has **no** timeout (`Invoke-RestMethod` is called with no `-TimeoutSec`, `:3971-3985`), which is why `.sse off` "works". → Replace with configurable **connect / first-byte / idle / total** timeouts plus a real watchdog.
2. **`STREAM-02` (P0)** — during a stream the CLI sets `[Console]::TreatControlCAsInput = $true` (`:3863`) but **never polls the keyboard** in the streaming loops, so **Ctrl+C does not work** while a model is thinking. Combined with `STREAM-01` the user is locked in for up to 2 × 600 s with no escape. This is the reason the failure "feels like" a hang rather than an error.
3. **`STREAM-03` (P0)** — the fallback machinery is essentially non-functional: `Test-GemmaSseFallbackEligible` can never return `$false` (the streamers `throw` strings, not `WebException`s, `:448-462` vs `:511/:1114`), `$streamFallback` and `$script:SseStreamFailedOnce` are **write-only / never read** (`:185`, `:3907`), and the "no fallback attempted" branch still falls through into the blocking request **without rebuilding the payload** — so a `"stream": true` body is sent to `Invoke-RestMethod`.
4. **`STREAM-04` (P1)** — a streamed response that contains *only* `tool_calls` (normal for fast instruct models) is treated as "SSE stream produced no output" (`:3923-3925`) → the whole generation is silently re-run in blocking mode.
5. **`STREAM-06` (P1)** — NVIDIA usage tokens are never captured (no `stream_options.include_usage`), so the status bar always shows `↑ 0  ↓ 0` and the context-budget logic loses its only real measurement.
6. **`PAY-01` (P1)** — `.effort xhigh` / `.effort max` are silently downgraded to `high` for NVIDIA (`:443`) although `.effort` advertises them and `docs/NIM-QUIRKS.md` documents them as supported.

Everything else (30 findings total) is listed in §3 with severity and evidence, and turned into a numbered job list in §6.

---

## 2. Root-cause analysis of the reported failure

### 2.1 What actually times out, per transport

| Path | Code | Timer that exists | Effective limit |
|---|---|---|---|
| SSE (NVIDIA) | `Invoke-GemmaSseStream` `:463-649` | `$request.Timeout = 600000` (`:481`), `$request.ReadWriteTimeout = 600000` (`:482`) | **600 s to first byte** (headers). After headers, reads are `ReadLineAsync()` (`:525`) — `ReadWriteTimeout` is documented for *synchronous* reads in .NET Framework and is unreliable for async reads, so in practice **there is no per-read timeout at all** after the first byte. |
| SSE (Gemini / Antigravity) | `Invoke-GemmaAntigravityStream` `:1053-1337` | identical pair (`:1078-1079`) | same |
| Blocking (all providers) | `Invoke-RestMethod` inside a child runspace `:3960-3995` | **none** — `$requestParameters` has no `TimeoutSec`, so PS 5.1 defaults to infinite | unlimited (that is why it "works") |

### 2.2 The 600 s timeline the user experiences

```
t=0      POST :streamGenerateContent?alt=sse  (Accept: text/event-stream)
t=0..600 the gateway holds the response headers back (SSE proxies usually flush headers with the
         first *token*; an xhigh-effort thinking model emits no token for minutes)
         → the wait indicator renders ONE frame and freezes (see note below), no Ctrl+C
           handling, TreatControlCAsInput=$true swallows the key
t=600    GetResponse() throws WebException "The operation has timed out"
         → catch: prints "[SSE] Streaming failed: ..." then "[SSE] Falling back to blocking ..."
t=600    the *entire* request is re-sent with stream=false → the model thinks for another ~600 s
t=1200   answer finally appears (2× latency, 2× prompt tokens billed)
```

Two aggravating details:

* The **"first byte" wait indicator never animates**. `$streamSpinnerActive` is latched to `$true` on the first render (`:535`) and the render guard is `if (-not $streamGotLine -and -not $streamSpinnerActive)` (`:533`), so the frame is drawn **exactly once** and the elapsed seconds never update — the user stares at a frozen `.  0.0s` for the entire 600 s. `$streamSpinnerIdx++` is dead. It also stops at the first *line* even if that line is an SSE comment (`: keep-alive`), because `$streamGotLine` is set on any line (`:542-550`). Together this is why the failure looks like a hang rather than a slow model.
* After the fallback the CLI does **not** remember anything, so in a tool-calling loop the same 600 s SSE timeout is paid **again on every round** (`$script:SseStreamFailedOnce` is never read — see `STREAM-03`).

### 2.3 Why "thinking for 600 s" is a systematic, not accidental, trigger

* `$MIRA_MAX_OUTPUT_TOKENS = $null` (`:55`) → no `max_tokens` is sent (`:440`, `:152`). `docs/NIM-QUIRKS.md` §2 states reasoning models need `max_tokens ≥ 8192` "to avoid truncation"; with the provider default the reasoning block can consume the whole budget, giving `finish_reason = length` and an **empty `content`** — which the streaming path reports as `"SSE stream produced no output."` (`:3925`) and the blocking path reports as `Generation halted by API. Finish Reason: MAX_TOKENS` (or appears to work if the model answers in a later round). Both are the same underlying "reasoning budget" bug (`PAY-02`).
* `.effort xhigh` on the Gemini path does map to `thinkingLevel = HIGH` (`:2216-2221`) — correct — but on the NVIDIA path `xhigh`/`max` collapse to `reasoning_effort = "high"` (`:443`), so the CLI cannot actually reach xhigh on NIM (`PAY-01`).

---

## 3. Findings

Severity: **P0** = data-loss / cannot recover / reported bug · **P1** = wrong behaviour or silent double cost · **P2** = robustness/UX · **P3** = hygiene.

### 3.1 Streaming transport (SSE)

| ID | Sev | Finding | Evidence |
|---|---|---|---|
| **STREAM-01** | P0 | Hard-coded 600 s `Timeout`/`ReadWriteTimeout`, no first-byte/idle/total separation, no config knobs. First byte after 600 s ⇒ `WebException`; after the first byte a stalled stream can hang **forever** (async reads ignore `ReadWriteTimeout`). | `:481-482`, `:1078-1079` |
| **STREAM-02** | P0 | Ctrl+C unavailable during streaming: `TreatControlCAsInput = $true` is set for the whole request block (`:3863`) and restored only in `finally` (`:4490`), but the only keyboard poll lives in the *blocking* waiter (`:4009-4020`). | `:3860-3866`, `:4009-4020`, `:4490` |
| **STREAM-03** | P0 | Fallback logic is broken in three ways: (a) `Test-GemmaSseFallbackEligible` always returns `$true` because the streamers `throw "<string>"` (a `RuntimeException` has no `.Response`, so the property read yields `$null`); (b) `$streamFallback` (`:3907`,`:3937`) and `$script:SseStreamFailedOnce` (`:185`) are never read; (c) the "no fallback attempted" branch (`:3956-3958`) still executes the blocking block at `:3960` **with the un-rebuilt `"stream": true` payload** → NVIDIA returns SSE text to `Invoke-RestMethod` → `ConvertFrom-GemmaNvidiaResponse` sees no `choices` → *"No candidates returned. Possible safety filter block or malformed context."* | `:448-462`, `:511`, `:1114`, `:185`, `:3906-3960`, `:4202-4206` |
| **STREAM-04** | P1 | Empty-stream guard ignores tool calls: a valid response consisting only of `tool_calls` (no content, no reasoning) throws `"SSE stream produced no output."` and re-runs the generation in blocking mode. | `:3923-3925` |
| **STREAM-05** | P1 | No "output already emitted" guard: if the stream dies mid-answer, the fallback re-runs the prompt and the console prints the answer twice (old text + new text). `$printedAnswer`/`$printedReason` are computed and never read (`:519-520`, `:580`). | `:519-520`, `:577-580` |
| **STREAM-06** | P1 | NVIDIA streaming never asks for usage: no `stream_options = @{ include_usage = $true }`; the final usage frame is therefore absent, `$usage` stays `$null` (`:555`), `usageMetadata` is `$null`, so `$turnPromptTokens/$turnCompletionTokens` stay 0 → status bar shows `↑ 0  ↓ 0` (`:4433`) and `$script:LastPromptTokens` (`:4188`) is never set. | `:432`, `:555`, `:651-700`, `:4431-4433` |
| **STREAM-07** | P1 | Pending `ReadLineAsync()` is never cancelled before `$reader.Dispose()` (`:610`, `:1300`); `$request.Abort()` is never called on any exit path; `$streamSpinnerTask.Result` (`:540`, `:1242`) throws a raw `AggregateException` on a mid-stream reset, so the user sees `One or more errors occurred.` instead of the real cause. | `:525-550`, `:610`, `:1242-1256` |
| **STREAM-08** | P2 | Liveness UI is broken, not merely weak: the wait indicator renders **one** frame and freezes because `$streamSpinnerActive` latches `$true` while the guard requires `-not $streamSpinnerActive` (`:533-539`, `:1235-1241`), so elapsed seconds never tick; it also stops animating at the first *line* (even a `:` keep-alive) and there is no elapsed/byte counter while tokens flow; the wait loop is a hard-coded `Start-Sleep -Milliseconds 150` spin that ignores `$MIRA_SPINNER_INTERVAL_MS` (`:538`, `:1240`). | `:525-550`, `:1227-1250` |
| **STREAM-09** | P2 | Streamed tool-call assembly is naive: `$entry.name += …` (`:600`) duplicates the name if a gateway repeats it in every delta; entries are keyed by `[string]$tcDelta.index` and later `Sort-Object`-ed as **strings** (`:626`) so `"10" < "2"`; a JSON parse failure silently becomes `@{}` (`:671-674`) → the tool runs with empty arguments and reports a confusing error. | `:590-606`, `:626`, `:671-674` |
| **STREAM-10** | P2 | The Antigravity/Gemini SSE parser only dispatches on a blank line (`:1255-1276`). A proxy that strips blank lines (or a server that sends `data:` without the trailing blank line until the end) buffers the entire answer and renders nothing until completion; `data: [DONE]` is only checked inside `$processChunk` (`:1152`) instead of terminating the loop. | `:1255-1276` |
| **STREAM-11** | P2 | `-e`/`-p` (CommandMode / OneShot) still stream live: thoughts (DarkGray ticker), the spinner and the Cyan answer all go to stdout, while the *cleaned* reply (`$reply`, fence-stripped at `:4420`) is **never printed** in the streamed branch (`:4454-4458`). `gemma-lite.ps1 -e "..." | clip` therefore receives ticker/spinner/colour garbage and loses the sanitised command. | `:4420`, `:4454-4458` |
| **STREAM-12** | P2 | Per-call stream state lives in **script scope** (`$script:_agyReason`, `_agyAnswer`, `_agyCalls`, `_agyUsage`, `_agyFinish`, `_agyGrounding`, `_agySig`, `_agyPrinted*`) so the function is not re-entrant and leaks state into the global namespace (`:1119-1135`). | `:1119-1135`, `:1287-1330` |
| **STREAM-13** | P3 | Request hygiene + ~190 duplicated lines between the two streamers: no `ContentLength` on the NVIDIA POST (`:484-492` vs `:1080`), no `AllowReadStreamBuffering = $false`, no `Expect100Continue = $false`, no `KeepAlive`/`ProtocolVersion` pinning, no `AutomaticDecompression`, no `ServicePoint` reuse, identical error-mapping blocks copy-pasted (`:496-511` vs `:1093-1114`). | as cited |

### 3.2 Payload / provider parameters

| ID | Sev | Finding | Evidence |
|---|---|---|---|
| **PAY-01** | P1 | `xhigh` and `max` are downgraded to `high` for NVIDIA; `.effort` help advertises all five levels (`:1904-1916`) and `docs/NIM-QUIRKS.md` lists `xhigh`/`max` as valid. Silent intent loss. | `:443-445`, `:1904-1916` |
| **PAY-02** | P1 | No default `max_tokens` for reasoning runs and **no handling of `finish_reason = length`** anywhere: truncated reasoning yields an empty answer that is reported as "SSE stream produced no output" or "No candidates returned", never as "output budget exhausted". | `:55`, `:440`, `:651-660`, `:4202-4212` |
| **PAY-03** | P2 (verify) | Gemini-3 `thinkingLevel` receives `MEDIUM` (from `.effort medium`) and `NONE` (from `.effort off`) via the `default`/`off` arms; current Gemini 3 thinking-level enum is `LOW`/`HIGH` only, so these likely 400. Verify against the live API, then clamp to `LOW`/`HIGH`. | `:2213-2222` |
| **PAY-04** | P2 | Tool declarations are gated on an Antigravity token file (`:3767`), so on the NVIDIA provider `web_search` (Bing fallback works!) and `get_tool_output` (tool-memory paging) are **never advertised** although their handlers exist. | `:3767-3790`, `:4270-4312` |
| **PAY-05** | P3 | No capability fallback for provider quirks: if a gateway rejects `reasoning_effort` / `chat_template_kwargs` / `stream_options` with 400, nothing retries without the offending field (the stream retry only covers transient transport). | `:3960-3995` |

### 3.3 Tool loop & context

| ID | Sev | Finding | Evidence |
|---|---|---|---|
| **TOOL-01** | P1 | `Repair-GemmaMessages` corrupts Gemini/Antigravity history: for a `functionCall` **without an `id`** (the normal Gemini shape — see `:4346-4347`) it mints a random GUID into `$callIds` (`:3206-3207`), therefore the *id-less* `functionResponse` written by the tool loop never matches and is **dropped** (`:3220-3223`), leaving a `functionCall` with no response in history → next turn can return `400: number of function response parts … must be equal`. | `:3192-3282`, `:4340-4350` |
| **TOOL-02** | P2 | Safety: in the A/W/D gate **Enter = "allow"** (`:1425`) and Escape/Ctrl+C = deny — Enter is also the REPL submit key, so a habitual Enter runs a destructive `run_powershell`/`edit_file`. The printed hint says "(press a key, no Enter)". | `:1410-1445`, `:1455-1495` |
| **TOOL-03** | P2 | `quick_web` returns a raw string (`:1729-1756`) but the offload call tests `$toolResult.output` (`:4299-4304`), which is `$null` on a string → large `cht.sh` dumps are never offloaded to tool memory. | `:1729-1756`, `:4294`, `:4301` |
| **TOOL-04** | P3 | `edit_file`: `"$full.tmp-edit"` is left behind when `Move-Item` fails; `Move-Item -Force` is not atomic on Windows; the alternate-data-stream check runs on `$full.Substring(2)` so it can only ever catch ADS on a path longer than 2 chars (`:3141`, `:3181-3185`). | `:3128-3190` |
| **TOOL-05** | P3 | `$MIRA_MAX_TOOL_ROUNDS = 9932` — the runaway-loop guard is effectively disabled; a model that loops on tool calls will burn the account. | `:81`, `:3804-3806` |
| **CTX-01** | P2 | `ConvertTo-GemmaBoundedContents` is dead code: `Build-GeminiPayload` only calls it when `ConvertTo-GemmaRequestContents` returns a non-array, but that function always returns an array (`:2007-2050`, `:2180-2185`). | `:2052`, `:2178-2185` |
| **CTX-02** | P2 | Budget estimation is `chars / 4` on both the proactive check (`:3878-3884`) and `Invoke-GemmaHistoryTrim` (`:2406-2445`), over-counting base64 image data as ~4 chars/token; and because streaming loses usage (`STREAM-06`), the only ground-truth token count never arrives in streaming mode. | `:3872-3905`, `:2392-2458` |
| **CTX-03** | P3 | `Invoke-GemmaContextCompaction` / `Invoke-GemmaHistoryTrim` mutate `$Contents` from the *caller's* scope (no `-History` parameter on the former) — untestable, and easy to get wrong when the loop `continue`s. | `:2334-2379`, `:2392` |

### 3.4 UX / misc / security

| ID | Sev | Finding | Evidence |
|---|---|---|---|
| **UX-01** | P2 | Status bar reports `↑ 0 ↓ 0` whenever streaming is on (see `STREAM-06`) — the user loses the token telemetry that the docs advertise. | `:4431-4433` |
| **UX-02** | P3 | `Save-GeminiCodeBlocks` assigns to `$matches`, shadowing PowerShell's automatic variable used all over the REPL (`:2848`, `:2876`, `:3049`, `:3379`); typing bare `save` triggers `.save` (`:3435`). | `:3092`, `:3435` |
| **SEC-01** | P2 | Antigravity OAuth client id/secret are embedded as byte arrays (`:701-708`) and the refresh token is stored **in plaintext** in `%USERPROFILE%\.gemini\antigravity-cli\antigravity-oauth-token` (`:719-722`, `:737-766`) with no DPAPI protection. | `:701-766` |
| **SEC-02** | P2 | No secret redaction: `run_powershell` output (which can contain `$env:*` dumps) goes straight into model context and into `.exportsession` JSON (`:3468-3485`) — exactly the vector described in `docs/security-incident-issue.md`. | `:1562-1599`, `:3468-3485` |

---

## 4. Side-by-side: current vs. intended streaming state machine

```
CURRENT                                  INTENDED
------                                   --------
Timeout       600 s (headers/first byte)  first-byte budget 900 s (configurable; thinking models)
ReadWrite    600 s, ignored by async      disabled; our own idle watchdog 600 s (reset on every
                                          line, incl. `:` keep-alive) + optional total cap
cancel        none during stream          Ctrl+C polled every 100 ms → Abort() → clean rollback
no data       spinner until 1st *line*    status line with elapsed/bytes/last-frame age until the
                                          first *content or reasoning* delta
usage         never requested             stream_options.include_usage + capture usage-only frames
fallback      always "eligible", payload  only on transport errors AND only when nothing was printed;
              not rebuilt                 else keep partial output + report the error
retry memory  none                        remember failure for the session, tell the user, honour
                                          `.sse on` to re-arm
```

---

## 5. Non-goals

* Do not rewrite the REPL line editor (`Read-GemLineConsole`) or the UIA/desktop tooling in this change.
* Do not change the Gemini/Antigravity HTTP envelope (`{project, requestId, request, model, userAgent, requestType}`) — it is verified working.
* Do not switch the blocking path away from the child runspace (it is what makes Ctrl+C work there).

---

## 6. Job list

Each job is independently shippable, testable without spending model tokens (see §7), and references the findings it closes. Suggested order = the order below.

### J1 — P0 — Configurable streaming timeouts + real watchdog (`STREAM-01`, `STREAM-08`, `STREAM-07`)

* Add config knobs next to the other `MIRA_*` limits (`:44-100`):

```powershell
# SSE timeouts (seconds; 0 = "off", see the note under the snippet). Reasoning models may be
# silent for many minutes before the first token — the first-byte budget is deliberately large.
$MIRA_SSE_FIRST_BYTE_TIMEOUT_SEC = 900     # headers + waiting for the FIRST streamed line
$MIRA_SSE_IDLE_TIMEOUT_SEC       = 600     # silence tolerated between frames (keep-alives reset it)
$MIRA_SSE_TOTAL_TIMEOUT_SEC      = 0       # hard cap for a whole stream (0 = no cap)
```

* In **both** streamers replace the two `600000` assignments with:

```powershell
# HttpWebRequest cannot tell "TCP connect" apart from "server buffering until the first token",
# so Timeout has to carry the first-byte budget (a dead socket is still surfaced by the OS/DNS
# much earlier). Do NOT set a small Timeout here — that is exactly the bug being fixed.
$request.Timeout = if ($MIRA_SSE_FIRST_BYTE_TIMEOUT_SEC -gt 0) {
                       [int]($MIRA_SSE_FIRST_BYTE_TIMEOUT_SEC * 1000)
                   } else { 3600000 }          # 0 (infinite) is not a valid HttpWebRequest.Timeout
$request.ReadWriteTimeout = 2147483647         # effectively off; the watchdog below owns all limits
$request.AllowReadStreamBuffering = $false     # already set for Antigravity, missing for NVIDIA
$request.KeepAlive    = $false
$request.ProtocolVersion = [Version]'1.1'
$request.ServicePoint.Expect100Continue = $false
```

* Replace the `while (-not $task.IsCompleted) { Start-Sleep 150 }` spin (`:532-539`, `:1234-1241`) with a sliced wait that enforces the budgets and keeps the UI alive. PS 5.1-safe template:

```powershell
$reader = New-Object System.IO.StreamReader($responseStream, [System.Text.Encoding]::UTF8)
$pending   = $reader.ReadLineAsync()
$idle      = [Diagnostics.Stopwatch]::StartNew()   # silence timer
$total     = [Diagnostics.Stopwatch]::StartNew()
$gotFrame  = $false
$bytesSeen = 0

while ($true) {
    $line = $null
    while (-not $pending.Wait(100)) {
        if ($MIRA_SSE_TOTAL_TIMEOUT_SEC -gt 0 -and $total.Elapsed.TotalSeconds -gt $MIRA_SSE_TOTAL_TIMEOUT_SEC) {
            $request.Abort(); throw "SSE total timeout ($($MIRA_SSE_TOTAL_TIMEOUT_SEC)s) exceeded."
        }
        $budget = if ($gotFrame) { $MIRA_SSE_IDLE_TIMEOUT_SEC } else { $MIRA_SSE_FIRST_BYTE_TIMEOUT_SEC }
        if ($budget -gt 0 -and $idle.Elapsed.TotalSeconds -gt $budget) {
            $request.Abort()
            if ($gotFrame) { throw "SSE idle timeout: no data for $([int]$idle.Elapsed.TotalSeconds)s." }
            throw "SSE first-byte timeout: no data for $([int]$idle.Elapsed.TotalSeconds)s. Try .sse off."
        }
        Show-GemmaStreamStatus -Elapsed $total.Elapsed -Idle $idle.Elapsed -Bytes $bytesSeen -Waiting $(-not $gotFrame)
    }
    try { $line = $pending.Result }
    catch [System.AggregateException] { throw $_.Exception.InnerException }   # no more "One or more errors occurred"
    if ($null -eq $line) { break }
    $idle.Restart(); $gotFrame = $true; $bytesSeen += $line.Length
    $pending = $reader.ReadLineAsync()
    # … frame handling …
}
```

* `Show-GemmaStreamStatus` = the existing DarkGray single-line renderer, but it must keep running until the **first content/reasoning delta** and print e.g. `· waiting 182.4s (last data 3.1s ago) · 412 KiB`. Reuse it in both streamers. Use `$MIRA_SPINNER_INTERVAL_MS` for the cadence.

**Acceptance criteria**
1. `.sse on` + a model that is silent for 700 s with default settings (first-byte budget 900 s) → **no** failure; the status line keeps counting seconds.
2. `$MIRA_SSE_FIRST_BYTE_TIMEOUT_SEC = 5` → fails after ~5 s with the explicit message, not a bare `WebException`.
3. `$MIRA_SSE_IDLE_TIMEOUT_SEC = 5` while a mock server sends `: keep-alive` every 2 s → does **not** time out (keep-alive resets the idle timer).
4. A stalled socket after the first frame terminates within `idle + 1 s` (this is the "hangs forever" case today).
5. The wait line animates continuously and its elapsed seconds increase monotonically (today it latches after one frame — `STREAM-08`).
6. No `AggregateException` text ever reaches the console.

### J2 — P0 — Ctrl+C must cancel a live stream (`STREAM-02`)

* Until J2 lands, the only escape is J1 (idle timeout) — do both.
* Compute `$canReadConsoleKeys` **before** the SSE router (it is already computed at `:3856-3866`) and pass it (or re-read `[Console]::KeyAvailable`) into the streamers; poll it in the sliced-wait loop exactly like `:4009-4020`:

```powershell
if ($canReadKeys -and [Console]::KeyAvailable) {
    $k = [Console]::ReadKey($true)
    if ($k.Key -eq [ConsoleKey]::C -and (($k.Modifiers -band [ConsoleModifiers]::Control) -ne 0)) {
        $request.Abort(); throw (New-Object System.OperationCanceledException 'cancelled by user')
    }
}
```

* In the caller (`:3936-3958`) treat `OperationCanceledException` specially: `Rollback-MiraTurn`, print `[Request cancelled]`, `$toolLoop = $false`, **no fallback**.
* Keep the spinner/status line cleared on cancel (same `\r` + spaces + `ResetColor()` pattern already used).

**Acceptance criteria**
1. Pressing Ctrl+C at 3 s of a 60 s mock stream aborts within 200 ms, history rolls back, the prompt returns, no ghost rows on screen.
2. Ctrl+C during a *blocking* request still behaves as today (regression check).
3. Cancel does not print `[SSE] Streaming failed` (a user cancel is not a stream failure).

### J3 — P0 — Make the fallback honest (`STREAM-03`, `STREAM-05`)

1. `Test-GemmaSseFallbackEligible` must work on structured errors. Stop throwing strings — PS 5.1 supports classes, so declare one near the other helpers:

```powershell
# Declared once, before the streamers.
class GemmaStreamException : System.Exception {
    [string]$Kind            # 'http' | 'transport' | 'cancel'
    [int]$StatusCode
    [bool]$OutputEmitted     # did we already print streamed text?
    GemmaStreamException([string]$kind, [string]$message) : base($message) { $this.Kind = $kind }
}
```

```powershell
# in the streamers, on a non-2xx response:
$ex = [GemmaStreamException]::new('http', "Antigravity stream request failed (HTTP $([int]$webResp.StatusCode)): $bodyText")
$ex.StatusCode = [int]$webResp.StatusCode
throw $ex

# on a socket/proxy failure:            $ex = [GemmaStreamException]::new('transport', $_.Exception.Message)
# on user cancel (J2):                   $ex = [GemmaStreamException]::new('cancel', 'cancelled by user')
```

   `Test-GemmaSseFallbackEligible` then becomes a two-line predicate over `$_.Exception -is [GemmaStreamException] -and $_.Exception.Kind -eq 'transport'`. If classes are undesirable, return `@{ Kind = …; Status = …; Message = … }` instead — but the router must never again duck-type `.Response` on a thrown string.
2. Use `$streamFallback`:
   * `Kind = 'cancel'` → rollback + break (J2).
   * `Kind = 'transport'` **and** nothing was printed → rebuild the payload with `stream = $false` and retry once.
   * `Kind = 'transport'` **and** text was already printed → do **not** re-send; append `[stream interrupted: partial answer above]` and stop the round.
   * `Kind = 'http'` → print status + body, do **not** retry, `throw` (the blocking request would fail identically).
3. Rebuild the blocking payload **on every** fallback path, not just inside the eligibility branch (`:3941-3955`), and assert `$nvidiaPayload.stream = $false` before serialising.
4. Wire `$script:SseStreamFailedOnce`: set it on the first `transport` failure, print `[SSE] Streaming disabled for this session (transport failure). Use .sse on to re-arm.`, and make the router skip streaming while it is `$true`. Reset it in the `.sse on` handler (`:3426`).
5. Delete or implement `$streamFallback`/`$printedAnswer`/`$printedReason` — no write-only flags.

**Acceptance criteria**
1. 401 key → one request, one clear error, no second request (verify with a mock server that counts requests).
2. Connection reset **before** any output → exactly two requests (stream + blocking), one answer, no duplicated text.
3. Connection reset **mid-answer** → one request, partial text + `[stream interrupted …]`, no second generation.
4. Transport failure in round 1 of a tool loop → rounds 2..n go straight to blocking (no repeated 600 s waits), and the message announcing it is printed exactly once.
5. Ctrl+C → zero requests after cancel.

### J4 — P1 — Correct "empty stream" detection (`STREAM-04`)

* The guard at `:3923-3925` must require *no content, no reasoning and no tool calls*:

```powershell
$hasToolCalls = $false
if ($usingNvidia) {
    $hasToolCalls = ($null -ne $streamCandidate.choices[0].message.tool_calls -and
                     @($streamCandidate.choices[0].message.tool_calls).Count -gt 0)
} else {
    $hasToolCalls = @($streamCandidate.candidates[0].content.parts | Where-Object { $null -ne $_.functionCall }).Count -gt 0
}
if ([string]::IsNullOrWhiteSpace($streamedAnswer) -and
    [string]::IsNullOrWhiteSpace([string]$streamCandidate.thoughtText) -and
    -not $hasToolCalls) { throw 'SSE stream produced no output.' }
```

* Also surface `finish_reason` in the error text so `length` is self-explanatory (see J6).

**Acceptance criteria**
1. A model that answers only with a tool call streams once and executes the tool — assert exactly **one** upstream request (mock server counter).
2. A truly empty stream still falls back once.

### J5 — P1 — Capture streaming token usage (`STREAM-06`, `UX-01`)

* In `ConvertTo-GemmaNvidiaPayload` (`:430-446`) add:

```powershell
if ([bool]$script:EnableStreaming) { $payload.stream_options = @{ include_usage = $true } }
```

* If a gateway 400s on `stream_options` (some OpenAI-compatible proxies do), retry once without it and cache the decision in a script flag (`$script:NvidiaNoStreamUsage`).
* Keep the current "usage may arrive in a `choices: []` frame" handling (`:555`) — it is already correct.
* Print usage in the streaming status bar (the plumbing at `:4429-4453` already reads `$turnPromptTokens/$turnCompletionTokens`).
* For the Gemini/Antigravity streamer nothing changes (usage is always in the frames).

**Acceptance criteria**
1. Streaming a NIM response prints non-zero `↑ / ↓` matching the blocking run of the same prompt (≤2 % delta).
2. `$script:LastPromptTokens` is set after a streamed round.
3. A gateway that rejects `stream_options` still streams and only loses usage (no visible error).

### J6 — P1 — Reasoning budget + `finish_reason` handling (`PAY-02`)

* Default `max_tokens` when the effort implies heavy reasoning and `$MIRA_MAX_OUTPUT_TOKENS` is `$null` (e.g. `high/xhigh/max` → 32768, else provider default). Keep it overridable and documented next to `:55`.
* Detect `finish_reason = 'length'` / `finishReason = 'MAX_TOKENS'` in both streamers and the blocking path and print a dedicated message: `[Output budget exhausted while thinking — raise $MIRA_MAX_OUTPUT_TOKENS or lower .effort]`.
* Do not convert that case into "SSE stream produced no output" (J4).

**Acceptance criteria**
1. A xhigh-effort run that only produces reasoning does not silently return an empty answer; the user is told why.
2. `max_tokens` appears in the serialised payload for reasoning efforts (log it under a `.debug`-style flag or a temporary `Write-Verbose`).

### J7 — P1 — Do not downgrade `.effort` (`PAY-01`, `PAY-03`, `PAY-05`)

* NVIDIA: map `xhigh → 'xhigh'`, `max → 'max'` (they are documented in `docs/NIM-QUIRKS.md` §2). Keep `off → 'none'`.
* Gemini 3: clamp `medium → 'HIGH'` (or `'LOW'`) and `off → 'LOW'` **if** the API rejects `MEDIUM`/`NONE` — verify first with `Invoke-RestMethod` and record the result in the code comment.
* Add a one-shot capability fallback: on `400` whose body mentions `reasoning_effort`/`thinkingLevel`/`stream_options`, retry **once** with the field removed and warn.
* Update the `.effort` help (`:1904-1916`) to state the per-provider mapping.

**Acceptance criteria**
1. `grep reasoning_effort` in a captured payload shows `"xhigh"` after `.effort xhigh` on NVIDIA.
2. `.effort medium` on a Gemini-3 model either succeeds or fails with a message that names the clamped value actually sent.
3. A synthetic 400 mentioning `reasoning_effort` produces exactly one retry and then a normal answer.

### J8 — P1 — Repair the tool-history pairing (`TOOL-01`)

* In `Repair-GemmaMessages` pass 1 (`:3240-3262`): **do not mint ids**. Build `$callIds` only from real ids; treat id-less calls/responses as paired by *order within the same round* (or simply leave id-less responses untouched).
* In pass 2, when a call has no id, match it positionally against the following user turn's `functionResponse` count.
* Add a unit-style self-test (see §7) that runs the repair over a synthetic Antigravity history (model turn with 2 id-less `functionCall`s + user turn with 2 id-less `functionResponse`s) and asserts **nothing is dropped**.

**Acceptance criteria**
1. The self-test above passes.
2. A real 2-round Antigravity tool conversation survives `.save` → `.loadsession` → next request without a `400` about function-response counts.

### J9 — P2 — Tool-call assembly hardening (`STREAM-09`)

* `$entry.name`: set on first non-empty fragment, then only append if the new fragment is not a repeat (`if (-not $entry.name) { $entry.name = $frag } elseif ($frag -ne $entry.name -and -not $entry.name.EndsWith($frag)) { $entry.name += $frag }`).
* Sort tool calls by `[int]$key` when the key is numeric (`$toolCalls.Keys | Sort-Object { [int]($_ -replace '\D','') }`).
* If the assembled `arguments` string fails `ConvertFrom-Json`, **do not** pass `@{}` silently: return a tool result `@{ error = "invalid JSON arguments received for $name: <first 200 chars>" }` so the model can correct itself.
* Add `logs` under `.verbose` for the assembled calls.

**Acceptance criteria**
1. Mock stream that repeats `function.name` in every delta produces one call with the correct name.
2. 12 parallel tool calls keep their stream order.
3. Broken arguments produce a model-visible error, not a bogus tool execution.

### J10 — P2 — Antigravity/SSE frame parsing robustness (`STREAM-10`, `STREAM-12`)

* Dispatch **per `data:` line** (each Gemini SSE frame is a complete JSON object) instead of waiting for the blank line; keep the blank-line flush as a fallback. Handle `[DONE]` as loop termination.
* Replace the `$script:_agy*` parking lot with locals + a single `[hashtable]$state` created per call and passed to the scriptblock via `param($chunkJson, $state)` (scriptblocks can take parameters — no global state needed).
* Keep the `{response:…}` unwrapping and the mid-stream `error` detection; move the `throw` out of the scriptblock into the caller (set `$state.Error` and break) so the `finally` still runs before the exception surfaces.

**Acceptance criteria**
1. Mock server that sends frames **without** blank lines still renders tokens live (not all at the end).
2. Two interleaved calls (e.g. a stream started from a tool handler) do not share buffers — assert with a nested test harness.
3. Mid-stream API error still aborts with the API message and no partial history corruption.

### J11 — P2 — Machine-readable modes must not stream (`STREAM-11`)

* In the router, force blocking when `$script:CommandMode` is true, and buffer stdout for `$script:OneShot` (or at minimum suppress the ticker/spinner/Cyan when `[Console]::IsOutputRedirected`).
* Print `$reply` in the streamed branch when `$script:CommandMode`/`OneShot` is set so the fence-stripped text is what the pipe receives.

**Acceptance criteria**
1. `.\gemma-lite.ps1 -e "open settings" | Set-Clipboard` yields a single clean command (no ANSI, no ticker, no spinner, no fences).
2. Interactive output is unchanged.

### J12 — P2 — Retire the dead/duplicated code in the streaming path (`STREAM-13`, `CTX-01`)

* Factor the common parts of `Invoke-GemmaSseStream` / `Invoke-GemmaAntigravityStream` into `New-GemmaHttpStreamRequest` (transport + error mapping) and `Read-GemmaSseLines` (the sliced-wait loop from J1), so J1..J3 only need to be implemented once.
* Delete `ConvertTo-GemmaBoundedContents` or actually route it (`:2178-2185`).
* Remove the unused `$frames`/`$sw` in the request block (`:3850-3855`), `$printedAnswer`/`$printedReason` (or wire them, J3), `$streamFallback`.
* Set `ContentLength` explicitly in the NVIDIA POST.

**Acceptance criteria**
1. Roughly −150 LOC with no behaviour change (both providers still stream).
2. `Select-String` finds no unreferenced `$script:` streaming variables.

### J13 — P2 — Safety & secret hygiene (`TOOL-02`, `SEC-01`, `SEC-02`)

* A/W/D gate: **Enter = deny** (keep `a` as the explicit allow key). Update the hint text and the `.ask` banner. Keep `y`/`n` legacy aliases.
* Redact before anything enters model context, tool memory, or `.exportsession`: patterns for `sk-[A-Za-z0-9_-]{16,}`, `AIza[0-9A-Za-z_-]{20,}`, `ya29\.[0-9A-Za-z_-]+`, `Bearer\s+\S+`, `NVIDIA_API_KEY=…`, and the `env:` dump shape `(?im)^\s*[A-Z_]*(KEY|TOKEN|SECRET|PASSWORD)\s*=.*$` → `<redacted>`.
* Protect the token file: store `%USERPROFILE%\.gemini\antigravity-cli\antigravity-oauth-token` through `[System.Security.Cryptography.ProtectedData]::Protect(...)` (DPAPI, current user) with a backward-compatible plaintext read + silent migration.
* Move the embedded OAuth client id/secret into a comment-documented constant that explains it is a public installed-app credential, and allow `AGY_GOOGLE_CLIENT_ID/SECRET` overrides (already supported at `:706-707`).

**Acceptance criteria**
1. Enter at the approval gate denies; `a` allows.
2. `$env:SOME_API_KEY='sk-test…'` printed via `run_powershell` appears as `<redacted>` in the model's tool result and in the exported session.
3. Deleting the DPAPI-protected token file logs a clean "run .auth login", and an old plaintext file still loads once and is re-written encrypted.

### J14 — P3 — Housekeeping (`UX-02`, `TOOL-03`, `TOOL-04`, `TOOL-05`, `CTX-02`, `CTX-03`)

* `Save-GeminiCodeBlocks`: rename `$matches` → `$blockMatches`; require `.save` (drop the bare `save` alias).
* `quick_web`: wrap the string result as `@{ output = … }` before the offload check.
* `edit_file`: write to `$full + '.tmp-' + guid`, `[System.IO.File]::Replace` when the target exists, delete the temp in `finally`; fix the ADS check to inspect the whole path after the drive root.
* `$MIRA_MAX_TOOL_ROUNDS` → a sane `24` with an env override.
* Token estimation: count `inline_data` base64 as `bytes/3` tokens (not `chars/4`) and use `$script:LastPromptTokens` as a calibration factor when known.
* Give `Invoke-GemmaContextCompaction` a `-History` parameter.

**Acceptance criteria**: no behaviour regressions in `.save`, `quick_web`, `edit_file`, and a 30-round tool session still terminates with a clear message.

---

## 7. Test plan (no model tokens required)

### 7.0 Prerequisite: endpoint override (do this first)

The provider URLs are hard-coded (`:358`, `:3835`, `:3844`, `:3826`), so nothing can be tested without spending real model tokens. Add a test-only override next to the other config knobs:

```powershell
# Accepts a full base URL; empty = production endpoint.
$MIRA_NVIDIA_BASE_URL = $env:MIRA_NVIDIA_BASE_URL   # e.g. http://127.0.0.1:8787/v1/chat/completions
$MIRA_GEMINI_BASE_URL = $env:MIRA_GEMINI_BASE_URL   # e.g. http://127.0.0.1:8787/v1beta/models
$MIRA_ANTIGRAVITY_BASE_URL = $env:MIRA_ANTIGRAVITY_BASE_URL
```

At minimum wire `$MIRA_NVIDIA_BASE_URL` — that exercises every code path in J1–J9 without a provider key.

### 7.1 Mock SSE server

Save as `tools/mock-sse.ps1` (dev-only; add to `.gitignore` if the repo prefers, or keep it under `tools/`):

```powershell
param(
    [int]$Port = 8787,
    [int]$FirstByteDelaySec = 0,     # simulate a long-thinking model (600+ s case)
    [int]$FrameDelaySec = 1,
    [int]$Frames = 5,
    [int]$KeepAliveEverySec = 0,     # emit ": keep-alive" comments while thinking
    [switch]$NoBlankLines,           # SSE frames without the terminating blank line
    [switch]$ToolOnly,               # response consists only of a tool call
    [switch]$ResetAfterFirstFrame,   # mid-answer connection reset
    [switch]$RequireUsageOption,     # 400 unless stream_options.include_usage is present
    [int]$Status = 200               # 200, or any error code to simulate a rejected request
)
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://127.0.0.1:$Port/")
$listener.Start()
Write-Host "[mock-sse] listening on http://127.0.0.1:$Port/"
while ($true) {
    $ctx  = $listener.GetContext()
    $body = (New-Object System.IO.StreamReader($ctx.Request.InputStream)).ReadToEnd()
    Write-Host "[mock-sse] request $($ctx.Request.HttpMethod) $($ctx.Request.Url.PathAndQuery) ($($body.Length) bytes)"
    if ($Status -ne 200) {
        $ctx.Response.StatusCode = $Status
        $ctx.Response.ContentType = 'application/json'
        $err = @{ error = @{ code = $Status; message = "mock error $Status" } } | ConvertTo-Json -Depth 5
        $bytes = [Text.Encoding]::UTF8.GetBytes($err)
        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
        $ctx.Response.Close()
        continue
    }
    if ($RequireUsageOption -and $body -notmatch 'include_usage') {
        $ctx.Response.StatusCode = 400
        $ctx.Response.Close()
        continue
    }
    $ctx.Response.ContentType = 'text/event-stream'
    $ctx.Response.SendChunked = $true
    $w = New-Object System.IO.StreamWriter($ctx.Response.OutputStream)
    $w.AutoFlush = $true
    $w.NewLine = "`n"

    # simulate the "thinking" gap, optionally proving liveness with keep-alives
    $waited = 0
    while ($waited -lt $FirstByteDelaySec) {
        $slice = if ($KeepAliveEverySec -gt 0) { [Math]::Min($KeepAliveEverySec, $FirstByteDelaySec - $waited) } else { $FirstByteDelaySec - $waited }
        Start-Sleep -Seconds $slice
        $waited += $slice
        if ($KeepAliveEverySec -gt 0 -and $waited -lt $FirstByteDelaySec) { $w.WriteLine(': keep-alive') }
    }

    for ($i = 0; $i -lt $Frames; $i++) {
        if ($ToolOnly) {
            $delta = @{ tool_calls = @(@{ index = 0; id = 'call_1'; type = 'function'
                                          function = @{ name = 'get_current_datetime'; arguments = '{}' } }) }
        } else {
            $delta = @{ content = "tok$i " }
        }
        $frame = @{ id = 'mock'; choices = @(@{ index = 0; delta = $delta }) } | ConvertTo-Json -Depth 8 -Compress
        $w.WriteLine("data: $frame")
        if (-not $NoBlankLines) { $w.WriteLine('') }
        if ($i -eq 0 -and $ResetAfterFirstFrame) { $ctx.Response.Abort(); break }
        Start-Sleep -Seconds $FrameDelaySec
        if ($KeepAliveEverySec -gt 0) { $w.WriteLine(': keep-alive') }
    }

    if (-not $ResetAfterFirstFrame) {
        $final = @{ choices = @(@{ index = 0; delta = @{}; finish_reason = 'stop' })
                    usage   = @{ prompt_tokens = 11; completion_tokens = 22; total_tokens = 33 } } |
                 ConvertTo-Json -Depth 8 -Compress
        $w.WriteLine("data: $final"); $w.WriteLine('')
        $w.WriteLine('data: [DONE]'); $w.WriteLine('')
    }
    $w.Flush()
    try { $ctx.Response.Close() } catch { }
}

<#
Run:            powershell -File tools\mock-sse.ps1 -FirstByteDelaySec 700
Point the CLI:  $env:MIRA_NVIDIA_BASE_URL = 'http://127.0.0.1:8787/v1/chat/completions'
                .\gemma-lite.ps1 -p 'hello'
#>
```

Matrix to run after each job:

| Scenario | Command | Expected |
|---|---|---|
| long thinking | `-FirstByteDelaySec 700`, defaults | no failure (J1) |
| first-byte budget | `$MIRA_SSE_FIRST_BYTE_TIMEOUT_SEC=5`, `-FirstByteDelaySec 30` | explicit first-byte message (J1) |
| keep-alive keeps stream alive | `$MIRA_SSE_IDLE_TIMEOUT_SEC=5`, mock `-KeepAliveEverySec 2 -FirstByteDelaySec 20 -FrameDelaySec 3` | no timeout (J1) |
| stall after first frame | `-Frames 1 -FrameDelaySec 60 -ResetAfterFirstFrame` | terminates ≤ idle+1 s (J1) |
| Ctrl+C | `-FrameDelaySec 30` then press Ctrl+C | aborts <200 ms, rollback (J2) |
| HTTP error | `-Status 401` | 1 request, clear error, no blocking retry (J3) |
| reset before output | `-ResetAfterFirstFrame` | 2 requests, 1 answer (J3) |
| reset mid-answer | `-Frames 3 -ResetAfterFirstFrame` (with delay) | 1 request, partial + notice (J3) |
| tool-only response | `-ToolOnly` | 1 request, tool runs (J4) |
| usage | default | non-zero ↑/↓ (J5) |
| no blank lines | `-NoBlankLines` | live rendering (J10) |
| `-e` piping | `-e "list files" | clip` | clean single command (J11) |

Regression checks (must be re-run manually): `.sse off` blocking flow, `.shots`/image turn, `.model` picker, `.auth status`, `run_powershell` with `a`/`w`/`d`, `.exportsession` → `.loadsession`.

---

## 8. Suggested commit sequence

1. `fix(sse): configurable connect/first-byte/idle/total timeouts + watchdog (J1)`
2. `fix(sse): Ctrl+C cancels a live stream (J2)`
3. `fix(sse): structured stream failures, honest fallback, session disable flag (J3)`
4. `fix(sse): tool-only responses are not "empty"; usage via stream_options (J4, J5)`
5. `fix(provider): honour xhigh/max; surface finish_reason=length; capability retry (J6, J7)`
6. `fix(history): stop dropping id-less functionResponse pairs (J8)`
7. `refactor(sse): single transport + line reader, drop dead code (J9, J10, J12)`
8. `fix(cli): machine-readable modes never stream (J11)`
9. `fix(safety): Enter=deny, secret redaction, DPAPI token (J13)`
10. `chore: housekeeping (J14)`

Each commit should include the mock-server scenario it was verified against in the message body, because none of this is covered by automated tests today (there is no CI in the repo).

---

## 9. Appendix — exact diff sketch for the reported bug only (fastest possible hotfix)

If the user needs relief **today**, this two-line change per streamer makes the reported failure disappear without the rest of the work:

```diff
-    $request.Timeout = 600000
-    $request.ReadWriteTimeout = 600000
+    # Reasoning models can be silent for many minutes before the first token.
+    # Timeout covers connect + response headers only; keep it generous.
+    $request.Timeout = 3600000            # 60 min for first byte
+    $request.ReadWriteTimeout = 3600000
```

(apply at `:481-482` **and** `:1078-1079`). This is a band-aid: it removes the 600 s cliff but keeps every other defect in §3 — a stalled stream still hangs for an hour, Ctrl+C still does nothing, and a lost stream still re-runs the whole generation. Ship J1–J3 after it.

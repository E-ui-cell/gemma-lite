# 02 — Transport, retries, and provider mapping

**Scope:** every byte that leaves or enters the process: `Invoke-GemmaSseStream` (`:463-649`), `Invoke-GemmaAntigravityStream` (`:1053-1337`), the blocking request block (`:3960-4164`), `Invoke-AntigravityPost` (`:877-896`), `Invoke-AntigravityTokenRequest` (`:768-781`), `Get-GeminiModels` (`:197-219`), `Get-GemmaNvidiaModels` (`:355-366`), `ConvertTo-GemmaNvidiaPayload` (`:367-447`), `Build-GeminiPayload` (`:2174-2242`), and the 3 hard-coded endpoints.
**Findings:** 12 (3 S0, 4 S1, 3 S2, 2 S3) · **Jobs:** 4
**Read first:** `ISSUE-stability-review.md` §2 (root-cause of the 600 s bug — not repeated here).

---

## 1. Verdict

The script has **three transports that do not share anything**: a `HttpWebRequest` SSE reader for OpenAI-style streams, another `HttpWebRequest` reader for Gemini-style streams (with a second, third and fourth parser inside it), and `Invoke-RestMethod` inside a throw-away runspace. They disagree about timeouts, retries, error shape, TLS, buffering and even about what a "response" is. The provider layer is worse: `ConvertTo-GemmaNvidiaPayload` and `Build-GeminiPayload` are two hand-written mappers with no shared model, so every new parameter (effort, thinking level, streaming usage) has to be implemented twice, differently, with no way to see what actually went over the wire.

The fix is not a patch; it is one transport function and one adapter per provider, both small, both testable against a mock server.

---

## 2. What exists today

### 2.1 Call sites and their timeout posture

| # | Call site | Purpose | Timeout | Retry | Cancellable |
|---|---|---|---|---|---|
| 1 | `:463` `Invoke-GemmaSseStream` | NVIDIA chat (stream) | 600 s to headers, **none** afterwards | none (falls back) | no |
| 2 | `:1053` `Invoke-GemmaAntigravityStream` | Gemini + Antigravity chat (stream) | same | none | no |
| 3 | `:3983` `Invoke-RestMethod` in runspace | all providers, blocking | **infinite** | 4 attempts on `timeout|unavailable|reset|closed|name resolution` | yes (Ctrl+C) |
| 4 | `:877-879` `Invoke-AntigravityPost` | project/models/search | **infinite** | 3 attempts in the search request path only | no |
| 5 | `:768` `Invoke-AntigravityTokenRequest` | OAuth refresh | **infinite** | none | no |
| 6 | `:209` `Get-GeminiModels` | model catalogue | **infinite** | pagination only (100 pages) | no |
| 7 | `:358` `Get-GemmaNvidiaModels` | model catalogue | 30 s | none | no |
| 8 | `:2249` Bing scrape | web search fallback | 30 s | none | no |
| 9 | `:1725` `Invoke-WebRequest` / `curl.exe` | quick_web | 15 s / `--max-time 15` | none | no |

Four call sites plus both streaming readers can block the CLI **forever**, and none of them respects a cancellation flag because no such flag exists (see `ISSUE-stability-review.md` STREAM-02 / EXEC-01).

### 2.2 Endpoints are literals in the control flow

```
:3832  https://daily-cloudcode-pa.googleapis.com/v1internal:generateContent
:3839  https://integrate.api.nvidia.com/v1/chat/completions
:3844  https://generativelanguage.googleapis.com/v1beta/models/$MODEL:generateContent
:877   https://daily-cloudcode-pa.googleapis.com/v1internal:<method>
:776   https://oauth2.googleapis.com/token
:209   https://generativelanguage.googleapis.com/v1beta/models
:358   https://integrate.api.nvidia.com/v1/models
```

No override, no region/enterprise variant, no way to point the CLI at a mock. That alone makes the whole script untestable (see `ENG-J1`).

### 2.3 Two stream readers, four parsers

| Path | Parser | Line discipline | Termination |
|---|---|---|---|
| NVIDIA | `data:` + JSON, single-line only | breaks on `[DONE]`/empty (`:558-560`); **malformed JSON silently dropped** (`:555`) | `[DONE]`, EOF |
| Gemini SSE | buffered multi-line `data:`, dispatch on blank line (`:1258-1276`) | `:` comments ignored | EOF, flush at end (`:1285-1290`) |
| Gemini non-SSE | brace-depth JSON array slicer (`:1277-1295`) | line reassembly, string/escape aware | depth returns to 0 |
| (blocking) | none — full JSON body | — | — |

Three of them are only reachable depending on `Content-Type` sniffing (`:1225`), which a proxy can rewrite.

---

## 3. Findings

### NET-F1 · S0 · Four network paths have no timeout at all, and neither stream has a post-header timeout · `verified`

`:3983`, `:895`, `:776`, `:209` and (transitively) every blocking chat request omit `-TimeoutSec`, which in PS 5.1 means *infinite*. Symptom the user sees: the CLI stops responding, Ctrl+C does nothing, the only exit is closing the window. The 600 s bug you reported is the *streaming* sibling of this defect.

**Standard approach:** a single `Invoke-GemmaHttp` wrapper (see §4.1) with a mandatory timeout argument; no call site may reach `Invoke-RestMethod` directly. Enforce with a grep gate in CI:
`Select-String -Path gemma-lite.ps1 -Pattern 'Invoke-RestMethod|Invoke-WebRequest'` must return only the wrapper's lines.

### NET-F2 · S0 · SSE has no post-header timeout, blocking has no retry, streaming has no retry · `verified`

* Streaming: `ReadWriteTimeout = 600000` (`:482`, `:1079`) does not reliably apply to `ReadLineAsync` (async reads). A stalled TCP connection after the first frame hangs forever.
* Blocking: retries 4× (`:3965-3995`) — but only for a status/message regex, with **no jitter**, **no idempotency check** and **`Retry-After` parsed as integer seconds only** (`:3992`, so an HTTP-date `Retry-After` is ignored).
* Streaming: zero retries. Any transient failure escalates straight to "re-send the whole prompt in blocking mode", i.e. a full second generation (`ISSUE-stability-review.md` STREAM-03/05).

**Standard approach:** retry *inside* the transport for both modes, on `408/429/500/502/503/504` + connection errors, with exponential backoff + full jitter, `Retry-After` parsed as both delta-seconds and HTTP-date, a cap (3 attempts), and a rule: **never retry after any response bytes have been delivered to the renderer**.

### NET-F3 · S1 · Errors are printed as raw provider JSON · `verified`

Blocking: `:4072-4112` prints `[API Failure]: HTTP <code> <status>` and dumps up to 1 500 chars of body. Streaming: `:511`/`:1114` embed the body in a thrown string. Nothing extracts the actionable fields that all three providers actually send: `error.message`, `error.status`, `error.code`, `error.details[].reason`, `RetryInfo.retryDelay`, `violations[]`. Users therefore see:

```
[API Failure]: HTTP 400 BadRequest
{"error":{"code":400,"message":"* GenerateContentRequest.contents[3].parts[0].function_response.response:
 FunctionResponse.response is not a valid Struct.","status":"INVALID_ARGUMENT"}}
```

which is where "the CLI is unstable" comes from — the CLI knows the cause and refuses to say it.

**Standard approach:** `Get-GemmaErrorSummary($status, $body)` → `@{ Code; Reason; Message; RetryAfter; Hint }`, with per-provider extractors and a hint table (`400+INVALID_ARGUMENT+function_response` → "history pairing broken; run `.repair`"; `429+RESOURCE_EXHAUSTED` → "quota; retry in Ns or switch model"; `400+thinkingLevel` → "unsupported effort for this model"). Print one line + the hint; keep full body behind `.debug`.

### NET-F4 · S1 · Provider selection is stringly-typed and duplicated per round · `verified`

Inside the loop, three booleans are recomputed every round (`:3817-3819`) and the URL/headers/payload are chosen by an `if/elseif/else` chain (`:3820-3846`). Consequences:

* The Gemini **API-key** provider reuses the *Antigravity* streamer (`:3917`), so it inherits Antigravity-specific header handling (`:1084-1088` skips `User-Agent`/`Accept`/`Content-Type` in `Headers.Add` and sets `UserAgent` separately) even though it has none of the Antigravity headers. Any fix in one path changes the other.
* The Gemini URL embeds `$MODEL` (`:3844`) while the envelope path embeds `$MODEL` too (`:3827`) but NVIDIA uses `$script:MODEL` (`:432`) — after `.model` sets `$script:MODEL`, the loop's plain `$MODEL` resolves to the same variable *only because both live at script scope*. This is an accident waiting for the first function boundary: a `$MODEL` read inside a function would return `$null`.
* `Test-GemmaSseFallbackEligible` (`:448`) and the fallback rebuild (`:3941-3955`) must know the provider again, duplicating the same switch a third time.

**Standard approach:** one `$Provider` object per backend (`Name`, `ChatUrl`, `Headers()`, `BuildBody()`, `Parse()`), selected once per turn. The loop then never mentions a provider.

### NET-F5 · S1 · Parameter support is assumed, not negotiated · `verified` (`PAY-04` in the umbrella doc)

`Build-GeminiPayload` writes `generationConfig` keys unconditionally (`:2196-2209`) and picks thinking parameters by regex on the model id (`:2211-2232`). `ConvertTo-GemmaNvidiaPayload` writes `reasoning_effort` from a fixed map (`:443-445`) and silently drops Gemini-only fields (`safetySettings`, `candidateCount`, `topK`, `responseMimeType`, `stopSequences` have no OpenAI equivalent and are never translated or reported).

So: a user who sets `$MIRA_TOP_K = 40` gets no `top_k` on NVIDIA and **no warning**; a user who sets `$MIRA_CANDIDATE_COUNT = 3` gets a 400 on Gemini-with-tools and no explanation. This is silent configuration loss.

**Standard approach:** a capability descriptor per model (see `FEAT-J5`) with `SupportsTemperature/TopK/Stop/ReasoningParam/StreamUsage/Context`. Builders consult it; anything unsupported is (a) not sent and (b) reported once per session: `[config] topK is not supported by nvidia/nemotron-3.5-… — ignored (use .config to review)`.

### NET-F6 · S2 · `ConvertTo-GemmaNvidiaPayload` loses message structure · `verified`

`:386-428` flattens each turn: all text parts are joined with `\n` into one string, all images are collected and appended as a *single user message after* the text (`:419-426`), and the original order of `text, image, text` is destroyed. For a screenshot-with-caption turn the model sees the caption, then a separate message containing the image — a different prompt than the one the Gemini path builds.

It also emits `content = $null` for a tool-call-only assistant message (`:413`) — correct for OpenAI, but several NIM models require `content: ""`. Worth a capability flag (`EmptyContentForToolCalls`).

**Standard approach:** iterate parts in order and emit content chunks in order (`{type:'text'}`, `{type:'image_url'}` interleaved), preserving order; add the capability flag for the empty-content case.

### NET-F7 · S2 · No connection reuse, no compression, no protocol control · `verified`

Each streaming round creates a fresh `HttpWebRequest` (`:477`, `:1068`) → new TCP + TLS handshake per tool round. In a 10-round task that is 10 handshakes (150-400 ms each on a typical uplink) plus 10 TLS tickets. No `AutomaticDecompression` is requested (so SSE bodies are uncompressed), no `Expect: 100-continue` control (`ServicePointManager.Expect100Continue` defaults to true on .NET Framework → an extra round trip on POST), and `ProtocolVersion` is left at the default.

**Standard approach:** one `HttpClient` (or one `ServicePoint` at minimum) reused for the process, `Expect100Continue = $false`, `AutomaticDecompression = GZip|Deflate`, `Connection: keep-alive` with `MaxServicePointIdleTime` raised above the longest expected stream.

### NET-F8 · S2 · `Content-Type` sniffing decides the parser · `verified`

`:1225` `$isSseMode = ($response.ContentType -like 'text/event-stream*')`. If a corporate proxy normalises the header to `application/json` (common with some WAFs) while still forwarding `data: {...}` frames, the code drops into the brace-depth array parser (`:1277-1295`) and produces **nothing** — silently, because that parser simply never finds a complete object.

**Standard approach:** decide by *content*, not headers: peek the first non-empty line (`data:`/`:`/`{`/`[`), then commit to a parser. Log the sniff result at debug level.

### NET-F9 · S2 · The request body is serialised twice, inconsistently · `verified`

The Gemini body is serialised with `-Depth 20` (`:3841`), the Antigravity envelope and the NVIDIA body with `-Depth 30` (`:3829`, `:3946`), and the fallback rebuild uses yet another depth (`:3951-3954`). `ConvertTo-Json` silently truncates beyond the depth with `…` placeholders — a deeply nested tool schema (or a big image part) can be *mutilated* into invalid JSON, and the resulting provider error will not mention JSON depth.

**Standard approach:** one `ConvertTo-GemmaJson` with `-Depth 100 -Compress` and a size assertion; providers validate `$json -match '"…"'` never appears for truncated markers (or better: use `[System.Web.Script.Serialization.JavaScriptSerializer]`/`ConvertTo-Json -Depth 100` and a round-trip parse check in debug mode).

### NET-F10 · S3 · TLS is configured globally · `verified`

`:34` sets `[Net.ServicePointManager]::SecurityProtocol = Tls12` for the entire PowerShell session at import time. If the script is dot-sourced into a user profile it silently downgrades/upgrades every other module's TLS. Same call repeated inside both streamers (`:475`, `:1072`).

**Standard approach:** set it once, save the previous value, and document it; or use `HttpClientHandler.SslProtocols` on the client instance (`.NET 4.7+`), which is scoped.

### NET-F11 · S3 · `-SkipHeaderValidation` is detected by cmdlet introspection · `verified`

`:891-894` and `:3979-3981` do `(Get-Command Invoke-RestMethod).Parameters.ContainsKey('SkipHeaderValidation')` to decide whether to pass the switch. This breaks under constrained language mode / JEA and adds a `Get-Command` lookup per request. It also hides the real problem: the Antigravity `User-Agent` value is rejected by `HttpClient` on PS 7 (`:867-876` comment) — the transport should own that quirk (set it on `HttpRequestMessage.Headers.TryAddWithoutValidation`), not the caller.

### NET-F12 · S3 · No request identity or timing · `verified`

No request id, no per-phase timing, no way to correlate "the model was slow" with "the network was slow". The status bar shows total elapsed only (`:4433`). This is the difference between a 10-second diagnosis and a source-reading session (see `NET-J4`).

---

## 4. Target design

### 4.1 One transport

```powershell
# Returns a stream, not a string. Callers own the lifetime.
function Invoke-GemmaHttpStream {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][hashtable]$Headers,
        [Parameter(Mandatory)][byte[]]$Body,
        [int]$FirstByteSec = $MIRA_HTTP.FirstByteSec,
        [int]$IdleSec      = $MIRA_HTTP.IdleSec,
        [int]$TotalSec     = $MIRA_HTTP.TotalSec,
        [scriptblock]$IsCancelled = { Test-GemmaCancelRequested }
    )
    # HttpClient + HttpCompletionOption.ResponseHeadersRead
    # -> returns @{ Stream; Response; RequestId; PhaseTimings = @{ Connect; Headers; End } }
}
```

Rules the transport enforces, so no call site has to remember them:

| Rule | Implementation |
|---|---|
| Connect + headers are bounded | linked `CancellationTokenSource` with `CancelAfter(FirstByteSec*1000)` until the first byte is read |
| Idle is bounded | watchdog in the read loop, reset on every chunk *including* `:` keep-alives and `data: [DONE]` |
| Total is optional | third CTS if `TotalSec > 0` |
| user cancel wins | `IsCancelled` polled every 100 ms in the same loop; `OperationCanceledException` mapped to a `cancel`-kind failure |
| no double-billing | the transport records `BytesDelivered`; the caller can ask `$stream.BytesDelivered` before deciding to retry |
| retry only before output | `Invoke-GemmaHttpJson` retries; `Invoke-GemmaHttpStream` retries only if `BytesDelivered -eq 0` |
| errors are typed | throws `GemmaRequestException` with `Kind`/`StatusCode`/`RetryAfter`/`Provider` (see `ISSUE-stability-review.md` J3) |

### 4.2 One canonical path per mode

```powershell
switch ($Mode) {
    'stream'  { $src = Invoke-GemmaHttpStream @common; $result = Read-GemmaChatEvents -Source $src -Provider $p }
    'blocking'{ $raw  = Invoke-GemmaHttpJson   @common; $result = ConvertFrom-GemmaChatResponse -Raw $raw -Provider $p }
}
```

Both return the **same** `ChatResult` (see `ISSUE-stability-review.md` §4.1). The main loop then has exactly one branch: `$result = Invoke-GemmaChat -Request $ir -Mode (stream? 'stream':'blocking')`.

### 4.3 Provider adapter contract

```powershell
$Provider = @{
    Name       = 'nvidia' | 'gemini' | 'antigravity'
    ChatUrl    = { param($model) … }
    Headers    = { … }                     # full, incl. UA/Client-Metadata for antigravity
    BuildBody  = { param($ir, [bool]$stream) … }
    DecodeEvent= { param($json) … }        # -> TextDelta | ReasoningDelta | ToolCallDelta | Usage | Done | Error
    FromBlocking={ param($raw) … }         # -> ChatResult
    Capabilities = { param($model) … }     # supported params (see FEAT-J5)
}
```

Everything provider-specific lives here, including the Antigravity envelope, the `alt=sse` suffix, the `SkipHeaderValidation` quirk (handle it with `TryAddWithoutValidation` instead), and the `functionCall`/`tool_call` shape conversions.

### 4.4 Error taxonomy

```powershell
switch -regex ($code) {
    '401|403'                       { Kind='auth';    Hint='check .auth status / GEMINI_API / NVIDIA_API_KEY' }
    '429|RESOURCE_EXHAUSTED'        { Kind='quota';   Hint="rate limited; retry in $retryAfter s or .model switch" }
    '400.*thinkingLevel|effort'     { Kind='param';   Hint=".effort $effort is unsupported by $model" }
    '400.*function_response|tools'  { Kind='history'; Hint='tool pairing broken; .repair to rebuild history' }
    '5\d\d'                         { Kind='server';  Hint='provider error; retrying' }
    default                         { Kind='api';     Hint='see .debug for the full body' }
}
```

---

## 5. Jobs

### NET-J1 · Single transport with budgets, cancellation and retries

**Priority:** S0 · **Depends on:** ENG-J1 · **Effort:** L

**Files:** new `Invoke-GemmaHttp*` functions near `:463`; replace `:463-649`, `:1053-1337`, `:3960-4164`; endpoints overridable at `:209`, `:358`, `:776`, `:877`, `:3832`, `:3839`, `:3844`.

**Steps**

1. Add the `$MIRA_HTTP` config block (FirstByteSec 900, IdleSec 600, TotalSec 0, BlockingSec 1800, MaxRetries 3) and `MIRA_*_BASE_URL` overrides.
2. Implement `Invoke-GemmaHttpStream` (§4.1) on `HttpClient` (`Add-Type -AssemblyName System.Net.Http` for 5.1), one client per process, `Timeout = InfiniteTimeSpan`.
3. Implement `Invoke-GemmaHttpJson` for blocking calls: same client, same retry policy, `Retry-After` in both formats, jitter, and a hard `MaxRetries`.
4. Route **all nine** call sites from §2.1 through these two functions. Delete `ServicePointManager` writes from the streamers; keep one at startup.
5. Move `Get-GemmaSseEvents` (a single parser, see NET-J2) into the transport layer.
6. Assert the invariant in code: any retry path checks `BytesDelivered -eq 0`.

**Acceptance**

1. `-FirstByteDelaySec 700` mock: stream succeeds, no timeout (the reported bug).
2. `-IdleSec 5` + `: keep-alive` every 2 s: no timeout; without keep-alives: fails at 5 s ± 1 s.
3. Kill the mock mid-response (`-ResetAfterFirstFrame`): failure surfaces in <2 s with `Kind=transport`, exactly one retry (request counter = 2), and no duplicate text.
4. Mock returns 429 with `Retry-After: 2`: two attempts, second after ~2 s, both logged.
5. Mock returns 429 with `Retry-After: Wed, 21 Oct 2026 07:28:00 GMT`: delay parsed from the date, not zero.
6. Mock accepts a slow TLS handshake (use `-FirstByteDelaySec 0` + a delay *before* accept): bounded by `FirstByteSec`, never by infinity.
7. `Select-String 'Invoke-RestMethod|Invoke-WebRequest'` in the script returns only the transport implementation.
8. Ctrl+C at any point during any of the above aborts within 200 ms.

**Tests:** `Transport.Tests.ps1` (timeout maths with a fake clock, retry policy table, `Retry-After` parsers), `Sse.Tests.ps1` (parser fixtures).
**Don't:** keep `ReadWriteTimeout` as a safety net — it silently does nothing for async reads and produces false confidence. Don't reuse a single `CancellationTokenSource` across retries; create one per attempt and link it to the user cancel.
**Done:** acceptance 1–8, both providers unaffected functionally (regression §6), `$MIRA_HTTP` documented in `.config`.

### NET-J2 · Provider adapters + one SSE parser

**Priority:** S1 · **Depends on:** NET-J1 · **Effort:** L

**Files:** `:367-447` (NVIDIA mapper), `:2174-2242` (Gemini builder), `:1053-1337` (Antigravity decode), `:651-700` (response → Gemini shape), `:3820-3846` (selection).

**Steps**

1. Define the IR and `ChatResult` (`ISSUE-stability-review.md` §4.1) as plain hashtables with a fixed shape.
2. Implement one `Read-GemmaSseEvents` parser: byte-buffered, CRLF/LF/CR, multi-line `data:`, `event:`/`id:` ignored, `:` comments → `KeepAlive` event, `[DONE]` → `Done`, max event 8 MB, chunk-boundary safe. **Malformed frames are counted and reported** (`.debug` + a one-line `[stream] 3 malformed frames skipped`), never silently dropped as at `:555`.
3. Implement the three adapters (§4.3), each with `DecodeEvent`, `FromBlocking`, `BuildBody`, `Headers`, `ChatUrl`.
4. Delete the brace-depth array parser; if the Antigravity endpoint really returns an array, adapt the *event source* to synthesise frames from it (same event contract), not a second decode path.
5. Delete `ConvertFrom-GemmaNvidiaResponse`'s Gemini-shape simulation (`:651-700`): the IR removes the need to pretend NVIDIA responses are Gemini candidates.
6. Move the Antigravity envelope/`alt=sse`/`User-Agent` handling into `antigravity.Headers`/`ChatUrl`.

**Acceptance**

1. All three providers produce identical `ChatResult` shapes for the same logical content (unit test with recorded fixtures).
2. Mock `-ArrayMode` renders live (events synthesised from the array).
3. Mock with `Content-Type: application/json` but `data:` frames still parses (content sniffing, NET-F8).
4. Interleaved `text, image, text` survives NVIDIA conversion in order (fixture assertion on the built body).
5. `-NoBlankLines` renders live.
6. Tool-call deltas from both shapes assemble to the same `ChatResult.ToolCalls`.

**Tests:** `Providers.Tests.ps1` — per-provider body builders and decoders against fixtures; `Sse.Tests.ps1`.
**Don't:** change the Antigravity HTTP envelope, headers or `thoughtSignature` handling — they are verified working.
**Done:** acceptance 1–6 + fixtures committed.

### NET-J3 · Error taxonomy and user-facing messages

**Priority:** S1 · **Depends on:** NET-J1 · **Effort:** S

**Files:** `:4072-4112`, `:511`, `:1114`, `:4180-4187`.

**Steps:** implement `Get-GemmaErrorSummary` (§4.4) for all three providers; print `[error] <kind>: <message>` + `hint:` + `(.debug for body)`; keep the raw body only in the debug log; add the `400 + function_response` hint that names the repair path (see `HIST-J2`).

**Acceptance:** 401, 403, 429, 400-invalid-argument, 400-thinkingLevel, 500 and a DNS failure each produce one line + one hint, no JSON dump, and the exit code is 1 in `-p` mode.
**Tests:** `Errors.Tests.ps1` — summary table over 10 recorded bodies.
**Done:** acceptance + no raw-body dump outside debug.

### NET-J4 · Request tracing

**Priority:** S2 · **Depends on:** NET-J1 · **Effort:** S

**Files:** new `.debug` command near `:3400`; transport hooks.

**Steps:** write one JSON line per request to `%LOCALAPPDATA%\GemmaLite\debug.log` when `.debug on`: `{ ts, provider, model, request_id, mode, url, body_bytes, status, phase:{connect,headers,first_byte,end}, retries, error_kind }`; API keys masked as `***`; rotate at 10 MB; `.debug` prints the path and the last 5 entries.

**Acceptance:** the 600 s scenario is diagnosable from the log alone (first-byte timestamp present); `.debug off` writes nothing; the log never contains an API key or a full prompt.
**Done:** acceptance + path documented in `.help`.

---

## 6. Block regression checklist

1. `.sse on` **and** `.sse off` for all three providers (mock and live).
2. Tool round-trip (2+ rounds) per provider.
3. Image turn per provider (screenshot inline).
4. `.model` switch mid-session, both directions.
5. Antigravity OAuth refresh (expire the token artificially).
6. `429` with and without `Retry-After`; `503`; DNS failure; wrong key.
7. Cancellation at connect / first byte / mid-stream / between retries.
8. No provider JSON dumped to the console in any failure case.

## 7. Out of scope

* Proxy/enterprise CA configuration — needs a config surface, so it lands with `FEAT-J7` (config file) via `HttpClientHandler.Proxy`; not required for stability.
* HTTP/2 multiplexing (PS 5.1 limits it; PS 7 will get it from `HttpClient` for free).
* Streaming over WebSockets (no provider needs it).

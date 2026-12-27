# 03 — Conversation state and history integrity

**Scope:** `$Contents` — the single in-memory transcript — and everything that mutates it: `New-GemmaAssistantMessage` (`:404-418`), the turn loop's rollback/append logic (`:3679-3706`, `:3807-3812`, `:4170-4200`, `:4460-4490`), `Add-GemmaHistoryMessage` (`:1641-1649`), `Invoke-GemmaHistoryTrim` (`:2360-2440`), `Invoke-GemmaContextCompaction` (`:2336-2405`) — tool-output pruning, not summarisation, `Repair-GemmaMessages` (`:3192`, invoked at `:4484`), `Remove-GemmaConsumedImages` (`:2020`, invoked at `:4487`), and the token estimates (`:2418`, `:3875-3886`).
**Findings:** 9 (2 S0, 4 S1, 2 S2, 1 S3) · **Jobs:** 5
**Read first:** `00-INDEX.md` §2, `ISSUE-stability-review.md` HIST-01/02.

---

## 1. Verdict

`$Contents` is a flat `ArrayList` of provider-shaped hashtables — not an internal representation — and **nine different code paths mutate it** with no shared invariants. The result is a transcript that is silently malformed after almost any interesting event: a failure mid-stream, a tool round, a tool-output prune, a trim, a history repair, or a session reload. Every malformation is then reported by the provider as a 400 with a message nobody reads (see NET-F3).

The state layer must own three rules and enforce them in one place: **(a)** every tool call has exactly one matching response in the next turn, **(b)** roles alternate legally for every provider, **(c)** nothing is removed without removing its pair. Today rule (a) is violated by design (`:408`), rule (b) is violated by trim/compaction, and rule (c) is not implemented anywhere.

---

## 2. What exists today

```
$Contents = [System.Collections.ArrayList]::new()        :2443   (session-global)
turn:      $turnStartCount = $Contents.Count             :3681
           add user message (+ images, + offload note)   :3684-3690
  round:   $roundStartCount = $Contents.Count            :3807
           tool-output prune (proactive)                 :3888  KeepRecentTurns 6
           trim      (proactive)                         :3890  KeepRecentTurns 4
           request → stream/blocking
           on failure: rollback to $roundStartCount      :4194-4197
           append assistant (incl. reasoning)            :4170-4200
           tool exec → append tool result                :4281-4300
  end:     assistant append to history                   :4477  (includes reasoning)
           Repair-GemmaMessages  -FromIndex turnStart    :4484
           Remove-GemmaConsumedImages -FromIndex …       :4487
```

Message shape (`:404-418`): `@{role; content}` where `content` is a `string` or an `ArrayList` of `@{text}` / `@{inlineData=@{mimeType;data}}` / `@{functionCall=…}`; tool results append `@{functionResponse=@{name;response}}`. It is *Gemini-shaped*, and the NVIDIA mapper converts it at send time (`:367-447`).

---

## 3. Findings

### HIST-F1 · S0 · Reasoning is replayed as assistant content · `verified`

`:4388` builds `$reply = $thought + $answer`, `:4400-4460` prints it, and `:4477` appends `$reply` to `$Contents` as the assistant turn. Every subsequent request therefore sends the model's own chain-of-thought back as if it had said it. Consequences: token waste (thoughts are 2-5× the answer), reasoning drift, and — for models with thinking enabled — provider rejections where reasoning content is not allowed in input.

**Standard approach:** keep `thought` out of `content`; either drop it or put it in a provider-specific field only when the provider accepts it (`ContentPart.thought = $true` for Gemini).

### HIST-F2 · S0 · Tool results are attached without identity · `verified`

`:408` creates `functionResponse = @{ name = $name; response = … }` — no `id`, no `tool_call_id`. The Gemini `functionCall` parts minted at `:4300-4340` do carry an `id`-like field when the provider sent one (OpenAI-shape `id`, Gemini `name`), but that id is **never written back** into the response part. NVIDIA's OpenAI-compatible API *requires* `tool_call_id` on `role:'tool'` messages; the mapper emits `tool_call_id = ''` (`:420-426`), which several NIM deployments reject with `400 invalid tool_call_id`, and others silently associate with the wrong call.

Second-order: when the model emits two calls in one turn, both responses are separate `function`-role messages, and the NVIDIA mapper emits two `role:'tool'` messages **after** the assistant message — correct order — but without ids. With three or more parallel calls, the model can no longer tell which result belongs to which call.

**Standard approach:** the IR carries `CallId`; the response part carries `CallId`; the mapper emits `tool_call_id`; a validator asserts every response's id exists in the preceding assistant turn.

### HIST-F3 · S1 · Six writers, zero invariants · `verified`

| Writer | Line | Invariant risk |
|---|---|---|
| user turn append | `:3684-3690` | adds a user message even if the previous turn ended with an unanswered tool call |
| rollback on failure | `:2381-2391` `Rollback-MiraTurn`, called `:4032`/`:4503`, plus inline `RemoveAt` loops at `:3893`/`:4107` | four copies of the same idea; covers only the current round |
| assistant append | `:4170-4200` | may append an **empty** assistant message when the stream produced nothing (then `$null` content) |
| tool result append | `:4281-4300` | one message per call, no pairing record |
| pruning | `:3888`, `:4102` (`Invoke-GemmaContextCompaction`) | rewrites old tool payloads to stubs in place — see HIST-F4 |
| trim | `:3890`, `:4104` | `RemoveAt(0)` — see HIST-F5 |
| session load | `:3493-3600` | restores whatever was on disk, unvalidated |
| repair | `:3192-3290` via `:4484` | mints call ids it never writes back; ignores empty parts and leading-assistant turns |
| media removal | `:2020-2055` via `:4487` | replaces image parts with stubs in the *live* history (see SESS-F2) |

Nothing asserts: alternation, tool pairing, non-empty content, no leading assistant turn, image parts inside the correct role.

**Standard approach:** a single `Add-GemmaTurn` / `Add-GemmaToolResults` API that validates before appending, and `Assert-GemmaHistory` used in tests and (debug mode) before every request.

### HIST-F4 · S1 · There is no compaction — only destructive pruning of old tool output, with no recovery pointer · `verified`

`Invoke-GemmaContextCompaction` (`:2336-2405`) is the function named "compaction". It does **not** summarise anything. It walks the transcript up to `$Contents.Count - $KeepRecentTurns` (a **message** count, `:2341`), and for every `user` turn it finds whose `functionResponse` serialises to more than 4 000 chars, it replaces the payload with:

```json
{ "output": "Output of tool 'run_powershell' was pruned from context to stay within the token budget.
             Ask for the command to be re-run if you need the data again." }
```

That is the entire memory strategy. Consequences, all of them user-visible:

1. **Information is destroyed, not compressed.** The model is told to *re-run the command*. For a 20-minute build, an expensive search, or a command with side effects (`git log`, a deploy check, a database query) re-running is not free and may not be possible. There is no summary, no file pointer, no id — because the offload path that would supply one is dead (`SESS-F5`).
2. **Scope is a message count, not a turn boundary** (`:2341`). In a long tool loop (12 tool calls inside one turn) the pruning window reaches *into the current turn* and stubs the very results the model is working from, mid-task.
3. **It only prunes tool responses.** Large user text (a pasted 30 KB log via `.text`, a `.file` ingest) and large assistant turns are never pruned, so the budget can be exceeded with nothing to do about it.
4. **Nothing tells the user.** The only signal is one line printed at `:3892` listing counts, and only when the *pre-request estimate* tripped the budget.
5. **No reversible form.** A summary can be re-read; a stub cannot. Compare `SESS-J2` (offload with an id the model can page through) — the stub should carry that id, and today it cannot.

The neighbouring `Invoke-GemmaHistoryTrim` (`:2360-2440`) is the only thing that ever removes turns, and it removes **messages** one at a time (HIST-F5). So the CLI's complete memory management is: stub old tool output, then delete the oldest messages until the estimate fits.

**Standard approach:** three distinct mechanisms, in this order of preference — (a) keep tool output out of the transcript in the first place (inline cap + offload id: `SESS-J2`), (b) when the budget is hit, **summarise** whole turns into a checkpoint the model can reason from (design in `09-agent-architecture-comparison.md`, `AGE-J3`), (c) only as a last resort drop whole turns from the front (`HIST-J3`). Every case must leave a pointer that can be recovered.

### HIST-F5 · S1 · Trim removes messages one by one and silently breaks pairing · `verified`

`Invoke-GemmaHistoryTrim` (`:2360-2440`): while the estimate exceeds the budget, `RemoveAt(0)` (`:2436`), with a loop guard to stop when count ≤ `KeepRecentTurns`. Nothing checks whether index 0 is a `function`/`tool` message, an assistant message, or an image-only message. The function's own header comment (`:2367-2371`) claims *"Whole turns are removed so functionCall/functionResponse pairing is never broken"* — the body removes **one message at a time** and never checks roles. It also re-estimates each iteration, which is O(n²) over a 200-message history and produces a different cut point on every run for the same input (the estimate depends on string lengths only, so it is at least deterministic — but the cut is arbitrary).

Its `KeepRecentTurns 4` is a message count, so with tool calls a "4" can be a single turn.

**Standard approach:** compute a turn-indexed prefix, then drop whole turns; never drop an assistant message without its tool responses and vice versa; stop at the first turn that fits.

### HIST-F6 · S1 · The two token estimators disagree and neither is used for the decision that matters · `verified`

Three estimates exist:

* char/4 arithmetic, written out three times: `:2418` (trim), `:3886` (pre-request estimate), `:2437` (per-element decrement).
* `usageMetadata.promptTokenCount` / `usage.prompt_tokens` — captured at `:4188` and **written to `$script:LastPromptTokens` which is never read** (single occurrence in the file).
* `$MIRA_CONTEXT_TOKEN_BUDGET = 250000` (`:100`) — a fixed constant, while the actual model context is 128k for several configured models (`ISSUE-stability-review.md` PAY-03).

So the CLI can trim to 250k for a 128k model (guaranteed 400), or refuse to trim when the real prompt is already 200k.

**Standard approach:** a per-model `ContextLimit` (capability descriptor, `FEAT-J5`); budget = `ContextLimit - MaxOutput - Reserve`; use real usage from the last response when available, the heuristic only as a fallback and *with a safety factor of 1.3*.

### HIST-F7 · S2 · Empty and content-less messages are appended · `verified`

`:4170-4200` appends the assistant message after the stream ends even when no text, no thought and no tool call arrived (e.g. the stream was terminated by the idle timeout in the middle of a thought). The result is `@{role='assistant'; content=''}` — Gemini accepts it, NIM sometimes returns `400 contents[2].parts must not be empty`, and the *next* turn is now user→assistant(empty)→user, which several providers treat as an error.

Likewise the per-turn `Remove-GemmaConsumedImages` call (`:4486`, body `:2020-2055`) can leave `parts` as an empty array when the only part was an image, and no validator exists to notice.

**Standard approach:** validation in `Add-GemmaTurn`: no empty content, no empty parts array; if the assistant produced nothing, do **not** append — roll back and report the failure.

### HIST-F8 · S2 · Repair runs best-effort, mints ids it never persists, and ignores whole classes of damage · `verified`

`Repair-GemmaMessages` (`:3192-3290`) is the one component that *does* try to enforce pairing, and it is better than nothing. Three defects keep it from being a guard:

1. **Minted ids are never written back.** Pass 1 (`:3203-3212`) mints `call_<guid12>` for every `functionCall` without an id and stores it only in the local `$callIds` set. The part itself keeps its empty id, so the corresponding `functionResponse.id` can never match it, and pass 1 will drop the very response it just tried to legitimise (`:3228-3232`). Net effect: a tool round without ids is *deleted* rather than repaired.
2. **Invocation is optional and silent.** `if (Get-Command Repair-GemmaMessages -ErrorAction SilentlyContinue) { … }` (`:4484`) — if the function is renamed, moved into a dot-sourced file, or the script is parsed with a different scope, the repair silently stops running and nothing reports it. Same pattern for `Remove-GemmaConsumedImages` (`:4487`).
3. **Only two damage classes are handled.** It fixes id mismatches within `-FromIndex $turnStartCount`. It does *not* fix: empty `parts` arrays, empty `text`, a transcript that starts with or ends with a `model` turn, consecutive same-role turns, or a turn with `parts = $null`. Those are the classes HIST-F7 and HIST-F4 produce.

Also worth knowing: because it is scoped to `-FromIndex $turnStartCount`, damage created in *earlier* turns (e.g. by a trim) is never revisited.

**Standard approach:** `Test-GemmaHistory` returns a list of violations; `Repair-GemmaHistory` fixes each class and *writes back* every mutation; both are pure functions over the transcript and are unit-tested with one fixture per violation class (see HIST-J5).

### HIST-F9 · S3 · The transcript is provider-shaped, so "state" changes shape with the provider · `verified`

Because `$Contents` is Gemini-shaped, the NVIDIA path converts on the way out (`:367-447`) and *back* on the way in (`:651-700` synthesises Gemini candidates from OpenAI choices). Anything provider-specific (thought signatures, `reasoning_content`, `tool_call_id`, `index`-based delta assembly) therefore cannot be stored faithfully: switching `.model` mid-session from NVIDIA to Gemini mid-tool-round loses information and, in the reverse direction, produces the `$null` content case from NET-F6.

**Standard approach:** store the IR (§4), serialise to provider shapes only at the edge. The session file stores IR, so `.exportsession` output is provider-neutral and `.loadsession` can be resumed with a different provider.

---

## 4. Target design

### 4.1 Transcript model

```powershell
$Contents = [System.Collections.ArrayList]::new()   # of Turn objects, not messages

$Turn = @{
    Role      = 'user' | 'assistant'
    Parts     = @(                                    # ordered, typed
        @{ Kind='text';    Text='…' }
        @{ Kind='reasoning'; Text='…' }               # never serialised to providers unless allowed
        @{ Kind='image';   Mime='image/png'; Bytes=[byte[]] }
        @{ Kind='toolCall'; CallId='…'; Name='run_powershell'; Args=@{…} }
        @{ Kind='toolResult'; CallId='…'; Ok=$true; Output='…'; ExitCode=0 }
    )
    Meta = @{ Provider='gemini'; Model='…'; Tokens=$null; Ts=[datetime]::UtcNow }
}
```

All mutation goes through:

```powershell
function Add-GemmaTurn       { param($Role, $Parts)   … validation + append … }
function Add-GemmaToolResult { param($CallId, $Result) … finds owner turn by CallId or throws … }
function Remove-GemmaTurns   { param([int]$From, [int]$Count) … turn-granular … }
function Assert-GemmaHistory { param($History) … returns @() when clean … }
```

`Assert-GemmaHistory` checks (each a test case):

1. `History[0].Role -eq 'user'`.
2. Roles alternate except that consecutive `user` turns are merged and `toolResult` parts only appear on `user` turns (Gemini) / `tool` messages (NVIDIA).
3. Every `toolCall` part has exactly one `toolResult` with the same `CallId`, in the next turn.
4. No turn has zero parts; no part has empty `Text` (except `toolResult` with a legitimately empty output — allow but mark).
5. Image parts only on `user` turns.
6. `reasoning` parts never appear on `user` turns.

### 4.2 Budget

```powershell
$budget = Get-GemmaContextBudget -Model $script:MODEL
# = ContextLimit - MaxOutputTokens - 10_000 reserve - tool-schema tokens
# real usage preferred: $Contents.LastAssistant.Meta.Tokens.Prompt
# fallback: heuristic * 1.3
```

Trim/compact only at turn granularity, and only when `$used -gt $budget`.

### 4.3 Failure semantics

| Event | Action |
|---|---|
| Stream fails before any text | roll back to `$roundStartCount`, no assistant turn |
| Stream fails mid-thought | roll back; report |
| Stream fails mid-answer | **keep** the partial answer, mark `Meta.Incomplete = $true`, append an `assistant` turn, and tell the user; next turn works |
| Tool fails | append `toolResult` with `Ok=$false` + `ExitCode` + stderr; never skip the response |
| Tool output truncated | append note inside `toolResult.Output` (`…[truncated N bytes]`) so the model knows |

---

## 5. Jobs

### HIST-J1 · IR + `Add-GemmaTurn`/`Add-GemmaToolResult`/`Assert-GemmaHistory`

**Priority:** S0 · **Depends on:** ENG-J1 · **Effort:** L

**Files:** `:404-418`, `:1641-1649`, `:3679-3706`, `:4170-4200`, `:4281-4300`, `:4460-4490`; providers as in `NET-J2`.

**Steps**

1. Introduce the `Turn`/`Part` shape (§4.1) and route **every** append through the three functions. Convert at the provider edge only.
2. Implement `Assert-GemmaHistory` with the six checks; call it (a) in tests, (b) before each request when `.debug on`, throwing with the offending index.
3. Replace `Repair-GemmaMessages` with `Test-GemmaHistory` + `Repair-GemmaHistory` (HIST-F8): write back every mutation, cover all six violation classes, and call it **unconditionally** (no `Get-Command` guard) after every turn and after `.loadsession`/`--resume`.
4. Migrate session files: accept both shapes on load (v1 messages, v2 turns), write v2 with a `format` field.

**Acceptance**

1. A 3-round tool task produces a transcript that passes `Assert-GemmaHistory` (dump it and assert in a test).
2. Parallel tool calls (2 and 3 calls in one turn) round-trip with matching ids on both providers.
3. A mid-answer abort yields a valid transcript with `Incomplete = true`.
4. A v1 session file loads, converts to v2, and passes assertions; re-saving writes v2.
5. No provider-specific field (e.g. `functionCall`) appears in the persisted session.

**Tests:** `History.Tests.ps1` — one test per assertion rule (6), plus the parallel-call and incomplete-turn cases.
**Don't:** keep the "Gemini-shape is the state" shortcut inside the NVIDIA adapter; that is the source of HIST-F9.
**Done:** acceptance 1–5 + `Assert-GemmaHistory` clean in all fixtures.

### HIST-J2 · Keep reasoning out of the transcript

**Priority:** S0 · **Depends on:** HIST-J1 · **Effort:** S

**Steps:** stop concatenating `$thought` into `$reply` (`:4388`); store reasoning as `Kind='reasoning'` part with `Meta.Persist = $false` by default; providers receive it only when their capability flags it (`gemini: thought=$true`; `nvidia: reasoning_content`); `.debug on` may keep it in the session file for inspection.

**Acceptance:** after a turn with thinking, a request capture (mock) contains no reasoning text for NVIDIA; for Gemini it appears only with `thought=true`; token count drops by the thought length; `.show reasoning` still displays it live.
**Tests:** `History.Tests.ps1::reasoning-not-replayed`.
**Done:** acceptance + no regression in live thinking display.

### HIST-J3 · Turn-granular trim, recoverable stubs, real budget

**Priority:** S1 · **Depends on:** HIST-J1, SESS-J2 · **Effort:** M

*Design cross-reference: the summary checkpoint that replaces destruction with compression is `09-agent-architecture-comparison.md` `AGE-J3` (invariants P8–P10).*

**Files:** `:2336-2405` (the function currently called compaction), `:2360-2440` (trim), `:3872-3905`, `:4090-4110`.

**Steps**

1. Implement `Get-GemmaContextBudget` (§4.2) with a per-model `ContextLimit` (`FEAT-J5` supplies it).
2. Rename the current function to `Invoke-GemmaToolOutputPrune` and scope it to **completed turns only** (never touch the current round), keeping the "oldest first, stop when the budget is met" rule.
3. Make the stub **recoverable**: include the tool name, the byte count, a `get_tool_output` id when the output was offloaded (`SESS-J2`), and — when it was not offloaded — an explicit `rerun_hint` naming the exact command/args so the model can decide, instead of "ask for the command to be re-run".
4. Trim: drop whole turns from the front until `used <= budget`; never split a turn; recompute in one pass (today's loop re-estimates per element, `:2418-2437`).
5. Call each at most once per round; log `[context] 184k/250k → pruned 9 tool outputs (-61k), dropped 3 turns (-22k)`.
6. Remove the fixed `250000` default in favour of the model limit (keep the variable as an override cap). The summary-checkpoint mechanism is `AGE-J3`, not this job.

**Acceptance:** a 300k-token fixture ends under budget with `Assert-GemmaHistory` clean; a 12-call tool round never has its own results pruned; every stub contains either an offload id or a runnable hint; the same input produces the same cut (deterministic); no user/assistant text turn is ever pruned by this function.
**Tests:** `Context.Tests.ps1` — budget maths, turn-cut invariants, stub content, current-round protection.
**Done:** acceptance + no 400 `function_response` errors in the regression run.

### HIST-J4 · Real usage accounting

**Priority:** S2 · **Depends on:** NET-J2 · **Effort:** S

**Steps:** store `Meta.Tokens = @{ Prompt; Completion; Reasoning; Cached }` on each assistant turn from `usageMetadata`/`usage`; delete `$script:LastPromptTokens` if still write-only; show `[tokens 12.3k/250k in, 1.1k out]` in the status line (EDIT-J2) and in `.session` output.

**Acceptance:** numbers match the provider's usage block for a real turn; when absent (some NIM models) the estimate is shown with a `~` prefix.
**Done:** acceptance + no write-only variables left in this block.

### HIST-J5 · History invariants enforced at load and in debug

**Priority:** S2 · **Depends on:** HIST-J1 · **Effort:** S

**Steps:** on `.loadsession`, `--resume` and `.repair`, run `Assert-GemmaHistory`; if it fails, run `Repair-GemmaHistory`, print a one-line summary of what was fixed, and continue. Add `.repair` as an explicit command that prints the report (today the per-turn call at `:4484` is silent and best-effort).

**Acceptance:** a deliberately corrupted session file (orphan tool message, empty assistant, leading assistant) loads with a report and a clean transcript; `.repair` prints the same report on demand.
**Done:** acceptance + tests for each corruption kind.

---

## 6. Block regression checklist

1. Single-turn Q&A → transcript parses on both providers.
2. 3-round tool task; 2 and 3 parallel calls.
3. Abort mid-thought / mid-answer.
4. `.model` switch mid-session (both directions).
5. Long session > budget → trim → next turn works.
6. Compaction after a tool round.
7. `.exportsession` / `.loadsession` / `--resume` round-trip, old format and new.
8. Screenshot turn (image part) then trim.
9. Reasoning turn then second turn (no replay).
10. `Assert-GemmaHistory` clean at the end of every case above.

## 7. Out of scope

* Server-side context caching (`$GeminiCachedContent`, `:146`, is assigned and never sent). That is a feature request, not a state bug, and is not part of this program; delete the dead variable per `ENG-J5`.
* Multi-session isolation (one process, one transcript — see `SESS-J5`).
* Message-level "undo" (out of scope for the stability program; note as a feature).

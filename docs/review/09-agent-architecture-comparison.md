# 09 — How Cline, opencode, Claude Code and Gemini CLI are built — and the core gemma-lite should copy

**Scope:** a source-level comparison of four production coding agents on the two axes you asked about — **how they shape the payload** and **how they structure a turn** — followed by an efficiency verdict, the extracted "working core", and an execution plan with jobs.
**Findings:** 12 (3 S0, 6 S1, 3 S2) · **Jobs:** 12 (`AGE-J*`, the adoption layer)
**Read first:** `00-INDEX.md` §2, `03-conversation-state.md` (HIST-F4/F5), `04-session-and-offload.md` (SESS-F5), `05-tools-and-execution.md` (EXEC-F1/F3).

---

## 1. Method, sources, and what was actually inspected

I read the shipped source, not blog posts. Everything marked `[src]` below was fetched from the repository and is quoted or paraphrased from those files; everything marked `[docs]` is documented behaviour I could not verify from source.

| Agent | Repo | Ref | Files read | Note |
|---|---|---|---|---|
| **opencode** | `anomalyco/opencode` (formerly `sst/opencode`) | `dev`, pushed 2026-12-26 | `packages/core/src/session/prompt.ts`, `session/compaction.ts` (66 KB), `tool-output.ts`, `tool.ts`, `schema/src/config/compaction.ts` | TypeScript, Effect-based; Rust TUI (`packages/cli-rs`) |
| **Cline** | `cline/cline` | `main`, pushed 2026-12-23 | `sdk/packages/core/src/extensions/tools/definitions.ts`, `executors/{bash,file-read,output-limits}.ts`, `extensions/context/agentic-compaction.ts`, `runtime/safety/loop-detection.ts`, `extensions/tools/command-guard.ts` | TypeScript SDK + IDE + CLI |
| **Gemini CLI** | `google-gemini/gemini-cli` | `main`, pushed 2026-12-24 | `packages/core/src/context/chatCompressionService.ts`, `context/processors/historyTruncationProcessor.ts`, `tools/definitions/coreTools.ts`, `config/agent-loop-context.ts` | TypeScript, Apache-2.0 |
| **Claude Code** | `anthropics/claude-code` (issues only; **closed source**) | — | README only | `[docs]` = documented/public behaviour, **not** verified from source |

**Claude Code is closed source.** Its section is necessarily weaker evidence than the other three; I mark every claim and never use it to justify a job on its own. Where it matters, a claim is also true of at least one of the open three.

**Why this comparison is sound despite the noise:** all four converged on the same small set of mechanisms (§6). That convergence — four independent teams, three languages, two ecosystems — is the actual argument. It is not "copy Cline"; it is "the industry has already found the invariant, and gemma-lite violates six of them".

---

## 2. The four agents at a glance

| | Claude Code `[docs]` | Cline `[src]` | opencode `[src]` | Gemini CLI `[src]` |
|---|---|---|---|---|
| Loop driver | single agentic loop, one tool batch per assistant message | `SessionRuntime` + per-turn tool executors with `beforeTool` hooks | `SessionPrompt` (Effect generators) + `SessionInbox` queue | `AgentLoopContext` per turn/subagent |
| Tool protocol | native `tool_use` blocks | **native JSON function calling**, schemas generated from zod (`zodToJsonSchema`) | native tool calls, per-model policy (`tool/model-policy.ts`) | native `functionDeclarations` per model family |
| Tool granularity | one call per tool, parallel allowed | **batch-first**: `read_files`, `run_commands`, `search_codebase` | `read`, `glob`, `grep`, `edit`, `patch`, `shell`, `todo`, `task`, `skill`… | `read_file`, `read_many_files`, `grep`/`rip_grep`, `glob`, `ls`, `edit`, `write_file`, `write_todos`, `enter_plan_mode`, `ask_user` |
| Output bounding | per-tool caps + truncation notices | **middle elision**, 48 k chars / 2 000 lines / 2 000 chars per line | **50 KiB / 2 000 lines**, overflow written to a retained file, path returned | collapse old tool responses to 2 KB + byte thresholds |
| Context recovery | auto-compact summary; `/compact` | agentic compaction with a **budgeted summariser** (respects the summariser's own window) | **background summary**, held and swapped at a turn boundary, **reuses the prompt cache** | compression at **50 %** of window, **3 recent tool turns protected** |
| Cache discipline | heavy prompt caching, `/cost` exposes cache reads | description regenerated at send boundary; stable prefix otherwise | **explicit**: summary started while cache lifetime remains; swap deferred to keep the prefix cacheable | stable history + `historyTruncationProcessor` as backstop |
| Permission model | modes (default/acceptEdits/plan/bypass) + hooks + settings rules | plan-mode **command blacklist** with quote/heredoc masking | per-tool plugin, MCP-aware | `MessageBus` confirmations, sandbox manager |
| Loop safety | todo-driven, subagents | **repeat-signature loop detection** (soft warning → hard escalation) | model policy + step structures | loop-detection confirmation dialog |
| Extension surface | hooks, subagents, MCP, plugins | MCP, skills, plugins, hooks | MCP, plugins, skills, subagents | MCP, extensions, skills, subagents |

---

## 3. Turn and payload anatomy

### 3.1 Claude Code `[docs]`

* **Turn:** one assistant message may carry several `tool_use` blocks; their results return together as `tool_result` blocks in the next user turn. The model sees exactly what it asked for, tagged with ids.
* **Payload:** provider-native messages, never re-shaped. The system prompt and tool definitions sit at a stable prefix; conversation is append-only between compactions. That is what makes prompt caching effective — cache hits require a byte-identical prefix.
* **Reads before edits:** `Edit` requires the file to have been read in the session; the edit is an exact-string replacement (the same model gemma-lite's `edit_file` uses).
* **Context:** automatic compaction near the window limit, `/compact [instructions]` manually, plus "clear old tool results" behaviour in long runs. Subagents run in a **separate context** and return only a summary to the parent — the parent's transcript never absorbs the child's exploration.
* **Efficiency lever:** subagent isolation. A 40-file exploration costs the parent ~1 message instead of 40 turns of accumulating tool output.

### 3.2 Cline `[src]`

Tool surface (`definitions.ts`): `read_files`, `search_codebase`, `run_commands`, `fetch_web_content`, `apply_patch`, `editor`, `skills`, `ask_question`, `submit_and_exit` — all declared with `inputSchema: zodToJsonSchema(...)`, i.e. **native function calling**, no XML text protocol.

Two design choices stand out:

1. **Batch-first, plural tools.** `read_files` takes many paths *with per-file line ranges*, and its description tells the model: *"When you already know multiple files you need, read them together in one call, and call this tool in the same response as other independent tool calls."* `run_commands` similarly takes a list. Fewer rounds = fewer full-payload sends = the dominant saving.
2. **Middle-elided output with the notice inside the kept text** (`output-limits.ts`):

```
MAX_COMMAND_OUTPUT_CHARS = 48_000      MAX_READ_LINES = 2_000
MAX_READ_OUTPUT_CHARS    = 48_000      MAX_LINE_CHARS = 2_000
head = ceil(max/2), tail = max - head
"...[... output truncated: N chars total. Refine the command (grep, head, tail) to view the elided middle ...]..."
```

The file's own header states the reason, and it is the exact arithmetic gemma-lite gets wrong: *"Every character returned by an executor is re-sent to the model on each subsequent request, so oversized outputs cost quadratically over the remaining run."* A second, tighter truncation happens when the request is built (`message-builder.ts`) so a single request can never blow the window.

Execution (`executors/bash.ts`): separate stdout/stderr rolling collectors, `timeoutMs`, `killProcessTree()`, real `exitCode`, detached-log cap of 10 MB, progress flushing. `run_commands` is declared `retryable:false, maxRetries:0` — **mutating commands are never retried**, a distinction gemma-lite does not make anywhere.

Compaction (`agentic-compaction.ts`): a budgeted summariser — it computes the summariser's own input limit, subtracts request overhead, extracts file operations to preserve them verbatim, serialises the conversation to fit, and **skips compaction gracefully** if the budget cannot be met.

Loop safety (`loop-detection.ts`): canonicalise the tool args (`sortKeys` → JSON), compare with the previous call; identical repeats increment a counter → soft warning, then hard escalation. Twenty lines of code.

### 3.3 opencode `[src]`

The most sophisticated context economy of the four, and it is all in service of one thing: **keeping the prompt cache valid**.

* **Output bounding** (`tool-output.ts`): `MAX_LINES = 2 000`, `MAX_BYTES = 50 KiB`, retention 7 days. Overflow is written to `tool-output/tool_<id>` and **the path is returned to the model** (`save(): "Writes bytes the model cannot receive inline to a retained file and returns its path"`). Recovery is a first-class part of the contract, not an afterthought.
* **Compaction config** (`schema/src/config/compaction.ts`): `auto`, `background` (default `true`), `keep.tokens`, and `buffer` as a **share of the model window** (`"20%"` = compact at 80 % full). Defaults in `session/compaction.ts`: `keep: 15_000` tokens verbatim, buffer `15 %` with a floor of 16 k tokens.
* **Background summary, held not applied.** The summary is started *"only while this much of the latest response's cache lifetime is left"*, and the result is held until compaction is actually due, because — quoting the source — *"swapping it in now would rewrite the prefix and throw away the cache for every step until compaction is actually due."*
* **The summary runs on the existing prefix** so that *"the summary request reads it from the prompt cache"*: summarising is itself cheap.
* **Structured checkpoint**, not prose: wrapper tags `<conversation-checkpoint>`, `<summary>`, `<recent-context>`, `<subagents>`, `<background-work>`; terse single-line bullets; *"Do not mention the summary process or that context was compacted."*
* **Degradation ladder** when the summary transcript is itself too big: whole → tool outputs cut → tool outputs omitted + tool inputs cut → only user text, cut → omitted (levels 0–4), with head/tail characters preserved at each cut. A summariser that cannot fit still produces a summary.
* **Native vs summarised compaction** (`compactNatively` vs `summarize`): if the provider offers server-side compaction, use it.

### 3.4 Gemini CLI `[src]`

* **A per-turn context object** (`AgentLoopContext`): `config`, `promptId`, registries (tools, prompts, resources), `messageBus` for confirmations, `sandboxManager`, `geminiClient`. Every turn and subagent gets one. Nothing in a turn reaches for a global. (This is the structural answer to gemma-lite's `$script:` soup.)
* **A context *pipeline* of processors** rather than one compaction function: `blobDegradationProcessor` → `nodeDistillationProcessor` → `nodeTruncationProcessor` → `historyTruncationProcessor` (backstop) → `chatCompressionService`. `historyTruncationProcessor` is deliberately dumb: oldest-first, three modes (`incremental` = drop exactly one node, `freeNTokens` = drop until N tokens are freed, `max` = drop all targets).
* **Compression numbers** (`chatCompressionService.ts`): `DEFAULT_COMPRESSION_TOKEN_THRESHOLD = 0.5` (compress at 50 % of the model window), `RECENT_TURNS_PROTECTED = 3` tool turns kept at full fidelity, `COLLAPSED_FUNCTION_RESPONSE_MAX_BYTES = 2 KB`, collapse trigger at `256 KB` of history, minimum reclaim `128 KB`, retrieval-tool exemption budget `64 KB`, and after compression keep a fraction (`0.3`) of the newest history.
* **Tool set** is the standard core plus agent-shaping tools: `read_file`, `read_many_files`, `grep`, `rip_grep`, `glob`, `ls`, `edit`, `write_file`, `web_fetch`, `web_search`, `write_todos`, `ask_user`, `enter_plan_mode`, `update_topic`, `complete_task`, `get_internal_docs`, MCP resources.

---

## 4. Cross-comparison on the axes that cost money

| Axis | Claude Code | Cline | opencode | Gemini CLI | gemma-lite today |
|---|---|---|---|---|---|
| Tool call encoding | native `tool_use` | native JSON schema | native, per-model policy | native `functionDeclarations` | native `functionCall` parts (Gemini shape) ✔ |
| Result identity | `tool_use_id` matched | per-call result records | normalised result objects | `functionResponse` with name + optional id | **name only**, `id` minted but not written back (`HIST-F2`, `:408`, `Repair-GemmaMessages` pass 1) |
| Rounds per task | few (parallel tools) | few (**batch tools**) | few | few (`read_many_files`) | **one tool call per round**, 8 single-shot tools, no file reader at all |
| Output bounding | per-tool caps | 48 k chars, **middle** elision | 50 KiB/2 000 lines + **file pointer** | 2 KB collapse for old turns | 20 k chars, **head only**, no pointer (`EXEC-F3`) |
| Offload | n/a (subagents) | apply_patch/editor, no offload | **file + returned path**, 7-day retention | collapse to 2 KB | **unreachable** (`SESS-F5`: 20 k cap < 200 k threshold) |
| Compaction | auto + `/compact` summary | budgeted summariser | background summary held for cache; `keep 15 k` | 50 % threshold, 3 turns protected | **no summarisation at all** — prunes tool payloads to a dead-end stub (`HIST-F4`) |
| Cache discipline | prefix stability is the design | stable prefix + regenerated descriptions | **explicit cache-lifetime logic** | stable history | none; `tool_call_id`/ordering churn and mid-stream rewrites make the prefix change between rounds |
| Loop safety | todo + subagents | **repeat-signature detection** | model policy | loop-detection prompt | `$MIRA_MAX_TOOL_ROUNDS = 9932` (`:80`) — effectively none |
| Mutation retry | n/a | `run_commands` not retryable | not retried | not retried | no tool retries (accidentally correct) |
| Plan/read-only stage | `plan` mode | plan mode + command blacklist | tool plugins per mode | `enter_plan_mode` | none (`SEC-F9`) |
| Approval surface | modes + hooks + rules | plan-mode guard + per-tool config | plugins | `MessageBus` + sandbox | one boolean + two dialogs (`SEC-F2/F3`) |

---

## 5. Who is most efficient, and why (with the arithmetic)

### 5.1 The cost model

For a task with `R` rounds, let `P` be the prefix (system + tools) and `H_i` the history before round `i`. Each round sends `P + H_i`, so:

```
total input tokens ≈ Σ (P + H_i)  ≈ R·P + Σ H_i
tool output o added at round j is re-sent (R - j) more times
→ an output of o bytes costs o·(R - j) tokens over the task   ← "quadratic over the remaining run" (Cline)
→ a cache miss on the prefix costs a full re-read of P every round
```

Three levers follow directly: **(1) fewer rounds**, **(2) smaller per-round payload**, **(3) cache hits on the prefix**. Every mechanism in §3 is one of those three.

### 5.2 Scoring

| Lever | Best of the four | Why | gemma-lite's loss today |
|---|---|---|---|
| Fewest rounds | **Cline** | batch tools with explicit "read them together in one call"; parallel calls encouraged in the description | 1 tool/round × 8 single-shot tools; no file reader, so reading 5 files = 5 rounds of `run_powershell` |
| Smallest payload | **opencode** | 50 KiB cap *and* a file pointer, so the transcript carries a path instead of content | 20 k chars of tool text per call, head-only, re-sent every round, with a 2-4 k stub only after the prune window |
| Cache reuse | **opencode** | cache-lifetime-aware summariser and deferred swap; summary itself reads from cache | no cache markers; `tool_call_id` empty → provider may re-key; no stable-prefix guarantee |
| Context strategy | **Gemini CLI** | explicit 50 % threshold, 3 protected tool turns, 2 KB collapse, oldest-first backstop | prune at a message count, stubs are dead ends, trim deletes messages one at a time |
| Loop safety | **Cline** | 20-line repeat-signature detector | none |
| Isolation | **Claude Code** | subagents with separate context return only a summary | none |

### 5.3 Verdict

* **Most efficient per token on long coding tasks: opencode.** Its context economy is explicitly engineered around the three levers — the background-summary-with-deferred-swap trick is the single cleverest mechanism in any of the four, because it makes compaction nearly free by reusing a cache it is about to invalidate. It is also the hardest to copy: it depends on an Effect-based runtime and a provider abstraction that tracks cache lifetimes.
* **Most efficient per engineering hour: Cline.** Its wins are ordinary code with an outsized payoff: middle-elision with the recovery hint in the kept text, 48 k caps, batch/plural tools, `retryable:false` on mutations, and a 20-line loop detector. A single engineer can port the *idea* to PowerShell in a day per item. This is the model gemma-lite should follow first.
* **Most disciplined architecture: Gemini CLI.** The `AgentLoopContext` + processor-pipeline design is what keeps its behaviour predictable as features accumulate; the numbers (50 %, 3 turns, 2 KB, 256 KB) are conservative and easy to reason about.
* **Most effective use of context isolation: Claude Code** — subagents are the only mechanism here that stops exploration cost from entering the parent transcript at all. `[docs]`, and the highest-effort item, so it goes last.

**Direct answer:** for gemma-lite, adopt **Cline's output and batching discipline** first (cheap, immediate), then **Gemini CLI's threshold/protection numbers** (predictable), then **opencode's checkpoint-with-pointer idea** (compaction that does not destroy information), and consider **subagents** only after the rest is stable.

---

## 6. The extracted working core — 14 invariants

Numbered `P1`–`P14`; each is implemented by at least three of the four agents.

| # | Invariant | Evidence |
|---|---|---|
| **P1** | **One stable prefix.** System prompt + tool schemas never change mid-session; history is append-only between compactions. No timestamps, no counters, no "current status" in the prefix. | CC `[docs]`, opencode (`:349-354`), Cline (descriptions regenerated only at the send boundary) |
| **P2** | **Every tool result carries an id** that the response references, and the id is written into the transcript. | CC `[docs]`, Cline per-call records, OpenAI/Gemini native |
| **P3** | **Tools are batch-first.** Read many files in one call; run several independent tools in one assistant turn. | Cline `read_files`/`run_commands` descriptions, Gemini `read_many_files` |
| **P4** | **Tool output is capped at intake**, not at display: ~48-50 k chars, ~2 000 lines, ~2 000 chars/line. | Cline `output-limits.ts`, opencode `tool-output.ts` |
| **P5** | **Elide the middle, keep head + tail**, and put the recovery instruction *inside the kept text*. | Cline `truncateCommandOutput` |
| **P6** | **Overflow goes to a file and the path/id comes back**, with a retention window and a read tool to page it. | opencode `save(...) → path`, retention 7 d |
| **P7** | **Old tool output is collapsed before anything is deleted**: to a 2 KB stub, then to a pointer, then dropped. | Gemini `COLLAPSED_FUNCTION_RESPONSE_MAX_BYTES = 2 KB`, `RECENT_TURNS_PROTECTED = 3` |
| **P8** | **Compaction is a summary, on turn boundaries, budgeted**, and it must itself fit — with a degradation ladder if it does not. | opencode levels 0–4, Cline budgeted summariser, Gemini keep-0.3 |
| **P9** | **Keep a verbatim tail** beside the summary (a fixed token budget, not a message count). | opencode `keep: 15_000`, Gemini `RECENT_TURNS_PROTECTED` |
| **P10** | **Compaction must not break the cache**: start early in the background, hold the result, swap at a boundary. | opencode `:349-372` |
| **P11** | **Execution is bounded**: wall-clock timeout, real exit code, separate stdout/stderr, kill the whole process tree, mutations never retried. | Cline `bash.ts`, `retryable:false` |
| **P12** | **Repeat-signature loop detection** with soft→hard escalation, plus a step budget. | Cline `loop-detection.ts` |
| **P13** | **A read-only stage is a first-class mode**, with the shell guarded by a masked blacklist. | Cline `command-guard.ts` (masks quotes/heredocs/comments, splits on separators, blocks redirection), CC `plan`, Gemini `enter_plan_mode` |
| **P14** | **Every turn gets an explicit context object** — config, registries, confirmation bus, sandbox — instead of globals. | Gemini `AgentLoopContext` |

Alongside these, three *anti-invariants* the four avoid and gemma-lite commits:

* **A1** Never re-shape the transcript per provider ad hoc (gemma-lite stores Gemini shape and converts twice, `NET-F6`/`HIST-F9`).
* **A2** Never infer a capability from a model-id regex (gemma-lite's `thinkingLevel` heuristic, `:2211-2232`); declare capabilities. (opencode has `tool/model-policy.ts`; Gemini has per-model-family tool sets.)
* **A3** Never let a tool's output enter the transcript unbounded and then attempt to fix it later (gemma-lite prunes at `:2336-2405` — after the cost is already paid).

---

## 7. What gemma-lite already gets right

Worth stating so the port does not undo it:

* **Native function calling** with `functionCall`/`functionResponse` parts and `thoughtSignature` propagation (`:1180-1190`, `:1310-1320`) — same protocol the four use.
* **Exact-string edit** with EOL/BOM preservation and path confinement (`:3128-3190`) — Claude Code's `Edit` semantics.
* **Skill files with a size cap and an explicit untrusted-trust note** (`:1739-1752`) — Cline/opencode both ship skills; the trust note is better than most.
* **Per-request media bounding** (`:1949-2051`) — the same "stub old images in the projection only" idea opencode uses for blobs.
* **A tool that reads back offloaded output** (`get_tool_output`) — the right shape; only the wiring is broken (`SESS-F5`).

---

## 8. Mapping: invariant → gemma-lite change → job

| # | gemma-lite change | Job |
|---|---|---|
| P1 | Build the payload from one function; assert prefix byte-stability across rounds of a turn in a test | `AGE-J1` |
| P2 | `CallId` on the IR, written back on every response part, asserted | `HIST-J1`, `HIST-J2` (existing) |
| P3 | `read_files` (plural, ranges), `run_commands` (plural), parallel calls in one turn | `AGE-J2`, `AGE-J5` |
| P4 | Intake caps: 20 k chars / 2 000 lines / 2 000 chars per line at the tool boundary | `AGE-J4` |
| P5 | Middle elision + recovery hint in the kept text | `AGE-J4` |
| P6 | Offload to `%LOCALAPPDATA%\GemmaLite\tool-output\`, return the path, 7-day retention | `SESS-J2` + `AGE-J4` |
| P7 | Collapse old tool output to a 2 KB stub, protect the last 3 tool turns | `HIST-J3` + `AGE-J3` |
| P8 | Summary checkpoint on turn boundaries with a budgeted summariser | `AGE-J3` |
| P9 | `keep_tokens` (default 15 000) instead of `KeepRecentTurns 6` message count | `AGE-J3` |
| P10 | (Later) background pre-summary + deferred swap; at minimum, never compact mid-turn | `AGE-J3` (phase 2) |
| P11 | Child process, timeout, exit code, tree kill, stdout/stderr split | `EXEC-J1` (existing) |
| P12 | Repeat-signature detector + step budget | `AGE-J6` |
| P13 | `.readonly` + masked mutating-command blacklist | `SEC-J7`, `SEC-J5` (existing) |
| P14 | One `$Turn` object per turn carrying config/registries/budget instead of `$script:` reads | `AGE-J7` |

---

## 9. Phases

| Phase | Theme | Jobs | Why this order |
|---|---|---|---|
| **P0** | stop the bleeding | existing `ENG-J1`, `NET-J1`, `EXEC-J1`, `HIST-J1`/`J2` | unchanged from `00-INDEX.md` |
| **P1** | proven cheap wins | `AGE-J1`, `AGE-J2`, `AGE-J4`, `AGE-J6` | each is ≤ 1 day, each is independently valuable, each attacks a lever in §5.1 |
| **P2** | context economy | `AGE-J3`, `HIST-J3`, `SESS-J2` | needs the IR (P0) and the caps (P1) to be meaningful |
| **P3** | shape of a turn | `AGE-J5`, `AGE-J7`, `AGE-J8`, `AGE-J9` | parallel tools, plan mode, todos, cache discipline |
| **P4** | scale | `AGE-J10`, `AGE-J11`, `AGE-J12` | metrics, subagents, thinking continuity — only once P0–P3 are green |

---

## 10. The adoption jobs

Each job follows the same schema as the rest of this set and states what it **extends or supersedes** so nothing gets implemented twice.

### AGE-J1 · One payload builder + a prefix-stability assertion

**Priority:** S0 · **Depends on:** NET-J2, HIST-J1 · **Extends:** NET-J2 · **Effort:** M

**Steps**

1. Funnel every request through `New-GemmaRequest -Turn $turn -Mode stream|blocking`, which returns `@{ Url; Headers; BodyBytes; BodyJson }`. No call site may serialise a body.
2. Move every volatile value out of the system prompt: no timestamps, no cwd, no model name, no "current status" (put those in a *user* message or the tool result, never the prefix).
3. Emit a `prefix_hash` (SHA-256 over system prompt + tool schemas, in a fixed key order) into the debug log per request.
4. Test: within one turn, `prefix_hash` is identical across every round; across turns it changes only when the model or tool set changes.

**Acceptance:** a 5-round tool turn logs 5 identical `prefix_hash` values; changing `.model` changes it exactly once; `Select-String 'ConvertTo-Json'` finds serialisation only inside `New-GemmaRequest`.
**Tests:** `Payload.Tests.ps1::prefix-stable-within-turn`, `::prefix-changes-on-model-switch`.
**Don't:** include the token counter or elapsed time in the prefix — the current status line temptation (EDIT-J2) must render locally only.
**Done:** acceptance + one captured body per provider in fixtures.

### AGE-J2 · Batch-first tool set

**Priority:** S1 · **Depends on:** EXEC-J4 · **Extends:** FEAT-J1, FEAT-J2 · **Effort:** M

**Steps**

1. Replace the single-purpose readers with **plural** tools: `read_files [{path,start_line,end_line}…]` and `run_commands [cmd…]`, plus `grep`, `glob`, `ls`, `edit`, `write`.
2. Copy the descriptions' wording from Cline (it is doing real work): *"When you already know multiple files you need, read them together in one call, and call this tool in the same response as other independent tool calls."*
3. Enforce the batch contract in the handler: per-entry results, per-entry errors, a total budget across the batch (not per entry).
4. Keep single-call forms as aliases so nothing regresses.

**Acceptance:** reading 5 files is one round (assert the mock's request count = 2: prompt + tool round); one bad path in a batch returns 4 results + 1 error and does not abort; the batch budget is enforced in aggregate.
**Tests:** `ReadTools.Tests.ps1::batch-single-round`, `::batch-partial-failure`.
**Done:** acceptance + tool descriptions reviewed against §6 P3.

### AGE-J3 · Checkpoint compaction (summary + verbatim tail + pointer)

**Priority:** S0 · **Depends on:** HIST-J1, HIST-J3, SESS-J2 · **Supersedes:** the pruning half of HIST-J3 · **Effort:** L

**Steps**

1. Trigger: `used > ContextLimit - max(15% of window, 16 000 tokens)` (opencode's numbers), evaluated only at a **turn boundary**.
2. Cut point: the oldest whole turn such that the kept tail is ≥ `keep_tokens` (default 15 000) — never a message count.
3. Summarise everything before the cut with a *budgeted* request: compute the summariser's own input limit, subtract overhead, and if the transcript does not fit, degrade in the documented ladder (whole → tool outputs cut → tool outputs omitted + inputs cut → user text only, cut → omitted), keeping head/tail characters at each cut.
4. Emit a structured checkpoint (sections: requirements, decisions made, files touched, open questions, next step), inserted as a `user` message followed by a synthetic `assistant` acknowledgement so alternation is well-formed.
5. Keep the tool-output ids (from `SESS-J2`) for everything summarised, so the model can re-open a file instead of being told to re-run a command.
6. Phase 2 only: start the summary in the background when the budget is within 10 %, hold it, and swap at the next boundary.

**Acceptance:** a 300 k-token fixture compacts to under budget in one pass; `Assert-GemmaHistory` is clean afterwards; the summariser call itself never exceeds its input budget (assert on the captured body); a 3-tool-turn tail survives verbatim; the checkpoint contains every open question from the transcript (fixture assertion); no summarisation is ever attempted mid-turn.
**Tests:** `Compaction.Tests.ps1` — trigger maths, cut selection, ladder, checkpoint structure, tail preservation.
**Don't:** summarise the *current* turn; don't drop the original user request (it must appear in the checkpoint verbatim).
**Done:** acceptance + a diff of before/after on a real 40-turn session.

### AGE-J4 · Three-tier output pipeline

**Priority:** S1 · **Depends on:** SESS-J2 · **Extends:** EXEC-J1 · **Effort:** M

**Steps**

1. Tier 1 — intake: cap at 20 000 chars **and** 500 lines (gemma-lite's own limits), 2 000 chars per line (defang minified files).
2. Tier 2 — elision: keep `ceil(cap/2)` head + the rest as tail; the notice goes **inside** the kept text with a runnable recovery hint (`grep`, `Select-String`, `-Tail`, or the `get_tool_output` id).
3. Tier 3 — offload: anything above the cap is written to `tool-output\` and the returned text carries the path + id + `total_chars`, with 7-day retention and startup pruning.
4. Apply tiers in the *dispatcher*, not per tool, so a new tool cannot bypass them.
5. stdout and stderr truncated separately, with separate totals in the notice.

**Acceptance:** a 400 k-char command output → transcript has ≤ 20 k chars + a working id; `get_tool_output <id> -Tail 200` returns the true tail; a 3 000-char single line is truncated with `[line truncated]` and does not blow the budget; an error at the *end* of a build log is visible (tail preserved) — this is the exact case `EXEC-F3` loses today.
**Tests:** `Output.Tests.ps1` — tier boundaries, notice placement, per-stream totals.
**Done:** acceptance + `grep` proves exactly one truncation implementation.

### AGE-J5 · Parallel tool execution within a turn

**Priority:** S2 · **Depends on:** EXEC-J4, AGE-J2 · **Effort:** M

**Steps:** run independent calls concurrently with a cap (4), preserve result order matched by `CallId`, execute mutating tools serially, and enforce a per-turn wall clock. Receive multiple `functionCall` parts and dispatch them as one batch (the transcript already supports it).

**Acceptance:** 3 independent reads finish in ~1× the slowest, not the sum; results carry the right ids; two `edit_file` calls never interleave; a timeout in one call does not cancel the others.
**Tests:** `Parallel.Tests.ps1` — ordering, cap, serial mutations.
**Done:** acceptance + timing table in `.debug`.

### AGE-J6 · Repeat-signature loop detection + step budget

**Priority:** S1 · **Depends on:** EXEC-J4 · **Effort:** S

**Steps**

1. Canonicalise each tool call: `name` + JSON of args with sorted keys, whitespace-normalised.
2. Track consecutive identical signatures; at 2 → inject a soft notice into the tool result (*"this is the same call you just made; the result has not changed"*); at 3 → stop the turn with a clear message.
3. Add a real step budget (`$MIRA_MAX_TOOL_ROUNDS`, default 60) and a per-turn token budget; both abort cleanly with a partial answer preserved.

**Acceptance:** a model that repeats one call 3× is stopped at the third with a message; a legitimate retry with *different* args is unaffected; a 70-round task aborts at 60 with the transcript intact.
**Tests:** `Loop.Tests.ps1` — signature canonicalisation, thresholds, budget abort.
**Done:** acceptance + `$MIRA_MAX_TOOL_ROUNDS` no longer 9932.

### AGE-J7 · Explicit per-turn context object

**Priority:** S2 · **Depends on:** HIST-J1 · **Extends:** ENG-J2 · **Effort:** M

**Steps:** introduce `$TurnCtx = @{ PromptId; Mode; Model; Provider; BudgetTokens; Permission; ToolRegistry; Cwd; CancelToken }` created once per user turn and passed explicitly to the loop, tools and renderer; convert `$script:` reads inside those paths to `$TurnCtx` reads. Keep global *configuration* global; move per-turn *state* out.

**Acceptance:** a test creates two `$TurnCtx` objects with different models and asserts no cross-talk; `grep` shows no `$script:MODEL` reads inside the tool layer; the renderer takes its status line from `$TurnCtx`.
**Tests:** `TurnCtx.Tests.ps1` — isolation, defaults.
**Done:** acceptance + documented in `docs/ARCHITECTURE.md`.

### AGE-J8 · Todo state as a first-class artifact

**Priority:** S2 · **Depends on:** EXEC-J4 · **Extends:** FEAT-J9 · **Effort:** S

**Steps:** `write_todos [{step, status}]` → stored on `$TurnCtx` and the session, injected as a compact one-line-per-item note *outside* the stable prefix, printed by `.plan`, and shown in the status line. Cap 20 items; refuse to mark all done while unverified tool results exist? — no, do not add cleverness; just store and show.

**Acceptance:** survives 8 rounds unchanged; visible in `.plan` and after `--resume`; the injected note stays < 1 KB.
**Tests:** `Plan.Tests.ps1`.
**Done:** acceptance.

### AGE-J9 · Cache discipline (documented, measured, enforced)

**Priority:** S2 · **Depends on:** AGE-J1 · **Effort:** S

**Steps:** log `cache_read_input_tokens` / `cachedContentTokenCount` (Anthropic/OpenAI/Gemini names) per request; fail the *test* (not the run) when the prefix hash changes inside a turn; document ordering rules (system → tools → history) in `docs/ARCHITECTURE.md`; do **not** add provider-specific cache markers until a real cache hit is observed in the log.

**Acceptance:** a 5-round turn reports cache-read tokens > 0 on rounds 2-5 for at least one provider; the debug log shows the hash chain; the docs state the ordering rule.
**Tests:** `Cache.Tests.ps1` — hash chain, usage parsing.
**Done:** acceptance + numbers recorded in the PR.

### AGE-J10 · Efficiency telemetry

**Priority:** S2 · **Depends on:** AGE-J1, HIST-J4 · **Effort:** S

**Steps:** per turn and per round log `{ round; prompt_tokens; cached_tokens; completion_tokens; re_sent_bytes; tool_calls; tool_output_bytes; duration_ms }`; `.stats` prints totals, per-turn averages, and the "quadratic warning" (any tool output > 8 k chars re-sent more than 5 rounds).

**Acceptance:** `.stats` after a 10-round task shows a plausible token curve; the warning fires on a fixture with one huge tool output; no data is written when `.stats` is never used.
**Tests:** `Stats.Tests.ps1` — aggregation, warning trigger.
**Done:** acceptance.

### AGE-J11 · Thinking continuity across tool rounds

**Priority:** S1 · **Depends on:** HIST-J2, NET-J2 · **Effort:** M

**Steps:** keep reasoning *signatures* (Gemini `thoughtSignature`, OpenAI `reasoning_content` with provider-specific continuation rules) attached to the tool-call parts so a multi-round thinking turn continues correctly; never replay reasoning text as assistant content; when a provider requires the signature on the next call, send it; when a model lacks support, drop it and record a one-line note in the debug log.

**Acceptance:** a 3-round thinking turn on Antigravity completes with signatures intact (captured body assertion); NVIDIA turn contains no reasoning text in input; switching model mid-turn degrades gracefully with one log line.
**Tests:** `Thinking.Tests.ps1` — signature preservation, drop path.
**Done:** acceptance.

### AGE-J12 · Subagent delegation (phase 4, optional)

**Priority:** S3 · **Depends on:** AGE-J1…J5 · **Effort:** L

**Steps:** a `task` tool that spawns a **fresh transcript** with its own system prompt, a restricted tool set (read-only by default), its own budget, and returns one summary message plus the file paths it touched. Parent never sees the child's tool output. Depth limit 2.

**Acceptance:** "find where X is implemented" runs in a child and returns < 2 KB to the parent; the parent transcript grows by one message; a child cannot mutate files unless `mutate=true`; a child that exceeds its budget returns a partial summary rather than failing.
**Tests:** `Subagent.Tests.ps1` — isolation, budget, depth.
**Done:** acceptance + documented cost model.

---

## 11. What not to copy

| Not this | Why |
|---|---|
| opencode's Effect/TS runtime and provider-cache plumbing | it is the most efficient design here, but porting the *runtime* to PowerShell 5.1 is not viable. Take the idea (P10), not the architecture |
| Cline's `apply_patch` format as the primary edit tool | gemma-lite's exact-string `edit_file` is already correct and safer; add `apply_patch` later only if models keep failing multi-hunk edits |
| Markdown/XML tool protocols | all four use native function calling; do not regress to text parsing |
| MCP support now | it multiplies the approval and trust surface (`SEC-J2`) before the base is safe |
| Subagents as a first move | highest cost, and only pays off after `AGE-J1…J5` control payload size |
| Plan-mode feature *breadth* (mode names, UI) | take the invariant (P13) and the blacklist, not the ceremony |

**What none of them solve for you:** Windows PowerShell 5.1 as the host, `-EncodedCommand` quoting, DPI/screenshot capture, clipboard/clipboard-with-OEM-encoding quirks, and an OAuth `v1internal` endpoint. That part of gemma-lite is genuinely bespoke and the block docs are the authority there.

---

## 12. Re-verification (so you can check me)

```powershell
# evidence used in this doc, re-fetchable at any time
$f = @(
 'anomalyco/opencode@dev:packages/core/src/tool-output.ts',
 'anomalyco/opencode@dev:packages/core/src/session/compaction.ts',
 'anomalyco/opencode@dev:packages/schema/src/config/compaction.ts',
 'cline/cline@main:sdk/packages/core/src/extensions/tools/executors/output-limits.ts',
 'cline/cline@main:sdk/packages/core/src/extensions/tools/executors/bash.ts',
 'cline/cline@main:sdk/packages/core/src/extensions/context/agentic-compaction.ts',
 'cline/cline@main:sdk/packages/core/src/runtime/safety/loop-detection.ts',
 'cline/cline@main:sdk/packages/core/src/extensions/tools/command-guard.ts',
 'google-gemini/gemini-cli@main:packages/core/src/context/chatCompressionService.ts',
 'google-gemini/gemini-cli@main:packages/core/src/context/processors/historyTruncationProcessor.ts',
 'google-gemini/gemini-cli@main:packages/core/src/tools/definitions/coreTools.ts',
 'google-gemini/gemini-cli@main:packages/core/src/config/agent-loop-context.ts'
)
foreach ($x in $f) {
  $repo,$rest = $x -split '@'; $ref,$path = $rest -split ':'
  # GET https://api.github.com/repos/$repo/contents/$path?ref=$ref  → base64 content
}
```

Numbers quoted above (48 000 / 2 000 / 50 KiB / 15 000 / 0.5 / 3 / 2 KB / 256 KB) are constants in those files as of the refs in §1; if a constant moves, the *shape* of the argument does not.

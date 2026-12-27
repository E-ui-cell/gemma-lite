# Architecture, and how to merge the clones

Status: reference document for the `arena/3eb4909e-gemma-lite` branch, build `r2026-12-27.23`.
Purpose: decide what a merged `gemma` should look like, and judge every existing clone against
something written down instead of remembered.

Facts in this document are labelled with where they come from:

- **[code]** — read directly out of this branch.
- **[repo]** — measured from the GitHub API on 2026-12-27 (file trees, sizes, workflows).
- **[sampled]** — a targeted grep over a few representative files of another clone. Presence
  is meaningful; absence is not proof, because only some files were probed.
- **[open]** — unknown, needs a decision or a measurement.

---

## 0. Product thesis, and what that makes this branch

**The product is `gemma.ps1` from the `gemma` repo** — the first one, the cleanest, the one in
daily use. Everything below is written to serve it.

What it is:

- A coding agent that runs on **Windows 7** with **PowerShell 5.1**, controlling the machine
  through PowerShell: files, registry, services, settings, GUI automation.
- **Starts in milliseconds.** No node, no bun, no Electron — a script and the interpreter that
  is already installed.
- **Features are cheap to add**, because the whole program is PowerShell a person can read.

Why that is worth protecting: on Windows 7 there is effectively no competition. Node and Bun do
not run there; ports of `pi` exist but their plugin surface (computer-use, browser control) does
not work on that platform. A script-based agent is not a retro curiosity on Win7 — it is the only
member of its category.

Known gaps, stated so nobody plans around them: no computer-use, no browser control. Those are
future work, not constraints of the architecture.

### 0.1 Hard constraints any merged version must keep

| constraint | why | how it is checked |
| --- | --- | --- |
| Windows 7 SP1 + PowerShell 5.1 | the platform | no ternary, no `??`, no `-Parallel`, no `HttpClient` — enforced by contract checks |
| start-up stays in the low hundreds of ms | the reason it is usable on a cold machine | boot stopwatch, `.debug` and `$MIRA_BOOT_TIMING` (added in build `r2026-12-27.24`) |
| no load-time `Add-Type` | compiling C# at boot would cost more than the whole program | every `Add-Type` is inside a function; verify on review |
| TLS 1.2 explicitly | Win7 defaults to TLS 1.0 and the providers reject it | set in `01-bootstrap` and both streamers |
| no node / bun / .NET install prereq | they are unavailable or unreliable on the target | dependency check: PowerShell only |
| system control via PowerShell, not a sandbox | that is the product | — |

### 0.2 Consequence: which branch is which

- **`gemma` = the product.** It gets the features and keeps the platform.
- **`gemma-lite` (this branch) = the specification and the proving ground.** Not a competing
  product. Its value is the invariant set (§3), the two check suites, and the subsystems that
  were too risky to debug in the product: transport budgets, stream retry rules, session/repair
  safety, the gate model, payload economics.
- **Port direction: *into* `gemma`.** The first thing to port is not a feature — it is the
  checks, because until `gemma` has them, every port is unverifiable and the branch landscape
  grows again.

---

## 1. The situation

The problem is not three repositories. It is **twelve branches**, nine of them inside `gemma`
alone, and every clone is a *rewrite* rather than a fork of the previous one.

Measured through the GitHub API on 2026-12-27 **[repo]**:

| repo | branch | files | `.ps1` | `.ps1` KB | tests | `.md` | biggest script | last commit |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| gemma | `main` | 41 | 20 | 549 | 0 | 18 | `agent/Turn.ps1` (161 KB) | 2026-12-26 |
| gemma | `gemma-4` | **2** | 1 | 393 | 0 | 0 | `gemma-lite-4-zai.ps1` (393 KB, 7 256 lines) | 2026-12-26 |
| gemma | `gemma-merged-glm5` | 53 | 34 | 919 | 0 | 17 | `agent/Turn.ps1` (152 KB) | 2026-12-23 |
| gemma | `gemma-opencode-next` | 33 | 22 | 515 | 0 | 6 | `agent/Turn.ps1` (125 KB) | 2026-12-15 |
| gemma | `hydro` | 42 | 33 | 842 | 0 | 8 | `agent/Turn.ps1` (158 KB) | 2026-12-15 |
| gemma | `improve-turn-transport` | 23 | 20 | 415 | 0 | 2 | `agent/Turn.ps1` (100 KB) | 2026-11-26 |
| gemma | `opencode-gemma` | 46 | 24 | 680 | 0 | 15 | `agent/Turn.ps1` (151 KB) | 2026-12-26 |
| gemma | `turn-stability` | 25 | 21 | 432 | 0 | 3 | `agent/Turn.ps1` (100 KB) | 2026-11-30 |
| gemma | `work` | 23 | 20 | 417 | 0 | 2 | `agent/Turn.ps1` (101 KB) | 2026-12-04 |
| gemma-lite | `main` | 8 | 2 | 425 | 0 | 4 | `gemma-lite.ps1` (240 KB) | 2026-12-24 |
| gemma-lite | `gemma-4` | 7 | 2 | 761 | 0 | 4 | `gemma-lite-4-zai.ps1` (392 KB) | 2026-12-23 |
| gemma-lite | `gemma-lite-2` | 12 | 3 | 960 | 0 | 7 | `gemma-lite-3-steer.ps1` (366 KB) | 2026-12-20 |
| gemma-lite | `arena/3eb4909e-gemma-lite` | 34 | 15 | 656 | 1 | 17 | `lib/90-main.ps1` (132 KB) | this branch |

### 1.1 Why these cannot simply be merged

`git merge` needs a common ancestor. These branches do not have one that resembles them: each
clone is a fresh program that happens to speak the same API. `gemma:gemma-4` is literally two
files — one 393 KB script and nothing else — written in one pass. `gemma-lite:gemma-lite-2` is a
different 374 KB script. Diffing them produces a wall of unrelated changes, not a change set.

Consequences that follow from that measurement:

1. **"Merging the clones" means porting features into a chosen target.** It is a rewriting task
   with a specification, and the specification is §3 of this document. There is no git operation
   that does it.
2. **A modular layout does not fix it by itself.** `gemma` main is modular and still puts 161 KB
   into one `agent/Turn.ps1`. `gemma-merged-glm5` is what a previous merge attempt produced:
   34 scripts, 919 KB — more files and more bytes than what it came from.
3. **No clone branch has a test suite.** Nothing on the list can tell you whether a behaviour
   still works after a change, which is exactly why porting between them has felt like gambling.
   The target branch has two checks and is the only entry on the list that does.
   It is not innocent of the same disease, though: it still carries `bakup/gemma-lite_bak_presse.ps1`
   and `bakup/gemma-lite.zip` — the `bakup` spelling is in the path — which are the exact habit
   that made the branch landscape unreadable. They should be deleted before this branch is
   published, and the git history keeps the content either way.
4. **A clone that was generated in one pass has no provenance.** The branch message cannot tell
   you which behaviour was intentional, which was improvised to make the file parse, and which
   contradicts a real constraint (the transcript rules in I1–I3 are the usual casualty).

### 1.2 The economics of one-pass clones

A 7 000-line script generated in one pass is not reviewable by a human, cannot be diffed
meaningfully against its predecessor, and cannot be partially adopted: adopting it means adopting
whatever it does about history, streaming, tools and permissions simultaneously. That is the
opposite of a feature. The target branch exists to make the unit of adoption small — one knob,
one module, one test — which is the only practical way to absorb anything from a clone.

### 1.3 Salvage list: what the unstable branches contain that the target does not

Two features are worth taking. Both were found by probing the clone scripts, not by reading
their branch names **[sampled]**:

| feature | where | what it actually is | in target |
| --- | --- | --- | --- |
| **z.ai / GLM provider** | `gemma:gemma-4` (`gemma-lite-4-zai.ps1`) | a complete provider integration: `$MIRA_DEFAULT_PROVIDER = 'zai'`, `Get-GemmaZaiApiKeys`, `Get-GemmaZaiApiKeysCached`, `Get-GemmaZaiModels`, availability check, four dispatch sites, free tier `glm-4.5-flash` | no — target has antigravity, gemini, nvidia |
| **mid-turn steer queue** | `gemma:gemma-4` and `gemma-lite:gemma-lite-2` | user types *while the model is working*; `Submit-GemmaSteerText` → `Claim-GemmaQueuedItemForSteer` → `Take-GemmaPendingSteers` → `Join-GemmaSteerTexts` → `Add-GemmaSteerToTurn` injects that text into the turn in progress | no — target only has `$script:PendingInput`, which applies *between* turns |

The steer queue is the more interesting of the two, and the more dangerous: anything that adds
text to a turn in progress touches rollback (I6) and duplicate-output (I7). Ported, it needs the
same rules the retry path learned: never inject after output has been rendered, and never leave a
half-injected turn in the transcript.

Everything else in those branches is a re-derivation of code the target already has, at 7 000
lines a copy. Reading it for ideas is worthwhile; adopting it wholesale is not.

### 1.4 Sibling projects (not merge candidates)

`pi-go`, `pi-rust`, `opencode-rust`, `agy-open-astra` **[repo]** are reference designs in other
languages. Different runtime, different constraints (Win7), no code reuse possible. They are
useful for comparing approach — `docs/review/09-agent-architecture-comparison.md` already does
this for OpenCode, Cline, Gemini CLI and Claude Code.

### 1.5 One rule for the future

A branch is a **feature**, not a copy. If a branch cannot state in one line what it adds, and
cannot keep the checks green, it is a clone — and a clone is a liability that costs a day to
generate and a week to absorb. Nine branches in `gemma` is what that rule prevents.

## 2. Reference architecture (this branch)

The point of this branch is not that it has the most features. It is that it is the only one
where every behaviour has a name, a test, and a reason. That makes it usable as the **target**
architecture.

### 2.1 Module map

`gemma-lite.ps1` (57 lines) parses arguments and dot-sources twelve modules into one script
scope. No module is optional; the loader throws with the missing path rather than half-loading
**[code]**.

| module | owns | notable contents |
| --- | --- | --- |
| `01-bootstrap` | start-up | CLI args, TLS, config file, 85 `$MIRA_*` knobs, build tag **[code]** |
| `05-models` | model catalogue | provider table, shorthand resolver, `.model` switcher, Gemini→OpenAI payload conversion |
| `10-transport` | the wire | SSE streamers (Gemini-shaped and OpenAI-shaped), stream retry, failure classification and hints, Antigravity OAuth |
| `15-policy` | permission | tool metadata table (16 tools), gate rule, approval dialog, protected paths, injection markers, tool profile |
| `20-tools` | local tools | read/grep/glob/list/write/undo/plan/session snapshots, tool-output memory, thought ticker |
| `25-exec` | execution | bounded child runner, `run_powershell`, `run_commands`, quick web, skills |
| `30-native` | Windows | DPI interop, direct commands, effort |
| `35-context` | context | media budget, payload build, compaction, history trim, prompt history, `-Resume` |
| `40-ui` | interface | line reader, completion, `.help` table |
| `45-editing` | editing + invariants | `edit_file`, transcript repair, `Assert-GemmaHistory`, reply normalisation |
| `50-selftest` | verification | `-SelfTest` behavioural checks |
| `90-main` | orchestration | the interactive loop, one-shot mode, tool loop, `.`-command dispatch, `-DryRun` |

7555 lines in `lib/`, 7612 total **[code]**. The entry file is small on purpose: a contract
check fails if it grows past 120 lines, because that is how the original became unmaintainable.

### 2.2 One turn, end to end

1. **Input** — line reader returns a string; a `.`-command is dispatched here and never reaches
   the model. Prompts go into the history file (dot-commands do not).
2. **Context assembly** — `Contents` is the transcript. Compaction runs *only* at turn
   boundaries, so a tool call and its response can never be separated.
3. **Payload build** — `Build-GeminiPayload` produces the Gemini shape; the NVIDIA path converts
   it to OpenAI shape at the edge. Serialisation is minified by `ConvertTo-GemmaWireJson`, and
   `-DryRun` stops here.
4. **Transport** — streaming by default, with first-byte / idle / total budgets whose failure
   messages name the budget that fired. Blocking is the fallback, and only while nothing has
   been rendered.
5. **Tool loop** — model parts are appended verbatim (thinking signatures included). Each
   `functionCall` goes through: policy gate → repeat guard → unknown tool → missing args →
   handler. Handler results go back as a `functionResponse` in a user turn.
6. **Settle** — usage recorded, `.stats` counters updated, turn rolled back if the request
   failed, autosave writes a snapshot.

### 2.3 Failure model

Everything here exists because each item caused a real bug in this branch or in a clone.

| failure | behaviour | knob |
| --- | --- | --- |
| slow first byte | abort naming the first-byte budget | `$MIRA_HTTP_RESPONSE_TIMEOUT_SEC` |
| stalled stream | abort naming the idle budget | `$MIRA_HTTP_IDLE_TIMEOUT_SEC` |
| slow read/write | abort naming the read/write budget | `$MIRA_HTTP_READ_WRITE_TIMEOUT_SEC` |
| Ctrl+C | abort, roll the turn back, exit 130, never fall back | — |
| 429 / 503 / network **before output** | retry with backoff, announce attempt | `$MIRA_STREAM_RETRY_ATTEMPTS`, `$MIRA_STREAM_RETRY_BASE_MS` |
| any failure **after output** | stop; do not retry, do not re-send | — |
| command hangs | kill the tree, report the timeout | `$MIRA_TOOL_TIMEOUT_SEC` (0 = no limit) |
| provider rejects streaming | fall back to blocking once | `.sse off` |

The rule that took two attempts to get right: **retry is a decision about the console, not about
the error class.** A network drop after half an answer looks retryable and is not.

### 2.4 Security model

- **Gate per tool**: `auto` / `ask` / `deny`, computed by one function used by both `.tools` and
  the approval path, so the table cannot promise what the runtime will not do **[code]**.
- **Read-only mode** denies write/exec/screen before autopilot is consulted: it is a promise
  about the machine and survives a mode change.
- **Screen capture is separate consent**: `$MIRA_AUTOPILOT_SCREENSHOT` defaults to `true`
  (current behaviour) but can keep asking even in autopilot.
- **Untrusted output** is marked (`INJECTION_WARNING:`) rather than silently trusted.
- **Protected paths** are refused for writes regardless of mode.
- **Audit** optionally records every execution as JSONL (`$MIRA_AUDIT_LOG`).
- Out of scope by decision: credential storage, secret scanning of prompts.

### 2.5 Context model

- Compaction at turn boundaries, budgeted by `$MIRA_CONTEXT_TOKEN_BUDGET` and
  `$MIRA_COMPACTION_KEEP_TOKENS`, on a chars/4 estimate.
- That estimate is measured, not assumed: `.stats` reports estimate vs billed tokens and the
  observed chars-per-token, so the budget knobs can be recalibrated with evidence **[code]**.
- Inline images are budgeted and de-duplicated; snapshots replace them with a placeholder so a
  session file cannot grow without bound.
- The request prefix (system instruction + tool declarations) is fingerprinted; a change is
  reported because it invalidates the provider's prompt cache.
- Tool declarations are minified JSON and trimmed prose: a cold `hi` request went from 36 KB /
  ~9 300 estimated tokens to 9.9 KB / ~2 500 **[code]**. `$MIRA_TOOL_PROFILE = core` halves it
  again by declaring nine tools instead of sixteen.

---

## 3. Load-bearing invariants

These are the acceptance criteria for any merge. Each one is a bug that actually happened.
A clone that violates one is not "a bit worse" — it will produce a specific class of defect.

| # | invariant | why it exists | where enforced |
| --- | --- | --- | --- |
| I1 | A tool turn is `functionCall` in a **model** turn, `functionResponse` in a **user** turn | Gemini rejects the reverse; the original script wrote stubs into model turns and produced transcripts that failed its own validation | `Repair-GemmaMessages`, `Assert-GemmaHistory` |
| I2 | Every `functionCall` has exactly one matching `functionResponse` | orphaned calls poison every later request; the endpoint rejects the turn | `Assert-GemmaHistory` |
| I3 | No thinking text or thought signature is replayed as assistant content | it inflates every prompt and teaches the model to answer with its reasoning | `ConvertTo-GemmaNvidiaPayload`, history append |
| I4 | Compaction only at turn boundaries | cutting inside a tool pair breaks I1/I2 | `35-context` |
| I5 | Snapshot/export documents carry plan + version, images replaced by placeholder | export used to drop the plan, so resume silently lost state | `Save-GemmaSession` |
| I6 | A failed request rolls the partial turn back | otherwise the next request re-sends a half turn and the model latches onto stale content | `Rollback-MiraTurn` |
| I7 | Retry never duplicates rendered output | partial answers were printed twice with no way to tell which half was real | `Test-GemmaStreamRetrySafe` |
| I8 | Ctrl+C during a request stops the turn without a fallback re-send | falling back pays twice and hides the real reason | `10-transport` |
| I9 | One gate rule for display and for approval | the `.tools` table claimed `ask` for tools that ran unconfirmed in autopilot | `Get-GemmaToolGate` |
| I10 | `$MIRA_TOOL_TIMEOUT_SEC = 0` means "no limit" everywhere it is consulted | batches silently capped at 300 s while tools did not | `25-exec`, `!command` |
| I11 | Loader, registry, declarations, dispatch and `.help` agree | history shows a dispatch case labelled `get_current_datetime` holding the `write_file` body, and a help line that had gone stale | contract tests |
| I12 | Nothing is retried, logged or replayed that contains a credential | a leaked approval flag let a tool run unapproved after the fact | `SEC-J1`, audit |

---

## 4. Feature inventory

Presence for `gemma` and `mira` is **[sampled]** unless **[repo]** structural evidence exists.
This is a starting inventory to be completed by running the scanner described in §7 — not a
verdict.

| capability | gemma | mira | gemma-lite | notes |
| --- | --- | --- | --- | --- |
| modular layout | yes **[repo]** (`agent/`, `ui/`, `providers/`) | no **[repo]** (one 331 KB file) | yes **[code]** (12 modules) | gemma's split is by layer, gemma-lite's by topic |
| SSE streaming | present **[sampled]** | present **[sampled]** | yes **[code]** | |
| stream retry with backoff | unknown **[open]** | unknown **[open]** | yes **[code]** | |
| named stream budgets | unknown **[open]** | unknown **[open]** | yes **[code]** | the original problem this work started from |
| automated tests | **no** **[repo]** | syntax-only **[repo]** | 37 + 46 **[code]** | |
| CI | **no** **[repo]** | 3 workflows **[repo]** | none **[code]** | mira's ps51-syntax gate is worth porting |
| tool registry as data | unknown **[open]** | unknown **[open]** | yes, 16 tools **[code]** | |
| tool gate/approval model | present **[sampled]** | present **[sampled]** | yes, ask/autopilot/readonly **[code]** | |
| file editing tool | unknown **[open]** | unknown **[open]** | `edit_file` exact-match **[code]** | |
| session save/export | present **[sampled]** | unknown **[open]** | yes, atomic + plan + repair **[code]** | |
| transcript repair | unknown **[open]** | unknown **[open]** | 3-pass repair **[code]** | |
| compaction | unknown **[open]** | unknown **[open]** | turn-boundary, budgeted **[code]** | |
| prompt cache reporting | unknown **[open]** | unknown **[open]** | `.stats` hit rate + calibration **[code]** | |
| TTS | present `agent/Tts.ps1` (22 KB) **[repo]** | present **[sampled]** | **no** | candidate to port |
| graphical model picker | present `ui/ModelPicker.ps1` (31 KB) **[repo]** | unknown **[open]** | no (`.model`/`.models` text) | candidate to port |
| large line editor | present `ui/LineEditor.ps1` (57 KB) **[repo]** | unknown **[open]** | `40-ui` (own reader) | compare before merging both |
| prompt library | present, 8 files in `prompts/` **[repo]** | no **[repo]** | no (one inline system prompt) | candidate to port |
| skills | present `agent/Skills.ps1` **[repo]** | unknown **[open]** | yes, 6 built-in playbooks **[code]** | |
| web search / grounding | present, incl. Tavily **[repo]** (`tavily.md`) | present **[sampled]** | grounding + `quick_web` fallback **[code]** | Tavily is a gemma feature gemma-lite lacks |
| Win7 support | `windows/` directory **[repo]** | "win7" in repo description **[repo]** | unknown — not tested here **[open]** | must not be lost if a clone still needs it |
| backups inside the tree | `backups/` **[repo]** | `backups/` + `ai.log` **[repo]** | no | do not carry into a merge |

---

## 5. What each clone contributes

Read this as the merge shopping list, not as a ranking.

**From `gemma`**
- Prompt library (`prompts/`, 8 variants including `ps5.1.md` and a "safer" family) — a real
  asset that gemma-lite replaced with one inline prompt and lost.
- TTS (`agent/Tts.ps1`), graphical model picker (`ui/ModelPicker.ps1`), the large line editor.
- `windows/` layer — the Win7 path.
- The design writing in its root (`TODO.md`, `review-grounding.md`, `tavily.md`, `memory.md`).
- Tavily as a search backend.

**From the clone branches** (§1.3) — only two things are worth the port:
- the z.ai / GLM provider from `gemma:gemma-4` (`Get-GemmaZaiApiKeys`, model catalogue, availability);
- the mid-turn steer queue from `gemma:gemma-4` and `gemma-lite:gemma-lite-2`, which needs the
  rollback and duplicate-output rules applied before it can be trusted.

**From `mira`**
- CI: `ps51-syntax.yml` (a hard 5.1 parse gate) and `release.yml` (packaging). Both are cheap to
  port and would have caught real regressions.
- `tests/Test-ScriptSyntax.ps1` as the minimal smoke gate for environments without the full suite.

**From `gemma-lite` (this branch, the merge *target*)**
- The invariant set in §3 and the checks that enforce it.
- Transport budgets, retry-after-output rule, session/repair safety, gate model.
- The measured context economics (minified payloads, tool profiles, estimate calibration).

**Deliberately dropped**: in-tree backups, tracked logs, duplicate copies of the same script.

---

## 6. Merge strategy

Direction, from §0: **`gemma` is the target, `gemma-lite` is the source of method.** The merge is
not "combine two codebases" — it is "make `gemma` verifiable, then hand it one proven subsystem at
a time".

**Phase 0 — freeze the yardstick (done here).**
Invariants written down (§3), 37 structural + 46 behavioural checks, measured context economics,
measured boot time. Nothing else can be judged until this exists.

**Phase 1 — move the checks into `gemma`, before any feature.**
Both suites are plain PowerShell with no dependencies; they read the script and assert structure.
Porting them means pointing them at `gemma`'s layout (`agent/`, `ui/`, `providers/`, `config/`)
and tolerating its different shape: the tool-dispatch and transcript-repair invariants apply as
they are, the module-list check does not. This is the step that stops the next clone from being
generated, because a clone now fails a test instead of looking like progress.

**Phase 2 — port the proven subsystems into `gemma`, risk order.**
Lowest risk first, each with the check that fails without it:

1. **Minified request bodies** (`ConvertTo-GemmaWireJson`). One function, 36 KB → 9.9 KB on a cold
   turn, no behaviour change. This is the single best effort-to-value item in the whole branch.
2. **Tool declarations: trimmed prose + `$MIRA_TOOL_PROFILE`.** Fewer tokens every turn; the
   `core` profile needs a live check on the model's routing.
3. **Named stream budgets and the retry rules** (I7, I8): first-byte/idle/total, no retry after
   output, no fallback after output. This is what the whole engagement started from.
4. **Session/export/repair safety** (I1, I2, I5, I6): one writer, versioned document, three-pass
   repair, rollback on failure.
5. **Gate model** (I9): one rule for `.tools` and for approval.
6. **Estimate calibration and `.stats`** so the context budget means what it says.

**Phase 3 — absorb what the other clones have that `gemma` does not.**
From the `mira` repo: `ps51-syntax.yml` CI (a hard parse gate) and the release workflow. From the
clone branches: the z.ai/GLM provider, and the steer queue last (it writes into a turn in flight
and must respect I6 and I7). From `gemma`'s own prompt library: decide which prompts are live
before porting eight of them anywhere.

**Phase 4 — retire the clones.**
The nine `gemma` branches and the three `gemma-lite` branches become read-only once their unique
behaviour is listed in §1.3 and §5. Their git history stays as provenance. In-tree backups,
`ai.log`, and the `bakup/` folder are deleted — history keeps the content, and the tree stops
lying about what the current version is.

**What must not be lost**
- I1–I3 (transcript shape). A version that gets these wrong cannot talk to Gemini, and the
  failure looks like a model problem.
- The Win7 / PS 5.1 floor and the boot budget (§0.1).
- The checks themselves. A merge that deletes the tests is a clone with extra steps.

## 7. How to verify a merge

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-GemmaContractTests.ps1   # 37 structural checks
powershell -NoProfile -ExecutionPolicy Bypass -File .\gemma-lite.ps1 -SelfTest              # 46 behavioural checks
powershell -NoProfile -ExecutionPolicy Bypass -File .\gemma-lite.ps1 -p 'hi' -DryRun        # request built, nothing sent
```

Start-up cost is measured separately, because it is a product feature on the target platform:

```powershell
# one dim line at startup: total boot ms split into host and script
$env:MIRA_BOOT_TIMING = 'true'
# the same split, every module listed with its ms and its size, then exit
powershell -NoProfile -ExecutionPolicy Bypass -File .\gemma-lite.ps1 -BootOnly
```

`.debug` always reports it. If a change pushes boot time up, that is a regression in the same
class as a failing check, not a minor inconvenience.

**A measurement that cannot change is not a measurement.** Until build `r2026-12-27.30` the module
share read `0 ms` on every run: the figure was assigned after the loader loop, and `90-main` ends
in `while ($true)`, so the loop never returned and the assignment never ran. `[int]$null` is `0`,
and `0` reads as "parsing is free" — the conclusion that was drawn from it. The figure is now
taken inside the loop, and a self-test check fails if it is zero again.

The report separates the three costs, because they have different owners:

| segment | what it is | who can reduce it |
| --- | --- | --- |
| host ms | `powershell.exe` start, .NET load, compiling the entry file | the launcher (`-NoProfile`), the OS, nothing in this code |
| module ms | parse + top-level execution of each `lib\` file | file count, file size, work done at load |
| entry + main body | the entry script and whatever `90-main` does before the prompt | code |

Reading the `-BootOnly` table: a module whose ms is proportional to its KB is parse (fix: fewer
bytes). A module that is slow while small is doing work at load (fix: move it behind the first
use). If every module costs about the same regardless of size, the cost is per-file open
(Defender scanning twelve files on a cold Win7 disk) — the fix then is fewer files, not less code.

What these catch: structural drift (a tool declared but not dispatched, a command with no
handler, a lost module, an undefined call, a 5.1-incompatible construct, a knob nobody reads),
and behavioural regressions in the pure functions (transcript repair, retry decisions, gates,
serialisation, session snapshots).

What they cannot catch, and must be tested live: whether the model still chooses the right tool
under `$MIRA_TOOL_PROFILE = core`; whether a provider accepts the minified payload; whether
streaming feels right on a real network. Those are the only three things on the current branch
that no offline check covers.

**Open follow-up:** a capability scanner that takes any clone path and emits this §4 matrix as
data. Building it before the paper would have produced a matrix of guesses; building it now
means it can be written *against* §3 and §4 and cannot drift from them.

---

## 8. Open questions

1. Which clones must keep running on Windows 7 / PowerShell 5.1? This decides whether the Win7
   layer is a port or a constraint.
2. Of the nine `gemma` branches, which one is the daily driver? The others can be archived as
   soon as their unique behaviour is listed — that list is the work, not the archiving.
3. Do the prompt variants in `gemma/prompts/` represent current practice or experiments? Porting
   eight prompts without knowing which are live adds choice, not capability.
4. Does any clone depend on an on-disk format (session files, history files) that a merged
   version must keep reading? Format compatibility is a merge constraint, not a detail.

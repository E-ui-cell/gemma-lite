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

## 1. The situation

Three PowerShell implementations exist, and they are the same program three times over:

| repo | size | shape | entry point | automated tests | CI |
| --- | --- | --- | --- | --- | --- |
| `gemma` | 1420 KB | modular: `agent/`, `ui/`, `providers/`, `config/`, `prompts/`, `windows/` **[repo]** | `gemma.ps1` **[repo]** | none — `tests/` holds one markdown file **[repo]** | none **[repo]** |
| `mira` | 5033 KB | monolith `mira.ps1` (331 KB) + a second copy `gemma/gemma.ps1` (142 KB) + 4 backup scripts **[repo]** | `mira.ps1` **[repo]** | `tests/Test-ScriptSyntax.ps1` (857 B) **[repo]** | 3 workflows: ps51-syntax, release, gui-runner **[repo]** |
| `gemma-lite` (this branch) | 927 KB | 12 modules in `lib/`, 57-line entry **[code]** | `gemma-lite.ps1` **[code]** | 37 contract checks + 46 self-test checks **[code]** | none |

Two details that matter more than they look:

- `mira` tracks `ai.log` (12 KB of run output) and four `backups/*.ps1` copies of earlier
  variants **[repo]**. A repository that keeps its own history as files inside the tree cannot
  answer "which version does this behaviour come from".
- `gemma` keeps its thinking in the repo root: `TODO.md` (46 KB), `report-20261218.md`,
  `review-grounding.md`, `tavily.md`, `memory.md`, `warning.md` **[repo]**. That is real design
  knowledge, and it currently exists nowhere else.

So the mess is not laziness. It is three codebases that each solved a different part, with no
shared yardstick for "is this behaviour correct", which makes porting feel like gambling.

Sibling projects in other languages (`pi-go`, `pi-rust`, `opencode-rust`, `agy-open-astra`)
**[repo]** are useful as reference designs but are not merge candidates: different runtime,
different constraints (Win7), no code reuse possible.

---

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

Three phases, each independently shippable. Do not attempt a big-bang rewrite: the three
codebases disagree about the shape of the transcript, and that is the one thing a merge cannot
guess.

**Phase 0 — freeze the yardstick (done in this branch).**
The reference architecture exists, its invariants are written down, and 37 + 46 checks enforce
them. Nothing else can be judged until this is stable.

**Phase 1 — port features into the reference, one at a time, behind knobs.**
Each feature from §5 arrives as a module or a knob-gated addition, with a test that fails
without it. Order by risk, lowest first: prompt library → Tavily → CI workflows → model picker →
line editor → TTS → Win7 layer. Each is independent; none requires touching the transcript
shape.

**Phase 2 — retire the monoliths.**
`gemma` and `mira` become read-only archives. Their unique features live in the reference, their
design writing moves into `docs/`, and their in-tree backups and logs are dropped. Their git
history stays as the provenance record.

**What must not be lost in any phase**
- The transcript invariants (I1–I3). A merged implementation that gets these wrong cannot talk
  to Gemini at all, and the failure looks like a model problem rather than a code problem.
- Win7/5.1 compatibility, if any clone still targets it. Established by measurement
  (`$PSVersionTable` gates), not by assumption.
- The ability to run the checks: a merge that deletes the tests is not a merge.

---

## 7. How to verify a merge

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Invoke-GemmaContractTests.ps1   # 37 structural checks
powershell -NoProfile -ExecutionPolicy Bypass -File .\gemma-lite.ps1 -SelfTest              # 46 behavioural checks
powershell -NoProfile -ExecutionPolicy Bypass -File .\gemma-lite.ps1 -p 'hi' -DryRun        # request built, nothing sent
```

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
2. Is `mira.ps1` still the daily driver, or is `gemma`? The answer decides which one gets
   retired first.
3. Do the prompt variants in `gemma/prompts/` represent current practice or experiments? Porting
   eight prompts without knowing which are live adds choice, not capability.
4. Does any clone depend on an on-disk format (session files, history files) that a merged
   version must keep reading? Format compatibility is a merge constraint, not a detail.

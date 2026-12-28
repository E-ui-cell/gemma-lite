# Review set index — `gemma-lite`

This directory is a **block-by-block critical review** of `gemma-lite.ps1` (4 513 LOC) written to be executed **job-by-job by a coding agent**. Each document is self-contained: findings with `file:line` evidence, a target design, and jobs with objectively testable acceptance criteria.

Base commit reviewed: `199938f` (`main`). Line numbers drift — re-grep the anchors before editing.

| # | Document | Block | Findings | Jobs |
|---|---|---|---|---|
| 00 | `00-INDEX.md` (this file) | conventions, master job table, execution order | — | — |
| 01 | `01-prompt-editor.md` | REPL input, rendering, history, completion, interrupts | 10 | 4 |
| 02 | `02-transport-and-providers.md` | HTTP, SSE, timeouts, retries, provider mapping | 12 | 4 |
| 03 | `03-conversation-state.md` | transcript model, tool pairing, trim/compaction, budget | 9 | 5 |
| 04 | `04-session-and-offload.md` | session files, artifacts, tool-output offload | 9 | 5 |
| 05 | `05-tools-and-execution.md` | dispatcher, `run_powershell`, `edit_file`, screenshot, approvals | 11 | 6 |
| 06 | `06-security-and-trust.md` | execution boundary, policy, injection, sensitive sources, audit | 11 | 7 |
| 07 | `07-missing-features.md` | what a coding agent needs and this one lacks | 14 | 9 |
| 08 | `08-engineering-and-tests.md` | tests, CI, module seams, error discipline, output layer | 8 | 6 |
| 09 | `09-agent-architecture-comparison.md` | Cline / opencode / Claude Code / Gemini CLI compared on payload + turn design, the extracted core, the adoption jobs | 12 | 12 |
| | **Total** | | **96** | **58** |

`docs/ISSUE-stability-review.md` remains the **executive summary** (the reported 600 s bug, the architecture sketch and its own jobs `J0`–`J15`). Where it and a block document disagree on detail, **the block document wins** — it was written later, with more depth. Two of its jobs (`J2` cancellation, `J3` honest fallback) are referenced below as prerequisites; they are specified there and not duplicated here.

---

## 1. How to read this as a coding agent

1. Read `ISSUE-stability-review.md` §1–§2 for the reported bug and the shape of the fix.
2. Read the block document you were assigned **in full** before touching code.
3. Implement **one job per PR**. Each job states its dependencies; do not start a job whose dependencies are open.
4. Every job ends with the same ritual: run its acceptance tests, run the block's regression checklist (§6 of each doc), paste both into the PR body.
5. Never "clean up while you're in there". Adjacent cleanup is its own job; mixing it makes review impossible.
6. When a job's acceptance cannot be run because `ENG-J1` is missing, build the harness first. That is not scope creep — it is the prerequisite the whole set depends on.

## 2. Conventions

### 2.1 Severity

| Sev | Meaning | Example |
|---|---|---|
| **S0** | Blocks normal use or loses user data | stream dies at 600 s; offload unreachable; `run_powershell` cannot be cancelled; `edit_file` corrupts UTF-16 |
| **S1** | Wrong behaviour, silent cost, or a real hole | reasoning replayed to the provider; approval preview hides the command tail; no `read_file` |
| **S2** | Robustness / UX / maintainability | editor breaks on resize; no token accounting; 133 `Write-Host` |
| **S3** | Hygiene | dead state, unused variables, drifting command lists |

### 2.2 Confidence

* `verified` — provable by reading the code; no runtime required.
* `verify` — one empirical check is required, and the check is written into the finding.

### 2.3 Finding and job IDs

* `BLOCK-Fn` — finding, e.g. `EXEC-F3`.
* `BLOCK-Jn` — job, e.g. `EXEC-J3`.
* A commit message names the job and the findings it closes:

```
fix(exec): bound run_powershell in a child process with timeout and exit code (EXEC-J1, closes EXEC-F1 EXEC-F2 EXEC-F3)
```

### 2.4 Job schema

```
ID / Title / Priority / Depends on / Effort (S ≤ 1h, M ≤ 4h, L > 4h)
Files        exact paths and regions (file:line at base commit)
Steps        numbered, ordered
Acceptance   numbered, objectively testable (a command or an assertion)
Tests        Pester test names to add
Don't        the regression the implementer is most likely to cause
Done         acceptance + tests + docs updated
```

### 2.5 Shared prerequisites

* **`ENG-J1`** (test harness, mock server, fixtures, CI) — nothing else can be verified without it. Do it first even though it is "only" infrastructure.
* **`NET-J1`** (one transport with budgets and cancellation) — blocks 02/03/04 jobs and the reported bug.
* **`EXEC-J1`** (child-process execution) — prerequisite for the security block and for every filesystem tool.
* **`EXEC-J4`** (tool registry) — prerequisite for adding or gating any tool.
* **`AGE-J*`** (doc 09) — the "adopt the proven core" layer. Not parallel work: each extends an existing job (see its `Extends:` line) and slots into the phase table in §3.1. Starting an `AGE` job before its dependency is a wasted PR.

---

## 3. Master job table

Recommended execution order. "Depends" lists only hard prerequisites.

| Seq | Job | Block | Pri | Depends | Effort | Why here |
|---|---|---|---|---|---|---|
| 1 | `ENG-J1` | 08 | S1 | — | L | Nothing below can be verified without a test harness |
| 2 | `NET-J1` | 02 | S0 | ENG-J1 | L | One transport with budgets + cancel; fixes the 600 s bug |
| 3 | *(umbrella)* `J2` | — | S0 | NET-J1 | M | Cancellation everywhere — specified in `ISSUE-stability-review.md` |
| 4 | *(umbrella)* `J3` | — | S0 | NET-J1 | M | Honest fallback; stops double billing — same doc |
| 5 | `EXEC-J1` | 05 | S0 | ENG-J1 | L | Child-process engine: timeout, exit code, cancel, isolation |
| 6 | `NET-J2` | 02 | S1 | NET-J1 | L | One SSE parser + provider adapters |
| 7 | `HIST-J1` | 03 | S0 | ENG-J1 | L | Turn-structured transcript + invariants |
| 8 | `HIST-J2` | 03 | S0 | HIST-J1 | S | Stop replaying reasoning into the transcript |
| 9 | `EXEC-J4` | 05 | S1 | EXEC-J1 | M | Tool registry + per-call isolation (unblocks tool work) |
| 10 | `FEAT-J1` | 07 | S1 | EXEC-J4 | M | `read_file`/`glob`/`grep`/`list_dir` — biggest capability gap |
| 11 | `SEC-J1` | 06 | S0 | EXEC-J1 | S | Kill in-process execution; close the scope-escalation hole |
| 12 | `EXEC-J3` | 05 | S1 | EXEC-J1 | M | `edit_file` encoding/backup/undo hardening |
| 13 | `HIST-J3` | 03 | S1 | HIST-J1 | M | Turn-granular trim/compaction on a real budget |
| 14 | `NET-J3` | 02 | S1 | NET-J1 | S | Error taxonomy with actionable hints |
| 15 | `SESS-J1` | 04 | S1 | ENG-J1 | S | Artifact root + atomic writer + `.save` fix |
| 16 | `SESS-J2` | 04 | S0 | SESS-J1 | M | Make tool-output offload actually work |
| 17 | `SESS-J3` | 04 | S1 | HIST-J1, SESS-J1 | M | Session v2: validate-before-swap, atomic, repaired |
| 18 | `EXEC-J2` | 05 | S1 | EXEC-J1 | S | Shared tool cwd |
| 19 | `EXEC-J6` | 05 | S2 | EXEC-J4 | S | Approval dialog that shows the whole command |
| 20 | `SEC-J2` | 06 | S1 | SEC-J1, EXEC-J4 | M | Permission policy engine + deny-by-default prompt |
| 21 | `SEC-J3` | 06 | S1 | EXEC-J4 | M | Untrusted-content envelope + injection rule |
| 22 | `SEC-J4` | 06 | S2 | SEC-J2 | S | Gate screen/clipboard |
| 23 | `SEC-J5` | 06 | S2 | SEC-J2, EXEC-J1 | M | Protected paths + mutating-command analysis |
| 24 | `SEC-J6` | 06 | S2 | SEC-J2 | S | Audit log |
| 25 | `SEC-J7` | 06 | S3 | SEC-J2 | M | Read-only mode |
| 26 | `FEAT-J2` | 07 | S1 | EXEC-J3, FEAT-J1 | M | `write_file` + backups + `.undo` |
| 27 | `FEAT-J3` | 07 | S1 | ENG-J1 | M | Real CLI contract (`--json`, exit codes, stdin) |
| 28 | `FEAT-J4` | 07 | S1 | FEAT-J3 | S | Project instructions (`AGENTS.md`) |
| 29 | `NET-J4` | 02 | S2 | NET-J1 | S | Request tracing |
| 30 | `HIST-J4` | 03 | S2 | NET-J2 | S | Real token/usage accounting |
| 31 | `HIST-J5` | 03 | S2 | HIST-J1 | S | History assertions at load + `.repair` |
| 32 | `FEAT-J5` | 07 | S2 | NET-J2 | M | Model capability descriptor + `.models` |
| 33 | `SESS-J5` | 04 | S2 | SESS-J2, HIST-J1 | M | Media fidelity policy |
| 34 | `SESS-J4` | 04 | S2 | SESS-J3 | M | Autosave, `.sessions`, `--resume` |
| 35 | `EXEC-J5` | 05 | S2 | EXEC-J4 | M | Screenshot: scope, DPI, foreground window |
| 36 | `FEAT-J6` | 07 | S2 | FEAT-J3 | S | `.help` + one command table |
| 37 | `FEAT-J7` | 07 | S2 | FEAT-J3 | M | Config file with precedence |
| 38 | `FEAT-J8` | 07 | S3 | FEAT-J2 | S | `.retry`, `.edit`, `.last`, `.copy` |
| 39 | `FEAT-J9` | 07 | S3 | EXEC-J4 | M | Plan/todo tracking |
| 40 | `EDIT-J1` | 01 | S1 | — | M | PSReadLine-based input layer (or patch the renderer) |
| 41 | `EDIT-J2` | 01 | S2 | EDIT-J1 | S | Prompt status line |
| 42 | `EDIT-J3` | 01 | S3 | EDIT-J1 | S | Persistent history (config-only if PSReadLine route) |
| 43 | `EDIT-J4` | 01 | S3 | EDIT-J1 | S | Single input path |
| 44 | `ENG-J2` | 08 | S1 | ENG-J1 | L | Split into `lib\` modules, no behaviour change |
| 45 | `ENG-J3` | 08 | S1 | ENG-J2 | M | Error discipline: typed errors, no empty catches |
| 46 | `ENG-J4` | 08 | S2 | ENG-J2 | M | One output layer instead of 133 `Write-Host` |
| 47 | `ENG-J5` | 08 | S2 | ENG-J2 | S | Dead code, analyzer, naming |
| 48 | `ENG-J6` | 08 | S3 | ENG-J2 | S | Timing instrumentation + startup budget |

Notes on the order:

* Jobs 5–8 come before the feature work because they are S0 and because every later job touches the transport or the transcript.
* `EDIT-J1` is deliberately late: the editor is unpleasant but does not block anything else, and rewriting it after `ENG-J4` (output layer) is far cheaper than before.
* `ENG-J2`–`ENG-J6` are late on purpose — they are refactors, and doing them before the behaviour fixes would put every fix in a moving file.

### 3.1 Adoption layer (doc 09) — where the `AGE` jobs slot in

Derived from the four-agent comparison, not from a defect. Every one extends an existing job rather than replacing it.

| Phase | Job | Pri | Depends | Effort | Slot after seq | Extends |
|---|---|---|---|---|---|---|
| P1 | `AGE-J1` one payload builder + prefix-stability assertion | S0 | NET-J2, HIST-J1 | M | 13 | NET-J2 |
| P1 | `AGE-J2` batch-first tool set (`read_files`, `run_commands`) | S1 | EXEC-J4 | M | 10 | FEAT-J1, FEAT-J2 |
| P1 | `AGE-J4` three-tier output pipeline (cap → elide middle → offload + pointer) | S1 | SESS-J2 | M | 16 | EXEC-J1 |
| P1 | `AGE-J6` repeat-signature loop detection + step budget | S1 | EXEC-J4 | S | 10 | — |
| P2 | `AGE-J3` checkpoint compaction (summary + verbatim tail + pointers) | S0 | HIST-J1, HIST-J3, SESS-J2 | L | 31 | supersedes the pruning half of HIST-J3 |
| P3 | `AGE-J5` parallel tool execution | S2 | EXEC-J4, AGE-J2 | M | 26 | — |
| P3 | `AGE-J7` explicit per-turn context object | S2 | HIST-J1 | M | 44 | ENG-J2 |
| P3 | `AGE-J8` todo state as a first-class artifact | S2 | EXEC-J4 | S | 39 | FEAT-J9 |
| P3 | `AGE-J9` cache discipline (measure, document, assert) | S2 | AGE-J1 | S | 29 | NET-J4 |
| P4 | `AGE-J10` efficiency telemetry | S2 | AGE-J1, HIST-J4 | S | 47 | ENG-J6 |
| P4 | `AGE-J11` thinking continuity across tool rounds | S1 | HIST-J2, NET-J2 | M | 8 | HIST-J2 |
| P4 | `AGE-J12` subagent delegation | S3 | AGE-J1…J5 | L | 48 | — |

`AGE-J11` is S1 but scheduled late: the stop-the-bleeding version of the same defect is `HIST-J2`, and the full fix needs the IR and the provider adapters to be trustworthy first.

---

## 4. Cross-cutting rules for every job

Violating any of these is a review rejection.

1. **No `Write-Host` for data.** Data goes to the output stream; decoration goes through the output helper (`ENG-J4`). There are **133 `Write-Host`** calls today and automation can capture none of them.
2. **No empty `catch { }`.** There are **48** today. Every new catch handles, rethrows a typed error (`ENG-J3`), or logs the exception at warn/debug with a `# ignore: <reason>` comment.
3. **No new `$script:` mutable state without a named owner.** 38 `$MIRA_*` knobs and dozens of `$script:` singletons already exist.
4. **Every network call gets a timeout and a cancellation check.** No exceptions.
5. **Every user-facing failure gets one line of cause and one line of action.** `HTTP 400: <raw provider JSON>` is not an error message.
6. **Backwards compatibility.** `.sse`, `.model`, `.effort`, `.verbose`, `.auth`, `.grounding`, `.ask`, `.autopilot`, `.skills`, `.skill`, `.diff`, `.text`, `.file`, `.shot`, `.save`, `.exportsession`, `.loadsession`, `.q`, `.clear`, `!cmd`, `-p`, `-e` keep working. Renames ship with an alias and a one-time deprecation notice.
7. **PowerShell 5.1 is the floor.** No ternary, no `??`, no `-Parallel`, no `-AsByteStream`. Test on 5.1 **and** 7.
8. **No new external dependency** beyond what Windows ships plus Pester (tests only).

---

## 5. Program definition of done

1. `Invoke-Pester` green on Windows PowerShell 5.1 and PowerShell 7 in CI, no skips.
2. A thinking model that is silent for 900 s streams successfully with default settings; Ctrl+C aborts any operation within 200 ms and the CLI stays alive.
3. No network call can hang indefinitely; every one has a defined timeout and appears in the trace log.
4. A failed stream never causes a second paid generation.
5. Every tool returns one result schema; every mutating tool is gated; every gate shows the full command or diff.
6. UTF-16, ANSI and UTF-8-BOM files all survive a no-op `edit_file` byte-identically.
7. A 40-turn session with screenshots and large tool outputs runs without 400s, without losing the original request, and without exceeding the model's context budget.
8. `-p`, `-e` and `--json` are scriptable: stdout only, exit codes 0/1/2/130.
9. The CLI can be driven end-to-end by the mock server with zero API credits.
10. `grep` invariants: 0 empty catches, 0 `Invoke-Expression` in tool paths, 0 unbounded `Invoke-RestMethod`, ≤ 10 `Write-Host`, 1 command table, 1 JSON depth helper, entry file < 400 lines.

---

## 6. Known-good behaviours — do not regress

These are genuinely good; it is easy to "fix" this script into something worse.

* Antigravity envelope + headers (`:3820-3832`, `:867-876`) — verified working against the live endpoint.
* `thoughtSignature` capture on `functionCall` parts (`:1180-1190`, `:1310-1320`).
* `edit_file`'s exact-string model: EOL normalisation, uniqueness check, BOM preservation, path confinement (`:3131-3190`). The *intent* is right; only encoding detection and backup are missing.
* `Repair-GemmaMessages` intent (pair calls with responses) — implementation incomplete, idea correct.
* `Save-AntigravityToken` atomic replace with `File.Replace` + GUID temp (`:737-766`) — the pattern to copy for every other write.
* Skill-name validation `^[a-z0-9][a-z0-9_-]{0,63}$` and the 32 KB cap (`:1739-1752`) — prevents path traversal; keep it.
* `Get-GemmaCliArgs` handling of Explorer's `-Command`/`-File` wrapper (`:11-27`).
* Media bounding in the *request projection* (`:1949-2051`) and tool-output bounding (`:2105-2172`) — right ideas, wrong thresholds/types.
* `Test-GemmaToolApproval`'s A/W/D key dialog (no Enter needed) and the turn-scoped "allow all" *idea*.

---

## 7. Verification status of this review set

Every finding was re-audited after the first draft with a scripted check: for each cited anchor, the identifiers named on the same line were looked up within ±6 lines of the cited range in `gemma-lite.ps1` (283 token/anchor pairs). Five substantive errors were found and corrected — listed here because a coding agent that trusted the first draft would have gone looking for code that does not exist:

| Was claimed | Reality | Fixed in |
|---|---|---|
| a "compaction" step that summarises and reorders roles via `RemoveRange` | `Invoke-GemmaContextCompaction` (`:2336-2405`) only rewrites oversized `functionResponse` payloads to a stub — **no summarisation at all**; `RemoveRange` is never used in the file | `03` HIST-F4 (rewritten) |
| rollback via `RemoveRange($roundStartCount, …)` at `:4194-4197` | rollback is `Rollback-MiraTurn` (`:2381-2391`, called `:4032`/`:4503`) plus two inline `RemoveAt` loops (`:3893`, `:4107`) — four copies of one idea | `03` HIST-F3, `07` FEAT-F3 |
| `Remove-GemmaHistoryMedia` | does not exist; the function is `Remove-GemmaConsumedImages` (`:2020-2055`) | `03` HIST-F7 |
| Antigravity header skip at `:1092-1096`; `TEST-GemmaSseFallbackEligible` | headers are skipped at `:1084-1088`; the function is `Test-GemmaSseFallbackEligible` (`:448`) | `02` NET-F4/NET-F3 |
| `edit_file` at `:3116-3160` | the function is `:3128-3190` | `04` SESS-F7 |

Two accuracy upgrades to existing findings: the token estimate is raw `Length/4` arithmetic written out three times (`:2418`, `:2437`, `:3886`), not a helper function; and `Invoke-GemmaHistoryTrim`'s own header comment claims *"whole turns are removed so functionCall/functionResponse pairing is never broken"* while the body calls `$History.RemoveAt(0)` per message (`:2367-2371` vs `:2436`) — now quoted as evidence in HIST-F5.

**Residual risk:** line numbers drift with every edit. Anchors are exact at base commit `199938f`; always re-grep the function name before editing. The findings are deliberately anchored to symbols and behaviour rather than to line numbers.

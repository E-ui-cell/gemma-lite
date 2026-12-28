# 07 — Missing features (what a working coding-agent CLI needs and this one does not have)

**Scope:** capability gaps, not defects. Everything here is "absent", with evidence of the absence, an argument for why it blocks the "standard working script" goal, and a job that can be implemented and merged on its own.
**Findings:** 14 (4 S1, 6 S2, 4 S3) · **Jobs:** 9
**Read first:** `00-INDEX.md` §2. Rule for this doc: **no feature is listed unless its absence actively costs the user something today.**

---

## 1. Verdict

As a chat client, this script is complete. As a **coding agent**, it is missing the four things that matter most:

1. **It cannot read files.** There is no `read_file`, no `grep`, no `glob`, no `list_dir`. The only way for the model to see a file is `run_powershell "Get-Content …"` — which mangles encoding, wraps at 240 columns, truncates at 20 000 characters from the head, gives no line numbers, and cannot page.
2. **It cannot be scripted.** `-p` takes one string, ignores every extra argument (`$script:RemainingCliArgs` is computed at `:26` and never read), has no exit codes, no stdin, no `--json`, no `--model`, no `--version`.
3. **It cannot recover.** No undo for edits, no "remove the last turn", no regenerate, no backup. One bad `replace_all` is permanent.
4. **It has no memory of your project.** No `AGENTS.md`/`GEMMA.md` context file, no instructions file, no per-repo settings. Every session starts from the same generic persona.

Each of those is a small, independent job. Together they are the difference between "a wrapper around an API" and "a tool you can use for work".

---

## 2. Findings

### FEAT-F1 · S1 · No file-reading tools · `verified`

Tool schema (`:3726-3775`) contains: `get_current_datetime`, `run_powershell`, `quick_web`, `web_search`, `get_skill`, `edit_file`, `screenshot`, `get_tool_output`. Nothing that reads.

Consequences, each observed in the code paths that would be used instead:

* `run_powershell "Get-Content x.ps1"` → `Out-String -Width 240` reflows the file, truncates at 20 000 chars from the head (`:1582-1583`), and returns no line numbers.
* Non-UTF-8 files come back as mojibake (`Get-Content` default encoding on 5.1 is ANSI).
* The model cannot ask for "lines 400-460" or "the lines matching `TODO`". It must dump whole files — which then blow the 20 000-char cap.
* `get_tool_output` (`:2320`) is not a substitute: it only addresses *offloaded tool output*, and (SESS-F5) nothing is ever offloaded.

**Why it costs the user:** every real coding task begins with "find the relevant code". Without `grep`/`glob`, the model burns a round per file and gets truncated data.

### FEAT-F2 · S1 · No `write_file` — new files require shell heredocs · `verified`

`edit_file` refuses a non-existent file (`:3144` `ERROR: file not found`). Creating a file therefore means `run_powershell "Set-Content -Path x -Value @'…'@"` — through a command string that has already been mangled by JSON encoding, PowerShell quoting rules, and (today) an in-process `Invoke-Expression`. Every quoting bug in this CLI's history is downstream of that.

### FEAT-F3 · S1 · No undo, no backups, no "remove the last turn" · `verified`

* `edit_file` overwrites in place with no backup (`:3185-3186`).
* `Remove-Item` via `run_powershell` has no trash/backup.
* There is no `.undo` to drop the last exchange, no `.retry`, no `.edit` to resend a corrected prompt — even though the transcript is right there in `$Contents`, and `Rollback-MiraTurn -StartCount $turnStartCount` (`:2381-2391`, called at `:4032` and `:4503`) already does exactly that on failure.

**Why it costs the user:** the natural reaction to a bad turn ("that's wrong, try again with this extra constraint") requires retyping and pays for the bad turn twice in tokens.

### FEAT-F4 · S1 · The CLI is not scriptable · `verified`

Param block (`:1-5`) accepts `-p`, `-e`, and a catch-all `$RemainingArgs` that is normalised into `$script:RemainingCliArgs` (`:26`) and **never used**. Therefore:

| Expected | Today |
|---|---|
| `gemma -p "…"` | works, output via `Write-Host` (`:4468`), exit code always 0 |
| `echo x \| gemma -p -` (stdin) | not supported |
| `gemma --version` | not supported (build string only in the banner, `:37`) |
| `gemma --help` | not supported |
| `gemma --model <id>` / `--provider nvidia` | not supported (must `.model` interactively) |
| `gemma --cwd <dir>` | not supported (uses the process cwd) |
| `gemma --json` | not supported |
| `gemma --resume` / `--continue` | not supported (SESS-J4) |
| `gemma --readonly` / `--yes` | not supported (`SEC-J7`) |
| failure signalling | none: `exit` is never called, `$host.SetShouldExit` is never used |

**Why it costs the user:** the script cannot be used from CI, from a task runner, from an editor integration, or from another script — and the user cannot tell success from failure without parsing prose.

### FEAT-F5 · S1 · No project context file · `verified`

The persona is one fixed string (`$MIRA_DEFAULT_SYSTEM_PROMPT`, `:112-160`) plus hard-coded extras (`:129`, `:3732`). Nothing reads a repository-local `AGENTS.md` / `GEMMA.md` / `.gemma/instructions.md`, and there is no `.system`/`.instructions` command to override or append for the session.

**Why it costs the user:** conventions ("this repo uses 4-space indent, Pester 5, never touch `legacy/`") must be retyped every session, and the model cannot be told once and trusted.

### FEAT-F6 · S2 · No help, no discoverability, drifting command lists · `verified`

Three command lists exist and disagree:

* `$script:GemCommands` (`:2458`) — used for completion: `.q .clear .diff .file .text .save .exportsession .loadsession .shot .model .effort .verbose .sse .auth .grounding .ask .autopilot .skills .skill` (19)
* the banner list (`:3274`) — same 19, different order/format
* `Invoke-GemmaDirectCommand -Name help` (`:1804`) — a *different* command family (system-info, clipboard, …)

Missing from all of them: `.help`, `.config`, `.sessions`, `.audit`, `.undo`, `.retry`, `.models`, `.version`, `.cd`, `.repair`. There is no per-command help (what does `.effort high` do? what values?), no `?`/`.help <cmd>`, and no way for a user to discover that `.sse off` exists — which is *the workaround for the bug that motivated this program*.

**Why it costs the user:** the most important stability workaround in the product is invisible.

### FEAT-F7 · S2 · No task/plan tracking for long jobs · `verified`

The model is instructed to "continue using tool results to complete multi-step tasks" (`:3732`) but has no place to record a plan, no todo tool, and no progress surface. `$MIRA_MAX_TOOL_ROUNDS = 9932` (`:80`) means "unbounded", so a long task either finishes or drifts; there is no structure the user can inspect.

**Why it costs the user:** multi-step work (10+ rounds) becomes an opaque wall of tool calls; the model forgets steps 2 and 7 by round 12.

### FEAT-F8 · S2 · No output modes for the answer · `verified`

* `.save` extracts fenced code only (`:3088-3129`).
* No `.copy` (answer → clipboard), no `.last` (reprint the last answer), no `--json` with `{reply, tool_calls, usage, duration}`.
* The answer stream is `Write-Host`ed with colour and a ticker (`:4388-4460`), so piping it produces the raw stream with control sequences and thought text interleaved.

**Why it costs the user:** the answer cannot be moved anywhere without manual selection, and machine consumers can't read it.

### FEAT-F9 · S2 · No reasoning-effort/streaming visibility at the prompt · `verified`

`.effort`, `.sse`, `.verbose`, `.autopilot`, `.grounding` all change behaviour silently; the only feedback is the one-time message the command prints, which then scrolls away. (EDIT-J2 builds the mechanism; this finding is the *product* requirement that it show: mode, model, effort, streaming, cwd, and the last-turn token count.)

### FEAT-F10 · S2 · No model capability data, so configuration silently lies · `verified`

`Get-GemmaNvidiaModels` (`:355-366`) and `Get-GeminiModels` (`:197-219`) fetch catalogues that are used only for a startup banner line (`:209`, `:358`), never to validate `.model`, `.effort` or the payload (NET-F5/PAY-04). There is no `.models` command, no context-window display, no "this model does not support tools/vision/thinking" warning, and no way to see which provider a bare model id will resolve to.

**Why it costs the user:** `PAY-04` in the umbrella review *is* this gap: `thinkingLevel` sent to a model that does not accept it, `reasoning_effort` dropped silently, 250 000-token budget applied to a 128 000-token model.

### FEAT-F11 · S3 · No configuration file · `verified`

38 `$MIRA_*` variables (`:47-102`) are the entire configuration surface, all hard-coded at the top of the file. A user cannot persist "use nvidia, effort high, stream on, temperature 0.2, proxy CA" without editing the script — which they will lose on the next update.

### FEAT-F12 · S3 · `.cd` does not exist · `verified`

Directory changes happen through `!cd <path>` (`:3354`) or by running the script *from* the directory. There is no `.cd`, no `.pwd`, and the prompt never shows the cwd (EDIT-J2).

### FEAT-F13 · S3 · No build/version information in the UI · `verified`

`[gemma-lite build 2026-12-17c: …]` is printed once at startup (`:37`) and never again; there is no `.version`, no `--version`, and no way to include the build id in a bug report except by copying the banner.

### FEAT-F14 · S3 · No way to compare providers on one prompt · `verified`

Provider selection is implicit in the model id prefix (`.model nvidia:…`). There is no `.compare`/`--provider` override and no way to see the same answer from two providers, so provider-specific bugs (the `reasoning_content` vs `reasoning` difference, `tool_call_id` strictness) cannot be investigated from the CLI itself.

---

## 3. Jobs

Ordered so that each is independently useful and independently mergeable.

### FEAT-J1 · File-reading tools: `read_file`, `list_dir`, `glob`, `grep`

**Priority:** S1 · **Depends on:** EXEC-J4 (registry) · **Effort:** M — **highest value per hour in this program**

*Design cross-reference: the batch-first shape (`read_files` with per-file ranges, plural `run_commands`) and the wording of the tool descriptions are specified in `09-agent-architecture-comparison.md` (`AGE-J2`, invariant P3).*

**Steps**

1. `read_file {path, start_line=1, max_lines=400, encoding='auto'}` → line-numbered text (`   1│ …`), `total_lines`, `truncated`; detect BOM/UTF-8/UTF-16/ANSI (reuse EXEC-J3's detector); refuse > 5 MB with a hint to use `start_line`; return `ok=false` for binary files with `error='binary'`.
2. `grep {pattern, path='.', glob='*', max_matches=100, context=2}` → `path:line: text` lines, honouring `.gitignore` when present; regex (not wildcard), case-insensitive by default with `case_sensitive=true`.
3. `glob {pattern}` → up to 500 paths, `|` for alternatives, `**` recursion; skip `.git`, `node_modules`, `bin`, `obj` unless `include_ignored=true`.
4. `list_dir {path='.', depth=1}` → directories first, then files with sizes; cap 500 entries.
5. Register all four as `read`-class (auto-approve), and add them to the system prompt's tool guidance.
6. Route their file I/O through the shared encoding helper so `read_file` and `edit_file` agree on what a file is.

**Acceptance**

1. `read_file` on a 10 000-line file returns the first 400 lines with line numbers and `total_lines=10000`; `start_line=9000` returns the tail.
2. `read_file` on a UTF-16LE file returns correct text (no NULs).
3. `grep` finds all 37 occurrences of `TODO` in a fixture tree with 2 context lines; respects `.gitignore`.
4. `glob "**/*.ps1"` returns the expected set and skips `node_modules`.
5. `list_dir` on a 5 000-entry directory is capped and marked `truncated`.
6. A model asked "what does `Repair-GemmaMessages` do?" answers in **one** round using `grep`+`read_file` (regression test with a mock provider).

**Tests:** `ReadTools.Tests.ps1` — encoding matrix, range maths, glob ignore rules, grep context.
**Done:** acceptance 1–6 + tools documented in `.help`.

### FEAT-J2 · `write_file` + backups + `.undo`

**Priority:** S1 · **Depends on:** EXEC-J3, FEAT-J1 · **Effort:** M

**Steps**

1. `write_file {path, content, overwrite=false}`: refuse to overwrite unless `overwrite=true`; create parent directories; UTF-8 no BOM unless the file exists (then preserve its encoding/BOM/EOL).
2. Backup before every mutation (`edit_file`, `write_file`, `run_powershell` destructive commands declared with `--backup`) into `artifacts\<session>\backups\`, keep 20 per path.
3. `.undo` (last file mutation) restores the newest backup and prints the path; `.undo 3` steps back three.
4. `.undo-turn` (or `.undo --turn`) drops the last user+assistant exchange from `$Contents` (reuse the rollback code at `:4194-4197`).

**Acceptance:** create/edit/edit/`.undo`/`.undo` restores the original bytes exactly (sha256); `.undo` with no backup prints a clear message; `.undo-turn` removes exactly one exchange and the next request is valid (`Assert-GemmaHistory`).
**Tests:** `Undo.Tests.ps1` — backup rotation, byte-exact restore, turn removal.
**Done:** acceptance + documented.

### FEAT-J3 · A real CLI contract

**Priority:** S1 · **Depends on:** ENG-J1, SESS-J4 · **Effort:** M

**Steps**

1. Replace the param block with a proper parser: `-p|--prompt`, `-e|--explain`, `--model`, `--provider`, `--cwd`, `--json`, `--resume [name]`, `--readonly`, `--yes`, `--no-network`, `--out <dir>`, `--version`, `--help`, `--log-level`.
2. `-p -` reads the prompt from stdin; `-p @file` reads it from a file.
3. Honour `$RemainingCliArgs` or fail loudly on unknown arguments (`error: unknown argument '-x' (see --help)`), exit 2.
4. Exit codes: `0` success, `1` request/tool failure, `2` usage error, `3` cancelled, `4` auth/config error. Emit via `exit`, and in `--json` mode emit `{"ok":false,"error":{…},"exit_code":n}` on stdout.
5. `--json`: one JSON object on stdout, everything else on stderr.
6. `--version` prints the build id from `:37` (single source of truth) and exits 0.

**Acceptance:** `echo "hi" | gemma -p - --json` returns valid JSON; `gemma -p x --bogus` exits 2 with a usage line; a failing request exits 1; `--version` matches the banner string; no colour codes in `--json` output; `--cwd` changes file-tool resolution.
**Tests:** `Cli.Tests.ps1` — argument parser table (12 cases), exit-code matrix.
**Done:** acceptance + `--help` output generated from one table.

### FEAT-J4 · Project instructions file

**Priority:** S1 · **Depends on:** FEAT-J3 · **Effort:** S

**Steps:** on startup, look for `GEMMA.md`, then `AGENTS.md`, then `.gemma\instructions.md` in the cwd and its parents (first hit wins, `--no-context` disables); append to the system instruction under a clear header with a size cap (32 KB) and a one-line notice (`[context: AGENTS.md 4.1 KB]`); `.instructions` prints/edits it; `.instructions off` disables for the session.

**Acceptance:** a repo with `AGENTS.md` produces a request containing its text (capture assertion); a 100 KB file is truncated with a warning; `--no-context` omits it; parent-directory lookup works from a subdirectory.
**Tests:** `Context.Tests.ps1` — discovery order, cap, disable flag.
**Done:** acceptance + documented in `.help`.

### FEAT-J5 · Model capability descriptor + `.models`

**Priority:** S2 · **Depends on:** NET-J2 · **Effort:** M

**Steps:** a static `$script:ModelCatalog` (id → provider, context limit, max output, supports {tools, vision, thinking, effort levels, stream usage, topK, stop}) seeded from the providers' `/models` endpoints where available and overridable in config; `.models` lists them (provider, context, tools/vision/thinking flags); payload builders consult it (NET-F5); `.model` warns when switching to a model that lacks a capability the session is using (e.g. an image in the transcript, or tools enabled).

**Acceptance:** `.models` shows context limits; `.effort high` on a model without thinking support prints one warning and does not send `thinkingLevel`; switching to a vision-less model with an image in history warns before the request.
**Tests:** `Catalog.Tests.ps1` — lookup/override, capability query, warning trigger.
**Done:** acceptance + no hard-coded model regexes left in the payload builders (`:2211-2232`).

### FEAT-J6 · `.help` and one source of truth for commands

**Priority:** S2 · **Depends on:** FEAT-J3 · **Effort:** S

**Steps:** a single `$script:CommandTable` of `@{ Name; Args; Summary; Example }` generated into: the banner, `GemCommands` (completion), `.help`, and `.help <cmd>`; include every command that exists (`.config`, `.sessions`, `.audit`, `.undo`, `.retry`, `.models`, `.version`, `.cd`, `.repair`, `.instructions`) and delete the three drifting lists (`:2458`, `:3274`, `:1804`'s help string).

**Acceptance:** `grep -c "CommandTable"` shows one definition; `.help` lists exactly the commands the parser accepts (a test compares the two sets); `.help .sse` explains the flag and its fallback behaviour.
**Tests:** `Help.Tests.ps1` — table vs parser parity.
**Done:** acceptance + banner still readable.

### FEAT-J7 · Config file

**Priority:** S2 · **Depends on:** FEAT-J3 · **Effort:** M

**Steps:** `%LOCALAPPDATA%\GemmaLite\config.json` holding: defaults (provider, model, effort, stream, permission, temperature, top_p, max_output, timeout knobs, http budgets), per-repo overrides (`.gemma/config.json` in cwd), and CLI flags overriding both; precedence CLI > repo > user; `.config` prints the effective values *and where each came from*; 38 `$MIRA_*` defaults move into one `$script:Defaults` table with the same names as config keys.

**Acceptance:** a config value changes behaviour; a repo config overrides the user config; a CLI flag overrides both; `.config` shows provenance; an invalid value fails with the key name and the accepted range; no behaviour change with no config file.
**Tests:** `Config.Tests.ps1` — precedence, validation, unknown key warning.
**Done:** acceptance + the MIRA knobs documented in `.config` output.

### FEAT-J8 · Session ergonomics: `.retry`, `.edit`, `.last`, `.copy`

**Priority:** S3 · **Depends on:** FEAT-J2 · **Effort:** S

**Steps:** `.retry` re-sends the last user turn after dropping the failed/unsatisfying assistant turn; `.edit` re-opens the last prompt in the editor prefilled; `.last` reprints the last answer (no request); `.copy` puts the last answer (or the last code block with `.copy code`) on the clipboard via `GemmaNativeWindows` with an explicit notice.

**Acceptance:** `.retry` after a failure produces exactly one new request with the same user text; `.edit` round-trips a corrected prompt; `.last` makes no network call (assert on the mock's request counter); `.copy` writes the clipboard without approval (it is the user's own action, not the model's).
**Tests:** `Ergonomics.Tests.ps1` — turn manipulation invariants.
**Done:** acceptance + documented.

### FEAT-J9 · Plan/todo tracking

**Priority:** S3 · **Depends on:** EXEC-J4 · **Effort:** M

**Steps:** a `write_todo` tool taking a list of `{step, status}` and returning the current plan; the plan is injected into each request as a compact system note; `.plan` prints it; on turn end, unfinished items are listed in the status line; cap 20 items.

**Acceptance:** a 6-step task keeps a stable plan across 8 tool rounds (fixture run); `.plan` shows it; a completed task ends with all items `done`; the injected note stays under 1 KB.
**Tests:** `Plan.Tests.ps1` — serialisation, injection, cap.
**Done:** acceptance + prompt guidance updated.

---

## 4. What deliberately stays out

Recording these so no one re-adds them as "missing":

* **MCP / plugin system** — a large architectural commitment; not needed to reach "standard working script".
* **Multi-session parallel agents, subagents, worktrees** — powerful, but every prerequisite in this doc must land first.
* **Web UI / GUI wrapper** — out of the CLI's remit.
* **Embeddings / local indexing** — the `grep`/`glob` tools cover the need at this scale.
* **Auto-update** — the script is a file the user owns; document a manual upgrade path instead.

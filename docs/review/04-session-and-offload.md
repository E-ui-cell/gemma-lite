# 04 — Sessions, persistence, and tool-output offload (artifacts)

**Scope:** everything the CLI writes to or reads from disk on the user's behalf: `.exportsession` / `.loadsession` (`:3471-3502`), `.save` + `Save-GeminiCodeBlocks` (`:3454-3463`, `:3088-3129`), the tool-output memory (`Save-GemmaToolOutput` `:2284-2318`, `Get-GemmaToolOutput` `:2320-2350`), the media stub logic that runs *after* each turn (`Remove-GemmaConsumedImages` `:2020-2055`), and the storage roots (`$MIRA_TOOL_MEMORY_DIR` `:92`, `$HOME\.gemma\skills` `:1732`).
**Findings:** 9 (1 S0, 5 S1, 2 S2, 1 S3) · **Jobs:** 5
**Read first:** `00-INDEX.md` §2, doc `03-conversation-state.md` (the transcript these files serialise).

---

## 1. Verdict

The persistence layer is **three unrelated ad-hoc file writers with no directory, no format version, no validation, no atomicity and no cleanup**, plus one feature — tool-output offload — that **cannot fire by construction** because its threshold is larger than the truncation caps of the only two tools that call it.

Concretely, on a real machine:

* `.exportsession` writes `<name>.json` **into the current directory**, wherever that is;
* `.loadsession` **clears the live transcript before checking whether the file is valid**, so a corrupt file silently destroys the session it was supposed to replace;
* `.save` writes `gemcode_1.ps1`, `gemcode_2.py`, … into the current directory and **overwrites** yesterday's files without a word;
* `Save-GemmaToolOutput` is only reachable with a >200 000-byte output, but `run_powershell` output is hard-capped at 20 000 chars (`:82`, `:1583`) and `quick_web` at 64 000 chars (`:84`, `:1393`), so the two call sites at `:4295` and `:4302` **always** return `$null`;
* when it *is* forced to fire, the id → file map lives in `$script:ToolMemory`, so after a restart `get_tool_output` answers "Unknown tool memory id" while the files sit in `%LOCALAPPDATA%\MiraToolMemory` forever.

That is not a polish problem. It means users lose work and the model loses its own tool output.

---

## 2. What exists today

### 2.1 Paths

| What | Where | Chosen by |
|---|---|---|
| Session export | `<cwd>\<name>.json` (default `<yymmddhhmm>.json`) | `:3474-3480` |
| Code blocks (`.save`) | `<cwd>\gemcode_<n>.<ext>` | `:3122` |
| Tool memory | `%LOCALAPPDATA%\MiraToolMemory\<id>_<tool>.txt` | `:92`, `:2301` |
| Skills | `%USERPROFILE%\.gemma\skills\<name>.md` | `:1732` |
| Debug log | **does not exist** | — |

Nothing else is persisted: no history, no config, no logs, no crash dump.

### 2.2 Session format

```powershell
$sessionData = @{
    SessionName = "Mira"        # hard-coded, with the scaffolding comment "# <-- Change this to match your session name"
    Contents    = $Contents     # raw provider-shaped messages
}
$sessionData | ConvertTo-Json -Depth 10 | Set-Content -Path $fileName -Encoding UTF8
```

Load:

```powershell
$jsonContent = Get-Content -Path $fileName -Raw -Encoding UTF8
$loadedData  = $jsonContent | ConvertFrom-Json
$Contents.Clear()
foreach ($turn in $loadedData.Contents) { [void]$Contents.Add($turn) }
```

### 2.3 Offload chain

```
tool runs → output capped (20 000 / 64 000 chars) → Save-GemmaToolOutput:
     if bytes <= $MIRA_TOOL_MEMORY_MAX_BYTES (200 000) { return $null }   ← always true
     write file, register in $script:ToolMemory, prune entries older than 24 h
     return a 4 000-head + 2 000-tail summary string
main loop substitutes the summary for the tool output (:4295, :4302)
model may call get_tool_output(id, start, length) → reads the whole file, slices
```

---

## 3. Findings

### SESS-F1 · S1 · `.loadsession` destroys the live transcript before validating the file · `verified`

`:3493-3496` — `$Contents.Clear()` runs **before** `foreach ($turn in $loadedData.Contents)`. If:

* the JSON is valid but has no `Contents` key (e.g. a file produced by a different tool, or a session saved by an older/newer build),
* `Contents` is `null` / empty,
* `ConvertFrom-Json` returns an object whose `Contents` is a single object rather than an array (PS 5.1 collapses 1-element arrays),

then the loop iterates zero times and the user is left with **an empty session and a green "Session loaded" message** (`:3497`). The previous transcript is gone with no way to recover it (there is no autosave — see SESS-F3).

Two secondary defects in the same code:

* **No `-ErrorAction Stop`** on `Get-Content`/`ConvertFrom-Json`, so a malformed file produces a non-terminating error and the same empty-session outcome.
* **No repair after load.** `Repair-GemmaMessages` is only called at the end of a turn (`:4484`), so a session whose tool pairs were cut by an editing session loads malformed and the *first* request fails with a 400 (HIST/`NET-F3` hint territory).

**Standard approach:** parse into a temp variable, validate (`format`, `contents is array`, `Assert-GemmaHistory`), repair if needed, and only then swap: `$Contents = $newContents`. Never mutate before validation.

### SESS-F2 · S1 · Images are stubbed out of the *live* history, so export is not faithful and a resume loses them · `verified`

`Remove-GemmaConsumedImages` runs after every turn (`:4487`) and **rewrites `$Contents` in place**, replacing every `inline_data` part with `[Image: … not re-sent inline …]` text (`:2035-2041`).

That contradicts the design comment immediately above the media code: *"`$Contents` (and `.exportsession`) keep full fidelity; only the request payload is trimmed"* (`:1921-1925`). It also means:

* `.exportsession` stores stubs, not images — a session cannot be replayed, audited, or resumed with its screenshots;
* if a turn is interrupted after the stub pass but before the answer is stored, the image is gone even though the model never finished reasoning about it;
* there is no way for the user to recover an attached image short of re-taking a screenshot.

**Standard approach:** keep the *request* projection (`ConvertTo-GemmaRequestContents`) as the only place that stubs, and store images in the session with a content hash + a bounded on-disk blob store (e.g. `%LOCALAPPDATA%\GemmaLite\media\<sha256>.png`, pruned). Or, minimally: make the behaviour match the comment — stop mutating `$Contents`, and only stub the request payload.

### SESS-F3 · S1 · Nothing is autosaved; a crash or a closed window loses the whole session · `verified`

There is no autosave, no crash recovery, no `--resume`, no "last session" pointer. The transcript lives only in `$Contents` (`:2443`). The two realistic failure modes — a PowerShell crash on a 600 s stream (the bug you reported) and a user closing the window during a long tool run — both discard everything, including tool outputs already paid for.

**Standard approach:** write a rolling snapshot to `%LOCALAPPDATA%\GemmaLite\sessions\last.json` (atomic replace) on: every user turn, every assistant turn, every 30 s during a long tool round. On start, if `last.json` exists and is newer than the process and unreadable/non-current, offer `[resume last session? y/N]` or `--resume`.

### SESS-F4 · S1 · User-facing artifacts are written into the current directory with fixed names · `verified`

* `.exportsession` (`:3474`): filename relative to cwd; a user who runs from `C:\Windows\System32` (common with `Right-click → Run as administrator`) either fails or scatters files.
* `.save` → `Save-GeminiCodeBlocks` (`:3122`): `gemcode_1.ps1`, `gemcode_2.py`, … **fixed names, silently overwritten** on every call. Yesterday's `gemcode_1.ps1` is today's unrelated script.
* `.text`/`.file` also expect relative paths (see `05-tools-and-execution.md`).

`Set-Content -Value $code -Encoding UTF8` on PS 5.1 also writes a **BOM** into `.ps1`/`.py`/`.sh` files, which breaks `#!/usr/bin/env` scripts and some Python tooling.

**Standard approach:** one artifact root (`%LOCALAPPDATA%\GemmaLite\artifacts\<session-id>\`), collision-free names (`<stem>_<counter>_<hhmmss>.<ext>`), a printed absolute path, UTF-8 **without** BOM for text artifacts, and an explicit `--out <dir>` override.

### SESS-F5 · S0 · Tool-output offload is unreachable by construction · `verified`

```powershell
# :81-84
$MIRA_MAX_POWERSHELL_OUTPUT_CHARS = 20000
$MIRA_MAX_COMMAND_OUTPUT_CHARS    = 80000
$MIRA_MAX_SEARCH_OUTPUT_CHARS     = 64000
# :91
$MIRA_TOOL_MEMORY_MAX_BYTES       = 200000
```

`run_powershell` truncates to 20 000 chars (`:1583`) → `Save-GemmaToolOutput` sees ≤ 20 000 bytes → `if ($bytes -le 200000) { return $null }` (`:2290`). `quick_web` truncates to 64 000 chars (`:1393`) → same. The branches at `:4294-4296` and `:4301-4303` are dead code, and the tool `get_tool_output` (`:3770-3775`) advertises a capability that can never produce an id.

**Consequence beyond dead code:** the model is told (schema description, `:3726-3775`) that large outputs are offloaded and retrievable, while in reality it receives a 20 000-char *head* with `[PowerShell output truncated]` and **no way to get the rest** — the exact case where a coding agent needs `Select-String` context from a big build log.

**Standard approach:** make the caps consistent and make truncation *lossless by default*: cap what goes inline (e.g. 20 000 chars), offload the full output **above the inline cap**, and return a summary pointing at the file. Threshold must be `< inline cap`, not 10× above it.

### SESS-F6 · S1 · The tool-memory registry is process-local, so ids die on restart and files leak · `verified`

`$script:ToolMemory = @{}` (`:2282`) and `$script:ToolMemoryCounter = 0` (`:2283`). Files are written with the full output (`:2301`) but the id → file mapping exists only in memory. On restart:

* `get_tool_output` returns `Unknown tool memory id 'tm_3_…'` (`:2325`) even though `%LOCALAPPDATA%\MiraToolMemory\tm_3_…_run_powershell.txt` is on disk;
* the 24-hour prune (`:2305-2311`) iterates `$script:ToolMemory.Keys`, so it can only delete files it already knows about in *this* process → every previous run's files accumulate **forever**;
* the counter restarts at 0, so ids are not unique across runs (`tm_1_…` reappears every session, distinguished only by a timestamp suffix).

**Standard approach:** the id is the filename; resolving an id = looking up the directory (with a strict regex `^tm_\d+_[0-9a-z]+$` to prevent path traversal); prune by file mtime on startup; store a small index file only as an optimisation.

### SESS-F7 · S2 · Offload is wired to two of nine tools, none of them the ones that need it · `verified`

`Save-GemmaToolOutput` is called only for `run_powershell` (`:4295`) and `quick_web` (`:4302`). Not wired:

| Tool | Typical size | Offloaded? |
|---|---|---|
| `web_search` (`:2249`) | 10-60 KB of page text | no — capped at 64 KB silently (`:2270`) |
| `get_skill` (`:1739-1749`) | 32 KB cap | no |
| `edit_file` (`:3128-3190`) | returns one line | no (fine) |
| `screenshot` (`:3698`) | base64 PNG, MBs | no — goes inline as an image part |
| `get_tool_output` (`:2320`) | 16 KB chunk | no (by design) |

So the surface that *does* produce megabytes (screenshots, web pages, skills) is exactly the surface with no offload and no cap reporting.

### SESS-F8 · S2 · `get_tool_output` is an offset-guessing API over a whole-file read · `verified`

`:2320-2350`: `ReadAllText($entry.file)` reads the **entire** file for every call, then `Substring($Start, $Length)` with `$Length` default 16 000 and no line/grep capability. A 20 MB build log is fully re-read per chunk, and the model has no way to know how many chunks exist except `total_chars` in the response. There is no `grep`, no `head/tail`, no line numbers — so a model asked "find the error in the build log" must page through 1 000 chunks.

**Standard approach:** stream with `FileStream` + `StreamReader` and skip to the offset; add `-Pattern` (regex) and `-Context` lines, `-Tail N`, and return `next_start` plus a hint of how many matches exist.

### SESS-F9 · S3 · No atomic writes, no size guard, no encoding discipline · `verified`

* `Set-Content` truncates the target before writing → an interrupted save leaves a zero/partial file (`:3480`, `:3126`).
* `ConvertTo-Json -Depth 10` (`:3480`) silently truncates deeper structures to `"…"` — a tool call with nested args, or an image part with nested `inline_data`, can be **corrupted** in a way that only shows up on load (`ConvertFrom-Json` happily parses the placeholder as a string).
* On PS 5.1 `Set-Content -Encoding UTF8` writes a BOM; `Get-Content -Encoding UTF8` tolerates it, so sessions round-trip, but `.save`'d scripts do not.
* No size guard: exporting a session with a 6 MB image produces a ~8 MB JSON in your repo working tree, with no warning.

**Standard approach:** `Write-GemmaFileAtomic` (write `<file>.tmp` in the same directory, `[IO.File]::Replace`, fallback `Move-Item -Force`), `ConvertTo-Json -Depth 64`, UTF-8 **no BOM** via `[IO.File]::WriteAllText($p,$s,[Text.UTF8Encoding]::new($false))`, and a warning above 5 MB with `--force`.

---

## 4. Target design

### 4.1 One root, one layout

```
%LOCALAPPDATA%\GemmaLite\
  config.json            (user settings; see FEAT-J7)
  history.txt            (EDIT-J3 / PSReadLine)
  debug.log              (NET-J4)
  sessions\
    last.json            (autosave, atomic)
    <yyyymmdd-hhmmss>-<slug>.json
  artifacts\<session-id>\   (.save output, exported diffs)
  media\<sha256>.png        (opt-in, if SESS-J2 keeps images)
  tool-output\tm_<n>_<ts>_<tool>.txt
```

Override with `$env:GEMMALITE_HOME`; print the resolved root once at startup when `-Verbose`.

### 4.2 Session format v2

```json
{
  "format": "gemma-lite/session",
  "version": 2,
  "created": "2026-12-26T10:00:00Z",
  "updated": "2026-12-26T10:41:12Z",
  "meta": { "provider": "gemini", "model": "…", "effort": "high",
            "streaming": true, "permission": "ask", "cwd": "C:\\work\\repo",
            "turns": 12, "tokens": { "prompt": 41000, "completion": 3200 } },
  "turns": [ { "role": "user", "parts": [ … ] }, … ]
}
```

Loader contract:

1. Read → parse → **validate** (`format`, `version ≤ 2`, `turns` is an array, every turn passes the `Assert-GemmaHistory` rules).
2. `version 1` (today's `{SessionName, Contents}`) is migrated in memory, never rewritten silently.
3. Repair (never drop silently) with a printed report.
4. Swap `$Contents` only on success; on failure print a one-line reason and *keep the current session*.
5. Restore `meta` (provider/model/effort/streaming/permission) — or, if the file's provider differs from the active one, warn and keep the active config.

### 4.3 Offload contract

```powershell
$inlineCap   = 20000      # chars that go into the transcript
$offloadMin  = 20000      # >= inlineCap triggers offload (never larger)
Save-GemmaToolOutput -Name -Output -InlineCap $inlineCap
  → if Output.Length <= $inlineCap  → return $null (inline as-is)
  → else write full output, return:
      "[run_powershell: 184 233 chars. Full output: tm_7_… (use get_tool_output tm_7_… or .tool tm_7_…)]`n"
      + first 4 000 chars + "\n…\n" + last 2 000 chars
```

Wired for **every** tool that can exceed the cap, including `web_search`, `get_skill`, `get_tool_output` itself (nested reads are capped), and `screenshot` (which additionally records `bytes`/`sha256` in the transcript rather than raw base64 — see SESS-J5).

---

## 5. Jobs

### SESS-J1 · Artifact root + atomic writer + `.save` fix

**Priority:** S1 · **Depends on:** ENG-J1 · **Effort:** S

**Files:** `:92`, `:3088-3129`, `:3454-3463`, `:3471-3502`.

**Steps**

1. Add `Get-GemmaHome` (respects `$env:GEMMALITE_HOME`, creates `sessions/`, `artifacts/`, `tool-output/`, `media/` on first use).
2. Add `Write-GemmaFileAtomic -Path -Text` (§SESS-F9) and use it for every JSON/text write in this block.
3. `.save`: write to `artifacts\<session-id>\<stem>_<n>_<hhmmss>.<ext>`, refuse to overwrite without `--force`, print the absolute path, UTF-8 no BOM, and never derive a directory from the fence language.
4. `.save` must read the last assistant **text part**, not `parts[0]` (`:3458` currently assumes `parts[0].text`; after a tool turn that is a `functionResponse` and `.save` silently does nothing).

**Acceptance:** `.save` twice with the same response → two files, both kept, absolute paths printed; on a turn whose last assistant message has a tool call before the text, `.save` still finds the code block; a `.ps1` artifact has no BOM (check first three bytes); `.exportsession` in `C:\Windows\System32` (non-writable) fails with a clear message and does not leave a `.tmp`.
**Tests:** `Artifacts.Tests.ps1` (atomic replace under simulated failure, BOM check, collision naming).
**Done:** acceptance + no `Set-Content` in the persistence paths.

### SESS-J2 · Make offload real (thresholds, coverage, registry)

**Priority:** S0 · **Depends on:** SESS-J1 · **Effort:** M

*Design cross-reference: the intake-cap → elide → offload tiering that this job implements is specified with the four-agent evidence in `09-agent-architecture-comparison.md` (`AGE-J4`, invariants P4–P7).*

**Files:** `:81-92`, `:1583`, `:1393`, `:2270`, `:2284-2350`, `:4294-4304`, tool schema `:3726-3775`.

**Steps**

1. Replace the constants with one coherent set (§4.3): `$MIRA_TOOL_INLINE_CAP = 20000`, `$MIRA_TOOL_OFFLOAD_MIN = 20000`; assert `OffloadMin -le InlineCap` at startup (fail fast if a user override breaks it).
2. Change `Save-GemmaToolOutput` to trigger at `-gt $MIRA_TOOL_INLINE_CAP`, and call it from a single place in the tool dispatcher — not per tool — so every tool is covered.
3. Stop pre-truncating tool output before offload: the tool returns the full string; the dispatcher decides inline vs offload.
4. Resolve ids by filename under `$MIRA_TOOL_MEMORY_DIR` with a strict regex; prune by file mtime on startup, not from an in-memory dict.
5. `get_tool_output`: `StreamReader` seek, add `-Pattern`, `-Context`, `-Tail`, return `next_start` and `total_chars`; cap a single response at 16 000 chars.
6. Update the tool schema description to match the real behaviour.

**Acceptance**

1. A `run_powershell` producing 250 000 chars → transcript contains a summary + `tm_…` id; the file on disk contains all 250 000 chars; `get_tool_output` returns the exact tail.
2. Restart the CLI, then `get_tool_output <id>` → works.
3. `-Pattern 'error' -Context 2` on a 5 000-line log returns the matches and their neighbours only.
4. Delete `%LOCALAPPDATA%\GemmaLite\tool-output` → `get_tool_output` reports "expired" not "unknown".
5. Startup prune deletes files older than 24 h from a *previous* run.
6. `grep` shows exactly one `Save-GemmaToolOutput` call site.

**Tests:** `Offload.Tests.ps1` — threshold table, id regex (rejects `..\..\x`), seek correctness at offsets, prune by mtime.
**Don't:** keep `$MIRA_TOOL_MEMORY_MAX_BYTES`/`$MIRA_MAX_*_OUTPUT_CHARS` as two competing knobs; keep one cap and one offload threshold.
**Done:** acceptance 1–6 + `get_tool_output` documented in `.help`.

### SESS-J3 · Session v2: validate-before-swap, atomic, versioned, repaired

**Priority:** S1 · **Depends on:** HIST-J1, SESS-J1 · **Effort:** M

**Files:** `:3471-3502`.

**Steps**

1. Implement `Save-GemmaSession -Path -Meta -Turns` writing format v2 (§4.2) via `Write-GemmaFileAtomic`.
2. Implement `Import-GemmaSession -Path` returning `@{ Ok; Turns; Meta; Report }`: parse, migrate v1, validate, repair, **never** mutate `$Contents`.
3. `.loadsession` / `--resume` print one line: `[session v2: 42 turns, gemini/… , 2026-12-26 10:41; repaired 0]` and swap only on `Ok`.
4. Restore `meta` with the mismatch rule (§4.2 step 5).
5. `.exportsession` defaults to `sessions\<timestamp>-<slug>.json` inside the artifact root; `--out` overrides.

**Acceptance:** a truncated file, a `{}` file, a `{"Contents": null}` file, and a file with 1 turn each produce a clear message and **leave the current session intact** (assert `$Contents.Count` unchanged); a v1 file loads and reports the migration; a session saved mid-tool-round loads with a clean `Assert-GemmaHistory`; exported JSON contains `format`/`version`/`meta`.
**Tests:** `Session.Tests.ps1` — 6 malformed fixtures × (message, no-mutation), v1 migration, meta restore.
**Don't:** call `$Contents.Clear()` anywhere before validation succeeds.
**Done:** acceptance + no green "Session loaded" on a failed load.

### SESS-J4 · Autosave, `.sessions`, `--resume`

**Priority:** S2 · **Depends on:** SESS-J3 · **Effort:** M

**Steps**

1. Autosave `sessions\last.json` (atomic) on each completed turn and every 30 s during a tool round; keep the previous file as `last.prev.json`.
2. On start: if `last.json` exists, print `[previous session available — .loadsession last | --resume]` (one line, no prompt in `-p` mode).
3. `--resume` / `.loadsession last` loads it; `--resume <name>` loads a named one.
4. `.sessions` lists files with mtime, turns, model and tokens.

**Acceptance:** kill the process mid-tool-round (`Stop-Process -Force`), restart, `--resume` → transcript restored up to the last completed step with a clean assertion; `.sessions` shows both sessions with the right metadata; autosave never writes a file larger than 50 MB without `--force`.
**Tests:** `Autosave.Tests.ps1` — snapshot round-trip, interval behaviour (fake clock), prev-file rotation.
**Done:** acceptance + no autosave writes in `-p` mode unless `--save`.

### SESS-J5 · Media fidelity policy

**Priority:** S2 · **Depends on:** SESS-J2, HIST-J1 · **Effort:** M

**Steps**

1. Decide and document one policy. Recommended: `$Contents` keeps images as `@{Kind='image'; Sha256; Mime; Bytes}` referencing `media\<sha256>.png`; the request projection inlines only the newest N; old turns get stubs **in the projection only**.
2. Delete the in-place mutation in `Remove-GemmaConsumedImages`; keep the function as `Get-GemmaRequestMediaStubs` operating on a copy.
3. Prune `media\` on startup (unreferenced files older than 7 days).
4. `.exportsession` embeds base64 only with `--with-media` (and warns about size).

**Acceptance:** a screenshot turn followed by 3 more turns → `$Contents` still has the image reference; the request payload no longer contains the base64 (assert on the captured body); `.exportsession` without `--with-media` is small and loads; with it, round-trips byte-identical (sha256 compare).
**Tests:** `Media.Tests.ps1` — projection vs history separation, sha256 round-trip, prune.
**Done:** acceptance + the comment at `:1921-1925` is true.

---

## 6. Block regression checklist

1. `.exportsession` → `.loadsession` round-trip in a non-writable cwd (clear error, no `.tmp`).
2. Corrupt/empty/1-turn session files (never destroy the live session).
3. Autosave + `--resume` after `Stop-Process -Force`.
4. `.save` twice; `.save` on a tool-heavy turn; extension mapping for ps1/py/js/sh/bat/json/unknown.
5. 250 000-char tool output → offloaded → `get_tool_output` after restart, with `-Pattern`/`-Tail`.
6. Screenshot turn → request has no base64 for older turns; session still references the image.
7. Startup prune removes day-old tool-output and media files only.
8. UTF-8 no BOM for every artifact; valid JSON for every session.

## 7. Out of scope

* Cloud sync / sharing of sessions.
* Binary-safe diff artifacts (`edit_file` diffs) — see `05-tools-and-execution.md`.
* Encrypting artifacts (explicitly excluded from this program).

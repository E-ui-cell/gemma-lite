# 01 — Prompt editor, input handling and REPL ergonomics

**Scope:** everything between "the user presses a key" and "a message enters `$Contents`": `Read-GemLineConsole` (`:2567-2996`), `Read-GemLineFallback` (`:2978-2996`), the history store (`:2446-2449`, `:3326-3340`), Tab completion (`:2544-2566`, `:2841-2935`), the dead PSReadLine block (`:2998-3086`), and the `>` prompt itself.
**Findings:** 10 (1 S0, 3 S1, 5 S2, 1 S3) · **Jobs:** 4
**Read first:** `00-INDEX.md` §2 (conventions), `ISSUE-stability-review.md` §1.

---

## 1. Verdict

The editor is the most over-engineered and least reliable part of the script. 430 lines of hand-rolled console rendering replace a component that ships with PowerShell (PSReadLine), and the hand-rolled version breaks in three ordinary situations: **the window is resized, the prompt is near the bottom of the screen, or the input contains wide characters**. It also silently re-implements a *second* input path (`Read-Host`) with different semantics, and there is no way to test any of it because the key source is `[Console]::ReadKey` directly.

The correct move is not "fix the editor". It is **delete it and call PSReadLine**, keeping a thin fallback for non-console hosts. The non-negotiable part of that job is the pad: PSReadLine gives you Ctrl+A/E/L/R/D, persistent history, correct wide-char handling, resize handling and bracket-paste for free.

---

## 2. What exists today (inventory)

| Capability | Status | Evidence |
|---|---|---|
| Cursor movement ←/→, Home/End (per line) | works | `:2758-2779` |
| Ctrl+Home / Ctrl+End (buffer extremes) | works | `:2689-2691` |
| Word movement Ctrl+←/Ctrl+→ | works | `:2679-2684`, `Move-GemmaWordLeft/Right` `:2532-2542` |
| Ctrl+Backspace / Ctrl+Delete delete word | works | `:2667-2678` |
| Ctrl+K / Ctrl+U kill to end / start of line | works | `:2692-2704` |
| Ctrl+J, Shift+Enter → insert newline | works | `:2659-2666`, `:2731-2743` |
| Multi-line paste preserved | works | `:2935-2970` |
| Ctrl+C → clear buffer (not abort) | works as designed | `:2705-2727` |
| History ↑/↓ with draft restore | works, **in-memory only** | `:2780-2840`, store at `:2446` |
| Tab completion: `!cmd`, `.commands`, `.model`, `.skill`, `.grounding/.auth/.effort/.verbose/.sse`, `.file/.text/.exportsession/.loadsession` | works, **only at end of buffer** | `:2843-2940` |
| Ctrl+A / Ctrl+E / Ctrl+L / Ctrl+R / Ctrl+D (EOF) / Ctrl+Y | **absent** | no handlers (grep: no `ConsoleKey]::A/E/L/R/D/Y`; Home/End and Ctrl+Home/End exist, which is not the same thing) |
| Wide-char / emoji correctness | **absent** | `String.Length` used for width everywhere (`:2578`, `:2610`, `:2634`) |
| Resize handling | **absent** | `$row` captured once (`:2572`) |
| History persistence across runs | **absent** | `$script:MiraInputHistory` is a plain in-memory `List[string]` (`:2446`) |
| Second input implementation | `Read-Host` fallback | `:2978-2996` |
| PSReadLine | deliberately disabled, 90 lines of handlers dead | `:2456`, `:2998-3086` |
| Dead helper | `ShowChoices` never called, writes `$script:dummy` | `:2647-2651` |

---

## 3. Findings

### EDIT-F1 · S1 · The prompt breaks when the input scrolls or the window is resized · `verified`

`$row = [Console]::CursorTop` is captured when `Read-GemLineConsole` starts (`:2572`) and every redraw positions the cursor at the absolute row `$row + $i` (`:2599-2629`). `$row` is refreshed in exactly one situation — right after a completion candidate list is printed (`:2878`, `:2882`, `:2899`, `:2927`) — and **never** when the terminal scrolls or the window is resized.

Two ordinary situations invalidate it:

1. **Input taller than the remaining screen rows.** When the renderer writes past the last console row, the terminal scrolls, so the content that was on row `$row` is now one row up — but `$row` is unchanged. From the next keystroke on, `Redraw` blanks and redraws the wrong rows; the prompt visibly duplicates and the cursor lands in the wrong place.
2. **Window resize mid-edit.** `$usable` is recomputed from `[Console]::WindowWidth` on every redraw (`:2574`), but `$row`, `$renderedRows` and the already-drawn content were computed with the old width, and the terminal re-wrapped everything. The clear step (`:2597-2601`) then wipes the wrong rectangles.

The guard `if ($targetRow -ge [Console]::BufferHeight) { break }` (`:2598`) does not help — it silently stops clearing, so stale text stays on screen.

**Verify:** open a console, `cd` so the prompt is on the last visible row, paste an 8-line block, press ↑ twice. Expected: clean redraw. Actual: duplicated prompt lines and a misplaced cursor.

**Standard approach:** PSReadLine; it handles scroll and resize with a single relative-position model.

### EDIT-F2 · S1 · Width is measured in UTF-16 code units, not display cells · `verified`

Every layout decision uses `([string]$lines[$i]).Length` (`:2578`, `:2603`, `:2610`, `:2634`). That is wrong in three ways:

* **Wide characters** — a CJK character is 1 UTF-16 unit but occupies 2 cells. A prompt of 40 Cyrillic characters, or of 20 Chinese characters, wraps differently than the renderer thinks; the clear step leaves half-drawn rows.
* **Emoji / surrogate pairs** — 2 UTF-16 units, 2 cells. Coincidentally right, but the cursor can now land *inside* a surrogate pair: pressing ← over an emoji moves by one unit, `Substring` splits the pair, and the console renders ``.
* **Tabs** — a pasted `\t` is preserved as one unit but advances to the next 8-cell tab stop. Everything after it on that line is misplaced.

**Verify:** type `тест тест тест` (Cyrillic is 1 unit / 1 cell — this passes), then `测试测试测试` (fails), then an emoji followed by ← (fails).

**Standard approach:** a `Get-DisplayWidth` helper that maps East-Asian Wide/Fullwidth to 2, combining marks and ZWJ/VS16 sequences to 0, and expands tabs; use it in *all* layout math. PSReadLine already has this.

### EDIT-F3 · S1 · Tab completion only works with the cursor at the end, and replaces the whole buffer · `verified`

`:2842` — `if ($c -ne $b.Length) { continue }`. So `.skill fi|` completes, but `.skill fi| xyz` does nothing (silently — no beep, no message; the user thinks Tab is broken).

Worse, on a unique match the handler rewrites the buffer from scratch:

```powershell
$old=$b; $b='.skill '+$m[0]; $c=$b.Length; Redraw $old $b $c     # :2891
$old=$b; $b=$head+$path;        $c=$b.Length; Redraw $old $b $c   # :2924
$old=$b; $b='.model '+$m[0];    $c=$b.Length; Redraw $old $b $c   # :2877
```

Any text the user typed after the cursor position is destroyed, and the cursor jumps to the end of the buffer. For `.file` completion the path is rebuilt by string surgery on the *typed* token (`:2905-2919`) rather than by replacing the completed token, so a quoted path with a trailing prompt fragment is also lost.

**Standard approach:** replace only the token under the cursor (`$b.Substring(0,$tokenStart) + $completion + $b.Substring($tokenEnd)`), keep the cursor after the completion.

### EDIT-F4 · S1 · No Ctrl+A / Ctrl+E / Ctrl+L / Ctrl+R / Ctrl+D · `verified`

| Key | Expected (any readline) | Today |
|---|---|---|
| Ctrl+A / Ctrl+E | jump to start / end of line | nothing |
| Ctrl+L | clear screen, keep buffer | nothing |
| Ctrl+R | reverse-incremental history search | nothing |
| Ctrl+D | EOF → exit the REPL | nothing (only `.q` exits) |
| Ctrl+Y | yank last kill | nothing |

`Home`/`End` cover part of the first row, but only via `ConsoleKey` — many terminal emulators and remote sessions (SSH into Windows, Windows Terminal with certain keymaps) do not deliver `Home`/`End` as `ConsoleKey::Home/End`. Ctrl+R is the notable loss: with a 500-entry history and no search, recalling an earlier prompt means pressing ↑ dozens of times.

**Standard approach:** PSReadLine provides all of these plus `F7` history menu and `Ctrl+Space` menu-complete.

### EDIT-F5 · S2 · History is memory-only, un-deduped, and records command noise · `verified`

* Store: `$script:MiraInputHistory = [System.Collections.Generic.List[string]]::new()` (`:2446`) — never written to disk, so every restart starts empty.
* Cap: 500, trimmed from the front one element at a time (`:3332-3334`).
* Recording happens **before** dot-command dispatch (`:3326-3336`), so `.sse on`, `.verbose`, `.skills` and every `!cmd` land in the same recall list as real prompts.
* No consecutive-duplicate suppression: the same prompt asked twice appears twice.
* No leading-space suppression (the usual convention that a line starting with a space is not recorded — useful for throwaway or duplicated prompts).

**Standard approach:** `%LOCALAPPDATA%\GemmaLite\history.txt`, append-on-submit, load at start, dedupe consecutive, skip entries starting with a space, cap with a rewrite when the file exceeds N lines. PSReadLine has `Set-PSReadLineOption -HistorySavePath` for free.

### EDIT-F6 · S2 · Ctrl+C at the prompt is inconsistent with Ctrl+C during a request · `verified`

At the prompt, Ctrl+C clears the buffer and keeps you in the line editor (`:2705-2722`). During a request, Ctrl+C is swallowed entirely (`ISSUE-stability-review.md` STREAM-02/EXEC-01a). Two behaviours for the same key is exactly how users learn to distrust a CLI. After `EDIT-J1` + cancellation work, Ctrl+C must mean **one** thing everywhere: "cancel the current thing, stay alive".

### EDIT-F7 · S2 · The prompt carries no state · `verified`

The prompt is the literal string `'> '` (`:2571`, `:2574`). There is no indication of: current directory (only in the window title, `:105`), provider/model, effort, permission mode (`ask`/`autopilot`), streaming on/off, or whether a request is running. The user discovers `.autopilot` is still on only when a command executes without asking.

**Standard approach:** a compact status line above the prompt, or a prompt prefix that PSReadLine can render: `[autopilot] cwd (model) > `. The information already exists as script state (`$script:ExecutionPermission`, `$script:MODEL`, `$script:Effort`, `$script:EnableStreaming`).

### EDIT-F8 · S2 · Two input implementations with different semantics · `verified`

`Read-GemLineFallback` (`:2978-2996`) picks `Read-GemLineConsole` only when `$Host.Name -eq 'ConsoleHost'` and input is not redirected; otherwise `Read-Host '> '`. The fallback has no history, no completion, no multi-line, and a *different* prompt string (`'   >'`, `:2993`). Anything that works in one path is untested in the other, and the fallback is what every non-console host (ISE, VS Code host, some CI) will use.

**Standard approach:** one entry point, one editor. If PSReadLine is unavailable, degrade explicitly and print once: `[input: basic mode — install PSReadLine for history/completion]`.

### EDIT-F9 · S3 · Dead code and dead helpers in the editor · `verified`

* `ShowChoices` (`:2647-2651`) is defined and never called; it also touches an undeclared `$script:dummy`.
* `$renderedRows` is recomputed but only used by the Ctrl+C clear path (`:2708`).
* `$old` is threaded through every `Redraw` call (`:2574`) and never read inside `Redraw` — the parameter exists only because every call site was written as `Redraw $old $b $c`.
* The entire PSReadLine handler block (`:2998-3086`) is unreachable because `$script:UsePSReadLine = $false` (`:2456`).

### EDIT-F10 · S3 · The editor cannot be tested · `verified`

The key source is hard-coded: `$k = [Console]::ReadKey($true)` (`:2653`). There is no seam, so no test can drive a key sequence. Every finding above had to be found by reading, and every fix will have to be verified by hand.

**Standard approach:** `Read-GemmaLine -KeyReader { [Console]::ReadKey($true) } -Width { [Console]::WindowWidth }` — production passes the console, tests pass a scriptblock over a fixture array. (This is only worth doing if you keep the custom editor; with PSReadLine the seam is theirs.)

---

## 4. Target design

### 4.1 Recommended: PSReadLine

```powershell
function Read-GemmaLine {
    param([string]$Prompt = '> ')

    if (-not $script:PsReadLineAvailable) {
        return Read-Host $Prompt            # explicit, announced degradation (once)
    }
    $buffer = ''
    try {
        [Microsoft.PowerShell.PSConsoleReadLine]::ReadLine($Host, $Prompt, [ref]$buffer)
    } catch {
        # Ctrl+C at the prompt throws; treat as "clear line", not as exit.
        Write-Host ''
        return ''
    }
    return $buffer
}
```

Setup (once, at startup):

```powershell
$script:PsReadLineAvailable = $null -ne (Get-Module -ListAvailable Microsoft.PowerShell.PSReadLine2)
if ($script:PsReadLineAvailable) {
    Import-Module PSReadLine -ErrorAction SilentlyContinue
    Set-PSReadLineOption -HistorySavePath (Join-Path $env:LOCALAPPDATA 'GemmaLite\history.txt') `
                         -HistorySaveStyle SaveIncrementally -MaximumHistoryCount 2000
    Set-PSReadLineOption -PredictionSource None           # 5.1 has no predictions; harmless on 7
    Set-PSReadLineOption -BellStyle None
    Set-PSReadLineKeyHandler -Key Tab  -Function Complete
    Set-PSReadLineKeyHandler -Key UpArrow   -Function HistorySearchBackward
    Set-PSReadLineKeyHandler -Key DownArrow -Function HistorySearchForward
    Set-PSReadLineKeyHandler -Key 'Ctrl+Enter' -Function InsertLineAbove   # multi-line
    $script:GemmaCompletion = @{ ... }                    # see 4.2
    Set-PSReadLineKeyHandler -Key Tab -ScriptBlock $script:GemmaCompletionHandler
}
```

Notes that matter:

* `ReadLine($Host, $Prompt, [ref]$buffer)` accepts a prompt (PSReadLine 2.x) — keep the `Set-PSReadLineOption` path as fallback for 1.x, which has no prompt parameter.
* Multi-line: PSReadLine's own `Enter` submits; `Ctrl+Enter`/`Shift+Enter` inserts a newline. Document it; drop the custom `Ctrl+J` code.
* History: PSReadLine persists automatically — `EDIT-J3` becomes configuration, not code.

### 4.2 Completion provider (works with either editor)

```powershell
function Get-GemmaCompletion {
    param([string]$Line, [int]$Cursor)
    $before = $Line.Substring(0, $Cursor)
    $token  = ($before -split '\s+')[-1]
    # .commands
    if ($before -match '^\.[^\s]*$')            { return $script:GemCommands | ? { $_.StartsWith($before) } }
    # .skill / .model / .file / .text / .exportsession / .loadsession / !cmd
    if ($before -match '^\.skill\s+(\S*)$')     { return Get-GemmaSkillCompletions $Matches[1] }
    if ($before -match '^\.model\s+(\S*)$')     { return Get-GemmaModelCompletions $Matches[1] }
    if ($before -match '^(\.(?:file|text|exportsession|loadsession))\s+(\S*)$') { return Get-GemFiles $Matches[2] }
    if ($before -match '^!(\S*)$')              { return Get-GemCommands $Matches[1] }
    if ($before -match '^\.(grounding|auth|effort|verbose|sse)\s+(\S*)$') { return Get-GemOptionCompletions $Matches[1] $Matches[2] }
    return @()
}
```

This is a *pure function of the line and cursor* → unit-testable without a console (`EDIT-J1` tests).

### 4.3 If you must keep the custom editor (second choice)

Apply these in order and keep them independent:

1. Replace the absolute `$row` model with **relative redraw**: remember nothing; clear `N` lines upward from the current cursor position using `"`r"` + `SetCursorPosition(0, CursorTop - $i)`, and recompute `N` from the *current* width each time. Never cache a row number across keystrokes.
2. Introduce `Get-DisplayWidth` and replace every `.Length` in layout math (`:2578`, `:2603`, `:2610`, `:2634`, `:2645`).
3. Replace the token-rewriting completion with replace-the-token-under-cursor (`:2877`, `:2891`, `:2924`).
4. Add the missing keys (Ctrl+A/E/L/R/D/Y) — or drop the editor, because this is exactly what PSReadLine is.
5. Add the `-KeyReader`/`-Width` seam and a test that replays key fixtures.

---

## 5. Jobs

### EDIT-J1 · Rewrite the input layer on PSReadLine (fallback: patch the renderer)

**Priority:** S1 · **Depends on:** — · **Effort:** M (PSReadLine route) / L (patch route)

**Files:** `:2446-2459` (history store), `:2544-2566` (completion helpers), `:2567-2996` (editor), `:2998-3086` (delete or wire the PSReadLine block), `:3318-3340` (history recording in the main loop).

**Steps**

1. Add `Initialize-GemmaReadLine` (see §4.1): detect module, import, set history path/limits, register the completion handler and the Up/Down history-search handlers. Call it once before the main loop.
2. Implement `Get-GemmaCompletion -Line -Cursor` as a pure function (§4.2) and route the Tab handler through it. Keep the existing `Get-GemmaModelCompletions`, `Get-GemmaSkillCompletions`, `Get-GemFiles`, `$script:GemCommands` as data sources.
3. Replace `Read-GemLineFallback` with `Read-GemmaLine` (§4.1): PSReadLine → announced `Read-Host` degradation. Delete `Read-GemLineConsole` and the dead `ShowChoices`/`$script:dummy`.
4. Multi-line: PSReadLine `Ctrl+Enter`/`Shift+Enter` inserts a newline; the main loop already joins multi-line input correctly (`$lineBuffer`, `:3320-3328`) — verify and keep.
5. Ctrl+C at the prompt: catch the `ReadLine` exception, print a newline, return `''` (stay alive). Document the keys in `.help` (see `FEAT-J6`).
6. Update the startup banner's command list with the new keys.

**Acceptance**

1. Resize the window while typing a 200-char line → no artefacts, cursor stays at the caret.
2. Type 8 lines with the prompt at the bottom of the screen, press ↑/↓ through them → no duplication.
3. Paste `текст 测试 🎉` + `\t` → renders correctly, arrows move by whole characters.
4. Tab completes `.skill fi` → `.skill file-management` with the cursor at the end; Tab at mid-buffer completes the token without destroying the tail.
5. Ctrl+A/E/L/R/D all work; Ctrl+R finds a command from a previous session.
6. History survives a restart (`%LOCALAPPDATA%\GemmaLite\history.txt` exists and re-loads).
7. Non-console host (launch with `-NonInteractive` style input redirect) → announced basic mode, no hang.

**Tests:** `Input.Tests.ps1` — `Get-GemmaCompletion` table-driven cases (10 lines/cursors); `History.Tests.ps1` — dedupe, cap, skip-leading-space, file round-trip.

**Don't:** keep `[Console]::TreatControlCAsInput = $true` after the prompt returns — leave it set only *inside* the reader call (`:2569` sets it globally for the function; PSReadLine manages its own).
**Done:** acceptance 1–7 pass on 5.1 and 7, `Read-GemLineConsole` is deleted, no `[Console]::ReadKey` outside the approval dialog.

### EDIT-J2 · Prompt status line

**Priority:** S2 · **Depends on:** EDIT-J1 · **Effort:** S

**Files:** `:105` (title helper), `:2567+` (prompt), `:3426-3444` (`.sse` toggle, to refresh it).

**Steps**

1. Add `Get-GemmaPromptStatus` returning one line: `ask|autopilot · nvidia/nemotron-3.5-super-vl-120b · high · sse:on · C:\work\repo`.
2. Render it once above the prompt when it changes (compare with `$script:LastPromptStatus`), not on every keypress — PSReadLine cannot redraw arbitrary lines for you; printing a line before `ReadLine` is the safe pattern.
3. Never print it in `-p`/`-e`/`--json` mode.

**Acceptance:** toggling `.autopilot`, `.model`, `.effort`, `.sse` changes the next prompt line exactly once; `cd` updates the cwd; no output in one-shot mode.
**Tests:** `Prompt.Tests.ps1` — status string composition.
**Don't:** print the status line from inside the request loop (it would interleave with streaming output).
**Done:** acceptance passes; string is produced by a pure function with a test.

### EDIT-J3 · Persistent history (only if PSReadLine route was rejected)

**Priority:** S3 · **Depends on:** EDIT-J1 · **Effort:** S

If `EDIT-J1` used PSReadLine, this job is already done via `-HistorySavePath` — close it as "not needed" and record that in the PR.

Otherwise: implement `Save-GemmaHistory` / `Load-GemmaHistory` to `%LOCALAPPDATA%\GemmaLite\history.txt`, append-on-submit, skip entries starting with a space, dedupe consecutive, cap at 2 000 lines with rewrite, tolerate a missing/corrupt file.

**Acceptance:** history survives restart; a corrupt file does not crash; a 2 100-entry run rewrites to 2 000.
**Done:** acceptance + `History.Tests.ps1`.

### EDIT-J4 · Single input path

**Priority:** S3 · **Depends on:** EDIT-J1 · **Effort:** S

**Steps:** delete `Read-GemLineFallback`'s divergent prompt (`'   >'`, `:2993`) and its duplicated `TreatControlCAsInput` restore (`:2991`); ensure exactly one function chooses the input strategy and it prints the degradation notice once.

**Acceptance:** `grep -c "Read-Host '> '"` = 0; only one place sets `TreatControlCAsInput`.
**Done:** acceptance + no behaviour change in the console host.

---

## 6. Block regression checklist

Run after every job in this block:

1. Steady REPL: type, edit with arrows/Home/End, submit → correct text reaches the model.
2. Multi-line input (Ctrl+Enter / paste) → preserved as `\n`, one message.
3. History: ↑/↓, draft restore, restart persistence.
4. Completion for all seven families (`!`, `.`, `.model`, `.skill`, `.file`, options, `.text`).
5. Window resize + long input + scrollback.
6. Ctrl+C at prompt vs during request vs during tool (after `ISSUE-stability-review.md` J2).
7. Non-console host fallback.
8. One-shot `-p` / `-e` produce no prompt artefacts.

## 7. Out of scope

* Who owns the line editor's colours/themes (keep the current DarkGray/Cyan scheme).
* Fancy editing (syntax highlighting, multi-cursor). PSReadLine can add prediction/highlighting later; not a defect.
* Keyboard layout/IME specifics beyond the wide-char width fix.

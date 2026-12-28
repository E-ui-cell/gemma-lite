# Gemma-Lite Code Review Summary

---

## 1. Critical & High-Severity Bugs (Verified)

### A. Model Variable Mismatch (`$MODEL` vs. `$script:MODEL`)
* **Target Analysis:** Across `gemma-lite.ps1`, `$MODEL` and `$script:MODEL` are referenced interchangeably.
* **Impact:** While PowerShell script-scope variables share namespace, functions that don't explicitly declare `$MODEL` rely on dynamic scoping. Furthermore, `Invoke-GeminiModelSwitcher` explicitly assigns `$script:MODEL`, whereas Antigravity request loops and payload builders read `$MODEL`. If `$MODEL` is shadowed in any caller or nested scope, switching models via `.model` can diverge from actual API requests.
* **Fix:** Standardize on a single canonical variable (`$script:MODEL`) across all payload builders, switcher functions, and status displays.

### B. Redefinition of `Invoke-GemmaScreenshotTool` Inside the Main Loop
* **Target Analysis:** `function Invoke-GemmaScreenshotTool` is defined at line 3797, directly inside the main `while ($true)` interactive chat loop.
* **Impact:** Every single user prompt iteration re-parses and re-compiles the function AST unnecessarily, adding parse overhead and cluttering scope inspection.
* **Fix:** Move `Invoke-GemmaScreenshotTool` outside the `while ($true)` loop, placing it alongside the other tool helper functions.

### C. Session Serialization & Deserialization (`.exportsession` / `.loadsession`)
* **Target Analysis:** 
  - `.exportsession` serializes `$Contents` using `ConvertTo-Json -Depth 10`.
  - `.loadsession` deserializes with `ConvertFrom-Json`, turning turns and parts into `[PSCustomObject]` instances rather than `[hashtable]` structures.
* **Impact:** A depth of `10` is restrictive for nested tool outputs (`functionResponse.response`). Furthermore, deserializing into `PSCustomObject` causes mutations in functions like `Invoke-GemmaContextCompaction` and `ConvertTo-GemmaBoundedToolOutputs` to fail or skip type-checking (`-is [System.Collections.IDictionary]`), preventing proper context bounding and token management on loaded sessions.
* **Fix:** Increase `ConvertTo-Json` depth to `-Depth 30` (or higher) on session export, and ensure helper functions uniformly handle both `IDictionary` and `PSCustomObject`.

### D. Antigravity Stream Global State & Lack of `finally` Cleanup
* **Target Analysis:** `Invoke-GemmaAntigravityStream` initializes and mutates script-scope state variables (such as `$script:_agyReason`, `$script:_agyAnswer`, `$script:_agyCalls`, etc.).
* **Impact:** If an exception occurs mid-stream (API error, rate limit, or Ctrl+C interruption), these `$script:_agy*` variables retain stale data from the aborted stream, and thought tickers can remain active (`$script:GemmaTickerActive = $true`).
* **Fix:** Initialize and clean up all stream-related script-scope variables in a `finally` block and ensure `Show-GemmaThoughtTicker -Finalize -NewLine` is invoked on all exit/error paths.

### E. Context Compaction & History Trimming (`Invoke-GemmaContextCompaction`)
* **Target Analysis:** Functions mutating history directly target script-scope `$Contents` rather than accepting a parameter, and history trimming relies on a rough character-to-token heuristic (`chars / 4.0`) without accounting for system instruction or tool schema token overhead.
* **Impact:** Context windows can still overflow if huge tool definitions or system prompts are active, and direct scoping reduces modular testability.
* **Fix:** Pass history collections explicitly as parameters and account for system/tool overhead during budget estimation.

### F. Tool-Output Memory Gating (`get_tool_output`)
* **Target Analysis:** `get_tool_output` and `web_search` declarations are conditionally added to `$functionDeclarations` based on Antigravity token presence.
* **Impact:** If running under `nvidia` or `gemini` providers without an Antigravity token, a large tool output exceeding length bounds prompts the model to call `get_tool_output`, which is missing from function declarations.
* **Fix:** Decouple `get_tool_output` availability from Antigravity OAuth tokens so tool-memory offload works across all providers.

---

## 2. Medium-Severity Logic, State & Security Bugs (Verified)

### A. `Invoke-GemmaPowerShellTool` & `Invoke-Expression` Output Safety
* **Target Analysis:** `Out-String` output can occasionally be `null` or collection-based. Calling `.Length` or `.Substring` directly on `$output` without casting to `[string]` can throw runtime exceptions.
* **Impact:** Unexpected command output types crash the tool execution loop.
* **Fix:** Cast output to `[string]` explicitly (`[string]$output`) before checking lengths or substring formatting.

### B. `Invoke-GemmaFallbackWebSearch` (Bing Scraper) Fragility
* **Target Analysis:** Scraping Bing HTML via `Invoke-RestMethod` is susceptible to DOM layout changes, CAPTCHA bot blocks, and COM object returns on Windows PowerShell 5.1.
* **Impact:** Web search fallback fails or throws when Bing rate-limits or returns structured COM objects.
* **Fix:** Use `Invoke-WebRequest -UseBasicParsing` with explicit user-agent headers, or rely on dedicated grounded search / `quick_web`.

### C. `Invoke-GemmaEditFileTool` Path Security Checks
* **Target Analysis:** Current path validation checks `$Path.StartsWith('\')`.
* **Impact:** While workspace root confinement works, explicit use of `[System.IO.Path]::IsPathRooted($Path)` provides robust detection for absolute paths (`C:\...`, `\path`, `\\server\share`).
* **Fix:** Align path validation with tool documentation using `[System.IO.Path]::IsPathRooted`.

### D. `Read-GemLineConsole` Prompt Consistency & Fallback
* **Target Analysis:** Multi-match tab completions and command handlers inconsistently emit `"You: "` versus `"> "`.
* **Impact:** Visual prompt output shifts between commands.
* **Fix:** Standardize all interactive console prompts to use `> `.

### E. Nvidia Payload Tool-Call ID & Whitespace Handling (`ConvertTo-GemmaNvidiaPayload`)
* **Target Analysis:** Function calls lacking IDs synthesize `'call_' + $callSeq`, but mismatch with user turn responses can violate OpenAI API requirements. Additionally, whitespace-only content (`"   "`) is treated as truthy.
* **Impact:** API rejection of tool response turns.
* **Fix:** Ensure robust ID correlation and use `[string]::IsNullOrWhiteSpace` checks for content validity.

---

## 3. Recommended Action Plan

1. **Unify Model Variables:** Standardize on `$script:MODEL` everywhere.
2. **Move Tool Definition:** Extract `Invoke-GemmaScreenshotTool` out of the main chat loop.
3. **Fix Session Depth & Types:** Set `ConvertTo-Json -Depth 30` and ensure hashtable/PSCustomObject parity in compaction helpers.
4. **Harden Streams:** Wrap Antigravity SSE streaming in a `finally` block for state cleanup.
5. **Decouple Tool Memory:** Make `get_tool_output` available regardless of active provider token source.

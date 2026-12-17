# Comprehensive Research Report: SSE Streaming & Context Window Compaction in AI Coding Agents

This document provides an exhaustive technical analysis, architecture review, and **3-pass code check verification** covering Server-Sent Events (SSE) streaming across three primary providers (**NVIDIA NIM**, **Gemini API**, and **Antigravity OAuth**) as well as industry-standard streaming and context compaction strategies utilized by elite coding applications and CLI tools (**Cline**, **Claude Code**, and **Gemini/Google CLI**).

---

## Part 1: Provider Streaming Architecture & Protocols

### 1. NVIDIA NIM (OpenAI-Compatible Chat Completions API)
* **Endpoint:** `https://integrate.api.nvidia.com/v1/chat/completions`
* **Payload Flag:** `"stream": true`
* **Transport / Protocol:** HTTP POST with `Accept: text/event-stream`.
* **SSE Payload Structure & Delta Parsing:**
  - Events stream as `data: { ... }` frames, terminating with `data: [DONE]`.
  - **Text Delta:** `choices[0].delta.content` delivers incremental string tokens.
  - **Tool Call Delta:** `choices[0].delta.tool_calls` provides incremental tool ID, name, and partial JSON argument fragments in `function.arguments`.

### 2. Gemini API (Google Generative Language REST API)
* **Endpoint:** `https://generativelanguage.googleapis.com/v1beta/models/{model}:streamGenerateContent`
* **Query Requirement:** `?alt=sse&key={API_KEY}` (Mandatory for Server-Sent Events formatting).
* **Transport / Protocol:** HTTP POST with `Accept: text/event-stream`.
* **SSE Payload Structure:**
  - Frames arrive as `data: { ... }` containing standard `GenerateContentResponse` JSON objects.
  - **Text Delta:** `candidates[0].content.parts[0].text`.
  - **Grounding & Metadata:** Grounding chunks, search queries, and finish reasons arrive in terminal event frames.

### 3. Antigravity OAuth / Google GenAI Proxy
* **Endpoint:** Mirrored after Gemini API endpoints (`:streamGenerateContent?alt=sse`).
* **Protocol:** Uses standard Gemini SSE formatting backed by OAuth bearer token authentication (`Authorization: Bearer <token>`).

---

## Part 2: Industry Benchmark: How Leading Coding Apps Handle Streaming & Context

### 1. Cline (VS Code Coding Agent Extension)
* **Event-Driven Stream Consumption:** Uses an asynchronous event subscription model dispatching unified stream events (`assistant-text-delta`, `reasoning-delta`, `tool-call-delta`).
* **Tool Argument Accumulation (`mergeToolInputText`):**
  - Incremental JSON argument fragments are accumulated per `toolCallId`.
  - *Architectural Edge Cases:* Naive JSON brace/bracket heuristics can occasionally misinterpret nested string values containing `{` or `[` as structural replacements rather than deltas, requiring strict chunk validation and state tracking.
* **Dual-Path Tool Resolution:** Automatically reconciles native model function-calling streams (`tool_calls`) with XML tag parsing fallbacks (`<tool_use>`) for models without native tool support.

### 2. Claude Code (Anthropic CLI Agent)
* **Context Compaction Cascade (`autoCompact.ts` & `reactiveCompact.ts`):**
  - Proactively triggers automated compaction when session token utilization reaches high thresholds (~92% or ~150k tokens).
  - Server-side and client-side summarization condenses old conversation turns into a structured **compaction block** containing state, technical learnings, and next steps, dropping outdated message history.
* **Persistent Memory Safeguards (`CLAUDE.md`):**
  - Project memory files and adaptive system prompt injections are re-injected every turn to prevent compaction from destroying crucial formatting rules, coding standards, and architectural constraints.
* **Subagent Isolation:** Background subagents operate in isolated context windows, passing only final summaries back to the parent thread to preserve the main token budget.

### 3. Gemini CLI / Google GenAI CLI Tools
* **Streaming & Grounding Integration:** Combines `:streamGenerateContent?alt=sse` with real-time console rendering, displaying live Google Search grounding sources alongside model outputs.
* **Tool Memory Offloading:** Offloads massive tool outputs to disk while keeping concise summaries in active context to maximize efficient context window utilization.

---

## Part 3: Three-Pass Code Check Verification

### Pass 1: Syntax & Protocol Verification
* **REST Streaming Limitations in PowerShell 5.1:** `Invoke-RestMethod` and `Invoke-RestMethod` do not support real-time SSE chunk callbacks. Implementing streaming requires low-level `System.Net.HttpWebRequest` and synchronous/asynchronous `System.IO.StreamReader` line reading.
* **Provider Endpoint Compliance:** NVIDIA requires `stream: true` in the JSON body, whereas Gemini and Antigravity require `?alt=sse` in the query URI.

### Pass 2: Delta Accumulation & Tool Call Parsing Logic
* Stream parsing must maintain a persistent registry of active tool call indices (`tool_calls[i].index`) to assemble fragmented JSON argument strings safely before executing the tool approval gate.

### Pass 3: Fallback & Resilience Strategy
* **Robust Fallback:** If `text/event-stream` encounters proxy stripping, network interruptions, or HTTP 406/415 errors, architectures must automatically fall back to blocking non-streaming requests (`stream = $false`) to ensure 100% uptime.
* **Token Usage Extraction:** Because streaming payloads defer token usage statistics to the final SSE frame, parsers must capture and parse the trailing usage metadata object to drive accurate context budget thresholds.

---
*Comprehensive Architecture & Streaming Review Report.*
---

## Part 4: User Feature Request — Streaming & Thought Rendering in `gemma-lite.ps1`

### 1. User Requirement
The user explicitly demands the integration of a **streaming SSE feature** (comparable to Gemini / Google CLIs) for `gemma-lite.ps1`. Waiting for full blocking responses (`stream = $false`) creates an unresponsive user experience in terminal sessions.

### 2. Thought Summary & Message Integration Architecture
When streaming responses from reasoning-capable models (such as NVIDIA NIM reasoning models or Gemini thinking models), the model's internal thoughts and final response tokens are streamed in sequence or mixed across delta frames. 

As requested, thoughts/reasoning blocks should be clearly demarcated, rendered in **dark grey color** (`[Console]::ForegroundColor = 'DarkGray'`), and presented directly above the final answer payload.

### 3. Log Output & UI Render Example
Below is the target UI/log render specification illustrating how streaming chunks, timing metrics, model headers, token counts (`↑` prompt tokens, `↓` completion tokens), and dark-grey thought summaries are presented to the user:

```log
[Model switched to: nvidia/nemotron-3.5-super-vl-120b-a12b]
> test
┌── 1.6s                                     nvidia/nemotron-3.5-super-vl-120b-a12b  ↑ 1610  ↓ 45
[Thought summary]
The user said "test". This is likely just testing connectivity. I should respond briefly and professionally. No tools needed for this simple test message.
Test received. I'm ready to help. What do you need?
```

### 4. Implementation Guidelines for `gemma-lite.ps1`
1. **Enable Streaming SSE:** Switch API payloads to `stream = $true` for NVIDIA NIM (`/v1/chat/completions`) and Gemini (`:streamGenerateContent?alt=sse`).
2. **Low-Level SSE Parser:** Replace `Invoke-RestMethod` with `System.Net.HttpWebRequest` streaming line reader (`StreamReader.ReadLine()`).
3. **Color-Coded Stream Rendering:** 
   - Parse `delta.reasoning_content` (or equivalent thought tokens) and render them in **DarkGray**.
   - Parse `delta.content` and render them in default/cyan console text.
4. **Header / Footer Integration:** Output the status box (`┌── 1.6s ... ↑ prompt_tokens ↓ completion_tokens`) upon stream completion or initial chunk arrival.

---

## Part 5: Comprehensive Cross-Ecosystem Research: Reasoning & Thinking Tokens (`reasoning_content` vs `reasoning`)

To ensure `gemma-lite.ps1` and future iterations achieve robust compatibility across modern reasoning models (NVIDIA NIM, DeepSeek-R1, vLLM, SGLang, and Gemini thinking variants), this section compiles wide-ranging ecosystem research regarding thinking tokens, delta schema variations, and streaming segregation.

### 1. Ecosystem Standardization & Schema Variations
In OpenAI-compatible chat completion endpoints (such as NVIDIA NIM and vLLM-hosted reasoning models):
* **`reasoning_content`:** Originally introduced by DeepSeek and adopted across gateway APIs and NIM inference services to isolate chain-of-thought tokens from final answers.
* **`reasoning`:** Standardized by newer inference engine versions (e.g., vLLM standardizing on `reasoning` while retaining `reasoning_content` for backwards compatibility).
* **Implementation Requirement:** Robust client streaming parsers must check for **both** properties (`$chunk.choices[0].delta.reasoning` OR `$chunk.choices[0].delta.reasoning_content`) to prevent silent data drops.

### 2. Streaming Chunk Lifecycle for Reasoning Models
When streaming with reasoning enabled (`stream: true`):
1. **Phase 1 (Thinking / Reasoning):** The SSE stream emits chunks where `delta.content` is `null` or empty, while `delta.reasoning_content` (or `delta.reasoning`) incrementally streams thought tokens.
   - *UI Handling:* These tokens are immediately written to the console stream with **DarkGray** foreground color (`[Console]::ForegroundColor = 'DarkGray'`) to visually demarcate internal reasoning.
2. **Phase 2 (Transition / Conclusion):** Once the model finishes reasoning, reasoning deltas cease, and incoming chunks begin populating `delta.content` with the final conclusion text (rendered in standard console color).

### 3. Comparison Across Inference Providers
| Provider / Engine | Request Parameter | Streaming Property Name | Behavior on Standard Content Stream |
| :--- | :--- | :--- | :--- |
| **NVIDIA NIM** | `chat_template_kwargs: {"enable_thinking": true}` | `reasoning_content` | Segregates thought tokens; raw `<think>` tags are stripped from `content`. |
| **vLLM / SGLang** | `--enable-reasoning --reasoning-parser` | `reasoning` / `reasoning_content` | Segregates thoughts into dedicated delta property. |
| **Gemini API** | Model-specific thinking budget / flags | `.thought` or `.reasoning` | Emitted within candidate parts prior to final text. |
| **Anthropic / Claude** | `thinking: {type: "enabled", budget_tokens: ...}` | `content_block` (type: `thinking`) | Emitted as distinct blocks in SSE event streams. |

---
*End of Comprehensive SSE & Reasoning Research Report.*

---

## Part 6: Agent Self-Report — Research Methodology, Environment & Grounding Indicators

### 1. Research Methodology & Tooling
To produce this exhaustive architectural report and verify live API behaviors, this assistant utilizes a multi-layered tool suite:
* **`web_search`:** Performs targeted live queries against developer documentation, API specs (OpenAI chat completions, Gemini API `streamGenerateContent`, NVIDIA NIM reasoning endpoints, vLLM parameters), and agent architectures (Cline, Claude Code).
* **`quick_web`:** Executes fast network lookups for lightweight checks.
* **`run_powershell`:** Inspects the local Windows host environment, scans local PowerShell repositories (`gemma-lite.ps1`, `gemma-thin`, `coding-shit`, `gemma-hydro`), extracts working SSE implementations, and verifies file structures and syntax.

### 2. Environment Context
This session operates directly on the user's Windows host environment (`C:\Users\Jeroen\Documents\GitHub`), analyzing and comparing local PowerShell 5.1 AI scripts (`gemma-lite.ps1` and `coding-shit.ps1`), evaluating context window token budgets, disk offloading mechanisms, tool memory caches, and multi-provider request routing.

### 3. Grounding Verification & Visual Markers Spec
To ensure absolute transparency and verify when Google Search grounding or agentic web search is actively invoked during model queries, `gemma-lite.ps1` must implement clear visual grounding markers.

#### Grounding Indicator Implementation Pattern:
When grounding metadata is returned in the API response (e.g., `candidate.groundingMetadata`), the script should intercept it and render a distinct visual badge and source list in **DarkGray**:

```powershell
# Grounding Indicator & Source Display Pattern
$groundingMeta = $response.candidates[0].groundingMetadata
if ($null -ne $groundingMeta -and @($groundingMeta.groundingChunks).Count -gt 0) {
    $queries = @($groundingMeta.webSearchQueries) -join '; '
    [Console]::ForegroundColor = 'DarkGray'
    Write-Host "`n[🌐 Grounded via Google Search: $queries]" -ForegroundColor DarkGray
    
    foreach ($chunk in @($groundingMeta.groundingChunks)) {
        if ($null -ne $chunk.web -and $chunk.web.uri) {
            Write-Host "  - $($chunk.web.title) — $($chunk.web.uri)" -ForegroundColor DarkGray
        }
    }
    [Console]::ResetColor()
}
```

---
*End of Report — Fully Appended with Research Methodology, Self-Report, and Grounding Indicators.*

---

## Part 7: Qwen4 Integration Roadmap & Actionable Job List for `gemma-lite.ps1`

To ensure full compatibility and high efficiency when running **Qwen4** models (`qwen/qwen4-35b-a3b` or reasoning variants) within `gemma-lite.ps1`, this section establishes an actionable, prioritized **Job List / Implementation Roadmap**.

### 1. Qwen4 Streaming & Reasoning Job List
- [ ] **Task 1: Enable SSE Streaming (`stream = $true`)**
  - Replace blocking `Invoke-JsonPost` / `Invoke-RestMethod` with low-level `System.Net.HttpWebRequest` for chat completion requests.
  - Set `Accept: text/event-stream` and parse `data:` frames line-by-line via `StreamReader.ReadLine()`.
- [ ] **Task 2: Thought Token Extraction (`reasoning` / `reasoning_content`)**
  - Intercept Qwen4/NVIDIA NIM reasoning deltas (`choices[0].delta.reasoning` or `choices[0].delta.reasoning_content`).
  - Render internal thoughts dynamically in **DarkGray** (`[Console]::ForegroundColor = 'DarkGray'`) prior to emitting final answer content.
- [ ] **Task 3: Grounding Indicators**
  - Intercept search / grounding metadata in API responses and output visual badges (`[🌐 Grounded via Google Search]`) and source URIs in **DarkGray**.
- [ ] **Task 4: Context Window Compaction & Offloading**
  - Integrate proactive threshold checks against `MIRA_CONTEXT_TOKEN_BUDGET` (150k tokens) and offload oversized tool outputs (>200KB) to `MiraToolMemory` disk storage.
- [ ] **Task 5: Bulletproof Fallback**
  - Implement automatic fallback to non-streaming (`stream = $false`) if SSE connection errors or proxy stripping occur.

---
*Final Roadmap & Job List for Qwen4 Integration in `gemma-lite.ps1`.*

---

## Part 8: Surgical File Editing (`edit_file`) — Borrowed from `coding-shit`

To maximize efficiency and protect context window limits when editing files, `gemma-lite.ps1` should incorporate the **surgical edit** pattern (`edit_file`) from the `coding-shit` project (`coding-shit\lib\Tools.ps1`), rather than relying solely on full-file overwrites (`write_file`).

### 1. Why Surgical Edits Matter for Context Efficiency
- **Token Economy:** Rewriting an entire 1,000-line file for a 3-line change wastes prompt tokens and clogs the context window with redundant data.
- **Precision:** Exact-string replacement (`old_str` -> `new_str`) targets the exact lines needing modification.
- **Truncation Prevention:** Avoids hitting `max_tokens` limits during massive file writes.

### 2. Implementation Logic (`Invoke-EditFileTool`)
The surgical edit tool handles EOL normalization (`CRLF` vs `LF`), BOM preservation, and uniqueness validation:
```powershell
function Invoke-EditFileTool {
    param([string]$Path, [string]$OldStr, [string]$NewStr, [object]$ReplaceAll, [string]$WorkspaceRoot)
    $full = Join-Path $WorkspaceRoot $Path
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return "ERROR: file not found: $Path" }
    if ([string]::IsNullOrEmpty($OldStr)) { return "ERROR: old_str is required." }

    $bytes = [System.IO.File]::ReadAllBytes($full)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($hasBom -and $text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }

    # Normalize EOL to LF for matching
    $normText = $text.Replace("`r`n", "`n")
    $normOld = $OldStr.Replace("`r`n", "`n")
    $normNew = $NewStr.Replace("`r`n", "`n")

    $count = ([regex]::Matches($normText, [regex]::Escape($normOld))).Count
    if ($count -eq 0) { return "ERROR: old_str was not found. Match EXACT whitespace/indentation." }
    if ($count -gt 1 -and -not $ReplaceAll) { return "ERROR: old_str matches $count places. Add context or set replace_all=true." }

    $newText = if ($ReplaceAll) { $normText.Replace($normOld, $normNew) } else {
        $idx = $normText.IndexOf($normOld, [StringComparison]::Ordinal)
        $normText.Substring(0, $idx) + $normNew + $normText.Substring($idx + $normOld.Length)
    }

    [System.IO.File]::WriteAllText($full, $newText, [System.Text.Encoding]::UTF8)
    return "SUCCESS: surgical edit applied to $Path ($count replacement(s))."
}
```

### 3. Added to Qwen4 Implementation Job List
- [ ] **Task 6: Surgical File Editing (`edit_file`)**
  - Implement `edit_file` in `gemma-lite.ps1` for precise, exact-string code patching to conserve prompt tokens and prevent write truncation.

---

## Part 9: Global Streaming Switch & Dot Command (`.sse on` / `.sse off`)

To give users direct runtime control over streaming and manual fallback behavior in `gemma-lite.ps1`, a global dot command (`.sse on` / `.sse off`) should be implemented alongside configuration flags.

### 1. Runtime Configuration Variable & Dot Command Handler
In `gemma-lite.ps1`, define a global runtime switch:
```powershell
$script:MIRA_ENABLE_STREAMING = $true   # Master switch for SSE streaming
```

Add parsing in the interactive input loop for `.sse`:
```powershell
elseif ($trimmedInput -match '^\.sse\s+(on|off)$') {
    $arg = $Matches[1].ToLowerInvariant()
    $script:MIRA_ENABLE_STREAMING = ($arg -eq 'on')
    Write-Host "[Streaming (SSE) is now: $(if ($script:MIRA_ENABLE_STREAMING) { 'ON' } else { 'OFF (Blocking/Fallback)' })]" -ForegroundColor Green
    continue
}
elseif ($trimmedInput -eq '.sse') {
    Write-Host "[Streaming (SSE) status: $(if ($script:MIRA_ENABLE_STREAMING) { 'ON' } else { 'OFF' })]" -ForegroundColor Cyan
    continue
}
```

### 2. Manual Fallback Router Logic
When making API requests, check `$script:MIRA_ENABLE_STREAMING`:
- If `$true`: Execute the `HttpWebRequest` SSE streaming loop (`Accept: text/event-stream`, parsing `reasoning` and `content` deltas).
- If `$false`: Fall back cleanly to the synchronous blocking request (`stream = $false` via `Invoke-JsonPost` / `Invoke-RestMethod`), rendering the full response atomically with usage statistics.

### 3. Updated Qwen4 Implementation Job List
- [ ] **Task 7: Global SSE Dot Command (`.sse on` / `.sse off`) & Manual Fallback**
  - Implement runtime toggle variable `$script:MIRA_ENABLE_STREAMING` and interactive dot command handling (`.sse on` / `.sse off`) to instantly switch between live streaming and blocking non-streaming modes.

---

## Part 10: Advanced Tool Confirmation Dialog (A / W / D Modal Gate)

To provide a superior interactive terminal experience during autonomous agent turns, `gemma-lite.ps1` should implement an advanced **A / W / D permission dialog** (similar to professional agent runtimes), replacing simple `[y/N]` prompts with granular controls:

### 1. Dialog Options
- **`a` (Allow once):** Approves the currently pending tool call execution.
- **`w` (Allow all for current response):** Sets a transient flag for the duration of the current assistant turn, auto-approving any subsequent tool calls requested in the same turn without prompting again.
- **`d` (Deny):** Rejects the tool call, feeding back a DENIED status to the model.

### 2. Implementation Pattern (`Invoke-ToolApprovalModal`)
```powershell
$script:CurrentTurnAllowAll = $false

function Test-ToolApproval {
    param([string]$ToolName, [hashtable]$ToolArgs)
    
    # Auto-approve read-only inspection tools
    if (@('read_file', 'list_dir', 'search_codebase') -contains $ToolName) { return $true }
    
    # If user pressed 'w' (allow all) earlier in this turn
    if ($script:CurrentTurnAllowAll) { return $true }
    
    Write-Host ""
    Write-Host "  Agent wants to execute: $ToolName" -ForegroundColor Yellow
    foreach ($k in $ToolArgs.Keys) {
        $val = [string]$ToolArgs[$k]
        if ($val.Length -gt 250) { $val = $val.Substring(0, 250) + "..." }
        Write-Host "    $k : $val" -ForegroundColor DarkGray
    }
    
    $ans = Read-Host "    Action? [a]llow once / [w]allow all for response / [d]eny [d]"
    $choice = if ([string]::IsNullOrWhiteSpace($ans)) { 'd' } else { $ans.Trim().ToLowerInvariant() }
    
    switch ($choice) {
        'a' { return $true }
        'w' { 
            $script:CurrentTurnAllowAll = $true
            return $true 
        }
        default { return $false }
    }
}
```

### 3. Updated Qwen4 Implementation Job List
- [ ] **Task 11: Advanced A / W /D Tool Confirmation Dialog**
  - Implement granular tool approval gating (`a` = allow once, `w` = allow all for current response, `d` = deny) with transient turn-scoped auto-approval state tracking.

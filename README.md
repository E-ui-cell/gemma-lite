# Gemma-Lite

Almost beta, alpha, or theta. Version nano, pico, nano-pico, yocto.

`gemma-lite` (`gemma-lite.ps1`) is a feature-rich, single-script PowerShell AI assistant CLI. Originally built around Google Gemma (hence `gem`), it has evolved into a versatile multi-backend agent supporting NVIDIA NIM and Gemini/Antigravity APIs.

## Key Features & Capabilities
- **Multi-Model Support & Shorthand Resolver:** Connects seamlessly to NVIDIA NIM and Google Gemini backends. Features an intelligent model ID resolver that handles fuzzy substring matches and provider prefixes:
  - `.model nvidia:550` automatically resolves to `nvidia/nemotron-3-ultra-550b-a55b`.
  - `.model antigravity:3-f` switches provider and model in a single step:
```powershell
> .model antigravity:3-f

[Provider switched to: antigravity]
[Model switched to: gemini-3-flash]
```
- **Google Search Grounding:** Real-time web search integration (`.grounding on`, `.grounding off`, `.grounding status`) to ground model responses in live web data.
- **Agentic (not actually done yet) Tool Calling:** Automatically executes local Windows PowerShell commands (`run_powershell`), web searches (`web_search`), and tool-memory management.
- **Some support for models with Vision* (`.shot`/ or state llm to take screensot):** Captures desktop screenshots so models can inspect your UI and environment.
- **Interactive Dot-Commands:** Full runtime control directly in the REPL:
  - `.model [provider:model]` — switch providers and models with Tab-completion.
  - `.shot` — screenshot / desktop vision capture.
  - `.sse [on/off/status]` — toggle server-sent events streaming.
  - `.verbose [on/off]` — toggle model thought summaries.
  - `.auth [login/status/logout]` — manage Antigravity OAuth tokens.
  - `.grounding [on/off/status]` — control Google Search grounding.
  - `.effort [low/medium/high/xhigh/max]` — adjust reasoning effort.
  - Session management (`.save`, `.loadsession`, `.exportsession`, `.diff`, `.clear`).
- **PowerShell Native:** Single portable script implementation (`gemma-lite.ps1`).

> This is not vibe code.

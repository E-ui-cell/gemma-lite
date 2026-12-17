# NVIDIA NIM Models & Reasoning Quirks Guide

> Technical reference for model behaviors, reasoning control, and SSE streaming architecture in `coding-shit`.

## 1. NVIDIA NIM Free Models Catalog & Reasoning Characteristics

| Model ID | Name | Context Window | Reasoning / Thinking Behavior |
| :--- | :--- | :--- | :--- |
| `nvidia/nemotron-3-nano-omni-30b-a3b-reasoning` | Nemotron 3 Nano Omni | 262,144 | **Dedicated Reasoning:** Generates deep chain-of-thought blocks. Consumes substantial token budget; requires high `max_tokens` (≥8192) to avoid truncation. |
| `qwen/qwen4-35b-a3b` | Qwen4 35B-A3B | 1,048,576 | **Native Tags:** Emits `<think>` ... `</think>` tags in output stream. Highly reliable structured code generation. |
| `thinkingmachines/inkling-2-mini` | Inkling 2 Mini | 1,048,576 | **Agentic Planning:** Tuned for tool-calling loops and multi-step reasoning. |
| `thinkingmachines/inkling-2-small` | Inkling 2 Small | 1,048,576 | **Agentic Planning:** Larger variant tuned for complex reasoning and synthesis. |
| `stepfun-ai/step-5-preview` | Step 5 Preview | 1,048,576 | **Preview Reasoning:** Engages in extensive step-by-step internal evaluation before finalizing responses. |
| `moonshotai/kimi-k3.1-pro` | Kimi K3.1 Pro | 1,048,576 | **Large Context Reasoning:** Supports massive inputs with integrated chain-of-thought summaries. |
| `nvidia/nemotron-3-ultra-550b-a55b` | Nemotron 3 Ultra 550B | 1,048,576 | **General Ultra:** High-parameter model with robust general instruction following and reasoning. |
| `nvidia/nemotron-3.5-bolt-e4b` | Nemotron 3.5 Bolt E4B | 65,536 | **Fast Instruct:** Lightweight, low latency, non-reasoning instruct model. |
| `minimaxai/minimax-m3.1-flash` | MiniMax-M3.1-Flash | 262,144 | **Flash Inference:** High-speed general assistant model. |
| `z-ai/glm-5.3-flash` | GLM-5.3-Flash | 1,048,576 | **Fast General:** Quick response model with broad language support. |

---

## 2. Reasoning Control API Parameters

NVIDIA NIM models supporting chain-of-thought or reasoning control accept specific parameters in the API request body:

- **`reasoning_effort`**: Top-level parameter controlling depth.
  - *Supported values:* `low`, `high`, `xhigh`, `max`, `none` (disables reasoning).
  - *Quirk:* Unsupported strings (like `medium` or `minimal`) will throw an HTTP 400 validation error.
- **`chat_template_kwargs`**: Granular template controls.
  - *Numeric budget:* Integer between `1` and `100` (e.g. `{"reasoning_effort": 75}`).
  - *Boolean toggle:* `{"thinking": true}` or `{"thinking": false}`.
- **Token Budget Warning:** Reasoning tokens count against `max_tokens`. If reasoning exhausts the budget, `finish_reason` returns `length` and `content` may be empty.

---

## 3. SSE Streaming Architecture (PowerShell 5.1 Compatibility)

Because PowerShell 5.1's `Invoke-WebRequest` buffers responses entirely, real-time Server-Sent Events (SSE) streaming requires raw .NET HTTP streams:

1. **Client Setup:** Use `[System.Net.HttpWebRequest]` with POST method, `Content-Type: application/json; charset=utf-8`, and `Accept: text/event-stream`.
2. **Body:** Set `"stream": true` along with `max_tokens` and `messages`.
3. **Stream Reading:** Wrap `GetResponseStream()` in a `[System.IO.StreamReader]` (UTF-8).
4. **Line Processing:** Read line-by-line in a `while` loop:
   - Filter lines starting with `data: `.
   - Stop on `data: [DONE]`.
   - Parse JSON payload, extract `choices[0].delta.content` (and handle fragmented `tool_calls`).
   - Emit via callback for typewriter console rendering.

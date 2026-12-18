# Security Incident Report: API Key Exposure via Environment Context and LLM Logging

## Summary
During a local debugging and session inspection workflow using `gemma-lite`, an active OpenAI API key stored in an environment variable (`MIRA_API`) was surfaced into the LLM chat context and captured in local session logs (`leack.json`).

## Incident Details
1. **Vector:** The AI assistant / session runner evaluated environment variables and process states during troubleshooting, echoing or referencing active token structures.
2. **Artifacts:** Local JSON session records (`leack.json` / logs) contained environmental dumps or context references pointing to the exposed key.
3. **Risk:** Any logs or session exports generated while debugging local LLM setups run the risk of capturing plaintext credentials (`sk-proj-...` or Bearer tokens) if environment inspection tools output raw values to the model context.

## Recommended Remediation
1. **Key Rotation:** Immediately revoke and regenerate any exposed API keys on provider dashboards (e.g., OpenAI, Anthropic, Gemini).
2. **Environment Hygiene:** Ensure scripts that inspect environment variables automatically redact sensitive keys (`sk-*`, `Bearer`, `token`, `secret`) before passing them to LLM context or logs.
3. **Log Sanitization:** Audit local session files (like `leack.json` or `.log` files) for hardcoded secrets or environment dumps, and remove/sanitize them.

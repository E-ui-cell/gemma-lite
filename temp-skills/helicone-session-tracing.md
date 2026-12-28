# LLM Session Tracing & Debugging Framework
Source: Helicone / LangSmith Agent Observability Standards

## 1. Trace Hierarchy
A chat session trace consists of:
1. **User Turn:** Raw input prompt.
2. **System Instruction / Context:** Active preambles and tool definitions.
3. **Model Generation (Thought / Tool Call):** Intermediate reasoning and function arguments.
4. **Tool Execution Result (`functionResponse`):** stdout/stderr or return object.

## 2. Common Failure Modes
- **Tool Argument Mismatch:** Passing invalid types or missing required parameters.
- **Context Ignoring:** Model has the correct tool output in history but hallucinates or repeats a previous error.
- **Infinite Loop:** Repeating tool calls without state change.

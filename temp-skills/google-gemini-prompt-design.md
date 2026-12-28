# Google Gemini System Instruction & Prompt Design Guide
Source: Google AI / Vertex AI Documentation Best Practices

## 1. System Instruction Structure
- Persistent preamble applied before user turns.
- Separates core behavior, persona, and constraints from dynamic inputs.
- Eliminates polite conversational filler in favor of direct, imperative directives.

## 2. Structural Prompting & Delimiters
- Use XML tags (`<instructions>`, `<constraints>`, `<context>`, `<examples>`) to demarcate sections.
- Prevents context confusion and mitigates prompt injection.

## 3. Core Best Practices
- **Be Specific & Concise:** Avoid vague instructions.
- **Task Isolation:** Focus on single objectives per prompt turn.
- **Few-Shot Tracing:** Provide concrete input-output execution examples.
- **Output Constraints:** Explicitly mandate schema/format requirements.

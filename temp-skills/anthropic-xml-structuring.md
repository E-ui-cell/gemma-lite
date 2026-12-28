# Anthropic Prompt Engineering: XML Tag Structuring & System Prompts
Source: Anthropic Documentation / GitHub Prompt Engineering Libraries

## 1. Why XML Tags?
Large Language Models parse structured XML tags (`<instructions>`, `<context>`, `<examples>`, `<constraints>`) much more reliably than markdown headers or markdown blocks. It prevents prompt injection and separates user input from system instructions.

## 2. Structure Pattern
```xml
<system_instructions>
  <role>You are a precise, no-nonsense coding assistant.</role>
  <constraints>
    - Never assume missing facts.
    - Triple-check all data before responding.
  </constraints>
</system_instructions>
<context>
  $sessionData
</context>
```

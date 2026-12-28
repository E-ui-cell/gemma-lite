# LLM Self-Correction & Reasoning Verification Framework
Source: Advanced Prompt Engineering & Guardrail Patterns

## 1. Chain-of-Thought Reflection
- Mandate intermediate reasoning steps before final generation.

## 2. Triple-Check Principle (Anti-Stupidity Guardrail)
- Force the model to explicitly verify its data, assumptions, and constraints three times before outputting.
- Mitigates low reasoning effort and unconstrained probabilistic drift.

## 3. Declarative Boundary Framing
- Explicitly state negative constraints (what the model must not assume or do) alongside positive directives.

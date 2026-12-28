# LLM Correctness & Self-Correction Evaluation
Source: DeepEval / Confident AI Framework

## 1. Self-Correction Loop
- **Step 1:** Model generates draft response or tool call.
- **Step 2:** Reflection check (model evaluates output against constraints).
- **Step 3:** Execution / Correction.

## 2. Triple-Check Principle
- Instruct the model to review its own output 3 times against constraints and context before finalizing.

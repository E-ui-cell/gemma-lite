# LLM Session Trace Analysis & Debugging Framework
Source: Agent Observability & Evaluation Standards (LangSmith, Arize Phoenix, DeepEval)

## 1. Multi-Turn Trace Graphing
- Map session histories into hierarchical nodes (User Input -> System Prompt -> Model Thought -> Tool Call -> Tool Response -> Final Answer).

## 2. Pathological Failure Detection
- **Tool Parameter Misalignment:** Incorrect keys/types passed in function calls.
- **Infinite / Premature Loops:** Repeating turns without gathering new information.
- **Context Ignoring:** Right information present in history but disregarded by the LLM.

## 3. Automated Assertions
- Programmatic correctness checks on tool arguments and response structures.

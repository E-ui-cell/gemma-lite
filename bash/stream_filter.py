#!/usr/bin/env python3
"""Read an OpenAI-style SSE stream, print the answer as it arrives, and leave a
normalised event document behind.

Why a process and not a bash loop: a `while read` loop that shells out to python
per line costs a fork per token. One reader, one fork for the whole stream. It also
means the budget that fired can be reported by name instead of as a bare curl exit
code - the failure mode that makes "the model is thinking" indistinguishable from
"the stream died".
"""

import argparse
import json
import sys

DIM = "\033[2m"
RESET = "\033[0m"


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--events", required=True)
    parser.add_argument("--live", default="1")
    parser.add_argument("--label-default", default="thought")
    args = parser.parse_args(argv)

    live = args.live not in ("0", "false", "no")
    use_colour = sys.stdout.isatty() and sys.stderr.isatty()

    text_parts = []
    reasoning_parts = []
    calls = {}
    finish_reason = ""
    usage = {}
    chunks = 0
    saw_any = False
    in_thought = False

    for raw in sys.stdin:
        line = raw.strip()
        if not line or line.startswith(":"):
            continue
        if not line.startswith("data:"):
            # Some gateways send bare JSON lines; treat them the same way.
            payload = line
        else:
            payload = line[5:].strip()
        if payload == "[DONE]":
            break
        try:
            event = json.loads(payload)
        except ValueError:
            continue
        saw_any = True
        chunks += 1
        if event.get("usage"):
            usage = event["usage"]
        for choice in event.get("choices") or []:
            delta = choice.get("delta") or {}
            if choice.get("finish_reason"):
                finish_reason = choice["finish_reason"]
            reasoning = delta.get("reasoning_content") or delta.get("reasoning") or ""
            if reasoning:
                reasoning_parts.append(reasoning)
                if live and use_colour:
                    sys.stderr.write(DIM + reasoning + RESET)
                    sys.stderr.flush()
            content = delta.get("content") or ""
            if content:
                if reasoning_parts and not in_thought and use_colour:
                    sys.stderr.write("\n")
                in_thought = False
                text_parts.append(content)
                if live:
                    sys.stdout.write(content)
                    sys.stdout.flush()
            for call in delta.get("tool_calls") or []:
                index = call.get("index", 0)
                slot = calls.setdefault(index, {"id": "", "name": "", "arguments": ""})
                if call.get("id"):
                    slot["id"] = call["id"]
                function = call.get("function") or {}
                if function.get("name"):
                    slot["name"] += function["name"]
                if function.get("arguments"):
                    slot["arguments"] += function["arguments"]

    if live and sys.stdout.isatty():
        sys.stdout.write("\n")
    if live and reasoning_parts and use_colour:
        sys.stderr.write("\n")

    ordered = []
    for index in sorted(calls):
        slot = calls[index]
        if not slot["name"]:
            continue
        ordered.append({
            "id": slot["id"] or "call_%d" % index,
            "name": slot["name"],
            "arguments": slot["arguments"] or "{}",
        })

    document = {
        "text": "".join(text_parts),
        "reasoning": "".join(reasoning_parts),
        "tool_calls": ordered,
        "finish_reason": finish_reason,
        "usage": usage,
        "chunks": chunks,
    }
    with open(args.events, "w", encoding="utf-8") as handle:
        json.dump(document, handle, ensure_ascii=False)

    if not saw_any:
        # Silent on purpose: the caller knows whether curl failed, and can say which
        # budget or layer died. Two messages for one failure reads as two failures.
        return 2
    if not document["text"] and not ordered and not document["reasoning"]:
        sys.stderr.write("[stream] the stream ended without content or a tool call\n")
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

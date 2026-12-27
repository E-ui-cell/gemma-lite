#!/usr/bin/env python3
"""Read an OpenAI-style SSE stream, print the answer as it arrives, and leave a
normalised event document behind.

Two hard-won rules live in here:

1. Everything goes to stdout, in order. Streaming the answer to stdout while
   writing the model's reasoning to stderr looks fine on a real pty and becomes
   unreadable on a console that is not one (Windows conhost, Clink, an Android
   terminal): the two streams interleave mid-line. So reasoning is buffered and
   printed once, after the answer.
2. Colour is decided by the caller, never guessed from isatty(). A Windows console
   is a tty and still does not process ANSI, so "it is a tty" is not "it speaks
   ANSI" - the escape bytes simply appear as text.
"""

import argparse
import json
import sys

DIM = "\033[2m"
RESET = "\033[0m"

OUT = sys.stdout


def emit(text):
    """Write to stdout without dying on a console that cannot represent a character.

    Windows consoles are the case: Python writes through the locale code page when
    stdout is not a console handle, and an emoji then raises UnicodeEncodeError in the
    middle of a stream. A dropped character is a cosmetic problem; a traceback is a
    dead turn.
    """
    if not text:
        return
    try:
        OUT.write(text)
        OUT.flush()
    except UnicodeEncodeError:
        encoding = OUT.encoding or "utf-8"
        OUT.write(text.encode(encoding, "replace").decode(encoding, "replace"))
        OUT.flush()


def scrub(text):
    """Make a string writable as UTF-8: surrogates cannot be encoded, ever.

    They arrive when bytes are decoded with the wrong codec - the mojibake in front of
    a traceback like "рџ" is the same bug seen from the other side.
    """
    if not isinstance(text, str):
        return text
    return text.encode("utf-8", "replace").decode("utf-8")


def as_bool(text):
    return str(text).strip().lower() in ("1", "true", "yes", "on")


def main(argv):
    parser = argparse.ArgumentParser()
    parser.add_argument("--events", required=True)
    parser.add_argument("--live", default="1")
    parser.add_argument("--colour", default="0")
    parser.add_argument("--show-reasoning", default="1")
    args = parser.parse_args(argv)

    live = as_bool(args.live)
    colour = as_bool(args.colour)
    show_reasoning = as_bool(args.show_reasoning)

    text_parts = []
    reasoning_parts = []
    calls = {}
    finish_reason = ""
    usage = {}
    chunks = 0
    saw_any = False
    printed_any = False

    # Iterate BYTES, not text. sys.stdin decodes with the system locale (cp1251 on a
    # Russian Windows), so UTF-8 SSE payloads became mojibake and lone surrogates. The
    # wire format is UTF-8; say so here instead of inheriting the machine's opinion.
    for raw in sys.stdin.buffer:
        line = raw.decode("utf-8", "replace").strip()
        if not line or line.startswith(":"):
            continue
        payload = line[5:].strip() if line.startswith("data:") else line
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
            content = delta.get("content") or ""
            if content:
                text_parts.append(content)
                if live:
                    emit(content)
                    printed_any = True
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

    reasoning_text = "".join(reasoning_parts)
    if show_reasoning and reasoning_text.strip() and live:
        if printed_any:
            emit("\n")
        block = reasoning_text.strip()
        if colour:
            emit(DIM + block + RESET + "\n")
        else:
            # No escape codes to rely on: say what this is, in words.
            emit("[thoughts] " + block + "\n")
    if printed_any and not text_parts[-1].endswith("\n"):
        emit("\n")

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
        "text": scrub("".join(text_parts)),
        "reasoning": scrub(reasoning_text),
        "tool_calls": ordered,
        "finish_reason": finish_reason,
        "usage": usage,
        "chunks": chunks,
    }
    with open(args.events, "w", encoding="utf-8") as handle:
        json.dump(document, handle, ensure_ascii=False)

    if not saw_any:
        # Silent on purpose: the caller knows whether curl failed and can name the
        # budget or layer that died. Two messages for one failure reads as two failures.
        return 2
    if not document["text"] and not ordered and not document["reasoning"]:
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

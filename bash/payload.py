#!/usr/bin/env python3
"""Session store and request payloads for gemma.sh.

Bash is a good orchestrator and a bad JSON engine, so every read or write of the
session document happens here, in one place, with atomic replacement. That also
gives the repair pass somewhere to live: malformed transcripts are the class of
bug that only shows up on the tenth turn, in production, as a 400 from the provider.

Canonical message shape is the OpenAI chat shape (role/content/tool_calls/tool),
because that is what the daily-driver provider speaks. A provider that wants a
different shape gets a converter here, not a second copy of the loop in bash.
"""

import argparse
import json
import os
import sys

VERSION = 1


def load(path):
    if not os.path.exists(path):
        return {"version": VERSION, "messages": [], "model": "", "provider": "", "plan": ""}
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, dict):
        raise SystemExit("session file is not an object")
    data.setdefault("version", VERSION)
    data.setdefault("messages", [])
    return data


def scrub(value):
    """Remove surrogates before they reach json.dump.

    A lone surrogate raises UnicodeEncodeError when the file is encoded as UTF-8, which
    turns "the model said something with an emoji" into a dead session file. Replacing
    the character is the only honest option; keeping it is not possible.
    """
    if isinstance(value, str):
        return value.encode("utf-8", "replace").decode("utf-8")
    if isinstance(value, list):
        return [scrub(item) for item in value]
    if isinstance(value, dict):
        return {key: scrub(item) for key, item in value.items()}
    return value


def save(path, data):
    data = scrub(data)
    directory = os.path.dirname(path)
    if directory:
        os.makedirs(directory, exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(data, handle, ensure_ascii=False)
    os.replace(tmp, path)


def text_of(message):
    """Concatenated text of a message, tolerant of both shapes."""
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(part.get("text", "") for part in content if isinstance(part, dict))
    return ""


def estimate_tokens(data):
    chars = sum(len(text_of(m)) for m in data.get("messages", []))
    # Deliberately crude and deliberately labelled as an estimate wherever it is shown.
    return chars // 4


def cmd_init(args):
    data = load(args.path)
    if args.model:
        data["model"] = args.model
    if args.provider:
        data["provider"] = args.provider
    save(args.path, data)


def cmd_append(args):
    data = load(args.path)
    content = args.content
    if args.file:
        with open(args.file, encoding="utf-8") as handle:
            content = handle.read()
    data["messages"].append({"role": args.role, "content": content})
    save(args.path, data)


def cmd_append_assistant(args):
    data = load(args.path)
    message = {"role": "assistant"}
    tool_calls = json.loads(args.tool_calls) if args.tool_calls else []
    # Some providers reject an assistant turn whose content is null, so keep "" unless
    # there are tool calls and no text - then a stub keeps the transcript valid.
    message["content"] = args.text if args.text else ("" if tool_calls else "")
    if tool_calls:
        message["tool_calls"] = tool_calls
        if not message["content"]:
            message["content"] = ""
    data["messages"].append(message)
    save(args.path, data)


def cmd_append_tool(args):
    data = load(args.path)
    data["messages"].append({
        "role": "tool",
        "tool_call_id": args.call_id,
        "name": args.name,
        "content": args.content,
    })
    save(args.path, data)


def cmd_build(args):
    data = load(args.path)
    tools = []
    if args.tools_file:
        with open(args.tools_file, encoding="utf-8") as handle:
            tools = json.load(handle)

    messages = []
    if args.system:
        messages.append({"role": "system", "content": args.system})
    messages.extend(data.get("messages", []))

    payload = {
        "model": args.model or data.get("model") or "",
        "messages": messages,
        "stream": bool(args.stream),
    }
    if tools:
        payload["tools"] = tools
        payload["tool_choice"] = "auto"
    if args.max_tokens:
        payload["max_tokens"] = args.max_tokens
    if args.temperature != "":
        payload["temperature"] = float(args.temperature)
    if args.effort and args.effort != "off":
        # Off is expressed by omitting the field: some gateways reject "off".
        payload["reasoning_effort"] = args.effort
    if args.stream:
        payload["stream_options"] = {"include_usage": True}
    # Bytes out, UTF-8, not sys.stdout's opinion of an encoding: this string is the
    # request body, and a cp1251-encoded body is a 400 from the provider.
    sys.stdout.buffer.write(json.dumps(payload, ensure_ascii=False).encode("utf-8"))
    sys.stdout.buffer.flush()


def cmd_extract(args):
    """Blocking (non-streaming) provider answer -> normalised event document."""
    # Bytes in, for the same reason: the provider answers in UTF-8 whatever the machine
    # thinks the console code page is.
    raw = sys.stdin.buffer.read().decode("utf-8", "replace")
    try:
        data = json.loads(raw)
    except ValueError:
        raise SystemExit("provider returned something that is not JSON: " + raw[:200])
    event = {"text": "", "reasoning": "", "tool_calls": [], "finish_reason": "", "usage": {}}
    choices = data.get("choices") or []
    if choices:
        choice = choices[0]
        message = choice.get("message") or {}
        event["text"] = text_of(message)
        event["reasoning"] = message.get("reasoning_content") or ""
        event["finish_reason"] = choice.get("finish_reason") or ""
        for index, call in enumerate(message.get("tool_calls") or []):
            function = call.get("function") or {}
            event["tool_calls"].append({
                "id": call.get("id") or "call_%d" % index,
                "name": function.get("name") or "",
                "arguments": function.get("arguments") or "{}",
            })
    event["usage"] = data.get("usage") or {}
    if not choices and data.get("error"):
        raise SystemExit("provider error: " + json.dumps(data["error"])[:300])
    sys.stdout.buffer.write(json.dumps(event, ensure_ascii=False).encode("utf-8"))
    sys.stdout.buffer.flush()


def cmd_repair(args):
    """Drop orphan tool results and stub missing ones.

    A tool result with no matching assistant tool_call is a 400 from every strict
    provider; so is an assistant tool_call with no result. Both happen after an
    interrupted turn, which is exactly when the user retries.
    """
    data = load(args.path)
    messages = data.get("messages", [])
    repaired = []
    pending = set()
    dropped = 0
    stubbed = 0
    for message in messages:
        role = message.get("role")
        if role == "assistant":
            for call in message.get("tool_calls") or []:
                pending.add(call.get("id"))
            repaired.append(message)
            continue
        if role == "tool":
            call_id = message.get("tool_call_id")
            if call_id in pending:
                pending.discard(call_id)
                repaired.append(message)
            else:
                dropped += 1
            continue
        if role == "user":
            # An unanswered tool_call cannot be followed by a new user turn.
            for call_id in sorted(x for x in pending if x):
                repaired.append({
                    "role": "tool",
                    "tool_call_id": call_id,
                    "name": "",
                    "content": "(no result: the turn was interrupted)",
                })
                stubbed += 1
            pending.clear()
        repaired.append(message)
    for call_id in sorted(x for x in pending if x):
        repaired.append({
            "role": "tool",
            "tool_call_id": call_id,
            "name": "",
            "content": "(no result: the turn was interrupted)",
        })
        stubbed += 1
    data["messages"] = repaired
    save(args.path, data)
    print("repair: dropped %d orphan result(s), stubbed %d missing" % (dropped, stubbed))


def cmd_stats(args):
    data = load(args.path)
    messages = data.get("messages", [])
    print("turns: %d" % len(messages))
    print("chars: %d" % sum(len(text_of(m)) for m in messages))
    print("tokens: ~%d (estimate, chars/4)" % estimate_tokens(data))
    print("model: %s" % (data.get("model") or "(unset)"))
    print("provider: %s" % (data.get("provider") or "(unset)"))


def cmd_spec_names(args):
    with open(args.tools_file, encoding="utf-8") as handle:
        specs = json.load(handle)
    for spec in specs:
        print(spec["function"]["name"])


def main(argv):
    parser = argparse.ArgumentParser(prog="payload.py")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("init")
    p.add_argument("--path", required=True)
    p.add_argument("--model", default="")
    p.add_argument("--provider", default="")
    p.set_defaults(func=cmd_init)

    p = sub.add_parser("append")
    p.add_argument("--path", required=True)
    p.add_argument("--role", default="user")
    p.add_argument("--content", default="")
    p.add_argument("--file", default="")
    p.set_defaults(func=cmd_append)

    p = sub.add_parser("append-assistant")
    p.add_argument("--path", required=True)
    p.add_argument("--text", default="")
    p.add_argument("--tool-calls", default="")
    p.set_defaults(func=cmd_append_assistant)

    p = sub.add_parser("append-tool")
    p.add_argument("--path", required=True)
    p.add_argument("--call-id", required=True)
    p.add_argument("--name", default="")
    p.add_argument("--content-file", required=True)
    p.set_defaults(func=lambda a: cmd_append_tool_with_file(a))

    p = sub.add_parser("build")
    p.add_argument("--path", required=True)
    p.add_argument("--model", default="")
    p.add_argument("--system", default="")
    p.add_argument("--tools-file", default="")
    p.add_argument("--stream", default="0")
    p.add_argument("--max-tokens", default="")
    p.add_argument("--temperature", default="")
    p.add_argument("--effort", default="")
    p.set_defaults(func=cmd_build)

    p = sub.add_parser("extract")
    p.set_defaults(func=cmd_extract)

    p = sub.add_parser("repair")
    p.add_argument("--path", required=True)
    p.set_defaults(func=cmd_repair)

    p = sub.add_parser("stats")
    p.add_argument("--path", required=True)
    p.set_defaults(func=cmd_stats)

    p = sub.add_parser("spec-names")
    p.add_argument("--tools-file", required=True)
    p.set_defaults(func=cmd_spec_names)

    args = parser.parse_args(argv)
    if args.cmd == "build":
        # argparse lowercases nothing; keep the flag names predictable.
        args.stream = str(args.stream).lower() in ("1", "true", "yes", "on")
    args.func(args)


def cmd_append_tool_with_file(args):
    with open(args.content_file, encoding="utf-8") as handle:
        content = handle.read()
    data = load(args.path)
    data["messages"].append({
        "role": "tool",
        "tool_call_id": args.call_id,
        "name": args.name,
        "content": content,
    })
    save(args.path, data)


if __name__ == "__main__":
    main(sys.argv[1:])

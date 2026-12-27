#!/usr/bin/env python3
"""Encoding assertions for smoke.sh, in python because the assertions are about bytes.

Written as a file rather than `python3 -c` inside the test: five levels of shell quoting
turned a check into a syntax puzzle, and a test that is hard to read stops being run.
Every subcommand exits 0 on pass, non-zero on fail, and prints why on failure.
"""

import json
import sys

REPLACEMENT = "\ufffd"


def fail(message):
    print(message)
    return 1


def has_emoji(text):
    if chr(0x1F389) not in text:
        return fail("no emoji in the output: %r" % text[:200])
    return 0


def no_traceback(text):
    if "Traceback" in text:
        return fail("a python traceback reached the user: %s" % text[:400])
    return 0


def replacement_or_text(text):
    """A truncated UTF-8 sequence must degrade to U+FFFD or be dropped, never crash."""
    if REPLACEMENT in text or "party" in text:
        return 0
    return fail("neither a replacement char nor the surviving text: %r" % text[:200])


def session_json(path):
    try:
        with open(path, encoding="utf-8") as handle:
            json.load(handle)
    except Exception as error:  # noqa: BLE001 - the point is to report anything
        return fail("session file does not parse: %s" % error)
    return 0


def no_surrogates(path):
    with open(path, encoding="utf-8") as handle:
        document = json.load(handle)
    bad = []

    def walk(value):
        if isinstance(value, str):
            for char in value:
                if 0xDC80 <= ord(char) <= 0xDCFF:
                    bad.append(char)
        elif isinstance(value, list):
            for item in value:
                walk(item)
        elif isinstance(value, dict):
            for item in value.values():
                walk(item)

    walk(document)
    if bad:
        return fail("lone surrogates in the session: %r" % bad[:5])
    return 0


def body_utf8_with_emoji(path):
    raw = open(path, "rb").read()
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as error:
        return fail("request body is not UTF-8: %s" % error)
    if chr(0x1F389) not in text:
        return fail("the emoji from the prompt is not in the body")
    return 0


COMMANDS = {
    "has-emoji": (has_emoji, 1),
    "no-traceback": (no_traceback, 1),
    "replacement-or-text": (replacement_or_text, 1),
    "session-json": (session_json, 1),
    "no-surrogates": (no_surrogates, 1),
    "body-utf8-emoji": (body_utf8_with_emoji, 1),
}


def main(argv):
    if not argv or argv[0] not in COMMANDS:
        sys.stderr.write("usage: checks_encoding.py {%s} <argument>\n" % "|".join(COMMANDS))
        return 2
    function, arity = COMMANDS[argv[0]]
    if len(argv) - 1 != arity:
        return fail("%s takes %d argument(s)" % (argv[0], arity))
    return function(*argv[1:])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

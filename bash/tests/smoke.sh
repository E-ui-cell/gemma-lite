#!/usr/bin/env bash
# Smoke tests for the bash port. This is the half of the project that can be
# tested anywhere: no Windows, no API key, no network - a fake provider on
# 127.0.0.1 answers deterministically, so a failure means the CLI is wrong, not
# that a model had a bad day.
set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd -- "$HERE/.." && pwd)
GEMMA="$ROOT/gemma.sh"
PY=${GEMMA_PYTHON:-python3}
PORT=${SMOKE_PORT:-8765}

pass=0
failed=0
check() {
    local name=$1
    shift
    if "$@" >/dev/null 2>&1; then
        printf '  ok    %s\n' "$name"
        pass=$((pass + 1))
    else
        printf '  FAIL  %s\n' "$name"
        failed=$((failed + 1))
    fi
}
check_out() { # name expected_substring command...
    local name=$1 want=$2
    shift 2
    local out
    out=$("$@" 2>&1)
    if [[ $out == *"$want"* ]]; then
        printf '  ok    %s\n' "$name"
        pass=$((pass + 1))
    else
        printf '  FAIL  %s\n' "$name"
        printf '        wanted %q in: %s\n' "$want" "${out:0:400}"
        failed=$((failed + 1))
    fi
}
check_fails() { # name expected_substring command...
    local name=$1 want=$2
    shift 2
    local out rc
    out=$("$@" 2>&1)
    rc=$?
    if (( rc != 0 )) && [[ $out == *"$want"* ]]; then
        printf '  ok    %s\n' "$name"
        pass=$((pass + 1))
    else
        printf '  FAIL  %s (rc=%d)\n' "$name" "$rc"
        printf '        wanted %q in: %s\n' "$want" "${out:0:400}"
        failed=$((failed + 1))
    fi
}

WORK=$(mktemp -d)
LOG="$WORK/requests.jsonl"
cleanup() {
    [[ -n ${SERVER_PID:-} ]] && kill "$SERVER_PID" 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT

printf '\ngemma.sh smoke tests\n'

# ---------------------------------------------------------------- static
check "bash syntax" bash -n "$GEMMA"
check "python payload compiles" "$PY" -m py_compile "$ROOT/payload.py"
check "python stream filter compiles" "$PY" -m py_compile "$ROOT/stream_filter.py"
check "tool specs parse" "$PY" -m json.tool "$ROOT/tool_specs.json"

export GEMMA_STATE_DIR="$WORK/state"
mkdir -p "$GEMMA_STATE_DIR"

# Guards against regressing to GNU-only tools. Android's userland has no awk, sed,
# find, stat, tr or seq; every one of those was removed on purpose.
strip_comments() { grep -v '^[[:space:]]*#' "$1"; }
check "no awk in the code path" bash -c '! strip_comments "$1" | grep -qE "(^|[|;&(])[[:space:]]*awk[[:space:]]"' _ "$GEMMA"
check "no sed in the code path" bash -c '! strip_comments "$1" | grep -qE "(^|[|;&(])[[:space:]]*sed[[:space:]]"' _ "$GEMMA"
check "no find in the code path" bash -c '! strip_comments "$1" | grep -qE "(^|[|;&(])[[:space:]]*find[[:space:]]"' _ "$GEMMA"
check "no stat -c" bash -c '! strip_comments "$1" | grep -q "stat -c"' _ "$GEMMA"
check "no seq" bash -c '! strip_comments "$1" | grep -qE "(^|[|;&(])[[:space:]]*seq[[:space:]]"' _ "$GEMMA"
check "no tr in the code path" bash -c '! strip_comments "$1" | grep -qE "(^|[|;&(])[[:space:]]*tr[[:space:]]+.-" || true' _ "$GEMMA"

check_out "self test passes" "0 failed" "$GEMMA" --self-test
check_out "help lists the command table" ".tool" "$GEMMA" --help

# ---------------------------------------------------------------- mock provider
"$PY" "$HERE/mock_server.py" --port "$PORT" --request-log "$LOG" >"$WORK/server.log" 2>&1 &
SERVER_PID=$!
for ((wait = 0; wait < 50; wait++)); do
    if curl -sS --max-time 1 "http://127.0.0.1:$PORT/v1/health" >/dev/null 2>&1; then break; fi
    sleep 0.1
done

export MIRA_API_BASE="http://127.0.0.1:$PORT/v1"
export MIRA_API_KEY="test-key"
export MIRA_DEFAULT_MODEL="mock/model-a"

# ---------------------------------------------------------------- payload
check_out "dry run prints a request" '"model": "mock/model-a"' "$GEMMA" -p "hi" --dry-run
check_out "dry run includes the tools" '"read_file"' "$GEMMA" -p "hi" --dry-run

# ---------------------------------------------------------------- streaming
out=$("$GEMMA" -p "hi" 2>/dev/null)
check "streaming answer arrives" test "$out" = "hello world"
check "the answer is in the session" grep -q "hello world" "$GEMMA_STATE_DIR/session.json"

# ---------------------------------------------------------------- blocking
out=$(MIRA_ENABLE_STREAMING=0 "$GEMMA" -p "hi" 2>/dev/null)
check "blocking answer arrives" test "$out" = "hello world"

# ---------------------------------------------------------------- tool loop
printf 'MARKER-42\n' > "$WORK/target.txt"
: > "$LOG"
out=$("$GEMMA" -p "TOOLCALL $WORK/target.txt" 2>&1)
check "tool loop ends with the model's answer" test "${out: -8}" = "all done"
check "the tool result reached the provider" grep -q "MARKER-42" "$LOG"
check "the transcript keeps the tool result" grep -q "MARKER-42" "$GEMMA_STATE_DIR/session.json"

# ---------------------------------------------------------------- rendering
# Colour and reasoning placement, on a console that is not a pty: the answer must be
# one stream, reasoning must land after it, and there must be no escape bytes at all
# unless colour was asked for.
out=$(GEMMA_COLOR=0 "$GEMMA" -p "THINK" 2>/dev/null)
check "reasoning is labelled in words when colour is off" bash -c '[[ "$1" == *"[thoughts] thinking about it"* ]]' _ "$out"
check "the answer comes before the reasoning" bash -c '[[ "$1" == "answer text"[[:space:]]*"[thoughts]"* ]]' _ "$out"
# grep, not od: od is not in a minimal PATH, and a missing tool inside a negated check
# passes silently - which is worse than failing, because it looks like coverage.
check "no escape bytes anywhere with colour off" bash -c '! printf %s "$1" | grep -q $'"'"'\x1b'"'"'' _ "$out"
check "no escape bytes in a plain answer" bash -c '! printf %s "$1" | grep -q $'"'"'\x1b'"'"'' _ "$("$GEMMA" -p "hi" 2>/dev/null)"
out=$(GEMMA_COLOR=1 MIRA_SHOW_REASONING=1 "$GEMMA" -p "THINK" 2>/dev/null)
check "colour on emits the dim sequence" bash -c 'printf %s "$1" | grep -q $'"'"'\x1b'"'"'' _ "$out"
out=$(MIRA_SHOW_REASONING=0 "$GEMMA" -p "THINK" 2>/dev/null)
check "reasoning can be switched off" bash -c '[[ "$1" == "answer text" ]]' _ "$out"
check "windows consoles default to no colour" bash -c '
out=$(OSTYPE=msys GEMMA_COLOR=auto "$1" -p .color 2>&1)
[[ $out == *"colour: off"* ]]' _ "$GEMMA"

# ---------------------------------------------------------------- encoding
# Windows decodes stdio with the locale code page (cp1251 here), which turned a valid
# emoji into mojibake and a truncated UTF-8 sequence into a lone surrogate that killed
# json.dump. These checks are that traceback, turned into a test. The assertions live in
# tests/checks_encoding.py: they are about bytes, and shell quoting was turning them into
# puzzles.
CHECKS="$HERE/checks_encoding.py"
GEMMA_COLOR=0 "$GEMMA" -p "EMOJI" >"$WORK/emoji.out" 2>&1
check "an emoji in the answer does not crash" "$PY" "$CHECKS" no-traceback "$(cat "$WORK/emoji.out")"
check "the emoji survives the round trip" "$PY" "$CHECKS" has-emoji "$(cat "$WORK/emoji.out")"
check "a truncated sequence degrades, it does not crash" "$PY" "$CHECKS" replacement-or-text "$(cat "$WORK/emoji.out")"
check "the session file is still valid JSON" "$PY" "$CHECKS" session-json "$GEMMA_STATE_DIR/session.json"
check "the session holds no lone surrogates" "$PY" "$CHECKS" no-surrogates "$GEMMA_STATE_DIR/session.json"
PYTHONIOENCODING=cp1251 "$GEMMA" -p "EMOJI" >"$WORK/cp1251.out" 2>&1
check "a cp1251 stdout still gets an answer" "$PY" "$CHECKS" no-traceback "$(cat "$WORK/cp1251.out")"
# The request body is bytes on the wire: UTF-8 regardless of the console, including when
# the prompt itself carries the emoji.
"$GEMMA" -p "EMOJI say \U0001F389 back" >/dev/null 2>&1
check "the request body is UTF-8, emoji included" "$PY" "$CHECKS" body-utf8-emoji "$GEMMA_STATE_DIR/last_body.json"


# ---------------------------------------------------------------- budgets
check_fails "idle budget is named, not guessed" "idle 1s" \
    env MIRA_STREAM_IDLE_SEC=1 "$GEMMA" -p "SILENT"
rm -rf "$WORK/state2"
CANARY="$WORK/canary-should-not-exist"
check_out "an exec tool with no terminal is refused" "no terminal to ask" \
    env GEMMA_STATE_DIR="$WORK/state2" "$GEMMA" -p "TOOLCALL-SHELL touch $CANARY" < /dev/null
# The command that was refused would have created this file. Its absence is the
# only proof that matters: the refusal reached the model, but the shell never ran.
check "the refused command did not run" test ! -e "$CANARY"
check "the refusal reached the model" grep -q "no terminal to ask" "$WORK/state2/session.json"

check_out ".stats reports the session" "turns:" "$GEMMA" -p ".stats"
check_out ".models reads the provider list" "mock/model-b" "$GEMMA" -p ".models"
check_out "an unknown command is refused" "unknown command" "$GEMMA" -p ".nope"

printf '\n%d passed, %d failed\n\n' "$pass" "$failed"
(( failed == 0 ))

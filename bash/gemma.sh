#!/usr/bin/env bash
# ==============================================================================
# gemma.sh - a bash port of gemma-lite.ps1's portable core.
#
# What this is: the transport, the tool loop, the session document and the
# commands, in one plain script, with no runtime beyond bash + python3 + curl.
# What this is not: a replacement for the PowerShell build. Windows 7 has no
# bash, and run_powershell / UIAutomation / registry / screen capture do not
# port. See README.md for the exact split.
#
# Two rules carried over from the PowerShell tree on purpose, because both were
# paid for with a real bug:
#   1. One source of truth per fact. The command table below drives .help, the
#      dispatcher and .self-test; nothing restates it.
#   2. A number that cannot change is not a measurement. .stats says "estimate"
#      where it is estimating, and .debug reports what actually ran.
# ==============================================================================
set -uo pipefail

GEMMA_BUILD="r2026-12-27.bash.1"

SELF_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PAYLOAD="$SELF_DIR/payload.py"
STREAMF="$SELF_DIR/stream_filter.py"
TOOL_SPECS="$SELF_DIR/tool_specs.json"
# Termux ships `python` as often as `python3`, and a phone is where a missing
# interpreter must produce one clear line instead of a stack of "command not found".
if [[ -n ${GEMMA_PYTHON:-} ]]; then
    PY=$GEMMA_PYTHON
elif command -v python3 >/dev/null 2>&1; then
    PY=python3
elif command -v python >/dev/null 2>&1; then
    PY=python
else
    PY=python3   # named so the error message can say what to install
fi

# ------------------------------------------------------------------------------
# KNOBS - environment wins, and the names match the PowerShell build where the
# concept exists, so a habit transfers. Bash reads the environment naturally, so
# this is the whole override mechanism: no second config layer to drift.
# ------------------------------------------------------------------------------
PROVIDER=${MIRA_DEFAULT_PROVIDER:-nvidia}
MODEL=${MIRA_DEFAULT_MODEL:-nvidia/nemotron-3.5-super-vl-120b-a12b}
EFFORT=${MIRA_DEFAULT_EFFORT:-high}
STREAM=${MIRA_ENABLE_STREAMING:-1}
AUTOPILOT=${MIRA_AUTOPILOT:-0}
MAX_ROUNDS=${MIRA_MAX_TOOL_ROUNDS:-24}
TOOL_OUTPUT_MAX=${MIRA_TOOL_OUTPUT_MAX:-24000}
IDLE_SEC=${MIRA_STREAM_IDLE_SEC:-300}
TOTAL_SEC=${MIRA_HTTP_TOTAL_SEC:-1800}
MAX_TOKENS=${MIRA_MAX_OUTPUT_TOKENS:-}
TEMPERATURE=${MIRA_TEMPERATURE:-}
STATE_DIR=${GEMMA_STATE_DIR:-$HOME/.gemma/bash}
SESSION="$STATE_DIR/session.json"

# Python in UTF-8 mode: one setting that stops the locale from deciding whether a model's
# answer can be written to disk. Set here rather than in each helper.
export PYTHONUTF8=1

SYSTEM_PROMPT=${MIRA_SYSTEM_PROMPT:-"You are a careful assistant. Speak short and precise. Use the tools to look at the real files before claiming anything about them; never guess a file's contents."}

# ------------------------------------------------------------------------------
# SMALL HELPERS
# ------------------------------------------------------------------------------
GEMMA_COLOR=${GEMMA_COLOR:-auto}
COLOUR=0
# Terminals that really do interpret escape sequences, by their own declaration.
# ConEmu sets ConEmuANSI=ON when its ANSI support is enabled, Windows Terminal sets
# WT_SESSION, mintty announces itself, ANSICON injects for old conhost.
terminal_note() {
    [[ ${ConEmuANSI:-} == ON ]] && { printf 'ConEmu (ANSI on)'; return 0; }
    [[ -n ${WT_SESSION:-} ]] && { printf 'Windows Terminal'; return 0; }
    [[ ${TERM_PROGRAM:-} == mintty ]] && { printf 'mintty'; return 0; }
    [[ -n ${ANSICON:-} ]] && { printf 'ANSICON'; return 0; }
    printf 'none'
    return 1
}

terminal_speaks_ansi() { terminal_note >/dev/null 2>&1; }

set_colours() {
    case $1 in
        on|1|yes|always) COLOUR=1 ;;
        off|0|no|never) COLOUR=0 ;;
        *)
            # auto: off wherever an escape sequence is a gamble. A Windows console is a
            # tty and does not process ANSI, so the bytes show up as "\u2190[2m" in the
            # middle of the answer. MSYS/Cygwin may or may not translate them depending on
            # how bash was launched, so the safe default there is off - GEMMA_COLOR=1 is
            # one line away for mintty users.
            COLOUR=0
            if [[ -t 1 && -t 2 && -z ${NO_COLOR:-} && -n ${TERM:-} && ${TERM:-} != dumb ]]; then
                COLOUR=1
                case ${OSTYPE:-} in
                    msys*|cygwin*|win32*)
                        # A Windows console may not process ANSI - but these terminals do,
                        # and they say so. Ask them instead of refusing colour wholesale.
                        if terminal_speaks_ansi; then COLOUR=1; else COLOUR=0; fi
                        ;;
                esac
                [[ ${OS:-} == Windows_NT ]] && { terminal_speaks_ansi || COLOUR=0; }
            fi
            ;;
    esac
    if (( COLOUR )); then
        C_DIM=$'\033[2m'; C_CYAN=$'\033[36m'; C_YEL=$'\033[33m'; C_RED=$'\033[31m'; C_OFF=$'\033[0m'
    else
        C_DIM=""; C_CYAN=""; C_YEL=""; C_RED=""; C_OFF=""
    fi
}
set_colours "$GEMMA_COLOR"

dim() { printf '%s%s%s\n' "$C_DIM" "$*" "$C_OFF"; }
warn() { printf '%s%s%s\n' "$C_YEL" "$*" "$C_OFF" >&2; }
fail() { printf '%s%s%s\n' "$C_RED" "$*" "$C_OFF" >&2; }
die() { fail "$*"; exit 1; }

platform_name() {
    if [[ -n ${TERMUX_VERSION:-} || -d /data/data/com.termux ]]; then
        printf 'Termux (Android)'
    elif [[ ${OSTYPE:-} == msys* || ${OS:-} == Windows_NT ]]; then
        # Git Bash / MinGW. This is the console where ANSI is a gamble, so it is named
        # rather than collapsed into "Linux": the user needs to know why colour is off.
        printf 'Windows (Git Bash / MinGW)'
    elif [[ ${OSTYPE:-} == cygwin* ]]; then
        printf 'Windows (Cygwin)'
    elif [[ $(uname -s 2>/dev/null) == Darwin ]]; then
        printf 'macOS'
    elif [[ $(uname -s 2>/dev/null) == Linux ]]; then
        printf 'Linux'
    else
        printf '%s' "$(uname -s 2>/dev/null || echo unknown)"
    fi
}

pkg_hint() {
    # Say the command that fixes it, in the package manager that is actually here.
    if command -v pkg >/dev/null 2>&1; then
        printf 'pkg install %s' "$1"
    elif command -v apt-get >/dev/null 2>&1; then
        printf 'sudo apt-get install %s' "$1"
    elif command -v dnf >/dev/null 2>&1; then
        printf 'sudo dnf install %s' "$1"
    elif command -v brew >/dev/null 2>&1; then
        printf 'brew install %s' "$1"
    elif command -v winget >/dev/null 2>&1; then
        printf 'winget install %s' "$1"
    elif command -v scoop >/dev/null 2>&1; then
        printf 'scoop install %s' "$1"
    else
        printf 'install %s' "$1"
    fi
}

need_tools() {
    if ! command -v "$PY" >/dev/null 2>&1; then
        fail "gemma.sh needs python3 for JSON (bash should not parse it by hand)"
        fail "  fix: $(pkg_hint python)"
        exit 1
    fi
    if ! command -v curl >/dev/null 2>&1; then
        fail "gemma.sh needs curl"
        fail "  fix: $(pkg_hint curl)"
        exit 1
    fi
}

# Read a field out of a JSON object held in a shell variable.
jget() {
    "$PY" -c 'import sys
def _emit(*a, **k):
    sys.stdout.buffer.write(("".join(str(x) for x in a) + k.get("end", chr(10))).encode("utf-8", "replace"))
import json,sys
try:
    d=json.loads(sys.argv[1])
except ValueError:
    d={}
v=d.get(sys.argv[2], sys.argv[3] if len(sys.argv)>3 else "")
_emit("" if v is None else v)' "$1" "$2" "${3:-}"
}

# Write a field out byte-exact (no trailing-newline stripping) to a file.
jget_raw() {
    "$PY" -c 'import json,sys
d=json.loads(sys.argv[1])
sys.stdout.write(d.get(sys.argv[2]) or "")' "$1" "$2" > "$3"
}

# ------------------------------------------------------------------------------
# COMMAND TABLE - the single source of truth for .help, dispatch and self test.
# name | usage | description
# ------------------------------------------------------------------------------
read -r -d '' CMD_TABLE <<'TABLE'
.help|[command]|list commands, or describe one
.q||quit
.clear||forget the session and start a new one
.model|[name]|show or set the model for this session
.models||list models the provider reports (cached)
.tools||list the tools the model can call
.sse|on|off|stream the answer as it arrives
.effort|off|low|medium|high|max|reasoning effort for the next request
.auto||stop asking before writes and shell commands
.ask||ask again before writes and shell commands
.stats||session size and token estimate
.color|on|off|auto|ANSI colour; auto is off on Windows consoles that do not process it
.doctor||check the environment: platform, tools, key, state directory
.debug||what this build knows about itself and its last request
.retry||send the previous request again
.save|[path]|write the session document to a file
TABLE

# '.sse' -> 'sse' -> handler c_sse. The dot is the prompt marker, not part of the name.
cmd_name_of() { local n=${1#.}; printf '%s' "${n//-/_}"; }

cmd_rows() {
    local line
    while IFS= read -r line; do
        [[ -n $line ]] && printf '%s\n' "$line"
    done <<< "$CMD_TABLE"
}

# One row by name: name|usage|description. Parsed in bash rather than awk/cut, because
# neither is guaranteed on Android and both were only saving a line of code.
cmd_lookup() {
    local want=$1 name use desc
    while IFS='|' read -r name use desc; do
        [[ -z $name ]] && continue
        if [[ $name == "$want" ]]; then
            printf '%s|%s|%s' "$name" "$use" "$desc"
            return 0
        fi
    done <<< "$CMD_TABLE"
    return 1
}

# ------------------------------------------------------------------------------
# COMMANDS
# ------------------------------------------------------------------------------
c_help() {
    local want=${1:-}
    if [[ -n $want ]]; then
        [[ $want == .* ]] || want=".$want"
        local row name use desc
        row=$(cmd_lookup "$want") || die "no such command: $want"
        IFS='|' read -r name use desc <<< "$row"
        printf '%s%s%s  %s\n' "$C_CYAN" "$name" "$C_OFF" "$use"
        printf '  %s\n' "$desc"
        return 0
    fi
    printf '\n'
    cmd_rows | while IFS='|' read -r name use desc; do
        printf '  %s%-9s%s %-14s %s%s%s\n' "$C_CYAN" "$name" "$C_OFF" "$use" "$C_DIM" "$desc" "$C_OFF"
    done
    printf '\n'
}

c_q() { exit 0; }

c_clear() {
    "$PY" "$PAYLOAD" init --path "$SESSION" --model "$MODEL" --provider "$PROVIDER"
    dim "[clear] new session"
}

c_model() {
    if [[ -z ${1:-} ]]; then
        printf '%s\n' "$MODEL"
        return 0
    fi
    MODEL=$1
    "$PY" "$PAYLOAD" init --path "$SESSION" --model "$MODEL" --provider "$PROVIDER"
    dim "[model] $MODEL"
}

c_models() {
    # The save time lives inside the file. `stat -c %Y` is GNU, `stat -f %m` is BSD,
    # and neither is a safe assumption on a phone - so the format carries its own clock.
    local cache="$STATE_DIR/models-$PROVIDER.json"
    local ttl=${MIRA_MODEL_CACHE_TTL_HOURS:-24}
    local age=-1
    if [[ -f $cache ]]; then
        age=$("$PY" -c 'import sys
def _emit(*a, **k):
    sys.stdout.buffer.write(("".join(str(x) for x in a) + k.get("end", chr(10))).encode("utf-8", "replace"))
import json,sys,time
try:
    d=json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
saved=int(d.get("saved_at") or 0)
_emit(int(time.time())-saved if saved else -1)' "$cache" 2>/dev/null) || age=-1
    fi
    if [[ $age =~ ^[0-9]+$ ]] && (( ttl > 0 && age < ttl * 3600 )); then
        dim "[models] cached, ${age}s old (\$MIRA_MODEL_CACHE_TTL_HOURS=${ttl})"
        "$PY" -c 'import sys
def _emit(*a, **k):
    sys.stdout.buffer.write(("".join(str(x) for x in a) + k.get("end", chr(10))).encode("utf-8", "replace"))
import json,sys
d=json.load(open(sys.argv[1]))
_emit("\n".join(m.get("id","") for m in d.get("models") or []))' "$cache"
        return 0
    fi
    local body
    body=$(api_get "/models") || { fail "[models] the provider did not answer"; return 1; }
    mkdir -p -- "$STATE_DIR" 2>/dev/null
    printf '%s' "$body" | "$PY" -c 'import sys
def _emit(*a, **k):
    sys.stdout.buffer.write(("".join(str(x) for x in a) + k.get("end", chr(10))).encode("utf-8", "replace"))

import json,sys,time
raw=sys.stdin.read()
try: d=json.loads(raw)
except ValueError: sys.exit("[models] the provider answered, but not with JSON")
data=d.get("data") or d.get("models") or []
json.dump({"saved_at": int(time.time()), "models": data}, open(sys.argv[1],"w"))
_emit("\n".join(m.get("id","") for m in data))' "$cache"
}

c_tools() {
    local specs
    specs=$("$PY" -c 'import sys
def _emit(*a, **k):
    sys.stdout.buffer.write(("".join(str(x) for x in a) + k.get("end", chr(10))).encode("utf-8", "replace"))
import json,sys
for s in json.load(open(sys.argv[1])):
    f=s["function"]
    _emit("  %-20s %s" % (f["name"], f.get("description","").split(".")[0]))' "$TOOL_SPECS")
    printf '\n%s\n' "$specs"
}

c_sse() {
    case ${1:-} in
        on) STREAM=1; dim "[sse] on" ;;
        off) STREAM=0; dim "[sse] off" ;;
        ''|status) printf 'streaming: %s\n' "$([[ $STREAM == 1 ]] && echo on || echo off)" ;;
        *) die "usage: .sse on|off" ;;
    esac
}

c_effort() {
    if [[ -z ${1:-} ]]; then printf '%s\n' "$EFFORT"; return 0; fi
    case $1 in
        off|low|medium|high|max) EFFORT=$1; dim "[effort] $EFFORT" ;;
        *) die "usage: .effort off|low|medium|high|max" ;;
    esac
}

c_auto() { AUTOPILOT=1; dim "[permission] auto: writes and shell commands run without asking"; }
c_ask() { AUTOPILOT=0; dim "[permission] ask"; }

c_stats() { "$PY" "$PAYLOAD" stats --path "$SESSION"; }

c_color() {
    case ${1:-} in
        on|off|auto) set_colours "$1"; GEMMA_COLOR=$1 ;;
        '') ;;
        *) die "usage: .color on|off|auto" ;;
    esac
    # Always the same sentence: a diagnostic that answers differently depending on
    # whether you passed an argument is a diagnostic you cannot script.
    printf 'colour: %s (mode %s)  - if escape codes show up as text, .color off\n' \
        "$([[ $COLOUR == 1 ]] && echo on || echo off)" "$GEMMA_COLOR"
}

c_doctor() {
    # `.doctor` exists because "it does not work" is unanswerable over a chat window, and
    # on a phone the usual cause is a missing package, not a bug.
    local problems=0 tool
    printf '\n[environment]\n'
    printf '  platform   : %s\n' "$(platform_name)"
    printf '  bash       : %s\n' "${BASH_VERSION}"
    printf '  python     : %s\n' "$(command -v "$PY" 2>/dev/null || echo 'MISSING - '"$(pkg_hint python)")"
    printf '  curl       : %s\n' "$(curl --version 2>/dev/null | head -n 1 || echo 'MISSING')"
    local missing=""
    for tool in grep head tail date mktemp mkdir mv rm cat wc timeout sleep dirname; do
        command -v "$tool" >/dev/null 2>&1 || missing+="$tool "
    done
    if [[ -n $missing ]]; then
        printf '  missing    : %s\n' "$missing"
        problems=1
    else
        printf '  core utils : ok\n'
    fi
    printf '  state dir  : %s\n' "$STATE_DIR"
    if mkdir -p -- "$STATE_DIR" 2>/dev/null && : > "$STATE_DIR/.probe" 2>/dev/null; then
        rm -f "$STATE_DIR/.probe"
        printf '  writable   : yes\n'
    else
        printf '  writable   : NO - set GEMMA_STATE_DIR to a directory you own\n'
        problems=1
    fi
    printf '  term       : %s\n' "$(terminal_note || true)"
    printf '  colour     : %s (mode %s; .color on|off)\n' "$([[ $COLOUR == 1 ]] && echo on || echo off)" "$GEMMA_COLOR"
    printf '  provider   : %s\n' "$PROVIDER"
    printf '  api base   : %s\n' "$(api_base || echo '(unset)')"
    local key source="none"
    key=$(api_key)
    [[ -n ${MIRA_API_KEY:-} ]] && source='MIRA_API_KEY'
    [[ -z ${MIRA_API_KEY:-} && -n ${NVIDIA_API_KEY:-} ]] && source='NVIDIA_API_KEY'
    [[ -z ${MIRA_API_KEY:-} && -z ${NVIDIA_API_KEY:-} && -n ${GEMINI_API:-} ]] && source='GEMINI_API'
    if [[ -n $key ]]; then
        printf '  api key    : set, %d chars, from %s\n' "${#key}" "$source"
    else
        printf '  api key    : NOT SET (export MIRA_API_KEY=...)\n'
        problems=1
    fi
    if [[ $(platform_name) == Termux* ]]; then
        printf '  termux     : storage access: %s\n' "$([[ -d $HOME/storage ]] && echo granted || echo 'run termux-setup-storage')"
        printf '  termux     : wake lock: %s\n' "$(command -v termux-wake-lock >/dev/null 2>&1 && echo 'available (termux-wake-lock keeps long turns alive)' || echo unavailable)"
    fi
    printf '\n'
    if (( problems )); then
        fail "[doctor] something above is missing; fix it and run .doctor again"
        return 1
    fi
    dim "[doctor] looks usable"
    return 0
}

c_debug() {
    printf '\n[Diagnostics]\n'
    printf '  build          : %s\n' "$GEMMA_BUILD"
    printf '  provider       : %s\n' "$PROVIDER"
    printf '  model          : %s\n' "$MODEL"
    printf '  streaming      : %s\n' "$([[ $STREAM == 1 ]] && echo on || echo off)"
    printf '  effort         : %s\n' "$EFFORT"
    printf '  permission     : %s\n' "$([[ $AUTOPILOT == 1 ]] && echo auto || echo ask)"
    printf '  idle budget    : %ss ($MIRA_STREAM_IDLE_SEC)\n' "$IDLE_SEC"
    printf '  total budget   : %ss ($MIRA_HTTP_TOTAL_SEC)\n' "$TOTAL_SEC"
    printf '  session        : %s\n' "$SESSION"
    printf '  last request   : %s\n\n' "${LAST_REQUEST_NOTE:-(none yet)}"
}

c_retry() {
    local last
    last=$("$PY" -c 'import sys
def _emit(*a, **k):
    sys.stdout.buffer.write(("".join(str(x) for x in a) + k.get("end", chr(10))).encode("utf-8", "replace"))
import json,sys
d=json.load(open(sys.argv[1]))
for m in reversed(d.get("messages",[])):
    if m.get("role")=="user":
        c=m.get("content") or ""
        _emit(c if isinstance(c,str) else "")
        break' "$SESSION")
    if [[ -z $last ]]; then die ".retry: nothing to resend"; fi
    dim "[retry] resending the previous request"
    send_turn "$last"
}

c_save() {
    local out=${1:-}
    [[ -n $out ]] || die "usage: .save <path>"
    cp -- "$SESSION" "$out" || die "[save] could not write $out"
    dim "[save] $out"
}

# ------------------------------------------------------------------------------
# TOOLS
# ------------------------------------------------------------------------------
tool_kind() {
    case $1 in
        read_file|read_files|grep|glob|get_current_datetime) printf 'read' ;;
        write_file|edit_file) printf 'write' ;;
        run_shell) printf 'exec' ;;
        *) printf '' ;;
    esac
}

confirm() {
    local what=$1 answer
    [[ $AUTOPILOT == 1 ]] && return 0
    if [[ ! -t 0 ]]; then
        fail "[blocked] $what (no terminal to ask; .auto allows it)"
        return 1
    fi
    printf '%s%s%s [y/N] ' "$C_YEL" "$what" "$C_OFF" >&2
    read -r answer || return 1
    [[ $answer == [yY]* ]]
}

t_read_file() {
    local args=$1 path offset limit
    path=$(jget "$args" path)
    offset=$(jget "$args" offset 1)
    limit=$(jget "$args" limit 400)
    [[ -n $path ]] || { printf 'error: path is required'; return 1; }
    [[ -f $path ]] || { printf 'error: no such file: %s' "$path"; return 1; }
    # Pure bash: `sed -n 'a,bp'` is not guaranteed on Android, and a read loop costs
    # nothing at the sizes a model should be reading.
    local line_no=0 printed=0 line
    while IFS= read -r line || [[ -n $line ]]; do
        line_no=$((line_no + 1))
        (( line_no < offset )) && continue
        (( printed >= limit )) && break
        printf '%s\n' "$line"
        printed=$((printed + 1))
    done < "$path" | head -c "$TOOL_OUTPUT_MAX"
}

t_read_files() {
    local args=$1 out="" path
    while IFS= read -r path; do
        [[ -z $path ]] && continue
        out+="===== $path ====="$'\n'
        if [[ -f $path ]]; then
            out+=$(head -c "$((TOOL_OUTPUT_MAX / 4))" -- "$path")
        else
            out+="error: no such file"
        fi
        out+=$'\n'
    done < <("$PY" -c 'import sys
def _emit(*a, **k):
    sys.stdout.buffer.write(("".join(str(x) for x in a) + k.get("end", chr(10))).encode("utf-8", "replace"))
import json,sys
_emit("\n".join(json.loads(sys.argv[1]).get("paths") or []))' "$args")
    printf '%s' "$out" | head -c "$TOOL_OUTPUT_MAX"
}

t_write_file() {
    local args=$1 path tmp
    path=$(jget "$args" path)
    [[ -n $path ]] || { printf 'error: path is required'; return 1; }
    tmp=$(mktemp)
    jget_raw "$args" content "$tmp"
    mkdir -p -- "$(dirname -- "$path")" || { rm -f "$tmp"; printf 'error: cannot create %s' "$(dirname -- "$path")"; return 1; }
    if mv -- "$tmp" "$path" 2>/dev/null; then
        local size
        size=$(wc -c < "$path"); size=${size//[[:space:]]/}
        printf 'wrote %s bytes to %s' "$size" "$path"
    else
        rm -f "$tmp"
        printf 'error: could not write %s' "$path"
        return 1
    fi
}

t_edit_file() {
    local args=$1 path
    path=$(jget "$args" path)
    [[ -f $path ]] || { printf 'error: no such file: %s' "$path"; return 1; }
    "$PY" - "$path" "$args" <<'PY'
import io, json, sys
path, raw = sys.argv[1], sys.argv[2]
args = json.loads(raw)
old, new = args.get("old_text", ""), args.get("new_text", "")
if not old:
    sys.exit("error: old_text is required")
text = io.open(path, encoding="utf-8").read()
count = text.count(old)
if count != 1:
    sys.exit("error: old_text matched %d time(s) in %s; refusing to guess" % (count, path))
io.open(path, "w", encoding="utf-8", newline="").write(text.replace(old, new, 1))
print("edited %s (%d -> %d bytes)" % (path, len(text), len(text) - len(old) + len(new)))
PY
}

t_grep() {
    local args=$1 pattern path glob
    pattern=$(jget "$args" pattern)
    path=$(jget "$args" path ".")
    glob=$(jget "$args" glob "")
    [[ -n $pattern ]] || { printf 'error: pattern is required'; return 1; }
    local include=()
    [[ -n $glob ]] && include=(--include="$glob")
    grep -rnI "${include[@]}" -e "$pattern" -- "$path" 2>/dev/null | head -n 200 | head -c "$TOOL_OUTPUT_MAX"
}

t_glob() {
    local args=$1 pattern path
    pattern=$(jget "$args" pattern)
    path=$(jget "$args" path ".")
    [[ -n $pattern ]] || { printf 'error: pattern is required'; return 1; }
    [[ -d $path ]] || { printf 'error: not a directory: %s' "$path"; return 1; }
    # compgen instead of find(1): same answer for the patterns a model actually uses
    # (**/x via globstar), and bash is the one dependency guaranteed to be here.
    (
        cd -- "$path" 2>/dev/null || exit 1
        shopt -s globstar nullglob dotglob
        compgen -G "$pattern" | grep -v '/\.git/' | head -n 300
    ) | head -c "$TOOL_OUTPUT_MAX"
}

t_run_shell() {
    local args=$1 command timeout_sec out rc
    command=$(jget "$args" command)
    timeout_sec=$(jget "$args" timeout_sec 60)
    [[ -n $command ]] || { printf 'error: command is required'; return 1; }
    (( timeout_sec > 600 )) && timeout_sec=600
    local tmp
    tmp=$(mktemp)
    timeout "${timeout_sec}s" bash -c "$command" >"$tmp" 2>&1
    rc=$?
    out=$(head -c "$TOOL_OUTPUT_MAX" -- "$tmp")
    rm -f "$tmp"
    if (( rc == 124 )); then
        printf 'timeout after %ss\n%s' "$timeout_sec" "$out"
        return 1
    fi
    printf 'exit code: %d\n%s' "$rc" "$out"
    return 0
}

t_get_current_datetime() { date +%Y-%m-%dT%H:%M:%S%z; }

run_tool() {
    local name=$1 args=$2 kind
    kind=$(tool_kind "$name")
    if [[ -z $kind ]]; then
        printf 'error: unknown tool %s' "$name"
        return 1
    fi
    if [[ $kind != read ]]; then
        local preview
        preview=$(printf '%s' "$args" | head -c 200)
        confirm "run $name $preview" || { printf 'refused by the user'; return 1; }
    fi
    "t_$name" "$args"
}

# ------------------------------------------------------------------------------
# TRANSPORT
# ------------------------------------------------------------------------------
api_base() {
    case $PROVIDER in
        nvidia) printf '%s' "${MIRA_API_BASE:-https://integrate.api.nvidia.com/v1}" ;;
        *) printf '%s' "${MIRA_API_BASE:-}" ;;
    esac
}

api_key() {
    printf '%s' "${MIRA_API_KEY:-${NVIDIA_API_KEY:-${GEMINI_API:-}}}"
}

api_get() {
    local path=$1 base key
    base=$(api_base); key=$(api_key)
    [[ -n $base ]] || { fail "[http] MIRA_API_BASE is not set for provider $PROVIDER"; return 1; }
    local auth=()
    [[ -n $key ]] && auth=(-H "Authorization: Bearer $key")
    curl -sS --max-time 60 "${auth[@]}" "$base$path"
}

build_payload() {
    local stream_flag=$1
    check_provider || return 1
    "$PY" "$PAYLOAD" build \
        --path "$SESSION" \
        --model "$MODEL" \
        --system "$SYSTEM_PROMPT" \
        --tools-file "$TOOL_SPECS" \
        --stream "$stream_flag" \
        --max-tokens "$MAX_TOKENS" \
        --temperature "$TEMPERATURE" \
        --effort "$EFFORT"
}

check_provider() {
    case $PROVIDER in
        nvidia) return 0 ;;
        gemini|antigravity)
            fail "[provider] $PROVIDER is not ported to the bash build yet."
            fail "           The PowerShell build has it; use gemma-lite.ps1 for these, or"
            fail "           set MIRA_DEFAULT_PROVIDER=nvidia and MIRA_API_BASE=<openai-compatible endpoint>."
            return 1
            ;;
        *) return 0 ;;
    esac
}

# Explain the reason a transport call failed, by the budget or layer that fired.
explain_curl() {
    local rc=$1
    case $rc in
        0) return 0 ;;
        28) fail "[budget] the stream went quiet or ran long: idle ${IDLE_SEC}s (\$MIRA_STREAM_IDLE_SEC), total ${TOTAL_SEC}s (\$MIRA_HTTP_TOTAL_SEC)" ;;
        6) fail "[net] could not resolve the provider host" ;;
        7) fail "[net] could not connect to the provider host" ;;
        35) fail "[net] TLS handshake failed (a filtered network looks exactly like this)" ;;
        130) printf '\n[interrupted]\n' ;;
        *) fail "[net] curl exited $rc" ;;
    esac
    return 1
}

stream_call() {
    local body=$1 events=$2 base key headers
    base=$(api_base); key=$(api_key); headers="$STATE_DIR/last_headers.txt"
    mkdir -p -- "$STATE_DIR"
    local auth=()
    [[ -n $key ]] && auth=(-H "Authorization: Bearer $key")
    LAST_REQUEST_NOTE="POST $base/chat/completions (stream, idle ${IDLE_SEC}s, total ${TOTAL_SEC}s)"
    # The body goes to a file rather than into the pipe: then PIPESTATUS[0] is curl and
    # PIPESTATUS[1] is the filter, and a failed request can be read back afterwards.
    printf '%s' "$body" > "$STATE_DIR/last_body.json"
    curl -sS -N --no-buffer \
        --speed-limit 1 --speed-time "$IDLE_SEC" --max-time "$TOTAL_SEC" \
        -D "$headers" \
        "${auth[@]}" -H 'Content-Type: application/json' --data-binary "@$STATE_DIR/last_body.json" \
        "$base/chat/completions" 2>"$STATE_DIR/last_curl_err.txt" \
        | "$PY" "$STREAMF" --events "$events" --live 1 --colour "$COLOUR" \
            --show-reasoning "${MIRA_SHOW_REASONING:-1}"
    local rc=${PIPESTATUS[0]} filter_rc=${PIPESTATUS[1]}
    explain_curl "$rc" || return 1
    local status
    status=""
    if [[ -f $headers ]]; then
        local _proto
        read -r _proto status _ < <(head -n 1 "$headers")
    fi
    if [[ ${status:-0} =~ ^[0-9]+$ ]] && (( status >= 400 )); then
        fail "[http] the provider returned $status"
        [[ -s $STATE_DIR/last_curl_err.txt ]] && head -c 400 "$STATE_DIR/last_curl_err.txt" >&2
        return 1
    fi
    if (( filter_rc == 2 )); then
        fail "[stream] the provider accepted the request but sent no events"
        return 1
    fi
    (( filter_rc == 0 )) || return 1
    return 0
}

blocking_call() {
    local body=$1 events=$2 base key
    base=$(api_base); key=$(api_key)
    LAST_REQUEST_NOTE="POST $base/chat/completions (blocking, total ${TOTAL_SEC}s)"
    local auth=()
    [[ -n $key ]] && auth=(-H "Authorization: Bearer $key")
    local raw
    printf '%s' "$body" > "$STATE_DIR/last_body.json"
    raw=$(curl -sS --max-time "$TOTAL_SEC" \
        "${auth[@]}" -H 'Content-Type: application/json' --data-binary "@$STATE_DIR/last_body.json" \
        "$base/chat/completions" 2>"$STATE_DIR/last_curl_err.txt")
    local rc=$?
    explain_curl "$rc" || return 1
    printf '%s' "$raw" | "$PY" "$PAYLOAD" extract > "$events"
    local erc=$?
    if (( erc != 0 )); then
        fail "[http] the provider answer could not be used"
        head -c 400 "$STATE_DIR/last_curl_err.txt" >&2
        return 1
    fi
    return 0
}

# --- event document helpers
ev_get() {
    "$PY" -c 'import sys
def _emit(*a, **k):
    sys.stdout.buffer.write(("".join(str(x) for x in a) + k.get("end", chr(10))).encode("utf-8", "replace"))
import json,sys
d=json.load(open(sys.argv[1]))
_emit(d.get(sys.argv[2]) or "")' "$1" "$2"
}

ev_calls_tsv() {
    "$PY" -c 'import sys
def _emit(*a, **k):
    sys.stdout.buffer.write(("".join(str(x) for x in a) + k.get("end", chr(10))).encode("utf-8", "replace"))
import json,sys
d=json.load(open(sys.argv[1]))
for c in d.get("tool_calls") or []:
    a=c.get("arguments")
    a=a if isinstance(a,str) else json.dumps(a)
    _emit("%s\t%s\t%s" % (c.get("id",""), c.get("name",""), a.replace("\n"," ")))' "$1"
}

ev_calls_openai() {
    "$PY" -c 'import sys
def _emit(*a, **k):
    sys.stdout.buffer.write(("".join(str(x) for x in a) + k.get("end", chr(10))).encode("utf-8", "replace"))
import json,sys
d=json.load(open(sys.argv[1]))
out=[]
for c in d.get("tool_calls") or []:
    a=c.get("arguments")
    out.append({"id":c.get("id",""),"type":"function","function":{"name":c.get("name",""),"arguments":a if isinstance(a,str) else json.dumps(a)}})
_emit(json.dumps(out))' "$1"
}

# ------------------------------------------------------------------------------
# TURN
# ------------------------------------------------------------------------------
send_turn() {
    local user_text=$1
    "$PY" "$PAYLOAD" append --path "$SESSION" --role user --content "$user_text"
    local round=0 events text calls result tmp
    while (( round < MAX_ROUNDS )); do
        round=$((round + 1))
        local streamed=0
        [[ $STREAM == 1 ]] && streamed=1
        local body
        body=$(build_payload "$([[ $streamed == 1 ]] && echo 1 || echo 0)") || return 1
        if (( DRY_RUN )); then
            printf '%s\n' "$body" | "$PY" -m json.tool
            return 0
        fi
        events="$STATE_DIR/events.json"
        rm -f "$events"
        if (( streamed )); then
            stream_call "$body" "$events" || return 1
            text=$(ev_get "$events" text)
        else
            blocking_call "$body" "$events" || return 1
            text=$(ev_get "$events" text)
            [[ -n $text ]] && printf '%s\n' "$text"
        fi
        calls=$(ev_calls_tsv "$events")
        "$PY" "$PAYLOAD" append-assistant --path "$SESSION" --text "$text" \
            --tool-calls "$(ev_calls_openai "$events")"
        [[ -z $calls ]] && break
        while IFS=$'\t' read -r id name args; do
            [[ -z $name ]] && continue
            printf '%s→ %s%s\n' "$C_DIM" "$name" "$C_OFF" >&2
            result=$(run_tool "$name" "$args" 2>&1) || true
            # One line per call, whatever the outcome. A refusal or a timeout that only
            # reaches the model leaves the user wondering why nothing happened.
            printf '%s[%s: %s]%s\n' "$C_DIM" "$name" "$(printf '%s' "$result" | head -n 1 | head -c 120)" "$C_OFF" >&2
            tmp=$(mktemp)
            printf '%s' "$result" > "$tmp"
            "$PY" "$PAYLOAD" append-tool --path "$SESSION" \
                --call-id "${id:-call_$(date +%s%N)}" --name "$name" --content-file "$tmp"
            rm -f "$tmp"
        done <<< "$calls"
    done
    if (( round >= MAX_ROUNDS )); then
        warn "[tools] stopped after $MAX_ROUNDS rounds (\$MIRA_MAX_TOOL_ROUNDS)"
    fi
    return 0
}

dispatch() {
    local line=$1 name rest handler
    name=${line%% *}
    rest=${line#"$name"}
    rest=${rest# }
    handler="c_$(cmd_name_of "$name")"
    if ! cmd_lookup "$name" >/dev/null; then
        fail "unknown command: $name  (.help lists them)"
        return 1
    fi
    if ! declare -F "$handler" >/dev/null; then
        fail "$name is documented but has no handler - that is a build bug, not your typo"
        return 1
    fi
    # shellcheck disable=SC2086
    "$handler" $rest
}

# ------------------------------------------------------------------------------
# SELF TEST - the checks that would have caught the drift in the PowerShell tree
# ------------------------------------------------------------------------------
self_test() {
    local pass=0 failn=0
    check() {
        local name=$1; shift
        if "$@" >/dev/null 2>&1; then
            printf '  ok    %s\n' "$name"; pass=$((pass + 1))
        else
            printf '  %sFAIL%s  %s\n' "$C_RED" "$C_OFF" "$name"; failn=$((failn + 1))
        fi
    }
    printf '\ngemma.sh self test  -  %s\n' "$GEMMA_BUILD"

    check "python payload helper compiles" "$PY" -m py_compile "$PAYLOAD"
    check "python stream helper compiles" "$PY" -m py_compile "$STREAMF"
    check "tool spec file is valid JSON" "$PY" -m json.tool "$TOOL_SPECS"

    # Registry vs declarations, both directions: the PowerShell contract test that
    # catches "the model was told about a tool nothing dispatches".
    local missing=0 spec name
    while IFS= read -r spec; do
        [[ -z $spec ]] && continue
        [[ -n $(tool_kind "$spec") ]] || { printf '  %sspec without a kind: %s%s\n' "$C_RED" "$spec" "$C_OFF"; missing=1; }
        declare -F "t_$spec" >/dev/null || { printf '  %sspec without a handler: %s%s\n' "$C_RED" "$spec" "$C_OFF"; missing=1; }
    done < <("$PY" "$PAYLOAD" spec-names --tools-file "$TOOL_SPECS")
    check "every declared tool has a kind and a handler" test "$missing" -eq 0

    # Every command row has a handler, and every handler is a row.
    local rowcmd undocumented=0 documented_missing=0
    while IFS='|' read -r rowcmd _use _desc; do
        [[ -z $rowcmd ]] && continue
        declare -F "c_$(cmd_name_of "$rowcmd")" >/dev/null || documented_missing=1
    done < <(cmd_rows)
    check "every documented command has a handler" test "$documented_missing" -eq 0
    local asdot
    for name in $(compgen -A function | grep '^c_'); do
        asdot=".$(cmd_name_of "${name#c_}")"; asdot=${asdot//_/-}
        # .q is one letter; reconstruct those by hand is not worth it.
        [[ $asdot == ._q ]] && continue
        cmd_lookup "$asdot" >/dev/null || undocumented=1
    done
    check "every handler is documented" test "$undocumented" -eq 0

    # Payload construction is real JSON with the model and tools in it.
    local tmpdir body
    tmpdir=$(mktemp -d)
    "$PY" "$PAYLOAD" init --path "$tmpdir/s.json" --model "test/model" --provider nvidia
    "$PY" "$PAYLOAD" append --path "$tmpdir/s.json" --content "hi"
    body=$("$PY" "$PAYLOAD" build --path "$tmpdir/s.json" --model "test/model" \
        --system "sys" --tools-file "$TOOL_SPECS" --stream 1)
    check "request body is valid JSON" bash -c "printf '%s' '$body' | '$PY' -m json.tool >/dev/null"
    check "request body carries the model" bash -c 'case "$1" in *test/model*) exit 0;; *) exit 1;; esac' _ "$body"
    check "request body carries the tools" bash -c 'case "$1" in *read_file*) exit 0;; *) exit 1;; esac' _ "$body"

    # Transcript repair: two orphan results and one unanswered call.
    "$PY" - "$tmpdir/r.json" <<'PY'
import json, sys
doc = {"messages": [
    {"role": "user", "content": "a"},
    {"role": "tool", "tool_call_id": "orphan", "content": "x"},
    {"role": "assistant", "content": "", "tool_calls": [{"id": "c1", "type": "function",
        "function": {"name": "read_file", "arguments": "{}"}}]},
    {"role": "user", "content": "b"},
]}
json.dump(doc, open(sys.argv[1], "w"))
PY
    "$PY" "$PAYLOAD" repair --path "$tmpdir/r.json" >/dev/null
    check "repair drops the orphan tool result" bash -c "'$PY' -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if not [m for m in d[\"messages\"] if m.get(\"role\")==\"tool\" and m.get(\"tool_call_id\")==\"orphan\"] else 1)' '$tmpdir/r.json'"
    check "repair stubs the unanswered call" bash -c "'$PY' -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if [m for m in d[\"messages\"] if m.get(\"tool_call_id\")==\"c1\"] else 1)' '$tmpdir/r.json'"

    # Tools that touch disk really touch disk - called directly, because that is
    # where they live.
    printf 'hello\nthere\n' > "$tmpdir/t.txt"
    check "read_file returns the file" bash -c '[[ "$1" == *there* ]]' _ "$(t_read_file "{\"path\":\"$tmpdir/t.txt\"}")"
    check "read_file bounds the lines" bash -c '[[ "$1" != *there* ]]' _ "$(t_read_file "{\"path\":\"$tmpdir/t.txt\",\"limit\":1}")"
    t_write_file "{\"path\":\"$tmpdir/w.txt\",\"content\":\"a\\nb\\n\"}" >/dev/null
    local written
    written=$(wc -c < "$tmpdir/w.txt"); written=${written//[[:space:]]/}
    check "write_file keeps the bytes exactly" test "$written" = "4"
    t_write_file "{\"path\":\"$tmpdir/w2.txt\",\"content\":\"aaa\"}" >/dev/null
    check "edit_file applies a unique edit" bash -c '[[ "$1" == *edited* ]]' _ "$(t_edit_file "{\"path\":\"$tmpdir/w2.txt\",\"old_text\":\"aaa\",\"new_text\":\"bbb\"}")"
    check "edit_file wrote the new text" bash -c '[[ "$(cat "$1")" == bbb ]]' _ "$tmpdir/w2.txt"
    printf 'x\nx\n' > "$tmpdir/dup.txt"
    if t_edit_file "{\"path\":\"$tmpdir/dup.txt\",\"old_text\":\"x\",\"new_text\":\"y\"}" >/dev/null 2>&1; then
        printf '  %sFAIL%s  edit_file refuses a non-unique match\n' "$C_RED" "$C_OFF"; failn=$((failn + 1))
    else
        printf '  ok    edit_file refuses a non-unique match\n'; pass=$((pass + 1))
    fi
    check "run_shell reports the exit code" bash -c '[[ "$1" == *"exit code: 0"* ]]' _ "$(t_run_shell "{\"command\":\"echo hi\"}")"
    check "run_shell reports a failure" bash -c '[[ "$1" == *"exit code: 3"* ]]' _ "$(t_run_shell "{\"command\":\"exit 3\"}")"
    check "grep finds a string" bash -c '[[ "$1" == *there* ]]' _ "$(t_grep "{\"pattern\":\"there\",\"path\":\"$tmpdir\"}")"
    check "glob finds a file" bash -c '[[ "$1" == *t.txt* ]]' _ "$(t_glob "{\"pattern\":\"*.txt\",\"path\":\"$tmpdir\"}")"

    rm -rf "$tmpdir"
    printf '\n%d passed, %d failed\n\n' "$pass" "$failn"
    (( failn == 0 ))
}

# ------------------------------------------------------------------------------
# ENTRY
# ------------------------------------------------------------------------------
PROMPT_TEXT=""
EXPLAIN_TEXT=""
DRY_RUN=0
RESUME=0
JSON_OUT=0
WANT_SELF_TEST=0

usage() {
    cat <<'USAGE'
gemma.sh - bash port of the gemma CLI (portable core)

usage: gemma.sh [options]
  -p, --prompt TEXT   one-shot: send TEXT, print the answer, exit
  -e, --explain TEXT  one-shot: ask for a command only, do not run it
      --model NAME    override the model for this run
      --provider NAME override the provider (nvidia only, for now)
      --dry-run       print the request that would be sent, send nothing
      --resume        continue the last session
      --json          machine output: no banner, no colour
      --self-test     run the built-in checks and exit
  -h, --help          this text

Interactive commands are listed by .help. Knobs are environment variables with
the same names as the PowerShell build (MIRA_*), plus GEMMA_STATE_DIR.
USAGE
}

parse_args() {
    while (($#)); do
        case $1 in
            -p|--prompt) PROMPT_TEXT=${2:-}; shift 2 ;;
            -e|--explain) EXPLAIN_TEXT=${2:-}; shift 2 ;;
            --model) MODEL=${2:-}; shift 2 ;;
            --provider) PROVIDER=${2:-}; shift 2 ;;
            --dry-run) DRY_RUN=1; shift ;;
            --resume) RESUME=1; shift ;;
            --json) JSON_OUT=1; shift ;;
            --self-test) WANT_SELF_TEST=1; shift ;;
            -h|--help) usage; c_help; exit 0 ;;
            *) die "unknown option: $1 (try --help)" ;;
        esac
    done
}

main() {
    parse_args "$@"
    need_tools
    mkdir -p -- "$STATE_DIR"

    if (( WANT_SELF_TEST )); then
        self_test
        exit $?
    fi

    if (( ! RESUME )) && [[ ! -s $SESSION ]]; then
        "$PY" "$PAYLOAD" init --path "$SESSION" --model "$MODEL" --provider "$PROVIDER"
    fi

    if (( ! JSON_OUT )); then
        # stderr, not stdout: `-p` output must be pipeable. The banner is for the human,
        # the answer is for the pipe.
        dim "gemma bash $GEMMA_BUILD  |  $PROVIDER  |  $MODEL  |  .help for commands" >&2
    fi

    if [[ -n $EXPLAIN_TEXT ]]; then
        PROMPT_TEXT="Return only the best ready-to-run bash command for this request, no prose, no fences: $EXPLAIN_TEXT"
    fi
    if [[ -n $PROMPT_TEXT ]]; then
        # A one-shot command is convenient for scripting and for tests; it does not
        # start a turn.
        if [[ $PROMPT_TEXT == .* ]]; then
            dispatch "$PROMPT_TEXT"
            exit $?
        fi
        send_turn "$PROMPT_TEXT"
        exit $?
    fi

    trap 'printf "\n"; exit 130' INT
    local line
    while :; do
        printf '%s> %s' "$C_CYAN" "$C_OFF"
        if ! IFS= read -r line; then
            printf '\n'
            break
        fi
        [[ -z $line ]] && continue
        if [[ $line == .* ]]; then
            dispatch "$line"
            continue
        fi
        send_turn "$line"
    done
}

main "$@"

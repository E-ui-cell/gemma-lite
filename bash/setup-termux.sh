#!/usr/bin/env bash
# One-time setup for Termux. Idempotent: running it twice changes nothing twice.
#
# It installs the two packages gemma.sh actually needs, puts `gemma` on PATH, and
# writes an environment block into ~/.bashrc between markers, so a later edit of yours
# above or below it survives.
#
# Nothing here is required to run gemma.sh - `bash gemma.sh` works from any directory.
# This exists because on a phone, typing a path every time is the difference between
# using a tool and not using it.
set -uo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DRY=0
[[ ${1:-} == --dry-run ]] && DRY=1

say() { printf '%s\n' "$*"; }
do_it() {
    if (( DRY )); then
        say "would run: $*"
    else
        "$@"
    fi
}

if [[ -z ${TERMUX_VERSION:-} && ! -d /data/data/com.termux ]]; then
    say "This is for Termux/Android. On $(uname -s 2>/dev/null || echo 'this system') the script needs"
    say "bash, curl and python3 from your package manager, and then: bash gemma.sh"
    exit 0
fi

PREFIX_DIR=${PREFIX:-/data/data/com.termux/files/usr}

# ---------------------------------------------------------------- 1. packages
missing=()
command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1 || missing+=(python)
command -v curl >/dev/null 2>&1 || missing+=(curl)
if ((${#missing[@]})); then
    say "installing: ${missing[*]}"
    do_it pkg install -y "${missing[@]}"
else
    say "packages: python and curl already present"
fi

# ---------------------------------------------------------------- 2. PATH entry
link_dir="$PREFIX_DIR/bin"
if [[ ! -w $link_dir ]]; then
    link_dir="$HOME/.local/bin"
    mkdir -p -- "$link_dir"
fi
if (( DRY )); then
    say "would link: $link_dir/gemma -> $HERE/gemma.sh"
else
    ln -sf -- "$HERE/gemma.sh" "$link_dir/gemma"
    say "linked: $link_dir/gemma -> $HERE/gemma.sh"
fi

# ---------------------------------------------------------------- 3. ~/.bashrc
RC="$HOME/.bashrc"
MARK_BEGIN="# >>> gemma bash port >>>"
MARK_END="# <<< gemma bash port <<<"
if [[ -f $RC ]] && grep -qF "$MARK_BEGIN" "$RC"; then
    say "bashrc: block already present, left alone"
else
    say "bashrc: adding the environment block (API key left empty - fill it in)"
    block="$MARK_BEGIN
# gemma.sh (bash port). Fill in the key, then: gemma
export MIRA_DEFAULT_PROVIDER=nvidia
export MIRA_DEFAULT_MODEL=nvidia/nemotron-3.5-super-vl-120b-a12b
export MIRA_API_KEY=
# ~/.local/bin is where this script links gemma when PREFIX/bin is not writable
export PATH=\"\$HOME/.local/bin:\$PATH\"
$MARK_END"
    if (( DRY )); then
        say "would append to $RC:"
        printf '%s\n' "$block"
    else
        printf '\n%s\n' "$block" >> "$RC"
    fi
fi

# ---------------------------------------------------------------- 4. report
say ""
if (( ! DRY )); then
    "$HERE/gemma.sh" -p .doctor || true
fi
say "next:"
say "  1. edit ~/.bashrc and set MIRA_API_KEY"
say "  2. . ~/.bashrc   (or open a new session)"
say "  3. termux-setup-storage     only if you want gemma to read shared storage"
say "  4. termux-wake-lock         before a long turn, then termux-wake-unlock"
say "  5. gemma"

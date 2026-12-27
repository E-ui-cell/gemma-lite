# bash/ — a bash port of the portable core

The PowerShell build is the product: it runs on Windows 7 SP1, PowerShell 5.1, with
nothing installed, and it can drive the machine. None of that survives a port to bash,
and it was never the point of this directory.

What is here is the half that is not about Windows: **transport, the tool loop, the
session document, and the commands.** It runs on any box with bash, curl and python3,
and it can be tested without a key, a network or a model — which is something the
PowerShell tree could never claim from this side.

```
gemma.sh            the CLI: knobs, commands, tools, transport, turn loop
payload.py          session store + request bodies + transcript repair (JSON lives here)
stream_filter.py    SSE reader: prints the answer as it arrives, leaves an event document
tool_specs.json     tool declarations sent to the model - one source of truth for the registry
tests/mock_server.py  fake OpenAI-compatible provider, deterministic by prompt
tests/smoke.sh      end-to-end tests against the mock
setup-termux.sh     one-time Android setup: packages, PATH link, ~/.bashrc block
```

Requires **bash, curl and python3**. Deliberately nothing else: no awk, sed, find,
stat, tr or seq anywhere in the code path — a phone userland may not have them, and
each was removed rather than assumed. `tests/smoke.sh` fails the build if one comes
back.

## Run it

```bash
export MIRA_DEFAULT_PROVIDER=nvidia
export MIRA_API_KEY=...                 # or NVIDIA_API_KEY / GEMINI_API
./bash/gemma.sh                         # interactive; .help lists the commands
./bash/gemma.sh -p "what is in this dir?"   # one-shot, stdout is just the answer
./bash/gemma.sh -p "hello" --dry-run    # print the request, send nothing
./bash/gemma.sh --self-test             # structural checks
./bash/tests/smoke.sh                   # end-to-end against the mock provider
```

## Consoles that are not ptys (Git Bash, cmd, Clink, some Android terminals)

Two things were wrong for these, both found by looking at a screenshot rather than by reasoning:

- **Colour was decided by `isatty()`.** A Windows console *is* a tty and does not process
  ANSI, so the escape bytes appear as literal `←[2m` in the middle of the answer. Colour is
  now a platform judgement: `auto` is **off** on MSYS/Cygwin/`Windows_NT`, on dumb or missing
  `TERM`, and on `NO_COLOR`; on everywhere else in a tty it is on.

  ```
  .color on        # or GEMMA_COLOR=1 when starting
  .color off
  .color           # what it currently is, and why it might be off
  ```

  Terminals that declare ANSI support are believed: `ConEmuANSI=ON` (ConEmu), `WT_SESSION`
  (Windows Terminal), `TERM_PROGRAM=mintty`, `ANSICON`. So ConEmu gets colour automatically
  and a bare Git Bash window does not.

- **The stream was read as text, not as UTF-8 bytes.** `for line in sys.stdin` decodes with
  the machine's locale — cp1251 on a Russian Windows — so a valid emoji arrived as mojibake
  (`рџ„`) and a truncated multi-byte sequence arrived as a lone surrogate, which `json.dump`
  then refused to write: `UnicodeEncodeError: 'utf-8' codec can't encode character '\udc98'`.
  SSE is UTF-8 by specification, so the reader now iterates `sys.stdin.buffer`, decodes with
  `errors="replace"`, and writes request bodies and event documents as UTF-8 bytes regardless
  of the console. `payload.py` scrubs surrogates before any save, and `gemma.sh` exports
  `PYTHONUTF8=1`. A console that cannot render a character now gets `?` instead of a traceback.

- **Reasoning was streamed to stderr while the answer went to stdout.** On a real pty that
  looks fine. On a console without one the streams interleave mid-word and the answer arrives
  one token per line. The reader now writes one stream, in order: the answer as it arrives,
  then the reasoning as a single block (`[thoughts] ...`, dimmed only when colour is on).
  `MIRA_SHOW_REASONING=0` drops it entirely.

## On Android (Termux)

```bash
pkg install python curl          # both are usually already there
cd ~/gemma-lite/bash && bash setup-termux.sh
# then edit ~/.bashrc: set MIRA_API_KEY, . ~/.bashrc
gemma
```

`setup-termux.sh` is idempotent — it installs what is missing, links `gemma` into
`$PREFIX/bin` (or `~/.local/bin`), and writes one marked block into `~/.bashrc`
without touching anything outside the markers. `--dry-run` shows it first.

On a phone, three things are worth knowing:

- `.doctor` answers "why doesn't it work" in one screen: platform, missing tools,
  whether the state directory is writable, whether a key was found and where from.
- `termux-wake-lock` before a long turn. Android kills background processes, and a
  turn that is killed mid-stream looks exactly like a provider that stopped talking.
- `termux-setup-storage` if you want the file tools to reach `/sdcard`. Without it
  they can only see Termux's own home.

The state directory defaults to `~/.gemma/bash` inside Termux's private home; set
`GEMMA_STATE_DIR` to put sessions somewhere else.

## Port map

| PowerShell build | here | note |
| --- | --- | --- |
| SSE streaming, idle/total budgets, named failure | **ported** | `curl --speed-time` + a python reader; the message names the budget |
| blocking transport | **ported** | same event document, so the turn loop does not care which ran |
| tool loop + approval gate | **ported** | read tools run free; write/exec ask unless `.auto` |
| read_file, read_files, write_file, edit_file, grep, glob | **ported** | `edit_file` refuses a non-unique match rather than guessing |
| run_powershell | **became `run_shell`** | bounded child with timeout and a real exit code |
| get_current_datetime | **ported** | |
| `.help`, `.model`, `.models`, `.tools`, `.stats`, `.debug`, `.doctor`, `.color`, `.sse`, `.effort`, `.auto/.ask`, `.retry`, `.clear`, `.save` | **ported** | `.models` cached on disk with a TTL |
| session document, `--resume`, repair pass | **ported** | repair drops orphan tool results and stubs unanswered calls |
| env knobs (`MIRA_*`) | **ported** | bash reads the environment, so overrides are the same names |
| gemini / antigravity provider | **not ported** | refuses with a message naming the alternative |
| web_search, screen capture, UIAutomation, registry, WPF dialogs | **cannot port** | Win32 APIs; the reason the product stays PowerShell |
| per-command Tab completion | **not ported** | `read -e` cannot take a custom completion spec; faking it would be the same lie as the old PS chain |

## Two rules carried over, because each cost a real bug

1. **One source of truth per fact.** The `.help` table drives the help text, the
   dispatcher *and* the self test: a documented command with no handler, or a handler
   with no row, fails `.self-test`. `tool_specs.json` is the same idea for tools — a
   declaration with no handler fails too. The PowerShell tree had a completion list
   copied from a help table; the copies drifted and `.models refresh` stopped completing.
2. **A number that cannot change is not a measurement.** `.stats` prints `~tokens
   (estimate, chars/4)` and says so. `.debug` reports the budgets that are actually in
   force and the last request that was actually made.

## Tests

`./tests/smoke.sh` starts `tests/mock_server.py` on 127.0.0.1 and asserts: streaming and
blocking answers, the tool loop (the tool result really reaches the provider), transcript
repair, the idle budget being named, an exec tool being refused with no terminal — proven
by the canary file the refused command would have created never appearing.

41 checks in the smoke run (six portability guards, seven rendering checks, seven encoding
checks), 21 in `--self-test`,
no network, no key. The smoke suite also passes with a minimal `PATH` containing only
bash, curl and python3 plus core utilities — which is the closest thing to a
Termux boot this sandbox can emulate.

## What this is not

A replacement for `gemma-lite.ps1` / `gemma.ps1`. No Windows 7, no PowerShell 5.1
semantics, no machine control, and the providers are not all here. It is a second
implementation of the portable part, kept honest by tests that can run anywhere — useful
as a reference when merging clones, and as a place where the transport and tool-loop
logic can be exercised in seconds.

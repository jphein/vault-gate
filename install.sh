#!/bin/bash
# Install vault-gate: symlink scripts into ~/.claude/scripts/ and register
# the PreToolUse-Bash hook in ~/.claude/settings.local.json.
# Idempotent — safe to re-run.
#   install.sh          install or update (VAULT_GATE_REPOINT_SHARED=1: also move a synced ~/.claude's links)
#   install.sh --check  read only: do the installed copies, links and hook match this checkout's HEAD?
#                       exit 0 yes | 1 drift | 3 no drift, but the shared links still wait for the repoint
#   install.sh --print-hook [shared]   the exact hook command install registers (shared: the form a synced
#                       settings.json uses, naming the ~/.claude/scripts links); --check accepts only these two
set -euo pipefail
case "${1:-}" in
    "") MODE=install ;;
    --check) MODE=check ;;
    --print-hook) MODE=print ;;
    *) echo "usage: install.sh [--check | --print-hook [shared]]" >&2; exit 2 ;;
esac

# hook_cmd DIR: the PreToolUse-Bash hook, one line of POSIX sh, finding the matcher and the gate in DIR (text, expanded
# when the hook runs). The matcher answers TRIP + exit 0 or PASS + exit 1; only PASS + 1 lets the command through
# without the gate, read byte for byte: stdout exactly "PASS\n" (NULs mapped to \001 by tr, so none is dropped; a
# trailing x keeps $( ) from eating newlines) and nothing on stderr (its bytes counted by wc). The exit code and that
# count ride in the same capture (" <rc> <count>x"), as POSIX sh has no pipefail (xreview r1 on claude-config #417:
# a bare $( ) let "PASS\n\n", "PASS<NUL>" or PASS plus stderr through). Fd 4 (where tr writes into the capture) is
# closed for the matcher (4>&-): a matcher that malfunctions cannot put PASS there past both filters (xreview r1 on
# #39). That guards against a faulty matcher, not a hostile one: a hostile matcher could open /proc/<ppid>/fd/4, or
# simply print PASS, and no check of the capture isolates the hook from it. The matcher is trusted code at a fixed path
# the user owns (xreview r2 on #39).
# Bounded (xreview r2 on #39): Claude Code's hook timeout is assumed to fail OPEN (the command may run; not shown
# otherwise), so every step the hook runs that can be held by the matcher or a process it leaves behind has a bound of
# its own. The matcher is cut at 10 s (SIGKILL at 12); tr and wc, which read its stdout and stderr, each run under
# /usr/bin/timeout -k 1 13 (SIGKILL at 14), so a child the matcher leaves holding either cannot keep the capture
# waiting, and neither is cut before the matcher's own bound. A tr that is cut (or fails) adds " cut<status>" after
# whatever it wrote, so the capture cannot equal the PASS answer and the failure line shows it (rc cut124). wc -c
# prints its count only at the end of its input (xreview r3 on #39): a wc cut while its input is still held open, as a
# child holding the matcher's stderr keeps it, prints no count, so the count field is empty and cannot read 0. A wc cut
# after EOF may still have printed 0, and that 0 is true: EOF with no bytes means the matcher's stderr was empty, so no
# wrong answer passes. Either way the gate decides. cat and jq, which read the input Claude Code writes whole and
# closes, are bounded too (vault-gate #40): cat at 3 s (SIGKILL at 4) and jq the same. A cat that is cut or fails, and a
# jq that is cut or killed by a signal (rc 124, or above 128), BLOCK (exit 2): a cut read is not the input, so neither
# exit 0 nor the gate's answer may stand on it. Anything else
# (matcher missing or unreadable, no python3 or jq, a crash, a timeout, input jq rejects) runs the gate: it decides. A gate that is missing, or fails with anything but 0 or 2, blocks (exit 2).
# Every program it starts is named by absolute path, never looked up on PATH: cat (its input), jq, and the matcher under
# env -i with an absolute timeout and python3 -I; the answer through tr and wc. Every other command word is a shell
# keyword or a builtin of both sh and bash (echo, printf, [, return, exit); tests/install.sh checks that no other bare
# word stands at a command position. The gate runs as /bin/bash -p with BASH_ENV, ENV, SHELLOPTS and BASHOPTS removed, so
# no startup file and no exported function or option runs before its first line (bash --norc does not stop BASH_ENV).
# Not covered here: the shell Claude Code runs this line in reads its own environment first (install.sh --check
# refuses a BASH_ENV, ENV, SHELLOPTS, BASHOPTS or exported function in the environment it runs in).
HOOK_TEMPLATE="$(cat <<'HOOK'
I="$(/usr/bin/timeout -k 1 3 /usr/bin/cat)" || { echo "BLOCKED: vault-gate: the hook input did not end within 3 s, or could not be read; refusing a command that may run bw (fail closed)." >&2; exit 2; }; L="@DIR@"; g() { if [ ! -f "$L/vault-gate.sh" ]; then echo "BLOCKED: vault-gate: $L/vault-gate.sh is missing; refusing a command that may run bw (fail closed)." >&2; return 2; fi; /usr/bin/env -u BASH_ENV -u ENV -u SHELLOPTS -u BASHOPTS /bin/bash -p "$L/vault-gate.sh" </dev/null; s=$?; if [ "$s" -ne 0 ] && [ "$s" -ne 2 ]; then echo "BLOCKED: vault-gate.sh failed (rc $s); refusing a command that may run bw (fail closed)." >&2; return 2; fi; return "$s"; }; N="$(printf '\nx')"; N="${N%x}"; C="$(printf '%s' "$I" | /usr/bin/timeout -k 1 3 /usr/bin/jq -r '.tool_input.command // ""')"; j=$?; if [ "$j" -eq 124 ] || [ "$j" -gt 128 ]; then echo "BLOCKED: vault-gate: jq was cut or killed (rc $j) reading the hook input; refusing a command that may run bw (fail closed)." >&2; exit 2; fi; if [ "$j" -eq 0 ]; then A="$( { E="$( { { printf '%s' "$C" | /usr/bin/env -i /usr/bin/timeout -k 2 10 /usr/bin/python3 -I "$L/vault-gate-match.py" 4>&-; printf ' %s' "$?"; } | { /usr/bin/timeout -k 1 13 /usr/bin/tr '\000' '\001' || printf ' cut%s' "$?"; } >&4; } 2>&1 | /usr/bin/timeout -k 1 13 /usr/bin/wc -c)"; printf ' %s' "$E"; } 4>&1; printf x)"; t="${A% *}"; r="${t##* }"; else A=""; r=99; fi; if [ "$A" = "PASS$N 1 0x" ]; then exit 0; fi; if [ "$A" != "TRIP$N 0 0x" ]; then echo "vault-gate: the matcher failed (rc $r); fail closed: the gate decides" >&2; fi; g
HOOK
)"
hook_cmd() { printf '%s\n' "${HOOK_TEMPLATE//@DIR@/$1}"; }
HOOK_INSTALLED="$(hook_cmd '$HOME/.local/lib/vault-gate')"
HOOK_SHARED="$(hook_cmd '$HOME/.claude/scripts')"
# the whole hook entry is {"type": "command", "command": <one of the two>, "timeout": HOOK_TIMEOUT}: a synchronous command
# hook (no "async"). Claude Code reads a command hook's "timeout" in SECONDS (130000 here before #38 was ~36 h: a hung
# gate held the session that long). It has to outlast the longest wait the hook can legitimately hold a command, or
# Claude Code cuts the gate short mid-unlock. That wait, every bounded step at its bound (tests/install.sh reads each
# constant from the source and checks the sum against HOOK_WAIT_BOUND):
#      8  the hook's input: cat under /usr/bin/timeout -k 1 3 (4), then jq under the same (4) (HOOK_TEMPLATE; #40)
#     14  the matcher's answer: the matcher under /usr/bin/timeout -k 2 10 (12), read through tr and wc, each under
#         /usr/bin/timeout -k 1 13 (14), all three at once (HOOK_TEMPLATE above); the longest of them
#      4  vault-gate.sh: the first keyring lookup, READ_BOUND 3 under timeout -k 1 (#40)
#     16  vault-gate.sh: a cached token's status, STATUS_TIMEOUT 15 under timeout -k 1
#      9  vault-gate.sh: clearing a stale token: token_clear's flock -w 5, its keyring calls by CLEAR_BOUND 5 from the
#         start (the longer of the two, 5), + 2 x (1+1) for the call crossing the deadline and the one after (#40)
#     16  vault-gate.sh: the fresh status, STATUS_TIMEOUT again
#     20  vault-gate.sh: the launch lock, flock -w 20
#      5  vault-gate.sh: loginctl, every call by SEATS_BOUND 3 from the first, + 1+1 (#40)
#     21  vault-gate.sh: the desktop probes on a headless host, each bounded as a whole: PROBE_BOUND 6 under
#         timeout -k 1 (7; ssh ConnectTimeout=4 inside it) x DESKTOPS_CAP 3 (the default list is 2: katana, wakizashi)
#      9  vault-gate.sh: opening the window there, OPEN_BOUND 8 under timeout -k 1 (ssh ConnectTimeout=6 inside it)
#      9  vault-gate.sh: filing the card, ask add under timeout -k 1 ASK_BOUND 8 (#40)
#    120  vault-gate.sh: the wait for the unlock, MAX_WAIT (by the clock). The window's 5 password attempts
#         (vault-unlock.sh MAX_ATTEMPTS) run inside it and add nothing: the gate stops at the deadline, or at once on
#         the window's "failed"
#     14  vault-gate.sh: the last poll, past the deadline: keyring 1+1, status 1+1, a stale token's clear 5 + 2 x (1+1),
#         the 1 s sleep. Each keyring/status call is bounded by the time left read as it starts (LEFT, at least 1), so
#         a poll that starts earlier ends the call crossing the deadline within 1+1 of it and adds no more
#         (tests/run.sh: a slow stale-token clear)
#    265  in all; 35 s (13 %) under the 300 s hook timeout for the steps with no bound of their own, each well under a
#         second when healthy: hostname, date, mkdir, and the tmux kill-session/new-session that start the headless
#         unlock (a tmux server that hangs there still reaches the hook timeout, which is assumed to fail open). #40
#         bounded the rest, and a step cut at its bound fails closed (tests/bounds.sh): the first keyring lookup, a
#         pre-wait clear's keyring calls and lock, loginctl, the ssh commands once connected, ask add, the hook's cat and jq.
# The overrides are CAPPED at those values, or the sum would not hold: vault-gate.sh's vg_caps holds
# VAULT_GATE_MAX_WAIT (env, 0-9999) to MAX_WAIT_CAP 120 and VAULT_GATE_STATUS_TIMEOUT (env, 1-999) to
# STATUS_TIMEOUT_CAP 15, and vg_desktops probes at most DESKTOPS_CAP 3 of REMOTE_DESKTOPS (config, any number), each
# with one line saying so; lower values are kept (tests shorten them). The derivation above is at the caps
# (tests/install.sh reads them from vault-gate.sh). Install says so too, below, for an override in its own environment.
HOOK_WAIT_BOUND=265
HOOK_TIMEOUT=300
if [ "$MODE" = print ]; then
    case "${2:-}" in
        "") printf '%s\n' "$HOOK_INSTALLED" ;;
        shared) printf '%s\n' "$HOOK_SHARED" ;;
        *) echo "usage: install.sh --print-hook [shared]" >&2; exit 2 ;;
    esac
    exit 0
fi
case "${VAULT_GATE_MAX_WAIT:-}" in ""|[0-9]|[0-9][0-9]|1[01][0-9]|120) ;;
    *) echo "NOTE  VAULT_GATE_MAX_WAIT=$VAULT_GATE_MAX_WAIT: the gate holds it to 120 s (the hook's ${HOOK_TIMEOUT} s timeout allows no more)" ;; esac
case "${VAULT_GATE_STATUS_TIMEOUT:-}" in ""|[1-9]|1[0-5]) ;;
    *) echo "NOTE  VAULT_GATE_STATUS_TIMEOUT=$VAULT_GATE_STATUS_TIMEOUT: the gate holds it to 15 s (the hook's ${HOOK_TIMEOUT} s timeout allows no more)" ;; esac

REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
CLAUDE_SCRIPTS="$HOME/.claude/scripts"
# Where the hook is registered: the user settings, which Claude Code reads whatever folder it starts in. The
# settings.local.json beside it is a project-local file (Claude Code 2.1.357: ".claude/settings.local.json in the folder
# Claude Code was started in"), read only by sessions started in $HOME: older installs put the hook there, and install
# takes it out.
SETTINGS="$HOME/.claude/settings.json"
LOCAL_SETTINGS="$HOME/.claude/settings.local.json"
CONFIG_DIR="$HOME/.config/vault-gate"
CONFIG_FILE="$CONFIG_DIR/config"

# Detect installs from inside a live Claude Code session. Rewriting
# ~/.claude/settings.local.json mid-session can detach the in-memory hook
# chain (Claude Code loads hooks at startup, not on file change) — so the
# very hook you just installed silently won't fire until you restart.
if [ "$MODE" = install ] && [ -n "${CLAUDE_CODE_ENTRYPOINT:-}" ] && [ -z "${VAULT_GATE_FROM_CLAUDE:-}" ]; then
    RED='\033[1;31m'; YELLOW='\033[1;33m'; RESET='\033[0m'
    {
        echo ""
        printf "${RED}╔══════════════════════════════════════════════════════════════════╗${RESET}\n"
        printf "${RED}║  WARNING: installing vault-gate from inside Claude Code          ║${RESET}\n"
        printf "${RED}╚══════════════════════════════════════════════════════════════════╝${RESET}\n"
        printf "${YELLOW}This rewrites ~/.claude/settings.local.json. Claude Code loads hooks${RESET}\n"
        printf "${YELLOW}at session start, not on file change — modifying it mid-session can${RESET}\n"
        printf "${YELLOW}detach the entire PreToolUse-Bash hook chain until you restart.${RESET}\n"
        printf "${YELLOW}You'll get the wrapper + scripts on disk, but no hook will fire in${RESET}\n"
        printf "${YELLOW}this session — including the vault-gate hook itself.${RESET}\n"
        echo ""
        printf "${YELLOW}Recommended: cancel here, restart Claude Code, then run install.sh${RESET}\n"
        printf "${YELLOW}from a fresh terminal (or set VAULT_GATE_FROM_CLAUDE=1 to skip this${RESET}\n"
        printf "${YELLOW}prompt for automation).${RESET}\n"
        echo ""
    } >&2
    if [ -t 0 ]; then
        read -r -p "Continue anyway? [y/N] " ANSWER
        case "${ANSWER:-}" in
            y|Y|yes|YES) echo "  proceeding (you opted in)" >&2 ;;
            *) echo "  aborted." >&2; exit 1 ;;
        esac
    else
        echo "  non-interactive shell — proceeding. Restart Claude Code afterward." >&2
    fi
fi

[ "$MODE" = check ] || echo ">>> Installing vault-gate from ${REPO_ROOT}..."

# 0. The wrapper is what every vault call on this host runs, so it is installed as a copy of the COMMITTED file,
# outside every synced tree (a link into a synced checkout lets any synced host change it). Checked before anything
# is written: .git does not sync, so a working file that differs from HEAD is refused.
INSTALL_DIR="$HOME/.local/lib/vault-gate"
INSTALLED="$INSTALL_DIR/bw"
WRAPPER_SRC="$REPO_ROOT/bw-wrapper.sh"
LOCAL_BIN="$HOME/.local/bin"
sha() { sha256sum < "$1" | cut -d' ' -f1; }
# ownership goes beside every mode and link check. owned PATH: the path itself (a link is not followed) is root's or
# this user's. safe_file FILE: a regular file (through a link), root's or this user's, that nobody else can write.
owned() { local o; o="$(stat -c %u -- "$1" 2>/dev/null)" && { [ "$o" = 0 ] || [ "$o" = "$(id -u)" ]; }; }
safe_file() {
    local o m
    [ -f "$1" ] && read -r o m < <(stat -L -c '%u %a' -- "$1") && { [ "$o" = 0 ] || [ "$o" = "$(id -u)" ]; } && (( (8#$m & 8#022) == 0 ))
}
# >>> chain_safe (the same text in install.sh and uninstall.sh; tests/install.sh compares them)
# chain_safe DIR [create]: every component from / down to DIR is a real directory (no link), owned by root or this
# user and not group- or world-writable (a sticky /tmp-style one included): whoever can write an ancestor can swap
# what is under it. A missing component ends the walk, or with "create" is made 0755 and then checked like the rest.
chain_safe() {
    local dir="$1" create="${2:-}" p=/ rest owner mode
    case "$dir" in
        /*) rest="${dir#/}" ;;
        *) echo "  ERROR: $dir is not an absolute path" >&2; return 1 ;;
    esac
    while :; do
        [ ! -L "$p" ] || { echo "  ERROR: $p is a symlink" >&2; return 1; }
        if [ ! -e "$p" ]; then
            [ "$create" = create ] || return 0
            install -d -m 0755 "$p" || return 1
        fi
        [ -d "$p" ] || { echo "  ERROR: $p is not a directory" >&2; return 1; }
        read -r owner mode < <(stat -c '%u %a' -- "$p") || return 1
        [ "$owner" = 0 ] || [ "$owner" = "$(id -u)" ] \
            || { echo "  ERROR: $p is owned by neither root nor this user (uid $owner)" >&2; return 1; }
        (( (8#$mode & 8#022) == 0 )) \
            || { echo "  ERROR: $p is group- or world-writable (mode $mode): 'chmod go-w $p', then run again" >&2; return 1; }
        [ -n "$rest" ] || return 0
        p="${p%/}/${rest%%/*}"
        case "$rest" in */*) rest="${rest#*/}" ;; *) rest="" ;; esac
    done
}
# <<< chain_safe
COMMIT="$(git -C "$REPO_ROOT" rev-parse --verify -q HEAD)" \
    || { echo "  ERROR: $REPO_ROOT is not a git checkout, so nothing can be verified" >&2; exit 1; }
# the hook's scripts and everything they run are installed the same way, under their own names
HELPERS=(vault-gate.sh vault-gate-match.py vault-unlock.sh vault-unlock-inline.sh vault-login.sh)
# sync_scan SCRIPTS DIR...: refuses when a DIR is in a folder Syncthing shares, and prints "shared" when SCRIPTS is
sync_scan() {
python3 -I - "$HOME" "$@" <<'PYEOF'
import os, sys, xml.etree.ElementTree as E

home, scripts, dirs = sys.argv[1], sys.argv[2], sys.argv[3:]
configs = [c for c in (home + "/.local/state/syncthing/config.xml", home + "/.config/syncthing/config.xml")
           if os.path.lexists(c)]
if not configs:
    why = os.environ.get("VAULT_GATE_SYNC_ROOTS_OK", "").strip()
    if why:
        print(f"  no Syncthing config: synced folders not checked ({why})", file=sys.stderr)
        sys.exit(0)
    sys.exit("  ERROR: no Syncthing config found, so the synced folders are unknown: nothing installed "
             "(VAULT_GATE_SYNC_ROOTS_OK=<reason> installs anyway)")
for config in configs:
    try:
        folders = E.parse(config).getroot().findall("folder")   # not <defaults><folder>
    except (OSError, E.ParseError):
        sys.exit(f"  ERROR: cannot read {config}: nothing installed")
    for folder in folders:
        path = folder.get("path", "")
        if not path:
            continue
        path = home + path[1:] if path == "~" or path.startswith("~/") else os.path.join(home, path)
        root = os.path.realpath(path)
        for d in dirs:
            if os.path.commonpath([root, os.path.realpath(d)]) == root:
                sys.exit(f"  ERROR: {d} is inside the synced folder {root} ({config}): nothing installed")
        if os.path.commonpath([root, os.path.realpath(scripts)]) == root:
            print("shared")
PYEOF
}
# the other name login shells try first (claude-config's install-bw-path.sh): per host, repointed when it exists
ALT_DIR="$HOME/.local/share/vault-gate/bin"
# older installs and claude-config link into this place, wherever this run's checkout is
LEGACY_ROOT="$HOME/Projects/vault-gate"
# from_checkout LINK_TARGET SOURCE: it is this checkout's SOURCE, or the usual one's
from_checkout() { [ "$1" = "$REPO_ROOT/$2" ] || [ "$1" = "$(realpath -m "$REPO_ROOT/$2")" ] || [ "$1" = "$LEGACY_ROOT/$2" ]; }
# the health check reads the cached session token, so it too runs from copies: the scripts beside the others, and its
# units as files of their own (no ~/.claude link names these, so they take no part in the shared repoint)
TIMED=(check-cli-state.sh cli-lock.sh)
UNIT_DIR="$HOME/.config/systemd/user"
UNITS=(vault-cli-state.service vault-cli-state.timer)
UNIT_EXEC='ExecStart=/usr/bin/bash %h/.local/lib/vault-gate/check-cli-state.sh'
WANTS="$UNIT_DIR/timers.target.wants/vault-cli-state.timer"
DROPINS=("$UNIT_DIR/vault-cli-state.service.d" "$UNIT_DIR/vault-cli-state.timer.d")
# every host that shares ~/.claude and uses the vault; the shared links move only when each has the copies
VAULT_HOSTS=(familiar katana serialhub)
NAMES=(bw "${HELPERS[@]}")
source_of() { if [ "$1" = bw ]; then echo bw-wrapper.sh; else echo "$1"; fi; }
head_sha() { git -C "$REPO_ROOT" --no-replace-objects cat-file blob "$COMMIT:$(source_of "$1")" | sha256sum | cut -d' ' -f1; }
# "<sha|missing> <name>" per installed copy of the host it runs on: reads and hashes, runs none of them. The install
# directory gets the same checks there as here, their own text sent along: chain_safe from /, and sync_scan against
# THAT host's Syncthing folders (no readable config there: refused, as here). A failure prints "unsafe <why>" and every
# copy is reported missing. A copy counts only as a regular file, not a link, root's or the user's, with its owner's
# read and exec bits and no group or world write.
HOST_REPORT="$(declare -f chain_safe)
$(declare -f sync_scan)"'
d="$HOME/.local/lib/vault-gate"; u=$(id -u); safe=1
if ! why="$(chain_safe "$d" 2>&1)"; then safe=0; echo "unsafe $(tr "\n" " " <<<"$why")"
elif ! why="$(sync_scan "$d" "$d" 2>&1 >/dev/null)"; then safe=0; echo "unsafe $(tr "\n" " " <<<"$why")"; fi
for n in bw vault-gate.sh vault-gate-match.py vault-unlock.sh vault-unlock-inline.sh vault-login.sh; do
    o=$(stat -c %u "$d/$n" 2>/dev/null); m=$(stat -c %a "$d/$n" 2>/dev/null)
    if [ "$safe" = 1 ] && [ -f "$d/$n" ] && [ ! -L "$d/$n" ] && { [ "$o" = 0 ] || [ "$o" = "$u" ]; } \
        && (( (8#${m:-22} & 8#022) == 0 && (8#${m:-0} & 8#500) == 8#500 )); then s=$(sha256sum < "$d/$n"); echo "${s%% *} $n"; else echo "missing $n"; fi
done'
# HOSTS_LOG gets one line per host and file; returns 1 unless every one is at HEAD
HOSTS_LOG=""
hosts_ready() {
    local h n got want rc=0 report me
    me="$(hostname -s)"
    local hosts=("${VAULT_HOSTS[@]}")
    [[ " ${hosts[*]} " == *" $me "* ]] || hosts+=("$me")
    for h in "${hosts[@]}"; do
        if [ "$h" = "$me" ]; then report="$(bash -c "$HOST_REPORT" 2>/dev/null)" || report=""
        else report="$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$h" "$HOST_REPORT" 2>/dev/null)" || report=""; fi
        if [ -z "$report" ]; then
            echo "  ERROR: $h: could not be read (ssh)" >&2; rc=1; continue
        fi
        if grep -q '^unsafe ' <<<"$report"; then
            echo "  ERROR: $h: its install directory is not safe: $(sed -n 's/^unsafe //p' <<<"$report" | head -1)" >&2; rc=1
        fi
        for n in "${NAMES[@]}"; do
            got="$(awk -v n="$n" '$2 == n { print $1; exit }' <<<"$report")"
            want="$(head_sha "$n")"
            HOSTS_LOG+="$h $n ${got:-missing}"$'\n'
            if [ "$got" != "$want" ]; then
                if [ "${got:-missing}" = missing ]; then echo "  ERROR: $h: $n is missing or not a safe copy" >&2
                else echo "  ERROR: $h: $n is ${got:0:12}, HEAD has ${want:0:12} (mismatched)" >&2; fi
                rc=1
            fi
        done
    done
    return $rc
}

PATH_MARKER_BEGIN="# >>> vault-gate PATH (added by ~/Projects/vault-gate/install.sh) >>>"
PATH_MARKER_END="# <<< vault-gate PATH <<<"
# Every file a bash shell starts from: .bashrc (interactive shells), .profile (login shells, and sh), and the login
# files bash prefers to .profile when they exist. .bashrc and .profile are created when missing; .bash_profile is never
# created (it would stop a login bash from reading .profile).
RC_FILES=("$HOME/.bashrc" "$HOME/.profile")
for rcfile in "$HOME/.bash_profile" "$HOME/.bash_login"; do
    if [ -e "$rcfile" ] || [ -L "$rcfile" ]; then RC_FILES+=("$rcfile"); fi
done
# rc_block FILE [HOMEDIR]: the one vault-gate block, FIRST in the file. The rest of the file runs inside it, as a nested '.' (a
# per-file guard, this shell's PID, tells the nested read to skip the block), so nothing written there can skip the
# lines after: a 'return' anywhere in it, written out or built at run time, under any condition, only ends the nested
# read. Then, in bash, the block takes bash's own state back, whatever the file did and however it was spelled: posix
# mode by an assignment (no function can stand in for an assignment, and in posix mode the special builtins trap, set,
# unset, export, return and exit are found before any function), the RETURN, DEBUG and ERR traps and functrace off,
# functions named like the builtins it uses unset, extdebug off. It keeps no state of its own in variables a file could
# have made read-only first: POSIXLY_CORRECT's own value carries what it was (s<value>, or u for unset; set -o posix
# sets it and set +o posix unsets it, so it also says whether posix mode was on). A failed assignment would abandon the
# rest of the block (bash ends the whole compound command), so each assignment after the nested read is tried in a
# subshell first, POSIXLY_CORRECT before posix mode and the guard and PATH in it; bash that cannot be taken back (a
# read-only POSIXLY_CORRECT, guard, PATH or builtin-named function) ends the shell, exit 97: fail closed. In posix
# mode, functions named echo and exit go first (one of them read-only: exit 97 with no message, as echo cannot be
# trusted), then the other builtin-named ones, declare among them; then declare -p must show PATH, POSIXLY_CORRECT
# and the guard with no attribute but export (a nameref, integer, case or array one makes an assignment store
# something else, or elsewhere): exit 97 otherwise. The home folder is written into the block (HOMEDIR, the home it
# is installed for), so a HOME changed by the file cannot move the repair; PATH is checked again last. Then
# ~/.local/bin goes first, a bw alias, function or remembered path is dropped, a closing check (still in posix mode)
# confirms PATH, traps, functrace and extdebug, and POSIXLY_CORRECT and posix mode are put back as they were. POSIX
# sh: dash reads .profile too (the bash part is skipped there: BASH_VERSINFO is bash's, read-only; dash's exit is a
# special builtin no function can stand in for). The guard's first assignment comes before the nested read: a file
# read earlier in the same shell could have made it read-only, which leaves this file unread and unrepaired; those
# files are the system's or have their own block first, which repairs after them. Not closed: a DEBUG trap with extdebug can skip any command
# that follows it, these included, and a function named exit can stand in for the exit 97 that comes before posix
# mode; rc_scan refuses what it can read, and rc_resolves looks for both in the shells it starts, a terminal on stdin
# among them.
# sq TEXT: TEXT single-quoted for sh and bash alike
sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
# rc_fail WHY: the block's fail-closed line
rc_fail() { printf 'echo "vault-gate: %s, so PATH cannot be trusted: exiting" >&2; exit 97' "$1"; }
# rc_attr NAME EMPTY_OK: the block's check that NAME carries no attribute but export (declare -p in posix mode, with
# no function named declare left)
rc_attr() {
    printf '%s\n' "                case \"\$(declare -p $1 2>/dev/null)\" in" \
        "                    ${2:+''|}'declare -- $1='*|'declare -x $1='*) ;;" \
        "                    *) $(rc_fail "$1 carries an attribute (read-only, a nameref, integer, case or array)") ;;" \
        "                esac"
}
rc_block() {
    local name="${1##*/}" home="${2:-$HOME}" var lb f
    var="__vault_gate_$(printf '%s' "${name#.}" | tr -c 'A-Za-z0-9' _)"
    lb="$(sq "$home/.local/bin")"; f="$(sq "$home/$name")"
    printf '%s\n' "$PATH_MARKER_BEGIN" \
        "# Keep this block first: the rest of this file runs inside it (a nested '.'), so a 'return' there cannot skip" \
        "# the lines below. Then bash's own state is taken back (traps, functrace, extdebug, functions named like the" \
        "# builtins used here, attributes on what it assigns), ~/.local/bin goes first and any bw alias, function or" \
        "# remembered path is dropped. The home folder is written out: a HOME changed above cannot move it." \
        "case \"\${$var:-}\" in" \
        "    \"\$\$\") ;;" \
        "    *)" \
        "        $var=\$\$" \
        "        . $f || :" \
        "        case \"\${BASH_VERSINFO-}\" in" \
        "            ?*)" \
        "                ( POSIXLY_CORRECT=y ) 2>/dev/null \\" \
        "                    || { $(rc_fail 'POSIXLY_CORRECT is read-only (bash cannot be taken back)'); }" \
        "                case \"\${POSIXLY_CORRECT+s}\" in" \
        "                    s) POSIXLY_CORRECT=\"s\$POSIXLY_CORRECT\" ;;" \
        "                    *) POSIXLY_CORRECT=u ;;" \
        "                esac" \
        "                case \":\$SHELLOPTS:\" in" \
        "                    *:posix:*) ;;" \
        "                    *) $(rc_fail 'bash cannot be put in posix mode here') ;;" \
        "                esac" \
        "                trap - RETURN DEBUG ERR" \
        "                set +T" \
        "                unset -f echo exit 2>/dev/null || exit 97" \
        "                unset -f return unset export unalias shopt hash set trap declare bw \\" \
        "                    || { $(rc_fail 'a read-only function stands in for a builtin'); }" \
        "                shopt -u extdebug 2>/dev/null"
    rc_attr PATH empty-ok
    rc_attr POSIXLY_CORRECT
    rc_attr "$var" empty-ok
    printf '%s\n' "                ;;" \
        "        esac" \
        "        ( $var=; PATH=$lb\":\$PATH\" ) 2>/dev/null \\" \
        "            || { $(rc_fail "a read-only $var or PATH would stop this block halfway"); }" \
        "        $var=" \
        "        case \"\$PATH\" in" \
        "            $lb|$lb:*) ;;" \
        "            *) PATH=$lb\":\$PATH\" ;;" \
        "        esac" \
        "        export PATH 2>/dev/null || :" \
        "        unalias bw 2>/dev/null || :" \
        "        unset -f bw 2>/dev/null || :" \
        "        hash -r 2>/dev/null || :" \
        "        case \"\$PATH\" in" \
        "            $lb|$lb:*) ;;" \
        "            *) $(rc_fail '~/.local/bin is not first after the repair') ;;" \
        "        esac" \
        "        case \"\${BASH_VERSINFO-}\" in" \
        "            ?*)" \
        "                case \$- in *T*) $(rc_fail 'functrace is still on') ;; esac" \
        "                case \"\$(trap -p RETURN DEBUG ERR)\" in *\"trap -- '\"*) $(rc_fail 'a RETURN, DEBUG or ERR trap is still set') ;; esac" \
        "                ! shopt -q extdebug 2>/dev/null || { $(rc_fail 'extdebug is still on'); }" \
        "                case \"\$POSIXLY_CORRECT\" in" \
        "                    s*) POSIXLY_CORRECT=\"\${POSIXLY_CORRECT#s}\" ;;" \
        "                    *) unset POSIXLY_CORRECT ;;" \
        "                esac ;;" \
        "        esac" \
        "        case \"\$PATH\" in" \
        "            $lb|$lb:*) ;;" \
        "            *) $(rc_fail '~/.local/bin is not first once posix mode is put back') ;;" \
        "        esac" \
        "        return 0 2>/dev/null || exit 0 ;;" \
        "esac" \
        "$PATH_MARKER_END"
}
# rc_body FILE: its lines without any vault-gate block (this one, or an older first-and-last pair), and without the
# blank lines at either end
rc_body() {
    [ -e "$1" ] || return 0
    awk -v b="$PATH_MARKER_BEGIN" -v e="$PATH_MARKER_END" '
        $0 == b { skip = 1 } !skip { l[++n] = $0 } $0 == e { skip = 0 }
        END { s = 1; while (s <= n && l[s] ~ /^[[:space:]]*$/) s++; t = n; while (t >= s && l[t] ~ /^[[:space:]]*$/) t--
              for (i = s; i <= t; i++) print l[i] }' "$1"
}
# rc_wanted FILE: the block first, then the file's own lines (nothing comes before the block)
rc_wanted() {
    local body
    body="$(rc_body "$1")"
    rc_block "$1" "${2:-}"
    if [ -n "$body" ]; then printf '\n%s\n' "$body"; fi
}
# rc_current FILE: the file opens with the current block, and holds no other vault-gate marker line (what follows the
# block is the file's own, in any layout)
rc_current() {
    local blk n
    [ -f "$1" ] || return 1
    blk="$(rc_block "$1")"; n="$(printf '%s\n' "$blk" | wc -l)"
    [ "$(head -n "$n" "$1")" = "$blk" ] || return 1
    ! tail -n "+$((n + 1))" "$1" | grep -qxF -e "$PATH_MARKER_BEGIN" -e "$PATH_MARKER_END"
}
# rc_scan FILE [DEPTH]: reads FILE's own lines (any vault-gate block skipped) and, through '.'/source lines with a fixed
# path, the files of this user's they read (a root-owned file nobody else can write is the system's, and not read). One
# line per finding: "subverts<TAB>FILE:LINE<TAB>what" for code that changes bash itself (a trap, extdebug, functrace,
# 'enable', a function named like a builtin the block or the probe uses, a read-only PATH): refused, always. And
# "unscanned<TAB>FILE:LINE<TAB>what" for code this reading cannot see into (eval, a '.'/source of a path built at run
# time, a command word built from an expansion, a file of another user's, or nesting past four files): refused unless
# VAULT_GATE_RC_UNSCANNED_OK=<reason> says why that code is trusted. Conditions do not matter: every line counts. Never
# prints a line's text (an rc file can hold a secret).
rc_scan() {
    local f="$1" depth="${2:-0}" kind where what p o m
    [ -f "$f" ] && [ -r "$f" ] || return 0
    while IFS=$'\t' read -r kind where what; do
        if [ "$kind" != source ]; then printf '%s\t%s\t%s\n' "$kind" "$where" "$what"; continue; fi
        p="$what"
        case "$p" in "~/"*) p="$HOME/${p#\~/}" ;; '$HOME/'*) p="$HOME/${p#\$HOME/}" ;; '${HOME}/'*) p="$HOME/${p#\$\{HOME\}/}" ;; esac
        [ -e "$p" ] || continue   # nothing there is nothing read
        o="$(stat -L -c %u -- "$p" 2>/dev/null)"; m="$(stat -L -c %a -- "$p" 2>/dev/null)"
        if [ "$o" = 0 ] && (( (8#${m:-22} & 8#022) == 0 )); then continue
        elif [ "$o" != "$(id -u)" ]; then printf 'unscanned\t%s\t%s\n' "$where" "a '.' of a file neither yours nor the system's"
        elif [ "$depth" -ge 4 ]; then printf 'unscanned\t%s\t%s\n' "$where" "a '.' nested past four files"
        else rc_scan "$p" $((depth + 1)); fi
    done < <(awk -v b="$PATH_MARKER_BEGIN" -v e="$PATH_MARKER_END" -v f="$f" '
        function hit(kind, what) { printf "%s\t%s:%d\t%s\n", kind, f, FNR, what }
        $0 == b { skip = 1 } skip { if ($0 == e) skip = 0; next }
        /^[[:space:]]*#/ { next }
        {
            s = $0; W = "(^|[^A-Za-z0-9_./-])"; E = "([^A-Za-z0-9_./-]|$)"; C = "(^|[;&|({`]|then|do|else)[[:space:]]*"
            # the keywords also with quote characters and backslashes taken out (tr""ap, ext\debug): a first filter
            # only; the block takes bash back at run time however it was spelled
            q = s; gsub(/["\047\\]/, "", q)
            if (s ~ W "trap" E || q ~ W "trap" E) hit("subverts", "trap")
            if (s ~ /extdebug|functrace/ || q ~ /extdebug|functrace/) hit("subverts", "extdebug or functrace")
            if (s ~ W "set[[:space:]]+[-+][A-Za-z]*T" || q ~ W "set[[:space:]]+[-+][A-Za-z]*T") hit("subverts", "set -T")
            if (s ~ C "enable[[:space:]]" || q ~ C "enable[[:space:]]") hit("subverts", "enable")
            if (s ~ W "(function[[:space:]]+)?(return|builtin|unalias|unset|hash|export|command|exit|trap|shopt|set|type|printf|echo|declare|case|source|eval|bw)[[:space:]]*\\(\\)" \
                || s ~ W "function[[:space:]]+(return|builtin|unalias|unset|hash|export|command|exit|trap|shopt|set|type|printf|echo|declare|source|eval|bw)([[:space:]{(]|$)")
                hit("subverts", "a function named like a builtin")
            if (s ~ W "(readonly|declare[[:space:]]+-[A-Za-z]*r[A-Za-z]*|typeset[[:space:]]+-[A-Za-z]*r[A-Za-z]*)[[:space:]]+([^#]*[[:space:]])?PATH" E)
                hit("subverts", "a read-only PATH")
            # what the block itself assigns: its guard (__vault_gate_<file>) and POSIXLY_CORRECT; a read-only one ends
            # every shell that reads the file with exit 97 (the block fails closed), so install refuses it up front
            if (q ~ W "(readonly|declare|typeset|local|export)" E && q ~ /(__vault_gate_|__vg_|POSIXLY_CORRECT)/ \
                && (q ~ W "readonly" E || q ~ /(declare|typeset|local|export)[[:space:]]+-[A-Za-z]*r/))
                hit("subverts", "a read-only variable the block assigns")
            # a nameref (declared on one of these names, or pointing at one), an integer, case or array attribute on
            # PATH, HOME, POSIXLY_CORRECT, the guard or a __vg_ name: an assignment would store something else, or
            # elsewhere (readonly is the rule above)
            if (q ~ C "(declare|typeset|local)[[:space:]]+-") {
                rest = q; sub(/^.*(declare|typeset|local)[[:space:]]+/, "", rest); fl = ""
                while (match(rest, /^[-+][A-Za-z]+[[:space:]]*/)) { if (substr(rest, 1, 1) == "-") fl = fl substr(rest, 2, RLENGTH - 1); rest = substr(rest, RLENGTH + 1) }
                sub(/[;&|#].*$/, "", rest)
                N = "(PATH|HOME|POSIXLY_CORRECT|__vault_gate_[A-Za-z0-9_]*|__vg_[A-Za-z0-9_]*)"
                if ((fl ~ /n/ && rest ~ "(^|[[:space:]=])" N "([[:space:]=)]|$)") \
                    || (fl ~ /[ilauA]/ && rest ~ "(^|[[:space:]])" N "([[:space:]=]|$)"))
                    hit("subverts", "an attribute on a variable the block depends on")
            }
            if (s ~ W "eval" E) hit("unscanned", "eval")
            if (s ~ C "\"?(\\$|`)") hit("unscanned", "a command word built from an expansion")
            t = s
            while (match(t, C "\\\\?(source|\\.)[[:space:]]+[^[:space:];&|)]+")) {
                a = substr(t, RSTART, RLENGTH); t = substr(t, RSTART + RLENGTH)
                sub(/^.*(source|\.)[[:space:]]+/, "", a); gsub(/"/, "", a); gsub(/\047/, "", a)
                if (a ~ /^\/(dev|proc|sys)\//) hit("unscanned", "a . or source of a device or /proc file")
                else if (a ~ /^(\$HOME|\$\{HOME\}|~)?\/[A-Za-z0-9._\/+-]+$/) printf "source\t%s:%d\t%s\n", f, FNR, a
                else hit("unscanned", "a . or source of a path built at run time")
            }
        }' "$f")
}
# rc_scan_verdict: every rc file scanned; prints the refusal and returns 1, or prints NOTE lines (unscanned code
# accepted by VAULT_GATE_RC_UNSCANNED_OK) and returns 0
rc_scan_verdict() {
    local found sub uns
    # a file two rc files read (.profile sourcing .bashrc) is reported once per line
    found="$(for e in "${RC_FILES[@]}"; do rc_scan "$e"; done | awk '!seen[$0]++')"
    # the first eight of a kind, then a count per file (a completion file can hold thousands)
    list() { awk -F'\t' -v k="$1" '$1 == k { n++; f = $2; sub(/:[0-9]+$/, "", f); if (!(f in per)) order[++m] = f; per[f]++
            if (n <= 8) printf "%s%s (%s)", (n > 1 ? ", " : ""), $2, $3 }
        END { if (n > 8) { printf ", and %d more:", n - 8; for (i = 1; i <= m; i++) printf " %s %d in all%s", order[i], per[order[i]], (i < m ? "," : "") } }' <<<"$found"; }
    sub="$(list subverts)"
    uns="$(list unscanned)"
    if [ -n "$sub" ]; then echo "code that changes bash itself, which the PATH block cannot be proven to survive: $sub (unsupported: remove it)"; return 1; fi
    if [ -n "$uns" ] && [ -z "${VAULT_GATE_RC_UNSCANNED_OK:-}" ]; then
        echo "code this check cannot read into: $uns. It could change bash itself (a trap, a function named like a builtin), which the PATH block cannot survive (unsupported: remove it, or set VAULT_GATE_RC_UNSCANNED_OK=<why that code is trusted>)"
        return 1
    fi
    [ -z "$uns" ] || echo "NOTE  not read into, accepted by VAULT_GATE_RC_UNSCANNED_OK ($VAULT_GATE_RC_UNSCANNED_OK): $uns"
    return 0
}
# rc_resolves HOMEDIR: the second check, measured. Real bash shells start from HOMEDIR's files, interactive, login, and
# both (and non-interactive with BASH_ENV when the caller has one), in a bare environment and in the caller's own (its
# conditions: SSH_AUTH_SOCK, DISPLAY, ...), each with stdin from /dev/null and again under a real pty (a terminal: [ -t 0 ]
# is true), each time with a decoy bw first on PATH. In every shell `command -v bw`
# must name HOMEDIR/.local/bin/bw or $LOCAL_BIN/bw, and bash must be untouched: no RETURN, DEBUG or ERR trap, no
# extdebug or functrace, the builtins the block uses still builtins. Only `command -v`: nothing it finds is run. A shell
# that prints no answer (it exits, execs, fails or hangs before the command) fails too. Prints why and returns 1 on the
# first shell that fails.
rc_resolves() (
    home="$1"
    sh="$(command -v bash)" && to="$(command -v timeout)" \
        || { echo "bash or timeout is not on PATH, so which bw a shell runs cannot be measured"; exit 1; }
    w="$(mktemp -d "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/.vault-gate-rc.XXXXXX")" || { echo "no directory to measure in"; exit 1; }
    trap 'rm -rf -- "$w"' EXIT
    mkdir "$w/decoy" && printf '#!/bin/sh\nexit 97\n' > "$w/decoy/bw" && chmod 755 "$w/decoy/bw" || exit 1
    me="$(id -un)"
    probe='r="$(command -v bw)"; s=ok
case "$(trap -p RETURN DEBUG ERR)" in *"trap -- '\''"*) s="a RETURN, DEBUG or ERR trap is set" ;; esac
shopt -q extdebug && s="extdebug is on"
case "$(declare -p PATH 2>/dev/null)" in ""|"declare -x PATH="*|"declare -- PATH="*) ;; *) s="PATH carries an attribute" ;; esac
case $- in *T*) s="functrace is on" ;; esac
for b in return builtin unalias unset hash export command exit; do [ "$(type -t "$b")" = builtin ] || s="$b is not the builtin"; done
printf "\nvault-gate-resolved:%s\nvault-gate-state:%s\n" "$r" "$s"'
    # a terminal: the shell runs under a new pty that is its controlling terminal ([ -t 0 ] is true there, as in a
    # terminal window); python3's pty module, by absolute path, -I
    pty_py='import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], sys.argv[1:])
out = bytearray()
while True:
    try:
        b = os.read(fd, 65536)
    except OSError:
        break
    if not b:
        break
    out += b
os.waitpid(pid, 0)
sys.stdout.write(out.decode("utf-8", "replace").replace("\r", ""))'
    for envkind in bare caller; do
      for tty in none pty; do
        for shape in -ic -lc -lic ${BASH_ENV:+bash-env}; do
            if [ "$shape" = bash-env ]; then flag=-c; label="bash -c with BASH_ENV=$BASH_ENV"
            else flag="$shape"; label="bash $shape"; fi
            if [ "$envkind" = bare ]; then
                extra=(); [ "$shape" != bash-env ] || extra=("BASH_ENV=$BASH_ENV")
                cmd=(/usr/bin/env -i HOME="$home" USER="$me" LOGNAME="$me" TERM=dumb PATH="$w/decoy:/usr/bin:/bin" "${extra[@]}" "$sh" "$flag" "$probe")
            else
                label="$label (your environment)"
                cmd=(/usr/bin/env HOME="$home" PATH="$w/decoy:$PATH" "$sh" "$flag" "$probe")
            fi
            if [ "$tty" = pty ]; then
                label="$label, a terminal on stdin"
                out="$(cd / && "$to" -k 2 20 /usr/bin/python3 -I -c "$pty_py" "${cmd[@]}" </dev/null 2>/dev/null)" || true
            else
                out="$(cd / && "$to" -k 2 20 "${cmd[@]}" </dev/null 2>/dev/null)" || true
            fi
            got="$(sed -n 's/^vault-gate-resolved://p' <<<"$out" | tail -n 1)"
            state="$(sed -n 's/^vault-gate-state://p' <<<"$out" | tail -n 1)"
            case "$got" in
                "$home/.local/bin/bw"|"$LOCAL_BIN/bw") ;;
                "") echo "$label (starting from $home's files) printed no answer: it exited, exec'd, failed or hung before running a command, so which bw it runs is unknown"; exit 1 ;;
                *) echo "$label (starting from $home's files) runs $got, not ~/.local/bin/bw"; exit 1 ;;
            esac
            [ "$state" = ok ] || { echo "$label (starting from $home's files): ${state:-no state}, which the PATH block cannot be proven to survive"; exit 1; }
        done
      done
    done
)
# rc_farm DIR: a throwaway HOME for rc_resolves before anything is written: the rc files as install would write them;
# every other entry of $HOME, of ~/.local and of ~/.local/bin a link to the real one; a stand-in bw (never run)
rc_farm() {
    local d="$1" e
    for e in "$HOME"/* "$HOME"/.[!.]* "$HOME"/..?*; do
        [ -e "$e" ] || [ -L "$e" ] || continue
        case "${e##*/}" in .bashrc|.profile|.bash_profile|.bash_login|.local) continue ;; esac
        ln -s -- "$e" "$d/${e##*/}"
    done
    mkdir -p "$d/.local/bin"
    for e in "$HOME/.local"/* "$HOME/.local"/.[!.]* "$HOME/.local"/..?*; do
        [ -e "$e" ] || [ -L "$e" ] || continue
        [ "${e##*/}" != bin ] || continue
        ln -s -- "$e" "$d/.local/${e##*/}"
    done
    for e in "$LOCAL_BIN"/* "$LOCAL_BIN"/.[!.]* "$LOCAL_BIN"/..?*; do
        [ -e "$e" ] || [ -L "$e" ] || continue
        [ "${e##*/}" != bw ] || continue
        ln -s -- "$e" "$d/.local/bin/${e##*/}"
    done
    printf '#!/bin/sh\nexit 97\n' > "$d/.local/bin/bw"; chmod 755 "$d/.local/bin/bw"
    for e in "${RC_FILES[@]}"; do rc_wanted "$e" "$d" > "$d/${e##*/}"; done
}
# settings_verdict check|install: the settings Claude Code merges, judged; good/wrong lines, drift=1 on any wrong. --check
# and install run the same verdict: install before it writes anything, counting the registration it is about to make.
settings_verdict() {
    # The settings Claude Code merges, by scope (Claude Code 2.1.357):
    #   user     ~/.claude/settings.json: read whatever folder Claude Code starts in. A hook here protects every session.
    #   managed  /etc/claude-code/managed-settings.json and managed-settings.d/*.json: its hooks run even under a
    #            disableAllHooks set anywhere else; its own disableAllHooks stops everything.
    #   project  <folder>/.claude/settings.json and settings.local.json of the folder Claude Code starts in. --check reads
    #            the current folder and each folder above it (~/.claude/settings.local.json is one: sessions started in
    #            $HOME read it). A hook there adds; it never protects alone. A disableAllHooks there turns off every hook
    #            but managed ones.
    #   extra    VAULT_GATE_EXTRA_SETTINGS: one more file, read like a project file (it never replaces one).
    # Only the exact entry install writes ({"type": "command", "command": <install.sh --print-hook [shared]>, "timeout":
    # HOOK_TIMEOUT}), under the Bash matcher, is good; the installed form also needs both copies it runs verified, the
    # shared form both links. Any other entry that mentions vault-gate is drift.
    local how="$1" MANAGED=/etc/claude-code/managed-settings.json scoped d f i e named pinned protects scope from kind m t st form planned removed
    scoped=("user" "$HOME/.claude/settings.json" "managed" "$MANAGED")
    for f in /etc/claude-code/managed-settings.d/*.json; do [ ! -e "$f" ] || scoped+=("managed" "$f"); done
    d="$PWD"
    while :; do
        for f in "$d/.claude/settings.json" "$d/.claude/settings.local.json"; do
            [ "$f" = "$HOME/.claude/settings.json" ] || scoped+=("project" "$f")
        done
        [ "$d" != / ] && [ -n "$d" ] || break
        d="${d%/*}"; [ -n "$d" ] || d=/
    done
    [ -z "${VAULT_GATE_EXTRA_SETTINGS:-}" ] || scoped+=("extra" "$VAULT_GATE_EXTRA_SETTINGS")
    for ((i = 1; i < ${#scoped[@]}; i += 2)); do
        f="${scoped[i]}"
        [ ! -e "$f" ] || safe_file "$f" || wrong "$f is not a file of root's or yours that only its owner can write"
    done
    # install: the registration it is about to make counts as made (the user file's vault-gate hooks under Bash are the
    # ones it replaces); everything else is judged as --check judges it
    planned=""; [ "$how" != install ] || [ -n "${VAULT_GATE_NO_HOOK:-}" ] || planned="$HOME/.claude/settings.json"
    # install takes every vault-gate hook out of a plain ~/.claude/settings.local.json (step 5), so those are not judged
    removed=""; [ "$how" != install ] || [ -L "$LOCAL_SETTINGS" ] || removed="$LOCAL_SETTINGS"
    named="$(python3 -I - "$HOME" "$HOOK_INSTALLED" "$HOOK_SHARED" "$HOOK_TIMEOUT" "$planned" "$removed" "${scoped[@]}" <<'PYEOF'
import json, os, re, sys

home, want_installed, want_shared, timeout, planned, removed = sys.argv[1:7]
rest = sys.argv[7:]
if planned:
    print(f"user\t{planned}\tinstalled\tBash\tplanned")
want_entry = lambda command: {"type": "command", "command": command, "timeout": int(timeout)}
def clean(x):
    return re.sub(r"[\t\n\r]", " ", str(x))
seen = set()
for scope, path in zip(rest[0::2], rest[1::2]):
    if path in seen or not os.path.lexists(path):
        continue
    seen.add(path)
    out = lambda kind, matcher="-", detail="-": print(f"{scope}\t{path}\t{kind}\t{clean(matcher)}\t{clean(detail)}")
    try:
        with open(path) as f:
            s = json.load(f)
        for key in ("disableAllHooks",) + (("allowManagedHooksOnly",) if scope == "managed" else ()):
            if key in s and s[key] is not False:
                out("disabled", "-", key)
        entries = s.get("hooks", {}).get("PreToolUse", [])
        pairs = [(e.get("matcher", ""), h) for e in entries for h in e.get("hooks", [])]
        [h.get("command", "") for _, h in pairs]
    except (OSError, ValueError, AttributeError, TypeError):
        out("unreadable")
        continue
    for matcher, h in pairs:
        command = h.get("command", "")
        if not isinstance(command, str) or "vault-gate" not in command:
            continue
        if path == planned and matcher == "Bash":
            continue   # the registration replaces it
        if removed and path == removed:
            continue   # install takes it out
        if command in (want_installed, want_shared):
            if h == want_entry(command):
                out("installed" if command == want_installed else "shared", matcher)
            else:
                out("entry", matcher, json.dumps({k: v for k, v in h.items() if k != "command"}, sort_keys=True))
            continue
        found = [t for t in re.findall(r"""[^\s"'=;|&()<>]+""", command)
                 if "/" in t and ("/vault-gate/" in t or re.fullmatch(r"vault-[a-z-]+\.(sh|py)", t.rsplit("/", 1)[1]))]
        for t in found or ["(no path)"]:
            out("other", matcher, re.sub(r"^(\$\{HOME\}|\$HOME|~)(?=/)", lambda m: home, t))
PYEOF
)" || named=""
    # hook_state KIND MATCHER: ok | pending | why it is not
    hook_state() {
        if [ "$2" != Bash ]; then echo "the vault-gate command under matcher '$2', not Bash: it never runs for a Bash call"
        elif [ "$how" = install ]; then echo ok   # the copies it runs are written and hash-checked by this install
        elif [ "$1" = shared ]; then
            if [ "${LINKED[vault-gate.sh]:-}" = ok ] && [ "${LINKED[vault-gate-match.py]:-}" = ok ]; then echo ok
            elif [ -n "${LINKED[vault-gate.sh]:-}" ] && [ -n "${LINKED[vault-gate-match.py]:-}" ]; then echo pending
            else echo "runs $CLAUDE_SCRIPTS/vault-gate.sh and vault-gate-match.py, and those links are not both good (above)"; fi
        elif [ "${VERIFIED[vault-gate.sh]:-}" = 1 ] && [ "${VERIFIED[vault-gate-match.py]:-}" = 1 ]; then echo ok
        else echo "runs $INSTALL_DIR/vault-gate.sh and vault-gate-match.py, which did not both pass their checks"; fi
    }
    pinned=0; protects=0
    while IFS=$'\t' read -r scope from kind m t; do
        case "$kind" in installed|shared) ;; *) continue ;; esac
        st="$(hook_state "$kind" "$m")"
        if [ "$st" = ok ] || [ "$st" = pending ]; then
            case "$scope" in user) protects=1 ;; managed) protects=1; [ "$st" != ok ] || pinned=1 ;; esac
        fi
    done <<<"$named"
    while IFS=$'\t' read -r scope from kind m t; do
        [ -n "$scope" ] || continue
        case "$kind" in
            unreadable) wrong "$from ($scope settings) cannot be read" ;;
            disabled)
                if [ "$scope" = managed ] && [ "$t" = disableAllHooks ]; then wrong "$from sets disableAllHooks: managed, so no hook runs at all, the gate included"
                elif [ "$pinned" = 1 ]; then good "$from ($scope) sets $t, and the hook in managed settings runs regardless"
                elif [ "$t" = allowManagedHooksOnly ]; then wrong "$from sets allowManagedHooksOnly, and managed settings carry no good vault-gate hook: the gate never runs"
                else wrong "$from ($scope settings) sets $t: Claude Code started there runs no hook but managed ones, so the gate never runs (a hook in managed settings would survive it)"; fi ;;
            other) wrong "hook in $from names $t, and is not the command install.sh writes (install.sh --print-hook)" ;;
            entry) wrong "hook in $from has the command install.sh writes, but its entry is $t, not {\"type\": \"command\", \"timeout\": $HOOK_TIMEOUT} (a prompt or async hook, or a short timeout, does not block; a long one, such as 130000 s, holds a hung gate for hours)" ;;
            installed|shared)
                st="$(hook_state "$kind" "$m")"
                form="the command install.sh writes"; [ "$kind" = installed ] || form="$form, shared-links form"
                case "$st" in
                    ok) if [ "$how" = install ] && { [ "$scope" = user ] || [ "$scope" = managed ]; }; then good "hook in $from ($scope): $form, under Bash (--check verifies what it runs)"
                        elif [ "$scope" = user ] || [ "$scope" = managed ]; then good "hook in $from ($scope): $form, under Bash, running verified copies"
                        else good "hook in $from ($scope): $form, under Bash; it adds to the user or managed one, and never protects alone"; fi ;;
                    pending) echo "PENDING hook in $from ($scope): $form, its links still on HEAD's files in the checkout" ;;
                    *) wrong "hook in $from: $st" ;;
                esac ;;
        esac
    done <<<"$(sort -u <<<"$named")"
    # at least one hook that protects every session: in the user settings or the managed ones
    if [ "$protects" = 1 ]; then :
    elif [ "$how" = install ] && [ -n "${VAULT_GATE_NO_HOOK:-}" ]; then
        echo "  NOTE  no hook as install.sh writes it in $HOME/.claude/settings.json or managed settings yet: VAULT_GATE_NO_HOOK leaves it to the shared settings' own repo, and install.sh --check reports DRIFT until it is there"
    else wrong "no hook as install.sh writes it, under Bash, in $HOME/.claude/settings.json or managed settings (a project's .claude/settings*.json, $HOME's settings.local.json among them, only covers sessions started there)"; fi
    # The hook's own shell: Claude Code starts it with its environment, and a bash reads these before the first line
    while IFS= read -r -d '' e; do
        case "${e%%=*}" in
            BASH_ENV|ENV|SHELLOPTS|BASHOPTS|BASH_FUNC_*) wrong "${e%%=*} is set here: if Claude Code runs its hooks in bash with this environment, it runs before the hook's first line (unset it, or export no function)" ;;
        esac
    done < <(env -0 2>/dev/null)
    # Claude Code runs commands in $SHELL: only bash's start files are measured (by --check, and by install before it
    # writes); and it reads its settings from CLAUDE_CONFIG_DIR when that is set: the hook judged and registered here,
    # in $HOME/.claude, would not be the one it runs. Install refuses on either, as --check reports it.
    case "${SHELL:-}" in
        */bash) ;;
        *) wrong "SHELL is '${SHELL:-unset}', not bash: only bash's start files are measured, so which bw its shells run is unknown" ;;
    esac
    if [ -n "${CLAUDE_CONFIG_DIR:-}" ] && [ "${CLAUDE_CONFIG_DIR%/}" != "$HOME/.claude" ]; then
        wrong "CLAUDE_CONFIG_DIR is $CLAUDE_CONFIG_DIR: Claude Code reads its settings there, not from $HOME/.claude where the hook is checked and registered"
    fi
    # What --check cannot see, said rather than passed over
    if [ "$pinned" = 1 ]; then echo "NOT COVERED  the settings of folders other than $PWD and those above it: a disableAllHooks there is beaten by the managed hook"
    else echo "NOT COVERED  the settings of folders other than $PWD and those above it: a .claude/settings*.json there with disableAllHooks turns the hook off for sessions started there (only a hook in managed settings survives that; run --check from that folder to read it)"; fi
    echo "NOT COVERED  rc code left to run later, after the block (PROMPT_COMMAND, a function or alias that changes PATH when called, a trap on another signal): the hook's matcher, not the PATH order, decides there"
    echo "NOT COVERED  how Claude Code itself is started: --settings, --safe-mode, --bare, CLAUDE_CONFIG_DIR and the environment it hands its hooks, a workspace not yet trusted"
    echo "NOT COVERED  rc code that changes bash itself from inside eval or a file read through a path built at run time (refused unless VAULT_GATE_RC_UNSCANNED_OK; the block takes traps, functrace, extdebug and builtin-named functions back at run time, but not a DEBUG trap with extdebug, nor a function named exit when POSIXLY_CORRECT is read-only or a nameref; the measured shells look for those)"
}
# --- --check: one line per thing, nothing written, nothing that is hashed is run -------------------------------------
if [ "$MODE" = check ]; then
    drift=0; pending=()
    good() { echo "ok    $1"; }
    wrong() { echo "DRIFT $1"; drift=1; }
    SHARED="$(sync_scan "$CLAUDE_SCRIPTS" "$INSTALL_DIR" "$LOCAL_BIN" "$CONFIG_DIR" "$UNIT_DIR")" || { wrong "synced folders: see the error above"; SHARED=""; }
    # bits FILE|DIR NEEDED: the owner has the NEEDED bits and nobody else can write
    bits() { local m; owned "$1" || { wrong "$1 is owned by neither root nor this user"; return 1; }
        m="$(stat -c %a -- "$1")" && (( (8#$m & 8#022) == 0 && (8#$m & 8#$2) == 8#$2 )) \
        || { wrong "$1 has mode ${m:-unknown} (needs $2 for its owner and no group or world write)"; return 1; }; }
    if chain_safe "$INSTALL_DIR"; then good "$INSTALL_DIR: no link or foreign-writable directory on the way"
    else wrong "$INSTALL_DIR: see the error above"; fi
    declare -A VERIFIED=()   # the copies that passed hash, owner and mode: the only ones a hook may name
    for n in "${NAMES[@]}" "${TIMED[@]}"; do
        f="$INSTALL_DIR/$n"; want="$(head_sha "$n")"
        if [ -L "$f" ]; then wrong "$f is a link"
        elif [ ! -f "$f" ]; then wrong "$f is missing"
        elif [ "$(sha "$f")" != "$want" ]; then wrong "$f differs from HEAD $(source_of "$n") ($(sha "$f"))"
        elif bits "$f" 500; then good "$f $want"; VERIFIED[$n]=1; fi
    done
    [ ! -d "$INSTALL_DIR" ] || bits "$INSTALL_DIR" 500 || true
    [ ! -e "$INSTALL_DIR/bw.sha256" ] || bits "$INSTALL_DIR/bw.sha256" 400 || true
    if chain_safe "$CONFIG_DIR"; then
        if [ -L "$CONFIG_FILE" ]; then wrong "$CONFIG_FILE is a link"
        elif [ -e "$CONFIG_FILE" ] && [ ! -f "$CONFIG_FILE" ]; then wrong "$CONFIG_FILE is not a regular file"
        elif [ -e "$CONFIG_FILE" ]; then bits "$CONFIG_FILE" 400 || true; fi
    else wrong "$CONFIG_DIR: see the error above"; fi
    # the health check's units: regular files, as committed, running the installed copy and nothing else
    if chain_safe "$UNIT_DIR"; then good "$UNIT_DIR: no link or foreign-writable directory on the way"
    else wrong "$UNIT_DIR: see the error above"; fi
    for u in "${UNITS[@]}"; do
        p="$UNIT_DIR/$u"
        if [ -L "$p" ]; then wrong "$p is a link ($(readlink "$p"))"; continue; fi
        if [ ! -f "$p" ]; then wrong "$p is missing"; continue; fi
        runs="$(grep -E '^[[:space:]]*Exec' "$p" || true)"
        if [ "$u" = vault-cli-state.service ] && [ "$runs" != "$UNIT_EXEC" ]; then wrong "$p runs '$runs', not the installed copy"
        elif [ "$(sha "$p")" != "$(head_sha "systemd/$u")" ]; then wrong "$p differs from HEAD systemd/$u"
        elif bits "$p" 400; then good "$p"; fi
    done
    for d in "${DROPINS[@]}"; do [ ! -e "$d" ] && [ ! -L "$d" ] || wrong "$d: a drop-in can change what the unit runs"; done
    chain_safe "${WANTS%/*}" || wrong "${WANTS%/*}: see the error above"
    if [ -e "$WANTS" ] || [ -L "$WANTS" ]; then
        owned "$WANTS" || wrong "$WANTS is owned by neither root nor this user"
        [ "$(readlink "$WANTS" 2>/dev/null || true)" = "$UNIT_DIR/vault-cli-state.timer" ] \
            || wrong "$WANTS does not link to the installed timer ($(readlink "$WANTS" 2>/dev/null || echo 'not a link'))"
    fi
    # the PATH block: what install would write, so an old, missing or overtaken one, or a missing file, is drift; a
    # file the blocks cannot keep in order is unsupported (non-zero too)
    for rcfile in "${RC_FILES[@]}"; do
        if [ ! -e "$rcfile" ] && [ ! -L "$rcfile" ]; then wrong "$rcfile is missing, so a shell that reads it gets no PATH block (run install.sh)"
        elif [ -L "$rcfile" ] && [ ! -e "$rcfile" ]; then wrong "$rcfile is a dangling link"
        elif ! safe_file "$rcfile"; then wrong "$rcfile is not a file of root's or yours that only its owner can write"
        elif rc_current "$rcfile"; then good "$rcfile: the current PATH block, first, with the rest of the file inside it"
        else wrong "$rcfile: the vault-gate PATH block is missing, old, or not first (run install.sh)"; fi
    done
    # first check, read: nothing in the files (or the files of yours they read) that changes bash itself
    if why="$(rc_scan_verdict)"; then
        [ -z "$why" ] || echo "$why"
        good "rc files: nothing that changes bash itself (read, with the files of yours they read)"
    else echo "UNSUPPORTED $why"; drift=1; fi
    # second check, measured: real shells started from these files, bare and in this environment
    if why="$(rc_resolves "$HOME")"; then good "bash -ic, -lc and -lic started from $HOME's files, bare and in this environment, all run $LOCAL_BIN/bw, bash untouched (measured)"
    else echo "UNSUPPORTED $why"; drift=1; fi
    # the wrapper's names on PATH
    for l in "$LOCAL_BIN/bw" "$ALT_DIR/bw"; do
        [ "$l" = "$LOCAL_BIN/bw" ] || [ -e "$l" ] || [ -L "$l" ] || continue
        chain_safe "${l%/*}" || wrong "${l%/*}: see the error above"
        [ ! -L "$l" ] || owned "$l" || wrong "$l is owned by neither root nor this user"
        if [ "$(readlink "$l" 2>/dev/null || true)" = "$INSTALLED" ]; then good "$l -> the installed copy"
        else wrong "$l does not link to the installed copy ($(readlink "$l" 2>/dev/null || echo 'not a link'))"; fi
    done
    # ~/.claude/scripts: the names a shared settings.json uses
    chain_safe "$CLAUDE_SCRIPTS" || wrong "$CLAUDE_SCRIPTS: see the error above"
    # every link must be there and lead to a copy that passed above. The one other state, rollout pending (exit 3): a
    # synced ~/.claude whose link still names the checkout's file, and that file is HEAD's.
    declare -A LINKED=()
    for n in "${NAMES[@]}"; do
        l="$CLAUDE_SCRIPTS/$n"
        if [ ! -e "$l" ] && [ ! -L "$l" ]; then
            # bw there is only ever an older setup's, moved along (install never creates it); the helpers are what a
            # shared hook runs, and the gate runs the others from its own directory
            [ "$n" = bw ] || wrong "$l is missing (install.sh creates it; a hook in a shared settings.json runs it)"
            continue
        fi
        owned "$l" || { wrong "$l is owned by neither root nor this user"; continue; }
        to="$(readlink "$l" 2>/dev/null || true)"
        src="$(source_of "$n")"
        if [ "$to" = "$INSTALL_DIR/$n" ] && [ "${VERIFIED[$n]:-}" = 1 ]; then good "$l -> the installed copy"; LINKED[$n]=ok
        elif [ "$to" = "$INSTALL_DIR/$n" ]; then wrong "$l links to $to, which did not pass its checks above"
        elif [ "$SHARED" = shared ] && from_checkout "$to" "$src" && [ -f "$to" ] && [ ! -L "$to" ] \
            && [ "$(sha "$to")" = "$(head_sha "$n")" ]; then pending+=("$n"); LINKED[$n]=pending
        elif [ "$SHARED" = shared ] && from_checkout "$to" "$src"; then wrong "$l links to $to in the checkout, which is not HEAD's $src"
        else wrong "$l does not link to the installed copy (${to:-not a link})"; fi
    done
    settings_verdict check
    if [ "${#pending[@]}" -gt 0 ]; then
        echo "PENDING shared links still point into the checkout: rollout pending (${pending[*]})"
    fi
    [ "$drift" = 0 ] || exit 1
    [ "${#pending[@]}" = 0 ] || exit 3
    exit 0
fi

declare -A WANT
for f in bw-wrapper.sh "${HELPERS[@]}" "${TIMED[@]}" "${UNITS[@]/#/systemd/}"; do
    WANT[$f]="$(git -C "$REPO_ROOT" --no-replace-objects cat-file blob "$COMMIT:$f" | sha256sum | cut -d' ' -f1)"
    [ "$(sha "$REPO_ROOT/$f")" = "${WANT[$f]}" ] \
        || { echo "  ERROR: $f differs from commit $COMMIT: nothing installed" >&2; exit 1; }
done
# every directory something is written in or removed from, then every file that is rewritten: a link there is refused,
# never followed. All of it before the first change.
for dir in "$HOME" "$CONFIG_DIR" "$CLAUDE_SCRIPTS" "$INSTALL_DIR" "$LOCAL_BIN"; do
    chain_safe "$dir" || { echo "  nothing installed" >&2; exit 1; }
done
no_link() { [ ! -L "$1" ] || { echo "  ERROR: $1 is a symlink, and install would write it: nothing installed" >&2; exit 1; }; }
# a wrapper name that is not ours would be what runs: refused, rather than installing beside it and reporting success
if [ -e "$LOCAL_BIN/bw" ] || [ -L "$LOCAL_BIN/bw" ]; then
    WRAP_TO=""
    [ ! -L "$LOCAL_BIN/bw" ] || WRAP_TO="$(readlink "$LOCAL_BIN/bw")"
    [ "$WRAP_TO" = "$INSTALLED" ] || from_checkout "$WRAP_TO" bw-wrapper.sh \
        || { echo "  ERROR: $LOCAL_BIN/bw is not vault-gate's (${WRAP_TO:-a file}): move it away, then run again. nothing installed" >&2; exit 1; }
fi
no_link "$CONFIG_FILE"
# every script reads it, and the rc and settings files decide what runs: each must be root's or this user's and
# writable by its owner only
trusted_or_refuse() {
    [ ! -e "$1" ] || safe_file "$1" \
        || { echo "  ERROR: $1 is not a regular file of root's or yours, or is writable by others (chmod go-w it): nothing installed" >&2; exit 1; }
}
trusted_or_refuse "$CONFIG_FILE"
[ -n "${VAULT_GATE_NO_HOOK:-}" ] || trusted_or_refuse "$SETTINGS"
for rcfile in "${RC_FILES[@]}"; do trusted_or_refuse "$rcfile"; done
for l in "$LOCAL_BIN/bw" "$ALT_DIR/bw"; do
    [ ! -L "$l" ] || owned "$l" || { echo "  ERROR: $l is owned by neither root nor this user: nothing installed" >&2; exit 1; }
done
[ -n "${VAULT_GATE_NO_HOOK:-}" ] || no_link "$SETTINGS"
# the old registration's file: rewritten (its vault-gate hooks taken out) only through a rename, never a link
if [ -e "$LOCAL_SETTINGS" ] || [ -L "$LOCAL_SETTINGS" ]; then trusted_or_refuse "$LOCAL_SETTINGS"; no_link "$LOCAL_SETTINGS"; fi
for rcfile in "${RC_FILES[@]}"; do
    if [ -f "$rcfile" ]; then
        ! grep -qxF "$PATH_MARKER_BEGIN" "$rcfile" || grep -qxF "$PATH_MARKER_END" "$rcfile" \
            || { echo "  ERROR: $rcfile has a vault-gate PATH block with no end line: fix it by hand. nothing installed" >&2; exit 1; }
    fi
    rc_current "$rcfile" || no_link "$rcfile"   # one that needs no change is only read; a missing one is created
done
# The settings verdict --check gives, before anything is written and before the rc files are measured: a disableAllHooks, a hook entry that is not install's,
# an unreadable file, or no hook that every session runs is refused here rather than reported after "Installed"
declare -A LINKED=() VERIFIED=()
drift=0
good() { echo "  ok    $1"; }
wrong() { echo "  DRIFT $1" >&2; drift=1; }
settings_verdict install
if [ "$drift" != 0 ]; then echo "  ERROR: the settings above would keep the gate from running. nothing installed" >&2; exit 1; fi
# read before anything is written: nothing in the rc files that changes bash itself, nor code that cannot be read into
if ! why="$(rc_scan_verdict)"; then echo "  ERROR: $why. nothing installed" >&2; exit 1; fi
[ -z "$why" ] || echo "  $why"
# measured before anything is written: real shells started from the rc files as install would write them
why=""; RCW="$(mktemp -d "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/.vault-gate-home.XXXXXX")"
if ! rc_farm "$RCW" || ! why="$(rc_resolves "$RCW")"; then
    rm -rf -- "${RCW:?}"
    echo "  ERROR: with the PATH blocks written, ${why:-a throwaway copy of HOME could not be built} (unsupported). nothing installed" >&2
    exit 1
fi
rm -rf -- "${RCW:?}"
ALT=""
if [ -e "$ALT_DIR/bw" ] || [ -L "$ALT_DIR/bw" ]; then
    ALT="$ALT_DIR"
    chain_safe "$ALT_DIR" || { echo "  nothing installed" >&2; exit 1; }
    to="$(readlink "$ALT_DIR/bw" 2>/dev/null || true)"
    [ "$to" = "$INSTALLED" ] || from_checkout "$to" bw-wrapper.sh \
        || { echo "  ERROR: $ALT_DIR/bw is not vault-gate's (${to:-a file}), and login shells run it first: nothing installed" >&2; exit 1; }
fi
# the units: written only into a plain directory; a link of an older setup (into the checkout) is replaced, any other
# link refused; a drop-in could put a synced path back, so it is refused too
chain_safe "$UNIT_DIR" && chain_safe "${WANTS%/*}" || { echo "  nothing installed" >&2; exit 1; }
for u in "${UNITS[@]}"; do
    p="$UNIT_DIR/$u"
    if [ -L "$p" ]; then
        from_checkout "$(readlink "$p")" "systemd/$u" \
            || { echo "  ERROR: $p is a link to $(readlink "$p"), not vault-gate's: nothing installed" >&2; exit 1; }
    elif [ -e "$p" ] && [ ! -f "$p" ]; then
        echo "  ERROR: $p is not a file: nothing installed" >&2; exit 1
    fi
done
for d in "${DROPINS[@]}"; do
    [ ! -e "$d" ] && [ ! -L "$d" ] \
        || { echo "  ERROR: $d is a drop-in that can change what the unit runs: remove it, then run again. nothing installed" >&2; exit 1; }
done
if [ -e "$WANTS" ] || [ -L "$WANTS" ]; then
    to="$(readlink "$WANTS" 2>/dev/null || true)"
    [ "$to" = "$UNIT_DIR/vault-cli-state.timer" ] || from_checkout "$to" systemd/vault-cli-state.timer \
        || { echo "  ERROR: $WANTS is not vault-gate's (${to:-a file}): nothing installed" >&2; exit 1; }
fi
# Neither the copy nor the link may sit in a folder Syncthing shares, as this host's own config lists them. No config
# means the folders are unknown: refused, unless VAULT_GATE_SYNC_ROOTS_OK=<reason> says why that is right here.
SHARED="$(sync_scan "$CLAUDE_SCRIPTS" "$INSTALL_DIR" "$LOCAL_BIN" "$CONFIG_DIR" "$UNIT_DIR" ${ALT:+"$ALT"})"
if [ "$SHARED" = shared ] && [ -n "${VAULT_GATE_REPOINT_SHARED:-}" ]; then
    hosts_ready || { echo "  REPOINT refused: run install.sh on the hosts above first. nothing installed" >&2; exit 1; }
fi
# A settings.json Syncthing shares reaches every host, and the hook install writes runs THIS host's copies: a host
# without them would block every Bash call. A shared settings.json carries the shared form, through its own repo.
if [ -z "${VAULT_GATE_NO_HOOK:-}" ] && [ "$(sync_scan "$SETTINGS")" = shared ]; then
    echo "  ERROR: $SETTINGS is in a folder Syncthing shares: put the entry install.sh --print-hook shared prints there, through" >&2
    echo "         that folder's own repo, and run install.sh with VAULT_GATE_NO_HOOK=1. nothing installed" >&2
    exit 1
fi
# 1. Create default config if not present
chain_safe "$CONFIG_DIR" create
if [ ! -f "$CONFIG_FILE" ]; then
    cat > "$CONFIG_FILE" <<'EOF'
# vault-gate storage backend for the BW session token.
# keyring — GNOME Keyring via secret-tool (recommended, default)
# file    — plaintext file in $XDG_RUNTIME_DIR (mode 700, RAM-backed, not on disk)
STORAGE=keyring
EOF
    chmod 644 "$CONFIG_FILE"   # whatever the umask: a config others can write is refused
    echo "  created $CONFIG_FILE (STORAGE=keyring)"
else
    echo "  config exists at $CONFIG_FILE (not overwritten)"
fi

# 2. The verified copies, outside every synced tree
chain_safe "$INSTALL_DIR" create
chain_safe "$LOCAL_BIN" create
tmp=""; rec="$(mktemp "$INSTALL_DIR/.sha.XXXXXX")"
trap 'rm -f ${tmp:+"$tmp"} "${rec:?}"' EXIT
printf '# vault-gate at %s\n' "$COMMIT" > "$rec"
# put SOURCE NAME: a checked copy, renamed into place (-T: a link or directory in the way is never moved into)
put() {
    tmp="$(mktemp "$INSTALL_DIR/.copy.XXXXXX")"
    cp "$REPO_ROOT/$1" "$tmp"
    chmod 755 "$tmp"
    [ "$(sha "$tmp")" = "${WANT[$1]}" ] \
        || { echo "  ERROR: the copy of $1 does not match commit $COMMIT: install incomplete" >&2; exit 1; }
    mv -fT "$tmp" "$INSTALL_DIR/$2"
    printf '%s  %s\n' "${WANT[$1]}" "$2" >> "$rec"
    echo "  installed $INSTALL_DIR/$2"
}
for f in "${HELPERS[@]}" "${TIMED[@]}"; do put "$f" "$f"; done
put bw-wrapper.sh bw
# the units, renamed into place the same way (a link there is replaced, never written through)
chain_safe "$UNIT_DIR" create
for u in "${UNITS[@]}"; do
    tmp="$(mktemp "$UNIT_DIR/.copy.XXXXXX")"
    cp "$REPO_ROOT/systemd/$u" "$tmp"
    chmod 644 "$tmp"
    [ "$(sha "$tmp")" = "${WANT[systemd/$u]}" ] \
        || { echo "  ERROR: the copy of systemd/$u does not match commit $COMMIT: install incomplete" >&2; exit 1; }
    mv -fT "$tmp" "$UNIT_DIR/$u"
    printf '%s  ../../../.config/systemd/user/%s\n' "${WANT[systemd/$u]}" "$u" >> "$rec"
    echo "  installed $UNIT_DIR/$u"
done
if [ -L "$WANTS" ] && [ "$(readlink "$WANTS")" != "$UNIT_DIR/vault-cli-state.timer" ]; then
    ln -sfn "$UNIT_DIR/vault-cli-state.timer" "$WANTS"
    echo "  ln -s $UNIT_DIR/vault-cli-state.timer $WANTS"
fi
systemctl --user daemon-reload 2>/dev/null || echo "  run: systemctl --user daemon-reload"
echo "  health check timer (vault hosts; not enabled here): systemctl --user enable --now vault-cli-state.timer"
# written aside and renamed over: a link planted at the record's name is replaced, never written through
chmod 644 "$rec"
mv -fT "$rec" "$INSTALL_DIR/bw.sha256"

# 3. ~/.claude/scripts/<name> -> the copies. A settings.json shared between hosts names these links, so when ~/.claude
# is itself synced they reach every host: repointing them before every host has the copies would leave those hosts'
# hook without its scripts. Then it takes VAULT_GATE_REPOINT_SHARED=1, once, after install.sh has run everywhere.
if [ "$SHARED" = shared ] && [ -z "${VAULT_GATE_REPOINT_SHARED:-}" ]; then
    echo "  WARNING: $CLAUDE_SCRIPTS is synced between hosts, so its links were NOT changed. A hook that names them still"
    echo "           runs what they point to now. After install.sh has run on EVERY host that shares it, run once:"
    echo "           VAULT_GATE_REPOINT_SHARED=1 ./install.sh"
else
    chain_safe "$CLAUDE_SCRIPTS" create
    changes=""
    for script in "${NAMES[@]}"; do
        target="$CLAUDE_SCRIPTS/$script"
        was="$(readlink "$target" 2>/dev/null || true)"
        # bw there is not this installer's: it is moved to the copy only if it runs this checkout's wrapper
        [ "$script" != bw ] || from_checkout "$was" bw-wrapper.sh || continue
        [ "$was" != "$INSTALL_DIR/$script" ] || continue
        rm -f "$target"
        ln -s "$INSTALL_DIR/$script" "$target"
        echo "  ln -s $INSTALL_DIR/$script $target"
        changes+="$target ${was:-(none)} -> $INSTALL_DIR/$script"$'\n'
    done
    if [ "$SHARED" = shared ] && [ -n "$changes" ]; then
        # nothing here commits: ~/.claude is a synced git tree, whose changes go through claude-config's own path
        STATE="$HOME/.local/state/vault-gate"; mkdir -p "$STATE"
        log="$(mktemp "$STATE/repoint-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")"
        printf 'vault-gate shared-link repoint at %s\nhashes read per host:\n%slink changes:\n%s' "$COMMIT" "$HOSTS_LOG" "$changes" | tee "$log"
        echo "  log: $log"
        echo "  now: one claude-config commit with these links AND scripts/checks/vault-links.sh's expected targets"
    fi
fi
if [ -n "$ALT" ] && [ "$(readlink "$ALT/bw")" != "$INSTALLED" ]; then
    # per host, not synced: login shells try this name before ~/.local/bin
    ln -sfn "$INSTALLED" "$ALT/bw"
    echo "  ln -s $INSTALLED $ALT/bw"
fi

# the wrapper name points at its copy (anything else there was refused above)
WRAPPER_TARGET="$LOCAL_BIN/bw"
if [ "$(readlink "$WRAPPER_TARGET" 2>/dev/null || true)" = "$INSTALLED" ]; then
    echo "  wrapper already linked: $WRAPPER_TARGET -> $INSTALLED"
else
    rm -f "$WRAPPER_TARGET"
    ln -s "$INSTALLED" "$WRAPPER_TARGET"
    echo "  ln -s $INSTALLED $WRAPPER_TARGET"
fi

# 4. ~/.local/bin first in PATH, in every file a bash shell starts from (idempotent, marker-guarded)
for rcfile in "${RC_FILES[@]}"; do
    if rc_current "$rcfile"; then
        echo "  PATH snippet already in $rcfile"
    else
        # a new file beside it, renamed over: the old one is never opened for writing
        new="$(mktemp "${rcfile%/*}/.vault-gate.XXXXXX")"
        if [ -f "$rcfile" ]; then cp -p -- "$rcfile" "$new"; else chmod 644 "$new"; fi
        rc_wanted "$rcfile" > "$new"
        mv -fT -- "$new" "$rcfile"
        echo "  wrote the PATH block first in $rcfile, the rest of the file inside it"
    fi
done

# 5. Register the PreToolUse-Bash hook in the user settings, ~/.claude/settings.json (idempotent), and take any older
# vault-gate hook out of ~/.claude/settings.local.json (a project-local file: only sessions started in $HOME read it).
# VAULT_GATE_NO_HOOK=1 skips the registration: JP's fleet carries the hook in the synced global ~/.claude/settings.json
# (claude-config repo), in the shared form.
if [ -f "$LOCAL_SETTINGS" ]; then python3 -I - "$LOCAL_SETTINGS" <<'PYEOF'
import json, os, shutil, sys, tempfile
p = sys.argv[1]
with open(p) as f:
    s = json.load(f)
changed = False
for entry in s.get("hooks", {}).get("PreToolUse", []):
    keep = [h for h in entry.get("hooks", []) if "vault-gate" not in (h.get("command", "") if isinstance(h, dict) else "")]
    if len(keep) != len(entry.get("hooks", [])):
        entry["hooks"] = keep
        changed = True
if changed:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(p), prefix=".vault-gate.")
    with os.fdopen(fd, "w") as f:
        json.dump(s, f, indent=4)
    shutil.copymode(p, tmp)
    os.replace(tmp, p)
    print(f"  took the older vault-gate hook out of {p} (only sessions started in $HOME read it)")
PYEOF
fi
if [ -n "${VAULT_GATE_NO_HOOK:-}" ]; then
    echo "  hook registration skipped (VAULT_GATE_NO_HOOK); the global settings.json carries it"
    SETTINGS=/dev/null
fi

# -I and a quoted heredoc: nothing from the current directory or the caller's Python settings runs, and no path is
# pasted into the program
[ "$SETTINGS" = /dev/null ] || python3 -I - "$SETTINGS" "$HOOK_INSTALLED" "$HOOK_TIMEOUT" <<'PYEOF'
import json, os, shutil, sys, tempfile

p = sys.argv[1]
s = {}
if os.path.lexists(p):
    with open(p) as f:
        s = json.load(f)

s.setdefault("hooks", {}).setdefault("PreToolUse", [])

# stdin-JSON hook: jq extracts the command; vault-gate-match.py decides whether it RUNS bw (a command position,
# never text in quotes/heredocs/comments); only then the gate runs.
hook_cmd = sys.argv[2]   # install.sh --print-hook: the one text --check compares with

# Find or create the Bash matcher entry
bash_entry = None
for entry in s["hooks"]["PreToolUse"]:
    if entry.get("matcher") == "Bash":
        bash_entry = entry
        break
if bash_entry is None:
    bash_entry = {"matcher": "Bash", "hooks": []}
    s["hooks"]["PreToolUse"].append(bash_entry)

# Remove any pre-existing vault-gate hook (so this is idempotent)
bash_entry["hooks"] = [
    h for h in bash_entry.get("hooks", [])
    if "vault-gate" not in h.get("command", "")
]

# Add the current hook
bash_entry["hooks"].append({
    "type": "command",
    "command": hook_cmd,
    "timeout": int(sys.argv[3]),
})

fd, tmp = tempfile.mkstemp(dir=os.path.dirname(p), prefix=".vault-gate.")
with os.fdopen(fd, "w") as f:
    json.dump(s, f, indent=4)
if os.path.lexists(p):
    shutil.copymode(p, tmp)
os.replace(tmp, p)

print(f"  registered PreToolUse-Bash vault-gate hook in {p}")
PYEOF

# and measured again, from the real files
if ! why="$(rc_resolves "$HOME")"; then
    echo "  ERROR: installed, but $why. install.sh --check shows the rest" >&2
    exit 1
fi

echo ""
echo ">>> Installed."
echo ">>> Restart Claude Code (and re-source your shell rc, or open a new terminal)"
echo ">>> so the PATH change picks up ~/.local/bin/bw ahead of ~/.npm-global/bin/bw."
echo ">>> Config: $CONFIG_FILE"
echo ">>> Logs:   \$XDG_RUNTIME_DIR/vault-gate.log  (e.g. /run/user/$(id -u)/vault-gate.log)"
echo ">>> Verify: \`which bw\` should print $LOCAL_BIN/bw, then a 'bw status' from"
echo ">>>         a fresh Claude Code session should report 'unlocked' after the"
echo ">>>         hook's first unlock prompt completes."

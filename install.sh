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
# without the gate. Anything else (matcher missing or unreadable, no python3 or jq, a crash, a timeout, input jq
# cannot read) runs the gate: it decides. A gate that is missing, or fails with anything but 0 or 2, blocks (exit 2).
HOOK_TEMPLATE="$(cat <<'HOOK'
I="$(cat)"; L="@DIR@"; g() { if [ ! -f "$L/vault-gate.sh" ]; then echo "BLOCKED: vault-gate: $L/vault-gate.sh is missing; refusing a command that may run bw (fail closed)." >&2; return 2; fi; bash "$L/vault-gate.sh" </dev/null; s=$?; if [ "$s" -ne 0 ] && [ "$s" -ne 2 ]; then echo "BLOCKED: vault-gate.sh failed (rc $s); refusing a command that may run bw (fail closed)." >&2; return 2; fi; return "$s"; }; if C="$(printf '%s' "$I" | jq -r '.tool_input.command // ""')"; then V="$(printf '%s' "$C" | timeout -k 2 10 python3 -I "$L/vault-gate-match.py")"; r=$?; else V=""; r=99; fi; if [ "$r" -eq 1 ] && [ "$V" = PASS ]; then exit 0; fi; if [ "$r" -ne 0 ] || [ "$V" != TRIP ]; then echo "vault-gate: the matcher failed (rc $r); fail closed: the gate decides" >&2; fi; g
HOOK
)"
hook_cmd() { printf '%s\n' "${HOOK_TEMPLATE//@DIR@/$1}"; }
HOOK_INSTALLED="$(hook_cmd '$HOME/.local/lib/vault-gate')"
HOOK_SHARED="$(hook_cmd '$HOME/.claude/scripts')"
# the whole hook entry is {"type": "command", "command": <one of the two>, "timeout": HOOK_TIMEOUT}: a synchronous command
# hook (no "async"), with a timeout (seconds) longer than the gate's unlock wait, so Claude Code never cuts it short
HOOK_TIMEOUT=130000
if [ "$MODE" = print ]; then
    case "${2:-}" in
        "") printf '%s\n' "$HOOK_INSTALLED" ;;
        shared) printf '%s\n' "$HOOK_SHARED" ;;
        *) echo "usage: install.sh --print-hook [shared]" >&2; exit 2 ;;
    esac
    exit 0
fi

REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
CLAUDE_SCRIPTS="$HOME/.claude/scripts"
SETTINGS="$HOME/.claude/settings.local.json"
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
PATH_SNIPPET="$PATH_MARKER_BEGIN
case \"\$PATH\" in
    \"\$HOME/.local/bin\"|\"\$HOME/.local/bin:\"*) ;;
    *) export PATH=\"\$HOME/.local/bin:\$PATH\" ;;
esac
$PATH_MARKER_END"
# rc_body FILE: its lines without any vault-gate block, and without the blank lines at either end
rc_body() {
    [ -e "$1" ] || return 0
    awk -v b="$PATH_MARKER_BEGIN" -v e="$PATH_MARKER_END" '
        $0 == b { skip = 1 } !skip { l[++n] = $0 } $0 == e { skip = 0 }
        END { s = 1; while (s <= n && l[s] ~ /^[[:space:]]*$/) s++; t = n; while (t >= s && l[t] ~ /^[[:space:]]*$/) t--
              for (i = s; i <= t; i++) print l[i] }' "$1"
}
# rc_wanted FILE: the block FIRST (it runs before any early return) and LAST (no later line can overtake it), the
# file's own lines between them; one block for a file with nothing else in it
rc_wanted() {
    local body
    body="$(rc_body "$1")"
    if [ -z "$body" ]; then printf '%s\n' "$PATH_SNIPPET"; else printf '%s\n\n%s\n\n%s\n' "$PATH_SNIPPET" "$body" "$PATH_SNIPPET"; fi
}
rc_current() { [ -f "$1" ] && cmp -s <(rc_wanted "$1") "$1"; }
# rc_unsupported FILE: prints why and returns 0 when the blocks cannot keep ~/.local/bin first. A shell that returns
# early skips the last block, so every line of the file's own up to its LAST 'return' (the word anywhere outside a
# comment line, deliberately broad) must be one of the known safe shapes below: the interactive-shell tests of Ubuntu's
# and Debian's default .bashrc (and Arch's). Anything else there (a PATH change, source, '.', eval, a function, a
# subshell, any command) is not read, so it is unsupported: fail closed. An 'exit' ends the shell, so it is no hole.
# Only line numbers are printed, never a line's text (an rc file can hold a secret).
rc_unsupported() {
    [ -f "$1" ] || return 1
    awk -v b="$PATH_MARKER_BEGIN" -v e="$PATH_MARKER_END" -v f="$1" '
        BEGIN {
            safe["case $- in"]; safe["case \"$-\" in"]; safe["*i*) ;;"]; safe["*i*);;"]
            safe["*) return;;"]; safe["*) return ;;"]; safe["*)return;;"]; safe["esac"]
            safe["[ -z \"$PS1\" ] && return"]; safe["[ -z \"${PS1-}\" ] && return"]; safe["[ -z \"${PS1:-}\" ] && return"]
            safe["[[ $- != *i* ]] && return"]; safe["[[ $- == *i* ]] || return"]
        }
        $0 == b { skip = 1 } skip { if ($0 == e) skip = 0; next }
        { n++; no[n] = FNR; text[n] = $0 }
        $0 !~ /^[[:space:]]*#/ && /(^|[^A-Za-z0-9_])return([^A-Za-z0-9_]|$)/ { last = n }
        END {
            if (!last) exit 1
            for (i = 1; i <= last; i++) {
                s = text[i]
                if (s ~ /^[[:space:]]*(#.*)?$/) continue
                sub(/[[:space:]]+#.*$/, "", s); gsub(/[[:space:]]+/, " ", s); sub(/^ /, "", s); sub(/ $/, "", s)
                if (s in safe) continue
                printf "%s: line %d comes before the last return (line %d) and is not a shape this check can read, so a shell that returns there may not have ~/.local/bin first (unsupported: move it below the last return)\n", f, no[i], no[last]
                exit 0
            }
            exit 1
        }' "$1"
}
# rc_resolves HOMEDIR: the verdict, measured rather than parsed (rc_unsupported is only a fast first filter: a 'return'
# can be built at run time). Real bash shells start from HOMEDIR's files, interactive, login, and both (and non-
# interactive with BASH_ENV when the caller has one), in a bare environment whose PATH starts with a decoy directory
# holding a bw of its own. In every shape `command -v bw` must name HOMEDIR/.local/bin/bw or $LOCAL_BIN/bw. Only
# `command -v`: nothing it finds is run. A shell that prints no answer (it exits, execs, fails or hangs before the
# command) fails too. Prints why and returns 1 on the first shape that fails.
rc_resolves() (
    home="$1"
    sh="$(command -v bash)" && to="$(command -v timeout)" \
        || { echo "bash or timeout is not on PATH, so which bw a shell runs cannot be measured"; exit 1; }
    w="$(mktemp -d "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/.vault-gate-rc.XXXXXX")" || { echo "no directory to measure in"; exit 1; }
    trap 'rm -rf -- "$w"' EXIT
    mkdir "$w/decoy" && printf '#!/bin/sh\nexit 97\n' > "$w/decoy/bw" && chmod 755 "$w/decoy/bw" || exit 1
    me="$(id -un)"
    for shape in -ic -lc -lic ${BASH_ENV:+bash-env}; do
        if [ "$shape" = bash-env ]; then extra=("BASH_ENV=$BASH_ENV"); flag=-c; label="bash -c with BASH_ENV=$BASH_ENV"
        else extra=(); flag="$shape"; label="bash $shape"; fi
        out="$(cd / && "$to" -k 2 20 env -i HOME="$home" USER="$me" LOGNAME="$me" TERM=dumb PATH="$w/decoy:/usr/bin:/bin" \
            "${extra[@]}" "$sh" "$flag" 'printf "\nvault-gate-resolved:%s\n" "$(command -v bw)"' </dev/null 2>/dev/null)" || true
        got="$(sed -n 's/^vault-gate-resolved://p' <<<"$out" | tail -n 1)"
        case "$got" in
            "$home/.local/bin/bw"|"$LOCAL_BIN/bw") ;;
            "") echo "$label (starting from $home's files) printed no answer: it exited, exec'd, failed or hung before running a command, so which bw it runs is unknown"; exit 1 ;;
            *) echo "$label (starting from $home's files) runs $got, not ~/.local/bin/bw: something in those files puts another directory first or defines bw"; exit 1 ;;
        esac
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
    for e in "${RC_FILES[@]}"; do rc_wanted "$e" > "$d/${e##*/}"; done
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
        elif why="$(rc_unsupported "$rcfile")"; then echo "UNSUPPORTED $why"; drift=1
        elif rc_current "$rcfile"; then good "$rcfile: the current PATH block, first and last"
        else wrong "$rcfile: the vault-gate PATH block is missing, old, or not both first and last (run install.sh)"; fi
    done
    # the verdict: real shells started from these files, measured
    if why="$(rc_resolves "$HOME")"; then good "bash -ic, -lc and -lic started from $HOME's files all run $LOCAL_BIN/bw (measured)"
    else echo "UNSUPPORTED $why"; drift=1; fi
    # Claude Code runs commands in $SHELL: only bash's start files are measured above
    case "${SHELL:-}" in
        */bash) ;;
        *) wrong "SHELL is '${SHELL:-unset}', not bash: only bash's start files are measured, so which bw its shells run is unknown" ;;
    esac
    # and reads its settings from CLAUDE_CONFIG_DIR when that is set: the hook below would not be the one it runs
    if [ -n "${CLAUDE_CONFIG_DIR:-}" ] && [ "${CLAUDE_CONFIG_DIR%/}" != "$HOME/.claude" ]; then
        wrong "CLAUDE_CONFIG_DIR is $CLAUDE_CONFIG_DIR: Claude Code reads its settings there, not from $HOME/.claude where the hook is checked"
    fi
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
    # the files that name the hook
    for f in "$HOME/.claude/settings.json" "$SETTINGS"; do
        [ ! -e "$f" ] || safe_file "$f" || wrong "$f is not a file of root's or yours that only its owner can write"
    done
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
    # every vault-gate hook in either settings file: only the exact command install writes (or its shared-links form),
    # under the Bash matcher, is good; the installed form also needs both copies it runs to have passed above. Any other
    # command that mentions vault-gate is drift, with the paths it names.
    # Claude Code merges these: the user's settings.json and settings.local.json, and the machine's managed settings,
    # where "disableAllHooks" (any of them) or "allowManagedHooksOnly" (managed) turns every hook here off.
    # VAULT_GATE_EXTRA_SETTINGS adds one more file to read; it never replaces one.
    MANAGED=/etc/claude-code/managed-settings.json
    named="$(python3 -I - "$HOME" "$HOOK_INSTALLED" "$HOOK_SHARED" "$HOOK_TIMEOUT" "$MANAGED" \
        "$HOME/.claude/settings.json" "$SETTINGS" "$MANAGED" ${VAULT_GATE_EXTRA_SETTINGS:+"$VAULT_GATE_EXTRA_SETTINGS"} <<'PYEOF'
import json, os, re, sys

home, want_installed, want_shared, timeout, managed = sys.argv[1:6]
want_entry = lambda command: {"type": "command", "command": command, "timeout": int(timeout)}
def clean(x):
    return re.sub(r"[\t\n\r]", " ", str(x))
for path in dict.fromkeys(sys.argv[6:]):
    if not os.path.lexists(path):
        continue
    try:
        with open(path) as f:
            s = json.load(f)
        for key in ("disableAllHooks",) + (("allowManagedHooksOnly",) if path == managed else ()):
            if key in s and s[key] is not False:
                print(f"{path}\tdisabled\t-\t{key}")
        entries = s.get("hooks", {}).get("PreToolUse", [])
        pairs = [(e.get("matcher", ""), h) for e in entries for h in e.get("hooks", [])]
        [h.get("command", "") for _, h in pairs]
    except (OSError, ValueError, AttributeError, TypeError):
        print(f"{path}\tunreadable\t-\t-")
        continue
    for matcher, h in pairs:
        command = h.get("command", "")
        if not isinstance(command, str) or "vault-gate" not in command:
            continue
        if command in (want_installed, want_shared):
            if h == want_entry(command):
                print(f"{path}\t{'installed' if command == want_installed else 'shared'}\t{clean(matcher)}\t-")
            else:
                extra = {k: v for k, v in h.items() if k != "command"}
                print(f"{path}\tentry\t{clean(matcher)}\t{clean(json.dumps(extra, sort_keys=True))}")
            continue
        found = [t for t in re.findall(r"""[^\s"'=;|&()<>]+""", command)
                 if "/" in t and ("/vault-gate/" in t or re.fullmatch(r"vault-[a-z-]+\.(sh|py)", t.rsplit("/", 1)[1]))]
        for t in found or ["(no path)"]:
            t = re.sub(r"^(\$\{HOME\}|\$HOME|~)(?=/)", lambda m: home, t)
            print(f"{path}\tother\t{clean(matcher)}\t{t}")
PYEOF
)" || named=""
    [ -n "$named" ] || wrong "no vault-gate PreToolUse hook in $HOME/.claude/settings.json or $SETTINGS"
    while IFS=$'\t' read -r from kind m t; do
        [ -n "$from" ] || continue
        case "$kind" in
            unreadable) wrong "hook: $from cannot be read" ;;
            disabled) wrong "$from sets $t: Claude Code runs no hook of these settings, so the gate never runs" ;;
            other) wrong "hook in $from names $t, and is not the command install.sh writes (install.sh --print-hook)" ;;
            entry) wrong "hook in $from has the command install.sh writes, but its entry is $t, not {\"type\": \"command\", \"timeout\": $HOOK_TIMEOUT} (a prompt or async hook, or a short timeout, does not block)" ;;
            *)
                if [ "$m" != Bash ]; then wrong "hook in $from is the vault-gate command under matcher '$m', not Bash: it never runs for a Bash call"
                elif [ "$kind" = shared ]; then
                    if [ "${LINKED[vault-gate.sh]:-}" = ok ] && [ "${LINKED[vault-gate-match.py]:-}" = ok ]; then
                        good "hook in $from: the command install.sh writes, shared-links form, under Bash, its links leading to verified copies"
                    elif [ -n "${LINKED[vault-gate.sh]:-}" ] && [ -n "${LINKED[vault-gate-match.py]:-}" ]; then
                        echo "PENDING hook in $from: the shared-links form, its links still on HEAD's files in the checkout"
                    else wrong "hook in $from runs $CLAUDE_SCRIPTS/vault-gate.sh and vault-gate-match.py, and those links are not both good (above)"; fi
                elif [ "${VERIFIED[vault-gate.sh]:-}" = 1 ] && [ "${VERIFIED[vault-gate-match.py]:-}" = 1 ]; then good "hook in $from: the command install.sh writes, under Bash, running verified copies"
                else wrong "hook in $from runs $INSTALL_DIR/vault-gate.sh and vault-gate-match.py, which did not both pass their checks"; fi ;;
        esac
    done <<<"$(sort -u <<<"$named")"
    # and at least one hook that would block: a settings file with only drift, or none, is no protection
    grep -qE $'\t(installed|shared)\tBash\t' <<<"$named" || wrong "no settings file carries the hook as install.sh writes it, under Bash"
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
    LINKED=""
    [ ! -L "$LOCAL_BIN/bw" ] || LINKED="$(readlink "$LOCAL_BIN/bw")"
    [ "$LINKED" = "$INSTALLED" ] || from_checkout "$LINKED" bw-wrapper.sh \
        || { echo "  ERROR: $LOCAL_BIN/bw is not vault-gate's (${LINKED:-a file}): move it away, then run again. nothing installed" >&2; exit 1; }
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
for rcfile in "${RC_FILES[@]}"; do
    if [ -f "$rcfile" ]; then
        ! grep -qxF "$PATH_MARKER_BEGIN" "$rcfile" || grep -qxF "$PATH_MARKER_END" "$rcfile" \
            || { echo "  ERROR: $rcfile has a vault-gate PATH block with no end line: fix it by hand. nothing installed" >&2; exit 1; }
        if why="$(rc_unsupported "$rcfile")"; then echo "  ERROR: $why. nothing installed" >&2; exit 1; fi
    fi
    rc_current "$rcfile" || no_link "$rcfile"   # one that needs no change is only read; a missing one is created
done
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
        echo "  wrote the PATH snippet first and last in $rcfile"
    fi
done

# 5. Register PreToolUse-Bash hook in settings.local.json (idempotent).
# VAULT_GATE_NO_HOOK=1 skips this: JP's fleet carries the hook in the synced global ~/.claude/settings.json
# (claude-config repo), and a second copy here would fire twice.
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

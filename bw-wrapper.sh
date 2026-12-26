#!/bin/bash -p
# >>> clean_start (the same text in bw-wrapper.sh, vault-gate.sh, vault-unlock.sh, vault-unlock-inline.sh and
# vault-login.sh; tests/install.sh compares them)
# Started as bash -p (the #! line, or the hook), this bash read no BASH_ENV or ENV file and took no shell option or
# function from the environment. bash -p still hands those on to whatever it starts (an unlock window's bash, where the
# master password is typed), so when any is there this script starts over without them.
__vg_drop=()
if [ -r "/proc/$$/environ" ]; then
    while IFS= read -r -d '' __vg_e; do
        case "${__vg_e%%=*}" in BASH_ENV|ENV|SHELLOPTS|BASHOPTS|BASH_XTRACEFD|PS4|BASH_FUNC_*) __vg_drop+=(-u "${__vg_e%%=*}") ;; esac
    done < "/proc/$$/environ"
fi
if [ "${#__vg_drop[@]}" -gt 0 ]; then exec /usr/bin/env "${__vg_drop[@]}" /bin/bash -p "$0" "$@"; fi
unset __vg_drop __vg_e
# <<< clean_start
# bw-wrapper.sh — Bridges vault-gate's cached session token into bw's environment.
#
# Background:
#   vault-gate.sh stores the unlocked $BW_SESSION token in GNOME Keyring (default)
#   or in $XDG_RUNTIME_DIR/bw-session-token. The real `bw` CLI only reads from the
#   $BW_SESSION env var, so without this wrapper the cached token is never picked
#   up and every subsequent `bw` call still reports "Vault is locked".
#
# Install location:
#   ~/.local/lib/vault-gate/bw, a sha256-checked copy made by install.sh (never a link into the checkout);
#   ~/.local/bin/bw (PATH-prepended ahead of ~/.npm-global/bin/bw) points at it. After a change here, run install.sh.

set -e

REAL_BW="$HOME/.npm-global/bin/bw"

# Lane hosts never unlock the vault (Sen 2026-11-17; the same rule as vault-gate.sh): no CLI here, or this host's own
# config says LANE_HOST=1 → say so and stop, instead of exec'ing a missing program
# >>> vg_config (the same text in every script that reads the config; tests/install.sh compares them)
# vg_config FILE: KEY=value lines read as data. Nothing in the file is run or expanded; other lines and keys are
# ignored; a desktop that is not a plain host name is dropped (it becomes an ssh argument).
vg_config() {
    local line key val word hosts owner mode
    [ -f "$1" ] && [ -r "$1" ] || return 0
    # it decides what the gate does: used only when it is root's or this user's and nobody else can write it
    read -r owner mode < <(stat -L -c '%u %a' -- "$1") && { [ "$owner" = 0 ] || [ "$owner" = "$(id -u)" ]; } \
        && (( (8#$mode & 8#022) == 0 )) || { echo "vault-gate: $1 ignored: not yours, or writable by others" >&2; return 0; }
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?(STORAGE|LANE_HOST|REMOTE_DESKTOPS|REMOTE_DESKTOP|VAULT_EMAIL|VAULT_SERVER)=(.*)$ ]] || continue
        key="${BASH_REMATCH[2]}" val="${BASH_REMATCH[3]}"
        if [[ "$val" =~ ^\"([^\"]*)\"[[:space:]]*(#.*)?$ ]] || [[ "$val" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]]; then
            val="${BASH_REMATCH[1]}"
        else
            val="${val%%[[:space:]]#*}"
            val="${val%"${val##*[![:space:]]}"}"
        fi
        if [[ "$key" == REMOTE_DESKTOP* ]]; then
            hosts=""
            while IFS= read -r -d ' ' word; do
                [[ ! "$word" =~ ^[A-Za-z0-9][A-Za-z0-9_.@-]*$ ]] || hosts+="${hosts:+ }$word"
            done <<<"$val "
            val="$hosts"
        fi
        printf -v "$key" '%s' "$val"
    done < "$1"
}
# <<< vg_config
LANE_HOST=0
vg_config "$HOME/.config/vault-gate/config"
if [ "$LANE_HOST" = 1 ] || [ ! -x "$REAL_BW" ]; then
    echo "no vault on this host ($(hostname)): lane hosts never unlock the vault; a secret reaches them only as a 0600 file the lead places." >&2
    exit 2
fi

# An unlock whose stdout is a regular file swallows the password prompt (Flow 8e17a741; CLAUDE.md "Don't redirect
# unlock --raw > file"): refused before the CLI runs. Checked at run time on THIS shell's fd 1 (/proc/$$/fd/1, which
# exec hands to the CLI unchanged), so every spelling of the redirect counts (>, >>, &>, >|, a $VAR path, a $( ) > f);
# a pipe (| tee), a terminal and /dev/null (a character device) are not regular files and pass, and so does 2> f.
# The subcommand is the first positional word: options and --session's value are skipped, as the ledger below does.
# Gap: a call by the CLI's absolute path (~/.npm-global/bin/bw) never comes through this wrapper; the matcher's
# --refuse answer is the parse-time half, not wired into the hook yet.
__sub=; __skip=0
for __w in "$@"; do
    if [ "$__skip" = 1 ]; then __skip=0; continue; fi
    case "$__w" in --session) __skip=1; continue ;; -*) continue ;; esac
    __sub=$__w; break
done
if [ "$__sub" = unlock ] && [ -f "/proc/$$/fd/1" ]; then
    echo "BLOCKED: vault-gate: unlock with its stdout sent to a file is refused: stdout is a file, so the password prompt is swallowed (vault-gate CLAUDE.md, Flow 8e17a741). Keep the terminal and copy the output with tee (unlock --raw | tee <file>), or let the gate's own unlock window do it." >&2
    exit 2
fi

if [ -z "${BW_SESSION:-}" ]; then
    CONFIG_FILE="$HOME/.config/vault-gate/config"
    STORAGE="keyring"
    vg_config "$CONFIG_FILE"

    RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SESSION_FILE="$RUNTIME_DIR/bw-session-token"

    TOKEN=""
    if [ "$STORAGE" = "keyring" ] && command -v secret-tool >/dev/null 2>&1; then
        TOKEN=$(secret-tool lookup service vault-gate account bw-session 2>/dev/null || true)
    fi
    if [ -z "$TOKEN" ] && [ -f "$SESSION_FILE" ]; then
        TOKEN=$(cat "$SESSION_FILE" 2>/dev/null || true)
    fi
    if [ -n "$TOKEN" ]; then
        export BW_SESSION="$TOKEN"
    fi
fi

# Caller ledger (money c81d2860, 2026-11-28): one line per CLI call so the busiest consumers can be named
# (the 11/27 sampler saw 349 password reads in 2 h and no caller). Nothing from any command line is copied:
# the verb and the object (the first positional words, the CLI's global options skipped wherever they sit) are
# written only when they are on the allowlists below (anything else is "other",
# so `unlock <password>` or a stray positional secret never lands here), the item NAME only as a sha256
# prefix, and the parent only as the basename of /proc/PPID/exe (never argv, which `exec -a` forges, nor comm,
# which prctl sets). The write goes only into a missing path or an owned regular non-symlink file (a FIFO,
# a symlink, dangling or not, or someone else's file is skipped), is forced to 0600, and runs under a 2 s
# timeout; every helper failure is tolerated, so the ledger can never stop the exec below.
# Off with VAULT_CALL_LEDGER=0. File: $XDG_RUNTIME_DIR/vault-calls.log (tmpfs, gone at logout).
if [ "${VAULT_CALL_LEDGER:-1}" != 0 ]; then
    __rt="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    __verb=other; __obj=-; __item=-; __parent=-
    # positional words only: the CLI's global options may sit anywhere (`bw --nointeraction get password <id>` is the
    # palace needle loader's shape), and a --session value is skipped as a unit, never read
    __a1=; __a2=; __a3=; __n=0; __skip=0
    for __w in "$@"; do
        if [ "$__skip" = 1 ]; then __skip=0; continue; fi
        case "$__w" in
            --session) __skip=1; continue ;;
            --session=*|--nointeraction|--raw|--pretty|--quiet|--cleanexit|--response) continue ;;
        esac
        __n=$((__n + 1))
        case "$__n" in 1) __a1=$__w ;; 2) __a2=$__w ;; 3) __a3=$__w; break ;; esac
    done
    case "$__a1" in
        get|list|create|edit|delete|restore|status|sync|generate|encode|move|share|confirm|send|serve|completion|--version|-v|help|--help) __verb="$__a1" ;;
    esac
    case "$__verb" in
        get|list|create|edit|delete|restore|move|share)
            case "$__a2" in
                item|items|username|password|uri|totp|notes|exposed|attachment|folder|folders|collection|collections|organization|organizations|org-collection|org-collections|org-members|template|fingerprint|send|sends) __obj="$__a2" ;;
                "") __obj=- ;;
                *) __obj=other ;;
            esac ;;
    esac
    case "$__verb" in
        get|edit|delete|restore)
            if [ -n "$__a3" ]; then
                __item=$( { printf '%s' "$__a3" | sha256sum | cut -c1-12; } 2>/dev/null ) || __item=-
                case "$__item" in *[!0-9a-f]*|"") __item=- ;; esac
            fi ;;
    esac
    __pexe=$(readlink "/proc/$PPID/exe" 2>/dev/null) || __pexe=""
    __parent="${__pexe##*/}"; [ -n "$__parent" ] || __parent=-
    __parent=$( { printf '%s' "$__parent" | tr -c 'A-Za-z0-9._+-' '_' | cut -c1-32; } 2>/dev/null ) || __parent=-
    [ -n "$__parent" ] || __parent=-
    __line="$(date +%H:%M:%S 2>/dev/null || echo -) pid=$$ ppid=$PPID verb=$__verb obj=$__obj item=$__item parent=$__parent"
    ( timeout 2 bash -c '
        rt=$1; line=$2; log="$rt/vault-calls.log"
        [ -d "$rt" ] || exit 0
        [ -L "$log" ] && exit 0
        if [ -e "$log" ]; then { [ -f "$log" ] && [ -O "$log" ]; } || exit 0; chmod 600 "$log" || exit 0; fi
        umask 077; printf "%s\n" "$line" >> "$log"' _ "$__rt" "$__line" ) >/dev/null 2>&1 || true
fi

exec "$REAL_BW" "$@"

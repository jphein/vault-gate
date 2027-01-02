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
# ignored; a desktop or allowlist word that is not a plain host or unit name is dropped (a desktop becomes an ssh argument).
vg_config() {
    local line key val word hosts owner mode
    [ -f "$1" ] && [ -r "$1" ] || return 0
    # it decides what the gate does: used only when it is root's or this user's and nobody else can write it
    read -r owner mode < <(stat -L -c '%u %a' -- "$1") && { [ "$owner" = 0 ] || [ "$owner" = "$(id -u)" ]; } \
        && (( (8#$mode & 8#022) == 0 )) || { echo "vault-gate: $1 ignored: not yours, or writable by others" >&2; return 0; }
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?(STORAGE|LANE_HOST|REMOTE_DESKTOPS|REMOTE_DESKTOP|VAULT_EMAIL|VAULT_SERVER|REMOTE_CALLERS_OK|CALLER_UNITS_OK|CALLER_GUARD)=(.*)$ ]] || continue
        key="${BASH_REMATCH[2]}" val="${BASH_REMATCH[3]}"
        if [[ "$val" =~ ^\"([^\"]*)\"[[:space:]]*(#.*)?$ ]] || [[ "$val" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]]; then
            val="${BASH_REMATCH[1]}"
        else
            val="${val%%[[:space:]]#*}"
            val="${val%"${val##*[![:space:]]}"}"
        fi
        if [[ "$key" == REMOTE_DESKTOP* || "$key" == *_OK ]]; then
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
# the caller guard's settings come from the config alone, never from the caller's environment
REMOTE_CALLERS_OK="" CALLER_UNITS_OK="" CALLER_GUARD=""
vg_config "$HOME/.config/vault-gate/config"
if [ "$LANE_HOST" = 1 ] || [ ! -x "$REAL_BW" ]; then
    echo "no vault on this host ($(hostname)): lane hosts never unlock the vault; a secret reaches them only as a 0600 file the lead places." >&2
    exit 2
fi

# >>> caller_guard (Flow 20f65e3e): a caller with no terminal is refused unless its login session is local
# Refused: a call with no terminal on stdin or stderr whose login session (the audit session id in /proc, looked up
# with loginctl) is not a live local user session: remote, unknown, closing, or no user session at all (a process a
# service manager started, which on newer systemd carries the manager's own session, Class=manager), unless the
# config names it: REMOTE_CALLERS_OK (the session's RemoteHost, or the first field of SSH_CONNECTION) or
# CALLER_UNITS_OK (a unit of this user's service manager). A listed unit counts only at its place in the tree
# (/user.slice/user-UID.slice/user@UID.service/<slice>/<unit>, read from /proc cgroup), running in that cgroup, not
# transient, and loaded from a unit file outside /run. Both lists are empty by default: default-deny.
# SSH_CONNECTION can only add a refusal, never allow. Every refusal writes one line (time, reason, session id, remote
# host, ssh source, unit) to $XDG_RUNTIME_DIR/vault-refused.log and exits 77; CALLER_GUARD=log writes the line
# ("would refuse") and lets the call through, for a rollout that collects the callers first.
# The tools are named by absolute path and the parsing is builtins, so a caller's PATH cannot change the answer.
# LIMITS (a tripwire, not a boundary): a caller that can run commands as this user can call the CLI directly or read
# the cached token, so this only stops a script that goes through the wrapper (see the README's Limits).
__vg_proc="/proc/$$"
__vg_loginctl=/usr/bin/loginctl
__vg_systemctl=/usr/bin/systemctl
vg_in_list() { local x=$1 w; local -a ws; read -r -a ws <<<"$2"; for w in "${ws[@]}"; do [ "$w" = "$x" ] && return 0; done; return 1; }
# vg_unit_ok: the caller's unit is listed, sits exactly at user@UID.service/<slice>/<unit>, is the unit systemd runs in
# that cgroup, is not transient, and was loaded from a unit file outside /run (a transient unit's file lives there).
vg_unit_ok() {
    local props k v cgp="" tr="" frag="" act=""
    [[ "$cg" =~ ^/user\.slice/user-$UID\.slice/user@$UID\.service/[^/]+\.slice/[^/]+$ ]] || return 1
    [ -n "$unit" ] && vg_in_list "$unit" "${CALLER_UNITS_OK:-}" || return 1
    props=$(/usr/bin/timeout -k 1 3 "$__vg_systemctl" --user show -p ControlGroup -p Transient -p FragmentPath -p ActiveState -- "$unit" 2>/dev/null) || return 1
    while IFS= read -r k; do
        v=${k#*=}
        case "$k" in ControlGroup=*) cgp=$v ;; Transient=*) tr=$v ;; FragmentPath=*) frag=$v ;; ActiveState=*) act=$v ;; esac
    done <<<"$props"
    [ "$cgp" = "$cg" ] && [ "$tr" = no ] && [ "$act" = active ] && [[ "$frag" == /* && "$frag" != /run/* ]]
}
vg_caller_guard() {
    local sid="" line cg="" unit="" info="" remote="" rhost="" class="" state="" src="" why="" rt msg
    if [ -t 0 ] || [ -t 2 ]; then return 0; fi
    # (set -e is on: every read here is guarded; the file has no newline, so read sets sid and returns 1)
    if [ -r "$__vg_proc/sessionid" ]; then IFS= read -r sid < "$__vg_proc/sessionid" || :; fi
    if [ -r "$__vg_proc/cgroup" ]; then
        while IFS= read -r line || [ -n "$line" ]; do case "$line" in 0::*) cg=${line#0::}; break ;; esac; done < "$__vg_proc/cgroup" || :
    fi
    unit=${cg##*/}
    src=${SSH_CONNECTION:-}; src=${src%% *}
    if [ -n "$src" ] && ! vg_in_list "$src" "${REMOTE_CALLERS_OK:-}"; then why=ssh-connection; fi
    if [ -z "$why" ]; then
        case "$sid" in
            ""|4294967295|*[!0-9]*)
                sid=-
                vg_unit_ok || why=no-session ;;
            *)
                info=$(/usr/bin/timeout -k 1 3 "$__vg_loginctl" show-session "$sid" -p Remote -p RemoteHost -p Class -p State 2>/dev/null) || info=""
                while IFS= read -r line; do
                    case "$line" in
                        Remote=*) remote=${line#Remote=} ;; RemoteHost=*) rhost=${line#RemoteHost=} ;;
                        Class=*) class=${line#Class=} ;; State=*) state=${line#State=} ;;
                    esac
                done <<<"$info"
                case "$class" in
                    user|user-early)
                        if [ "$state" != active ] && [ "$state" != online ]; then why=closing-session
                        elif [ "$remote" = no ]; then :
                        elif [ "$remote" = yes ] && [ -n "$rhost" ] && vg_in_list "$rhost" "${REMOTE_CALLERS_OK:-}"; then :
                        elif [ "$remote" = yes ]; then why=remote-session
                        else why=unknown-session; fi ;;
                    # a service manager's session, or one logind does not know: only a listed unit runs
                    manager|manager-early|background|background-light|"")
                        if [ "$remote" = yes ]; then why=remote-session
                        elif vg_unit_ok; then :
                        elif [ -n "$class" ]; then why=service-session
                        else why=unknown-session; fi ;;
                    *) why=unknown-session ;;
                esac ;;
        esac
    fi
    [ -n "$why" ] || return 0
    rt="${XDG_RUNTIME_DIR:-/run/user/$UID}"
    msg="$(printf '%(%H:%M:%S)T') $([ "${CALLER_GUARD:-}" = log ] && echo would-refuse || echo refused) reason=$why session=$sid remote=${rhost:--} ssh=${src:--} unit=${unit:--} pid=$$ ppid=$PPID"
    msg=${msg//[^A-Za-z0-9 ._@:=+-]/_}; msg=${msg:0:300}
    ( /usr/bin/timeout 2 /bin/bash -c '
        rt=$1; line=$2; log="$rt/vault-refused.log"
        [ -d "$rt" ] || exit 0
        [ -L "$log" ] && exit 0
        if [ -e "$log" ]; then { [ -f "$log" ] && [ -O "$log" ]; } || exit 0; chmod 600 "$log" || exit 0; fi
        umask 077; printf "%s\n" "$line" >> "$log"' _ "$rt" "$msg" ) >/dev/null 2>&1 || true
    [ "${CALLER_GUARD:-}" = log ] && return 0
    echo "vault-gate: refused ($why): no terminal, and the login session is not a local one (session $sid, remote ${rhost:--}, unit ${unit:--}). Allow a caller by name in ~/.config/vault-gate/config (REMOTE_CALLERS_OK, CALLER_UNITS_OK); one line is in $rt/vault-refused.log." >&2
    exit 77
}
# <<< caller_guard
vg_caller_guard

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

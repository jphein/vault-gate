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
# vault-login.sh — re-LOGIN the Vaultwarden CLI on this host after a server-side logout (changed master password,
# "deauthorize sessions", or a revoked session) and cache the session token exactly like vault-unlock.sh does.
# Run interactively in a window JP's hands are on: `bw login` asks for the master password (and 2FA if set).
# Never logs the password or the token. Sen 2026-11-07 (familiar CLI logged out at 13:14:59).
# This repo is public: the account (VAULT_EMAIL) and the server (VAULT_SERVER) come from the host's
# ~/.config/vault-gate/config or the environment, never from this file. A lane host (LANE_HOST=1) never logs in.
set -u
BW="$HOME/.npm-global/bin/bw"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
SESSION_FILE="$RUNTIME_DIR/bw-session-token"
CFG="$HOME/.config/vault-gate/config"; STORAGE="keyring"; LANE_HOST=0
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
vg_config "$CFG"
command -v secret-tool >/dev/null 2>&1 || STORAGE="file"
EMAIL="${VAULT_EMAIL:-}"; SERVER="${VAULT_SERVER:-}"
[ "$LANE_HOST" = 1 ] && { echo "no vault on this host ($(hostname)): lane hosts never log in"; sleep 4; exit 2; }
[ -n "$EMAIL" ] && [ -n "$SERVER" ] || { echo "set VAULT_EMAIL and VAULT_SERVER in $CFG"; sleep 6; exit 2; }
# >>> runtime_safe (the same text in vault-unlock.sh, vault-login.sh and vault-gate.sh; tests/install.sh compares them)
# runtime_safe DIR: DIR is absolute, every component from / down to it is a real directory (no link, no . or ..), owned
# by root or this user and writable by neither group nor world, and DIR itself is this user's with mode 0700. Checked
# before anything is written there: whoever can write an ancestor could swap the directory between check and write.
runtime_safe() {
    local p=/ rest owner mode me part
    me="$(id -u)"
    case "$1" in /*) rest="$1" ;; *) return 1 ;; esac
    while :; do
        [ ! -L "$p" ] && [ -d "$p" ] || return 1
        read -r owner mode < <(stat -c '%u %a' -- "$p" 2>/dev/null) || return 1
        { [ "$owner" = 0 ] || [ "$owner" = "$me" ]; } && (( (8#$mode & 8#022) == 0 )) || return 1
        while [ "${rest#/}" != "$rest" ]; do rest="${rest#/}"; done
        [ -n "$rest" ] || break
        part="${rest%%/*}"
        case "$part" in .|..) return 1 ;; esac
        p="${p%/}/$part"
        case "$rest" in */*) rest="${rest#*/}" ;; *) rest="" ;; esac
    done
    [ "$owner" = "$me" ] && [ "$mode" = 700 ]
}
# <<< runtime_safe
# the token file lives here: the dir and every directory above it are checked before the CLI runs or anything is written
if ! runtime_safe "$RUNTIME_DIR"; then
    echo "$RUNTIME_DIR is not a private (0700, mine) runtime dir on a safe path (no link, no ancestor others can write); refusing to keep the token there"; sleep 6; exit 2
fi
umask 077

cli_status() { BW_SESSION="${1:-}" "$BW" status 2>/dev/null | python3 -I -c 'import sys,json; print(json.load(sys.stdin).get("status","?"))' 2>/dev/null || echo '?'; }

# status FIRST: the CLI refuses `config server` while any account is logged in ("Logout required before server
# config update"), so a merely locked vault must go to the unlock window before anything is changed
status=$(cli_status)
if [ "$status" != "unauthenticated" ]; then
    echo "Status is '$status', not unauthenticated: use the normal unlock window instead."; sleep 4; exit 0
fi
"$BW" config server "$SERVER" >/dev/null 2>&1 || { echo "could not set server $SERVER"; sleep 6; exit 1; }
echo "Vault LOGIN on $(hostname) -> $SERVER: the CLI was logged out server-side. Email $EMAIL; master password + 2FA if asked."

# vault-unlock.sh's token_write: under the gate's token lock; the keyring entry is read back and must EQUAL the new
# token (a stale entry from before the logout would be preferred by the gate and the wrapper), else it is cleared and
# the file holds the token
# token_file TOKEN: vault-unlock.sh's: a new 0600 file renamed over the token file, never written through a link
token_file() {
    local tmp
    tmp="$(mktemp "$RUNTIME_DIR/.bw-session-token.XXXXXX")" || return 1
    if printf '%s' "$1" > "$tmp" && chmod 600 "$tmp" && mv -fT -- "$tmp" "$SESSION_FILE"; then return 0; fi
    rm -f -- "$tmp"; return 1
}
token_write() {
    local token="$1" readback
    exec 8>"$RUNTIME_DIR/vault-gate.tokenlock"
    flock -w 30 8 || echo "WARNING: token lock busy for 30 s; publishing anyway so the login is not wasted" >&2
    if [ "$STORAGE" = "keyring" ]; then
        printf '%s\n' "$token" | secret-tool store --label="Bitwarden session (vault-gate)" service vault-gate account bw-session 2>/dev/null || true
        readback=$(secret-tool lookup service vault-gate account bw-session 2>/dev/null || true)
        if [ "$readback" != "$token" ]; then
            secret-tool clear service vault-gate account bw-session 2>/dev/null || true
            token_file "$token" || echo "WARNING: the token could not be written to $SESSION_FILE" >&2
            STORAGE="file"
        fi
    else
        token_file "$token" || echo "WARNING: the token could not be written to $SESSION_FILE" >&2
    fi
    flock -u 8 2>/dev/null || true
}

token=$("$BW" login "$EMAIL" --raw) || { echo "login failed"; sleep 6; exit 1; }
[ -n "$token" ] || { echo "no session token returned"; sleep 6; exit 1; }
token_write "$token"
verify=$(cli_status "$token")
BW_SESSION="$token" "$BW" sync >/dev/null 2>&1 && echo "synced" || echo "sync failed (run bw sync later)"
unset token
echo "Vault status now: $verify (token cached: $STORAGE). This window closes in 5 s."
sleep 5

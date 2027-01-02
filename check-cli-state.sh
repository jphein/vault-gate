#!/usr/bin/env bash
# check-cli-state.sh — CHECK vault-cli-state (row 89ba0555): one line in ~/.local/state/checks/vault-cli-state.line.
#   fail  data.json holds only "stateVersion" (wiped by the lowdb race: logged out), or no active account (logged out
#         some other way), or it cannot be read: every vault read fails until a re-login (vault-login.sh, in a window
#         JP's hands are on)
#   warn  logged in, but the CLI entry is not wrapped by cli-lock (cli-lock.sh install); or the CLI held the lock past
#         30 s (unread)
#   ok    an active account and a wrapped entry
# Every logged-in line also names the VAULT's lock state (Sen 2026-11-30 06:50: "entry locked" was read as "vault
# locked" at 06:46 and 06:49 while the cached session was valid): "vault unlocked" only when the cached session token
# (keyring, then $XDG_RUNTIME_DIR/bw-session-token, as bw-wrapper.sh reads it) is present AND one status call with it
# (--nointeraction, stdin closed, the token in the environment only) answers "unlocked"; "vault locked" with no
# cached session or when the CLI answers "locked"; "vault lock state unknown" when the call fails or answers anything
# else. Only the status word is read from the call's output; the token, email, id and server never reach the line.
# Reads under the same host lock the CLI takes (never mid-write), and reads key NAMES and the presence of the active
# account id only, never a value. A host with no CLI (a lane host) writes nothing.
set -u
DATA="${VAULT_CLI_DATA:-${BITWARDENCLI_APPDATA_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/Bitwarden CLI}/data.json}"
OUT="${CHECKS_DIR:-$HOME/.local/state/checks}"
RT="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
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
here=$(cd "$(dirname "$0")" && pwd)
"$here/cli-lock.sh" check >/dev/null 2>&1; lk=$?
[ "$lk" = 2 ] && exit 0
h=$(hostname -s)
exec 9>>"$RT/vault-cli.lock"
if ! flock -w "${CHECK_LOCK_WAIT:-30}" 9; then
  state=busy
else
  state=$(python3 -I -c '
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    print("unreadable"); sys.exit()
if not isinstance(d, dict): print("unreadable")
elif list(d) == ["stateVersion"]: print("wiped")
elif d.get("global_account_activeAccountId"): print("in")
else: print("out")' "$DATA" 2>/dev/null || echo unreadable)
fi
flock -u 9 2>/dev/null
exec 9>&-
# The vault's lock state: only when logged in, and only after the host lock is released (the wrapped entry takes it)
vault=""
if [ "$state" = in ]; then
  STORAGE=keyring
  vg_config "$HOME/.config/vault-gate/config"
  tok=""
  if [ "$STORAGE" = keyring ] && command -v secret-tool >/dev/null 2>&1; then
    tok=$(timeout 5 secret-tool lookup service vault-gate account bw-session 2>/dev/null </dev/null || true)
  fi
  [ -z "$tok" ] && [ -f "$RT/bw-session-token" ] && tok=$(cat "$RT/bw-session-token" 2>/dev/null || true)
  if [ -z "$tok" ]; then
    vault="vault locked (no cached session)"
  else
    C=b""w
    ENTRY="${VAULT_CLI_ENTRY:-$HOME/.npm-global/bin/$C}"
    # The CLI's own exit decides first (Sen r1 7282507550): its output goes into a variable, and only a clean exit
    # (rc 0; never timeout's 124/137) gets parsed. A CLI that prints unlocked JSON and then fails or hangs is unknown.
    out=$(BW_SESSION="$tok" timeout -k 5 "${CHECK_STATUS_WAIT:-30}" "$ENTRY" --nointeraction status </dev/null 2>/dev/null)
    rc=$?
    if [ "$rc" != 0 ]; then
      st="exit $rc"
    else
      st=$(printf '%s' "$out" | python3 -I -c '
import json, sys
try:
    s = json.load(sys.stdin).get("status")
except Exception:
    s = None
print(s if s in ("unlocked", "locked", "unauthenticated") else "unknown")' 2>/dev/null) || st=unknown
    fi
    unset out
    case "$st" in
      unlocked) vault="vault unlocked" ;;
      locked)   vault="vault locked (cached session rejected)" ;;
      *)        vault="vault lock state unknown (the status call answered ${st:-nothing})" ;;
    esac
  fi
  unset tok
fi
mt=$(stat -c %y "$DATA" 2>/dev/null | cut -c1-16)
case "$state" in
  wiped)      line="CHECK vault-cli-state fail · $h: the vault CLI's state was wiped at $mt (data.json holds only stateVersion: logged out) · re-login with vault-login.sh in a window JP's hands are on" ;;
  out)        line="CHECK vault-cli-state fail · $h: the vault CLI has no active account (logged out) · re-login with vault-login.sh in a window JP's hands are on" ;;
  unreadable) line="CHECK vault-cli-state fail · $h: the vault CLI's data.json is unreadable · look at it before any vault read" ;;
  busy)       line="CHECK vault-cli-state warn · $h: a CLI held the host lock past ${CHECK_LOCK_WAIT:-30} s, state not read · read it next run" ;;
  in) if [ "$lk" = 0 ]; then line="CHECK vault-cli-state ok · $h: logged in, $vault, CLI entry wrapped by cli-lock · nothing to do"
      else line="CHECK vault-cli-state warn · $h: logged in, $vault, but the CLI entry is not wrapped by cli-lock (a concurrent start can wipe it) · vault-gate cli-lock.sh install"; fi ;;
esac
mkdir -p "$OUT"; tmp=$(mktemp "$OUT/.vault-cli-state.XXXXXX"); printf '%s\n' "$line" > "$tmp"; mv -fT "$tmp" "$OUT/vault-cli-state.line"
printf '%s\n' "$line"

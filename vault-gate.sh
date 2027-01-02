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
# vault-gate.sh — Claude Code PreToolUse hook for vault access
# Ensures Vaultwarden is unlocked before any bw command runs.
# If locked, opens Ghostty for interactive unlock, waits for token.
# Exit 0 = allow command, Exit 2 = block command.
# Status messages go to stderr so Claude Code sees them.
# vault-gate.sh --dry-run: say which window it would open instead of opening one, and leave the cached token alone
# (it still writes its log and lock state). Only that explicit argument turns it on: the hook runs this script with
# no argument, and neither the environment nor the config file can (VG_DRY_RUN is set here, first, and readonly).
# Any other argument is refused.

case "$#:${1:-}" in
    0:) VG_DRY_RUN="" ;;
    1:--dry-run) VG_DRY_RUN=1 ;;
    *) echo "BLOCKED: vault-gate.sh takes no argument, or only --dry-run." >&2; exit 2 ;;
esac
readonly VG_DRY_RUN

BW="${VAULT_GATE_BW:-$HOME/.npm-global/bin/bw}"   # VAULT_GATE_BW: a stub for tests
# the installed copy (install.sh) uses the copies beside it, however it was reached; run from a checkout, as before
SCRIPTS="$HOME/.claude/scripts"
[ "$(dirname -- "$(readlink -f -- "$0")")" != "$HOME/.local/lib/vault-gate" ] || SCRIPTS="$HOME/.local/lib/vault-gate"
UNLOCK_SCRIPT="$SCRIPTS/vault-unlock.sh"
POLL_INTERVAL=1
MAX_WAIT="${VAULT_GATE_MAX_WAIT:-120}"  # seconds (tests shorten it)
# Decimal seconds only, read as base 10 (08 is 8). Anything else (1x, an expression) would be evaluated by shell
# arithmetic; it means no wait at all, which is what the old loop's numeric test did with it: the command is blocked.
case "$MAX_WAIT" in
    [0-9]|[0-9][0-9]|[0-9][0-9][0-9]|[0-9][0-9][0-9][0-9]) MAX_WAIT=$((10#$MAX_WAIT)) ;;
    *) echo "VAULT: VAULT_GATE_MAX_WAIT is not a whole number of seconds (0-9999); not waiting." >&2; MAX_WAIT=0 ;;
esac
# The status calls before the wait are bounded too: a CLI that does not answer in time is an answer that cannot be
# read, and leads to the unlock window like any other (tests shorten it). Whole seconds 1-999, else the default.
STATUS_TIMEOUT="${VAULT_GATE_STATUS_TIMEOUT:-15}"
case "$STATUS_TIMEOUT" in
    [1-9]|[1-9][0-9]|[1-9][0-9][0-9]) ;;
    *) STATUS_TIMEOUT=15 ;;
esac
# >>> vg_caps: install.sh's HOOK_TIMEOUT (300 s) is derived from these caps (HOOK_WAIT_BOUND); an override above one
# would let Claude Code cut the hook mid-window, so it is held to the cap, with one line (tests/install.sh runs this)
MAX_WAIT_CAP=120
STATUS_TIMEOUT_CAP=15
DESKTOPS_CAP=3
[ "$MAX_WAIT" -le "$MAX_WAIT_CAP" ] || { echo "VAULT: VAULT_GATE_MAX_WAIT=$MAX_WAIT is held to $MAX_WAIT_CAP s: the hook's timeout allows no more." >&2; MAX_WAIT=$MAX_WAIT_CAP; }
[ "$STATUS_TIMEOUT" -le "$STATUS_TIMEOUT_CAP" ] || { echo "VAULT: VAULT_GATE_STATUS_TIMEOUT=$STATUS_TIMEOUT is held to $STATUS_TIMEOUT_CAP s: the hook's timeout allows no more." >&2; STATUS_TIMEOUT=$STATUS_TIMEOUT_CAP; }
# <<< vg_caps
# >>> vg_steps (vault-gate #40): the steps that ran with no bound, each with one now, fixed (no override), counted in
# install.sh's HOOK_WAIT_BOUND. A step cut at its bound fails CLOSED (tests/bounds.sh holds each one under a stub):
# the first keyring lookup: a cut lookup is no token, never the part of a value it printed
READ_BOUND=3
# a pre-wait clear of a stale token: its keyring calls end by this deadline; a cut call, or its lock not taken, BLOCKS
CLEAR_BOUND=5
# loginctl (the seat0 check), every call by this deadline: a cut check is "no desktop here" (the headless path)
SEATS_BOUND=3
# one desktop probe over ssh, the connect included: a cut probe skips that desktop
PROBE_BOUND=6
# opening the window over ssh, the connect included: a cut open BLOCKS
OPEN_BOUND=8
# ask add: a cut call leaves the card unfiled, logged with its status
ASK_BOUND=8
# <<< vg_steps
# Seconds from a clock that only moves forward (/proc/uptime), so a wall-clock step cannot stretch or cut the wait;
# date +%s only where uptime is missing. VAULT_GATE_UPTIME: another file, for tests.
UPTIME_FILE="${VAULT_GATE_UPTIME:-/proc/uptime}"
if [ -r "$UPTIME_FILE" ]; then clock_s() { local u="" _r; read -r u _r < "$UPTIME_FILE" 2>/dev/null; echo "${u%%.*}"; }
else clock_s() { date +%s 2>/dev/null; }; fi
# now_left: NOW from the clock and LEFT (seconds to DEADLINE, at least 1). A reading that is not a number blocks the
# command (exit 2): it is never used in arithmetic. Called directly, never in $( ), so the exit is the script's.
now_left() {
    NOW=$(clock_s)
    case "$NOW" in ''|*[!0-9]*) echo "BLOCKED: vault-gate could not read the clock; try the bw command again." >&2; exit 2 ;; esac
    [ "${#NOW}" -le 12 ] || { echo "BLOCKED: vault-gate could not read the clock; try the bw command again." >&2; exit 2; }
    NOW=$((10#$NOW))   # decimal: a leading zero (08) is not octal
    LEFT=$(( ${DEADLINE:-NOW} - NOW )); [ "$LEFT" -ge 1 ] || LEFT=1
}

# D-Bus address needed for secret-tool in shells spawned outside GNOME session
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=/run/user/$(id -u)/bus}"

# User-private tmpfs (mode 700, cleaned on logout, not written to disk)
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
umask 077   # every state file here (lock, card, log, token fallback) is private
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
# the dir and every directory above it, before any state is written there
if ! runtime_safe "$RUNTIME_DIR"; then
    echo "BLOCKED: $RUNTIME_DIR is not a private (0700, mine) runtime dir on a safe path (no link, no ancestor others can write); refusing to keep vault state there." >&2
    exit 2
fi
STATUS_FILE="$RUNTIME_DIR/bw-unlock-status"
LOG="$RUNTIME_DIR/vault-gate.log"

# Always log invocation so the absence of an unlock window doesn't hide whether
# the hook actually fired. Runs before any conditional, regardless of vault state.
{
    echo "[$(date -Iseconds)] entered: pid=$$ ppid=$PPID parent=$(ps -o comm= -p $PPID 2>/dev/null || echo '?') argv=$0"
} >> "$LOG" 2>/dev/null || true

# --- Config ---
# STORAGE=keyring (default) — GNOME Keyring via secret-tool
# STORAGE=file             — plaintext in $XDG_RUNTIME_DIR (mode 700 dir)
CONFIG_FILE="$HOME/.config/vault-gate/config"
STORAGE="keyring"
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
vg_config "$CONFIG_FILE"
# >>> vg_desktops: the desktops a headless host probes, at most DESKTOPS_CAP of them (each probe may take its 4 s
# connect timeout; the hook's timeout is derived for that many). Split on blanks, never globbed.
read -r -a DESKTOPS <<< "${REMOTE_DESKTOP:-${REMOTE_DESKTOPS:-katana wakizashi}}"
if [ "${#DESKTOPS[@]}" -gt "$DESKTOPS_CAP" ]; then
    echo "VAULT: ${#DESKTOPS[@]} desktops configured; probing the first $DESKTOPS_CAP: the hook's timeout allows no more." >&2
    DESKTOPS=("${DESKTOPS[@]:0:$DESKTOPS_CAP}")
fi
# <<< vg_desktops

# Lane hosts never unlock the vault (Sen 2026-11-17): a secret reaches a lane host only as a 0600 file the lead places.
# A host with no vault CLI, or whose own (unsynced) config says LANE_HOST=1, refuses at once: no window, no card.
# (serialhub 19:06: no CLI, a local unlock window ran, its script failed, and this gate said "too many wrong passwords".)
if [ "${LANE_HOST:-0}" = 1 ] || [ ! -x "$BW" ]; then
    echo "BLOCKED: no vault on this host ($(hostname): $([ "${LANE_HOST:-0}" = 1 ] && echo "LANE_HOST=1 in $CONFIG_FILE" || echo "$BW is not installed")). Lane hosts never unlock the vault; a secret reaches them only as a 0600 file the lead places. Ask the lead." >&2
    { echo "[$(date -Iseconds)] refused: no vault on this host"; } >> "$LOG" 2>/dev/null || true
    exit 2
fi

# Fallback to file if secret-tool is unavailable
if [ "$STORAGE" = "keyring" ] && ! command -v secret-tool >/dev/null 2>&1; then
    echo "VAULT: secret-tool not found, falling back to file storage." >&2
    STORAGE="file"
fi

SESSION_FILE="$RUNTIME_DIR/bw-session-token"
LOCKFILE="$RUNTIME_DIR/vault-gate.lockfile"     # flock: the whole launch decision (inspect, reclaim, probe, launch, card)
TOKENLOCK="$RUNTIME_DIR/vault-gate.tokenlock"   # flock: token clear (here) vs token publish (vault-unlock.sh); never held long

# --- Storage helpers ---

token_read() {   # token_read <secs>: the keyring lookup is bounded to that many seconds (READ_BOUND first, LEFT in the wait)
    if [ "$STORAGE" = "keyring" ]; then
        local val rc
        val=$(timeout -k 1 "$1" secret-tool lookup service vault-gate account bw-session 2>/dev/null); rc=$?
        # Only a lookup that ended by itself with 0 gives a value. A cut one (124, or 137 after the kill) is no token:
        # whatever it printed before the cut is never used, and the file fallback is not read in its place (#40).
        case "$rc" in
            124|137) echo "VAULT: the keyring lookup did not answer within ${1}s: treated as no token." >&2; return 0 ;;
            0) if [ -n "$val" ]; then echo "$val"; return; fi ;;
        esac
        # vault-unlock.sh may have fallen back to file if keyring write failed
        [ -f "$SESSION_FILE" ] && cat "$SESSION_FILE" || true
    else
        [ -f "$SESSION_FILE" ] && cat "$SESSION_FILE" || true
    fi
}

# The parser of the CLI's status output: it reads the raw bytes (a NUL makes the JSON invalid) and prints only an exact
# known word, so nothing a shell strips afterwards (a trailing newline) can turn another value into one.
readonly VG_STATUS_PARSE='import json, sys
try:
    d = json.loads(sys.stdin.buffer.read())
except Exception:
    sys.exit(1)
s = d.get("status") if isinstance(d, dict) else None
print(s if s in ("unlocked", "locked", "unauthenticated") else "unknown")'

cli_status() {   # cli_status <secs> [token]: "unlocked", "locked", "unauthenticated" or "unknown"
    # A word counts only when the CLI itself exited 0 within <secs> AND the parser accepted its output: output followed
    # by a timeout or a failing exit is not an answer. The CLI's output goes straight into the parser (never through a
    # shell variable), and the exit status of each side is read from PIPESTATUS.
    local w
    w=$( { if [ -n "${2:-}" ]; then BW_SESSION="$2" timeout -k 1 "$1" "$BW" status
           else timeout -k 1 "$1" "$BW" status; fi; } 2>/dev/null \
         | python3 -I -c "$VG_STATUS_PARSE" 2>/dev/null
         s=("${PIPESTATUS[@]}"); [ "${s[0]}" = 0 ] && [ "${s[1]}" = 0 ] ) || w=""
    case "$w" in unlocked|locked|unauthenticated) echo "$w" ;; *) echo unknown ;; esac
}

token_clear() {   # clear ONLY the value we found stale, under the lock the publisher (vault-unlock.sh) also takes
    local stale="$1"   # token_clear <token> [deadline]: with the wait's deadline, each keyring call is bounded by the
    # time left WHEN IT STARTS (now_left after the lock, and again before the clear): one reading taken before the
    # lock let a 5 s lock wait and a slow lookup each reuse it, about LEFT + 7 s past the deadline (xreview r1, #38)
    # Exit status (#40): 0 = done (cleared, or nothing of ours to clear); 75 = the lock was not taken in time; 3 = a
    # keyring call was cut at the deadline. Either failure means the token may still be there: the pre-wait caller
    # BLOCKS on it, never goes on as if it were cleared; the wait loop just polls again.
    (
        flock -w 5 8 || exit 75
        local bound=() cur rc
        [ -z "${2:-}" ] || { DEADLINE="$2"; now_left; bound=(timeout -k 1 "$LEFT"); }   # recompute: after the lock
        # clear only the backend(s) that actually hold the stale value: a fresh token in the other one survives
        if [ "$STORAGE" = "keyring" ]; then
            cur=$("${bound[@]}" secret-tool lookup service vault-gate account bw-session 2>/dev/null); rc=$?
            case "$rc" in 124|137) exit 3 ;; esac
            if [ "$rc" = 0 ] && [ "$cur" = "$stale" ]; then
                [ -z "${2:-}" ] || { now_left; bound=(timeout -k 1 "$LEFT"); }   # recompute: before the clear
                "${bound[@]}" secret-tool clear service vault-gate account bw-session 2>/dev/null; rc=$?
                case "$rc" in 124|137) exit 3 ;; esac
            fi
        fi
        if [ -f "$SESSION_FILE" ] && [ "$(cat "$SESSION_FILE")" = "$stale" ]; then
            rm -f "$SESSION_FILE"
        fi
    ) 8>"$TOKENLOCK"
}

# --- Check if vault is already unlocked ---

TOKEN=$(token_read "$READ_BOUND")
if [ -n "$TOKEN" ]; then
    STATUS=$(cli_status "$STATUS_TIMEOUT" "$TOKEN")
    [ -n "$STATUS" ] || STATUS=unknown
    case "$STATUS" in
        unlocked)
            exit 0 ;;
        *)
            # locked/unauthenticated is a DEFINITE answer: the token is stale. Any other answer (the CLI missing, a
            # timeout, output that does not parse) cannot verify the token, so it is treated the same way: only a
            # verified token lets the command run, and the unlock window is the way back. Never in a dry run
            # (2026-11-06 13:06: a dry run with a stub bw that said "locked" deleted JP's valid 12:42 token; the
            # window and card that followed were real).
            if [ -n "$VG_DRY_RUN" ]; then
                echo "DRY-RUN: bw says $STATUS for the cached token; a real run would clear it. Nothing touched." >&2
                exit 0
            fi
            # bounded (#40): the keyring calls end by CLEAR_BOUND from here; a cut call or a lock not taken BLOCKS
            DEADLINE=""; now_left
            if ! token_clear "$TOKEN" "$((NOW + CLEAR_BOUND))"; then
                echo "BLOCKED: vault-gate could not clear the stale cached token within ${CLEAR_BOUND}s (the keyring or its lock did not answer); no unlock window was opened. Try the bw command again." >&2
                exit 2
            fi
            case "$STATUS" in
                locked|unauthenticated) echo "VAULT: Cached token is $STATUS, need fresh unlock." >&2 ;;
                *) echo "VAULT: could not verify the cached token (bw status: $STATUS); cleared it, need fresh unlock." >&2 ;;
            esac ;;
    esac
fi

# Check vault status without a session
STATUS=$(cli_status "$STATUS_TIMEOUT")

if [ "$STATUS" = "unauthenticated" ]; then
    # Logged out (a server-side logout, a changed master password, a revoked session): the same window as an unlock,
    # running vault-login.sh instead (the login asks for the master password and 2FA; JP's hands, never an agent).
    # Before 2026-11-27 this printed a copy-paste line and exited 2; the window path below is the fix (Sen, JP at katana).
    LOGIN_SCRIPT="${VAULT_GATE_LOGIN_SCRIPT:-$SCRIPTS/vault-login.sh}"
    [ -f "$LOGIN_SCRIPT" ] || LOGIN_SCRIPT="$(cd "$(dirname "$0")" && pwd)/vault-login.sh"
    if [ ! -f "$LOGIN_SCRIPT" ]; then
        echo "BLOCKED: Vault not logged in and no vault-login.sh is installed (run vault-gate's install.sh)." >&2
        exit 2
    fi
    UNLOCK_SCRIPT="$LOGIN_SCRIPT"
    echo "VAULT: not logged in: the window runs vault-login.sh (email, master password, 2FA)." >&2
fi

# --- Vault is locked — launch interactive unlock ---

echo "VAULT: Vault is locked. Opening unlock window..." >&2

# The launch decision (inspect the lock, reclaim a stale one, probe, launch) runs under one flock: two callers can
# never both launch, and a fresh lock can never be reclaimed by a late caller. Released before the wait below.
exec 9>"$LOCKFILE"
if ! flock -w 20 9; then
    echo "BLOCKED: another caller is opening the unlock window; retry in a minute." >&2
    exit 2
fi
# A headless host's earlier caller opened a window on a desktop within LOCK_TTL: refuse at once, don't wait MAX_WAIT.
LOCK="$RUNTIME_DIR/vault-gate.remote-open"; LOCK_TTL="${LOCK_TTL:-600}"   # a directory: mkdir is the atomic acquire
if [ -d "$LOCK" ] && [ $(( $(date +%s) - $(stat -c %Y "$LOCK") )) -lt "$LOCK_TTL" ]; then
    echo "BLOCKED: unlock pending, card $(cat "$LOCK/card" 2>/dev/null || echo unfiled): a Vault Unlock window is open on $(cat "$LOCK/desk" 2>/dev/null || echo '?') since $(date -d "@$(stat -c %Y "$LOCK")" +%H:%M). Retry after JP unlocks (tmux 'vault-unlock' on $(hostname))." >&2
    exit 2
fi

if [ -f "$STATUS_FILE" ] && [ $(( $(date +%s) - $(stat -c %Y "$STATUS_FILE") )) -ge "$LOCK_TTL" ]; then
    rm -f "$STATUS_FILE"   # an abandoned unlock (window closed mid-way) left "unlocking"/"pending" behind: not proof of a live owner
fi
if [ -f "$STATUS_FILE" ] && [ "$(cat "$STATUS_FILE" 2>/dev/null)" = "unlocking" ]; then
    echo "VAULT: Unlock already in progress, waiting..." >&2
else
    rm -f "$STATUS_FILE"

    {
        echo "[$(date -Iseconds)] storage=$STORAGE unlock_script=$UNLOCK_SCRIPT"
    } >> "$LOG" 2>/dev/null || true

    # --- Where can a window appear? ---
    # A desktop THIS host shows = a seat0 graphical session of this user (loginctl). "Is gnome-shell running" was
    # the wrong test: familiar runs a HEADLESS gnome-shell (wayland-lane2, for the lane browsers), so the window
    # opened on a display nobody looks at and every lane waited out MAX_WAIT (2026-11-06, four lanes x 120 s).
    # Bounded (#40): every loginctl call ends by SEATS_BOUND from here. A cut call, or the deadline passing between
    # calls, is "no desktop here": the headless path below (a window over ssh and a card), never a local window.
    local_session=""; seats_cut=""
    DEADLINE=""; now_left; DEADLINE=$((NOW + SEATS_BOUND)); now_left
    seats=$(timeout -k 1 "$LEFT" loginctl list-sessions --no-legend 2>/dev/null); rc=$?
    case "$rc" in 124|137) seats=""; seats_cut=1 ;; esac
    for s in $(awk '{print $1}' <<<"$seats"); do
        now_left; [ "$NOW" -lt "$DEADLINE" ] || { seats_cut=1; break; }
        info=$(timeout -k 1 "$LEFT" loginctl show-session "$s" -p Name -p Seat -p Type -p Active 2>/dev/null); rc=$?
        case "$rc" in 124|137) seats_cut=1; break ;; esac
        [ "$(sed -n 's/^Name=//p' <<<"$info")" = "$USER" ] || continue
        [ "$(sed -n 's/^Seat=//p' <<<"$info")" = "seat0" ] || continue
        [ "$(sed -n 's/^Active=//p' <<<"$info")" = "yes" ] || continue
        case "$(sed -n 's/^Type=//p' <<<"$info")" in wayland|x11) local_session="$s"; break ;; esac
    done
    DEADLINE=""
    if [ -n "$seats_cut" ]; then
        local_session=""
        echo "VAULT: loginctl did not answer within ${SEATS_BOUND}s: treated as no desktop here (the headless path)." >&2
    fi

    if [ -z "$local_session" ]; then
        # Headless: run the unlock here in tmux (vault-unlock.sh: retries, keyring, status file) and open a window
        # on JP's active desktop that attaches to it over ssh. One window per LOCK_TTL; meanwhile every caller is
        # refused at once with the card id instead of waiting out MAX_WAIT.
        SSH="${VAULT_GATE_SSH:-ssh}"
        pick_desktop() {   # the unlocked desktop with the most recent input; else the first reachable; else none
            local h best="" best_idle="" out idle locked
            for h in "${DESKTOPS[@]}"; do
                # bounded as a whole (#40): ConnectTimeout covers only the connect; a cut probe skips this desktop
                out=$(timeout -k 1 "$PROBE_BOUND" "$SSH" -o BatchMode=yes -o ConnectTimeout=4 "$h" 'gdbus call --session --dest org.gnome.Mutter.IdleMonitor --object-path /org/gnome/Mutter/IdleMonitor/Core --method org.gnome.Mutter.IdleMonitor.GetIdletime 2>/dev/null; gdbus call --session --dest org.gnome.ScreenSaver --object-path /org/gnome/ScreenSaver --method org.gnome.ScreenSaver.GetActive 2>/dev/null' 2>/dev/null) \
                    || { rc=$?; case "$rc" in 124|137) echo "VAULT: $h did not answer the desktop probe within ${PROBE_BOUND}s; skipped." >&2 ;; esac; continue; }
                idle=$(sed -n 's/.*uint64 \([0-9][0-9]*\).*/\1/p' <<<"$out" | head -1); locked=$(grep -oE '\((true|false),\)' <<<"$out" | grep -oE 'true|false')
                [ -n "$idle" ] || idle=999999999; [ "$locked" = true ] && idle=$((idle + 1000000000))   # a locked screen loses to any unlocked one
                if [ -z "$best" ] || [ "$idle" -lt "$best_idle" ]; then best="$h"; best_idle="$idle"; fi
            done
            [ -n "$best" ] && echo "$best"
        }
        # Under the flock: the freshness check above already passed, so any lock dir here is stale.
        [ -d "$LOCK" ] && rm -rf "$LOCK"
        mkdir "$LOCK" 2>/dev/null || { echo "BLOCKED: cannot create $LOCK" >&2; exit 2; }
        desk=$(pick_desktop)
        if [ -z "$desk" ]; then
            rmdir "$LOCK" 2>/dev/null
            echo "BLOCKED: Vault is locked and no desktop (${REMOTE_DESKTOP:-${REMOTE_DESKTOPS:-katana wakizashi}}) answers. Unlock from a terminal: ssh -t $(hostname) bw unlock" >&2
            exit 2
        fi
        if command -v tmux >/dev/null 2>&1; then
            remote_cmd="ssh -t $(hostname) tmux attach -t vault-unlock"
        else
            remote_cmd="ssh -t $(printf %q "$(hostname)") /bin/bash -p $(printf %q "$SCRIPTS/vault-unlock-inline.sh")"
        fi
        open_cmd="systemd-run --user --collect --quiet /usr/bin/ghostty --title='Vault Unlock ($(hostname))' -e $remote_cmd"
        if [ -n "$VG_DRY_RUN" ]; then
            echo "DRY-RUN: would open on $desk: $open_cmd" >&2
            rmdir "$LOCK" 2>/dev/null
            exit 0
        fi
        if command -v tmux >/dev/null 2>&1; then
            tmux kill-session -t vault-unlock 2>/dev/null || true
            tmux new-session -d -s vault-unlock "/bin/bash -p '$UNLOCK_SCRIPT'"
        fi
        # bounded as a whole (#40): a cut open BLOCKS, as a failed one does
        if ! timeout -k 1 "$OPEN_BOUND" "$SSH" -o BatchMode=yes -o ConnectTimeout=6 "$desk" "$open_cmd" >/dev/null 2>&1; then
            rm -rf "$LOCK"
            echo "BLOCKED: could not open the unlock window on $desk. Unlock from a terminal: ssh -t $(hostname) tmux attach -t vault-unlock" >&2
            exit 2
        fi
        printf '%s' "$desk" > "$LOCK/desk"; touch "$LOCK"
        card=unfiled
        if command -v ask >/dev/null 2>&1; then
            # The actor is mandatory for the gateway (exit 22 without it; 2026-11-11 01:33 the card stayed "unfiled" and
            # nothing said why). `ask add` has no --who flag (only done/no/snooze do): the actor goes in $ASK_WHO
            # (2026-11-14 07:4x: every unlock card on familiar went unfiled with a usage error since 11-11). A repeat merges into the open vault:unlock card by key, so this is idempotent.
            # bounded (#40): a cut call leaves the card unfiled, and its status goes to the log with the gateway's words
            out=$(ASK_WHO=vault-gate timeout -k 1 "$ASK_BOUND" ask add --key vault:unlock --title "Unlock the password vault on $(hostname)" \
                --action "do: type your master password in the 'Vault Unlock ($(hostname))' window on $desk" \
                --minutes 1 --due "$(date +%F)" --lane admin --owner vault-gate \
                --why "agent jobs on $(hostname) wait for the vault; every retry is refused until it is unlocked" \
                --close "file:$SESSION_FILE" 2>&1); arc=$?
            [ "$arc" -ne 0 ] || card=$(grep -oE '\b[0-9a-f]{12}\b' <<<"$out" | head -1)
            if [ -z "$card" ] || [ "$card" = unfiled ]; then   # card=unfiled is the preset, so test both
                card=unfiled
                # the gateway's own words go to the log, so an unfiled card is never silent again
                { printf '%s\n' "[$(date -Iseconds)] card unfiled: ask add said: $(tr -d '\000-\011\013-\037\177' <<<"$out" | tr '\n' ' ' | cut -c1-300) (rc $arc)"; } >> "$LOG" 2>/dev/null || true
            fi
        fi
        printf '%s' "$card" > "$LOCK/card"
        { echo "[$(date -Iseconds)] headless: window on $desk, card $card"; } >> "$LOG" 2>/dev/null || true
        echo "VAULT: Unlock window opened on $desk (tmux 'vault-unlock' on $(hostname)); card $card. Enter the master password there." >&2
    else
        # A local desktop: import its display env from the seat's gnome-shell (never the --headless one).
        for gui_pid in $(pgrep -u "$USER" -x gnome-shell 2>/dev/null); do
            grep -qa -- '--headless' "/proc/$gui_pid/cmdline" 2>/dev/null && continue
            [ -r "/proc/$gui_pid/environ" ] || continue
            while IFS= read -r var; do
                case "$var" in
                    DISPLAY=*|WAYLAND_DISPLAY=*|XDG_RUNTIME_DIR=*|GDK_BACKEND=*) export "$var" ;;
                esac
            done < <(tr '\0' '\n' < "/proc/$gui_pid/environ")
            break
        done
        export DISPLAY="${DISPLAY:-:0}"
        export WAYLAND_DISPLAY="${WAYLAND_DISPLAY:-wayland-0}"
        if [ -n "$VG_DRY_RUN" ]; then
            echo "DRY-RUN: would open on this desktop: a terminal running $UNLOCK_SCRIPT" >&2
            exit 0
        fi
        [ -d "$LOCK" ] && rm -rf "$LOCK"   # under the flock, and the freshness check above passed: stale
        mkdir "$LOCK" 2>/dev/null && printf '%s' "this desktop" > "$LOCK/desk" && printf 'local' > "$LOCK/card"
        if [ -x /usr/bin/ghostty ]; then
            /usr/bin/ghostty --title="Vault Unlock" -e /bin/bash -p "$UNLOCK_SCRIPT" >/dev/null 2>&1 &
        elif command -v gnome-terminal >/dev/null 2>&1; then
            gnome-terminal -- /bin/bash -p "$UNLOCK_SCRIPT" >/dev/null 2>&1 &
        else
            echo "BLOCKED: No terminal (ghostty/gnome-terminal) found." >&2
            exit 2
        fi
        echo "VAULT: Unlock window opened. Enter master password there." >&2
        disown
    fi
fi

flock -u 9 2>/dev/null || true   # launch done; other callers may now inspect the lock

# A dry run never waits: the wait can clear a token, and a dry run touches none. (Reached when an unlock already in
# progress skipped both window branches.)
if [ -n "$VG_DRY_RUN" ]; then
    echo "DRY-RUN: an unlock is already in progress; a real run would wait up to ${MAX_WAIT}s for it. Nothing touched." >&2
    exit 0
fi

# --- Wait for unlock to complete ---

# MAX_WAIT is seconds by the clock, not a count of polls: a slow poll (a keyring lookup, the CLI's status) used to
# stretch the wait well past MAX_WAIT. The wait now ends at the first check after the deadline, and the poll's keyring
# lookup, status call and stale-token clear are each bounded by the time left, read again as each call starts (at
# least 1 s; the clear's lock wait is 5 s), so the overrun is bounded too: the call that crosses the deadline ends
# within 1 + 1 s of it and every later one gets 1 s (install.sh's 14 s last-poll term). The steps before the wait
# (the first token check, the desktop probe, opening the window) are outside MAX_WAIT.
DEADLINE=""
now_left; WAIT_START=$NOW
DEADLINE=$((WAIT_START + MAX_WAIT))
WAITED=0
NEXT_NOTE=10
LAST_STATUS=""
while now_left; [ "$NOW" -lt "$DEADLINE" ]; do
    TOKEN=$(token_read "$LEFT")
    if [ -n "$TOKEN" ]; then
        now_left
        VERIFY=$(cli_status "$LEFT" "$TOKEN")
        if [ "$VERIFY" = "unlocked" ]; then
            echo "VAULT: Unlocked successfully. Proceeding." >&2
            exit 0
        fi
        case "$VERIFY" in locked|unauthenticated) token_clear "$TOKEN" "$DEADLINE" ;; esac   # only a definite bad token is cleared
    fi

    if [ -f "$STATUS_FILE" ]; then
        CURRENT_STATUS=$(cat "$STATUS_FILE" 2>/dev/null)
        if [ "$CURRENT_STATUS" != "$LAST_STATUS" ]; then
            case "$CURRENT_STATUS" in
                unlocking)
                    echo "VAULT: Wrong password entered. Retrying in unlock window..." >&2
                    ;;
                failed)
                    echo "BLOCKED: Vault unlock failed — too many wrong passwords. Try the bw command again to reopen the unlock window." >&2
                    exit 2
                    ;;
            esac
            LAST_STATUS="$CURRENT_STATUS"
        fi
    fi

    sleep $POLL_INTERVAL
    now_left; WAITED=$(( NOW - WAIT_START ))

    if [ "$WAITED" -ge "$NEXT_NOTE" ]; then
        echo "VAULT: Still waiting for unlock... (${WAITED}s/${MAX_WAIT}s)" >&2
        NEXT_NOTE=$(( (WAITED / 10 + 1) * 10 ))
    fi
done

echo "BLOCKED: Vault unlock timed out after ${MAX_WAIT}s. Try the bw command again." >&2
exit 2

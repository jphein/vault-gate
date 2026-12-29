#!/usr/bin/env bash
# vault-gate #40: every vault-gate.sh step that used to run with no time bound has one, and a step cut at its bound
# fails CLOSED: never the allow path (exit 0), never a value it did not finish reading.
#   the first keyring lookup  -> no token (a partial value is never used)
#   a pre-wait clear          -> BLOCKED (never on as if the token were cleared)
#   loginctl                  -> the headless path (no desktop here)
#   a desktop probe over ssh  -> that desktop is skipped; none left -> BLOCKED
#   opening the window (ssh)  -> BLOCKED
#   ask add                   -> card unfiled, logged
# Each row holds one stub HOLD s. The stub leaves a mark first, and the row checks that mark before anything else, so a
# fast "pass" cannot come from a stub the gate never reached. Each row checks the outcome words as well as the time.
# No vault, no desktop, no network: bw, secret-tool, loginctl, ssh, tmux and ask are all stubs on a private PATH.
#   tests/bounds.sh
set -uo pipefail
umask 022
R="$(cd "$(dirname "$0")/.." && pwd)"; fails=0
bad() { echo "FAIL: $*"; fails=$((fails+1)); }; ok() { echo "ok:   $*"; }
# the scripts refuse a runtime dir others can write, so the fake one lives in the real runtime dir (or HOME), as run.sh's
T=$(mktemp -d "${XDG_RUNTIME_DIR:-$HOME}/vg-bounds.XXXXXX"); trap 'rm -rf "${T:?}"' EXIT
mkdir -p "$T/bin" "$T/run"; chmod 700 "$T/run"
HOLD=30   # longer than any bound below: an unbounded step shows as a row that takes HOLD s

# Each step's bound, read from vault-gate.sh (the gate's own constants). A missing one reads as 3, so the time checks
# below still fail for a step that has no bound (it takes HOLD s).
bnd() { local v; v=$(sed -n "s/^$1=\([0-9][0-9]*\)\$/\1/p" "$R/vault-gate.sh" | head -1); echo "${v:-}"; }
B_READ=$(bnd READ_BOUND); B_CLEAR=$(bnd CLEAR_BOUND); B_SEATS=$(bnd SEATS_BOUND)
B_PROBE=$(bnd PROBE_BOUND); B_OPEN=$(bnd OPEN_BOUND); B_ASK=$(bnd ASK_BOUND)
[ -n "$B_READ" ] && [ -n "$B_CLEAR" ] && [ -n "$B_SEATS" ] && [ -n "$B_PROBE" ] && [ -n "$B_OPEN" ] && [ -n "$B_ASK" ] \
  && ok "every step bound is a constant in vault-gate.sh (read $B_READ, clear $B_CLEAR, seats $B_SEATS, probe $B_PROBE, open $B_OPEN, ask $B_ASK)" \
  || bad "step bounds missing from vault-gate.sh: read=${B_READ:-?} clear=${B_CLEAR:-?} seats=${B_SEATS:-?} probe=${B_PROBE:-?} open=${B_OPEN:-?} ask=${B_ASK:-?}"
: "${B_READ:=3}" "${B_CLEAR:=3}" "${B_SEATS:=3}" "${B_PROBE:=3}" "${B_OPEN:=3}" "${B_ASK:=3}"
SLACK=6   # everything else in one run: MAX_WAIT 1, one poll sleep, the kill grace, whole-second clock steps

# --- stubs (STUB_DIR, HOLD_S, HOLD_WHAT and KR come from the row's environment) ---
cat > "$T/bin/secret-tool" <<'S'
#!/bin/sh
# KR=hold-read: the first lookup prints part of a value, then hangs. KR=stale-hold-lookup: the first lookup finds a
# stale token, the clear's lookup hangs. KR=stale-hold-clear: every lookup finds the stale token, the clear hangs.
d=${STUB_DIR:?}
case "$1" in
  lookup)
    n=$(( $(cat "$d/kr.n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$d/kr.n"
    case "${KR:-none}:$n" in
      hold-read:1) : > "$d/hit.kr-read"; printf 'PARTIAL'; exec sleep "$HOLD_S" ;;
      stale:*|stale-hold-lookup:1|stale-hold-clear:*) printf 'tok-stale'; exit 0 ;;
      stale-hold-lookup:*) : > "$d/hit.kr-lookup"; exec sleep "$HOLD_S" ;;
    esac
    exit 1 ;;
  clear) [ "${KR:-none}" = stale-hold-clear ] && { : > "$d/hit.kr-clear"; exec sleep "$HOLD_S"; }; exit 0 ;;
  store) cat >/dev/null; exit 1 ;;
esac
exit 1
S
cat > "$T/bin/bw" <<'S'
#!/bin/sh
# locked for every session; the session each call carried goes to the log (fake values only)
echo "s=${BW_SESSION:-}" >> "${STUB_DIR:?}/bw.log"
echo '{"status":"locked"}'
S
cat > "$T/bin/loginctl" <<'S'
#!/bin/sh
d=${STUB_DIR:?}
case "$1" in
  list-sessions) [ "${HOLD_WHAT:-}" = seats-list ] && { : > "$d/hit.seats-list"; exec sleep "$HOLD_S"; }
    printf '4 1000 jp - 7983  user    - no -\n' ;;
  show-session) [ "${HOLD_WHAT:-}" = seats-show ] && { : > "$d/hit.seats-show"; exec sleep "$HOLD_S"; }
    printf 'Name=jp\nSeat=\nType=tty\nActive=yes\n' ;;
esac
S
cat > "$T/bin/ssh" <<'S'
#!/bin/sh
# katana idle 153 s, wakizashi idle 362 s (katana wins when it answers); anything else unreachable
d=${STUB_DIR:?}; host=""
while [ $# -gt 0 ]; do case "$1" in -o) shift;; -*) ;; *) host=$1; shift; break;; esac; shift; done
case "$*" in
  *gdbus*)
    case "${HOLD_WHAT:-}:$host" in probe-katana:katana|probe-all:*) : > "$d/hit.probe-$host"; exec sleep "$HOLD_S" ;; esac
    case "$host" in katana) printf '(uint64 153087,)\n(false,)\n' ;; wakizashi) printf '(uint64 362308,)\n(false,)\n' ;; *) exit 255 ;; esac ;;
  *systemd-run*)
    [ "${HOLD_WHAT:-}" = open ] && { : > "$d/hit.open"; exec sleep "$HOLD_S"; }
    echo "$host" >> "$d/opened" ;;
  *) exit 255 ;;
esac
S
printf '#!/bin/sh\nexit 0\n' > "$T/bin/tmux"
cat > "$T/bin/ask" <<'S'
#!/bin/sh
[ "${HOLD_WHAT:-}" = ask ] && { : > "${STUB_DIR:?}/hit.ask"; exec sleep "$HOLD_S"; }
echo "ask abc123def456 filed"
S
chmod +x "$T/bin"/*
[ "$(PATH="$T/bin:$PATH" command -v secret-tool)" = "$T/bin/secret-tool" ] && [ "$(PATH="$T/bin:$PATH" command -v loginctl)" = "$T/bin/loginctl" ] \
  && ok "positive control: secret-tool and loginctl resolve to the stubs on the test PATH, never the real ones" || bad "stub PATH: a real secret-tool or loginctl comes first"

# gate env K=V...: one run of the gate, every stub's state reset first; sets out, rc, el (whole seconds)
gate() {
  rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status" "$T/run/bw-session-token" "$T/kr.n" "$T/opened" "$T/bw.log" "$T"/hit.*
  local s0; s0=$(date +%s)
  out=$(PATH="$T/bin:$PATH" XDG_RUNTIME_DIR="$T/run" HOME="$T" STUB_DIR="$T" HOLD_S=$HOLD VAULT_GATE_BW="$T/bin/bw" \
        VAULT_GATE_SSH="$T/bin/ssh" VAULT_GATE_MAX_WAIT=1 REMOTE_DESKTOPS="katana wakizashi" "$@" bash "$R/vault-gate.sh" 2>&1); rc=$?
  el=$(( $(date +%s) - s0 ))
}
flat() { tr '\n' ' ' <<<"$out" | cut -c1-400; }

# control: nothing held. The headless path runs end to end fast, opens on katana, files the card, and times out blocked.
gate env HOLD_WHAT=none
if [ "$rc" -eq 2 ] && grep -q "VAULT: Unlock window opened on katana" <<<"$out" && grep -q "card abc123def456" <<<"$out" \
   && [ "$(cat "$T/opened" 2>/dev/null)" = katana ] && ! ls "$T"/hit.* >/dev/null 2>&1 && [ "$el" -le "$SLACK" ]; then
  ok "control, nothing held: window on katana, card filed, blocked at the wait, no stub mark, ${el}s"
else bad "control, nothing held: rc=$rc ${el}s out=$(flat)"; fi

# 1. the first keyring lookup hangs after printing part of a value: no token, and bw never sees the partial value
gate env KR=hold-read; lim=$(( B_READ + 1 + SLACK ))
if [ ! -e "$T/hit.kr-read" ]; then bad "first lookup held: the stub was never reached (out=$(flat))"
elif [ "$rc" -eq 2 ] && grep -q "VAULT: the keyring lookup did not answer within ${B_READ}s: treated as no token" <<<"$out" \
     && ! grep -q "s=PARTIAL" "$T/bw.log" 2>/dev/null && [ "$el" -le "$lim" ]; then
  ok "first lookup held ${HOLD}s: no token (the partial value never reached bw), blocked, ${el}s (limit ${lim}s)"
else bad "first lookup held: rc=$rc ${el}s (limit ${lim}s) bw=$(tr '\n' ' ' < "$T/bw.log" 2>/dev/null) out=$(flat)"; fi

# 2-3. a pre-wait clear of a stale token: its lookup, or its clear, hangs. BLOCKED; no window, no card.
for kr in stale-hold-lookup stale-hold-clear; do
  gate env KR=$kr; lim=$(( B_CLEAR + 4 + SLACK )); mark=$T/hit.kr-${kr##*-}
  if [ ! -e "$mark" ]; then bad "pre-wait clear ($kr): the stub was never reached (out=$(flat))"
  elif [ "$rc" -eq 2 ] && grep -q "BLOCKED: vault-gate could not clear the stale cached token within ${B_CLEAR}s" <<<"$out" \
       && ! grep -q "Unlock window opened" <<<"$out" && [ ! -e "$T/opened" ] && [ "$el" -le "$lim" ]; then
    ok "pre-wait clear, ${kr#stale-} ${HOLD}s: BLOCKED, never on as if cleared (no window, no card), ${el}s (limit ${lim}s)"
  else bad "pre-wait clear ($kr): rc=$rc ${el}s (limit ${lim}s) opened=$(cat "$T/opened" 2>/dev/null) out=$(flat)"; fi
done

# 3b. the clear's lock is held by another process (a publisher that hangs): the lock wait is a timeout too. BLOCKED.
B_CW=$(sed -n 's/^ *flock -w \([0-9][0-9]*\) 8 || exit [0-9]*$/\1/p' "$R/vault-gate.sh" | head -1); : "${B_CW:=5}"
( exec 8>"$T/run/vault-gate.tokenlock"; flock 8; : > "$T/holder.up"; exec /usr/bin/sleep "$HOLD" ) & lp=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$T/holder.up" ] && break; sleep 0.2; done
gate env KR=stale; lim=$(( B_CW + SLACK ))
kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null
if [ ! -e "$T/holder.up" ] || ! grep -q "s=tok-stale" "$T/bw.log" 2>/dev/null; then bad "clear lock held: the holder or the stale token never took effect (out=$(flat))"
elif [ "$rc" -eq 2 ] && grep -q "BLOCKED: vault-gate could not clear the stale cached token within ${B_CLEAR}s" <<<"$out" \
     && ! grep -q "Unlock window opened" <<<"$out" && [ ! -e "$T/opened" ] && [ "$el" -le "$lim" ]; then
  ok "pre-wait clear, its lock held ${HOLD}s: BLOCKED after the ${B_CW}s lock wait, no window, ${el}s (limit ${lim}s)"
else bad "clear lock held: rc=$rc ${el}s (limit ${lim}s) opened=$(cat "$T/opened" 2>/dev/null) out=$(flat)"; fi

# 4-5. loginctl hangs (the session list, or one session's details): the headless path, never a local window
for w in seats-list seats-show; do
  gate env HOLD_WHAT=$w; lim=$(( B_SEATS + 2 + SLACK ))
  if [ ! -e "$T/hit.$w" ]; then bad "loginctl held ($w): the stub was never reached (out=$(flat))"
  elif [ "$rc" -eq 2 ] && grep -q "VAULT: loginctl did not answer within ${B_SEATS}s: treated as no desktop here" <<<"$out" \
       && grep -q "VAULT: Unlock window opened on katana" <<<"$out" && [ "$el" -le "$lim" ]; then
    ok "loginctl held (${w#seats-}) ${HOLD}s: the headless path (window on katana over ssh), blocked, ${el}s (limit ${lim}s)"
  else bad "loginctl held ($w): rc=$rc ${el}s (limit ${lim}s) out=$(flat)"; fi
done

# 6. katana's probe hangs once connected: katana is skipped, the window opens on wakizashi
gate env HOLD_WHAT=probe-katana; lim=$(( B_PROBE + 1 + SLACK ))
if [ ! -e "$T/hit.probe-katana" ]; then bad "probe held (katana): the stub was never reached (out=$(flat))"
elif [ "$rc" -eq 2 ] && grep -q "VAULT: katana did not answer the desktop probe within ${B_PROBE}s; skipped" <<<"$out" \
     && grep -q "VAULT: Unlock window opened on wakizashi" <<<"$out" && [ "$(cat "$T/opened" 2>/dev/null)" = wakizashi ] && [ "$el" -le "$lim" ]; then
  ok "probe held (katana) ${HOLD}s: katana skipped, window on wakizashi, ${el}s (limit ${lim}s)"
else bad "probe held (katana): rc=$rc ${el}s (limit ${lim}s) opened=$(cat "$T/opened" 2>/dev/null) out=$(flat)"; fi

# 7. every probe hangs: no desktop answers, BLOCKED, nothing opened
gate env HOLD_WHAT=probe-all; lim=$(( 2 * (B_PROBE + 1) + SLACK ))
if [ ! -e "$T/hit.probe-katana" ] || [ ! -e "$T/hit.probe-wakizashi" ]; then bad "probe held (all): a stub was never reached (out=$(flat))"
elif [ "$rc" -eq 2 ] && grep -q "BLOCKED: Vault is locked and no desktop" <<<"$out" && [ ! -e "$T/opened" ] && [ "$el" -le "$lim" ]; then
  ok "probe held (both desktops) ${HOLD}s: no desktop answers, BLOCKED, nothing opened, ${el}s (limit ${lim}s)"
else bad "probe held (all): rc=$rc ${el}s (limit ${lim}s) opened=$(cat "$T/opened" 2>/dev/null) out=$(flat)"; fi

# 8. opening the window hangs once connected: BLOCKED
gate env HOLD_WHAT=open; lim=$(( B_OPEN + 1 + SLACK ))
if [ ! -e "$T/hit.open" ]; then bad "open held: the stub was never reached (out=$(flat))"
elif [ "$rc" -eq 2 ] && grep -q "BLOCKED: could not open the unlock window on katana" <<<"$out" && [ "$el" -le "$lim" ]; then
  ok "window open held ${HOLD}s: BLOCKED, ${el}s (limit ${lim}s)"
else bad "open held: rc=$rc ${el}s (limit ${lim}s) out=$(flat)"; fi

# 9. ask add hangs: the card is unfiled (said, and logged with the cut), the gate still blocks at the wait
gate env HOLD_WHAT=ask; lim=$(( B_ASK + 1 + SLACK ))
if [ ! -e "$T/hit.ask" ]; then bad "ask held: the stub was never reached (out=$(flat))"
elif [ "$rc" -eq 2 ] && grep -q "card unfiled" <<<"$out" && grep -qE "card unfiled: ask add said: .*\(rc (124|137)\)$" "$T/run/vault-gate.log" 2>/dev/null && [ "$el" -le "$lim" ]; then
  ok "ask add held ${HOLD}s: card unfiled, the cut in the log, blocked, ${el}s (limit ${lim}s)"
else bad "ask held: rc=$rc ${el}s (limit ${lim}s) log=$(grep 'card unfiled' "$T/run/vault-gate.log" 2>/dev/null | tail -1 | cut -c1-160) out=$(flat)"; fi

echo "$fails failure(s)"; [ "$fails" -eq 0 ]

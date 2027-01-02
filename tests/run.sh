#!/usr/bin/env bash
# vault-gate tests (no vault, no desktop touched): the matcher fixtures, and the headless path of vault-gate.sh with
# stubs for loginctl (no seat0 session), bw (locked), ssh (canned idle/lock per desktop), tmux and ask.
#   tests/run.sh
set -uo pipefail
umask 022   # the scripts ignore a config others can write
R="$(cd "$(dirname "$0")/.." && pwd)"; fails=0
bad() { echo "FAIL: $*"; fails=$((fails+1)); }; ok() { echo "ok:   $*"; }
python3 -I "$R/vault-gate-match.py" --test "$R/tests/match-fixtures.txt" | tail -1 | grep -q '^0 failure' && ok "matcher fixtures" || bad "matcher fixtures"
bash "$R/tests/test-match-misses.sh" >/dev/null && ok "matcher misses (shell options, find -exec, functions, aliases)" || bad "matcher misses"
# the scripts refuse a runtime dir under a directory others can write (a sticky /tmp included), so the fake runtime dirs
# live in the real runtime dir, or HOME, as tests/install.sh's do; TMPRT is the /tmp case the scripts must refuse
T=$(mktemp -d "${XDG_RUNTIME_DIR:-$HOME}/vg-run.XXXXXX"); TMPRT=$(mktemp -d /tmp/vg-rt.XXXXXX)
trap 'rm -rf "${T:?}" "${TMPRT:?}"' EXIT; mkdir -p "$T/bin" "$T/run" "$TMPRT/run" "$TMPRT/vlrun"; chmod 700 "$T/run" "$TMPRT/run" "$TMPRT/vlrun"
# Explicit verdict: the matcher's LAST act prints exactly TRIP (exit 0) or PASS (exit 1) on stdout, so a caller can
# require the word as well as the exit code.
verdict() { # label, want-rc, want-stdout (exact bytes; '' = nothing), then the matcher's argv (stdin from $VIN)
  local l=$1 wr=$2 wo=$3; shift 3; local rc
  printf '%s' "${VIN-}" | python3 -I "$@" >"$T/v.out" 2>"$T/v.err"; rc=$?
  printf '%s' "$wo" > "$T/v.want"
  if [ "$rc" = "$wr" ] && cmp -s "$T/v.out" "$T/v.want" && [ ! -s "$T/v.err" ]; then ok "verdict: $l"
  else bad "verdict: $l (rc=$rc want $wr; stdout $(od -c "$T/v.out" | head -n 2 | tr -s ' ' | tr '\n' ' '); stderr $(wc -c < "$T/v.err") bytes)"; fi
}
nostdout() { # label, want-rc, redirect (full|closed), argv: the verdict cannot be written; rc and stderr as before
  local l=$1 wr=$2 how=$3; shift 3; local rc
  if [ "$how" = full ]; then python3 -I "$@" >/dev/full 2>"$T/v.err"; rc=$?; else python3 -I "$@" >&- 2>"$T/v.err"; rc=$?; fi
  [ "$rc" = "$wr" ] && [ ! -s "$T/v.err" ] && ok "verdict: $l" || bad "verdict: $l (rc=$rc want $wr; stderr $(wc -c < "$T/v.err") bytes)"
}
VIN='ls -la'          verdict "PASS + exit 1 for a command that does not run the CLI (stdin)" 1 $'PASS\n' "$R/vault-gate-match.py"
VIN='bw list items'   verdict "TRIP + exit 0 for a command that runs the CLI (stdin)" 0 $'TRIP\n' "$R/vault-gate-match.py"
VIN=''                verdict "TRIP + exit 0 for a command that runs the CLI (argv)" 0 $'TRIP\n' "$R/vault-gate-match.py" 'bw status'
VIN=''                verdict "PASS + exit 1 for empty input" 1 $'PASS\n' "$R/vault-gate-match.py"
VIN='echo "bw is a word"' verdict "PASS for the CLI's name inside quotes" 1 $'PASS\n' "$R/vault-gate-match.py"
# --refuse: an unlock whose stdout goes to a file (Flow 8e17a741). REFUSE + exit 0, else ALLOW + exit 1.
VIN='bw unlock --raw > token.txt' verdict "--refuse: REFUSE + exit 0 for an unlock to a file (stdin)" 0 $'REFUSE\n' "$R/vault-gate-match.py" --refuse
VIN='bw unlock --raw | tee token.txt' verdict "--refuse: ALLOW + exit 1 for an unlock through tee" 1 $'ALLOW\n' "$R/vault-gate-match.py" --refuse
VIN='bw status > s.json' verdict "--refuse: ALLOW + exit 1 for another subcommand to a file" 1 $'ALLOW\n' "$R/vault-gate-match.py" --refuse
VIN='ls -la'          verdict "--refuse: ALLOW + exit 1 for a command that does not run the CLI" 1 $'ALLOW\n' "$R/vault-gate-match.py" --refuse
# stdout that cannot take the word (full, closed): the exit code alone answers, as before, and nothing goes to stderr
nostdout "stdout full, runs the CLI: exit 0, no stderr" 0 full "$R/vault-gate-match.py" 'bw status'
nostdout "stdout full, does not: exit 1, no stderr" 1 full "$R/vault-gate-match.py" 'ls -la'
nostdout "stdout closed, runs the CLI: exit 0, no stderr" 0 closed "$R/vault-gate-match.py" 'bw status'
nostdout "stdout closed, does not: exit 1, no stderr" 1 closed "$R/vault-gate-match.py" 'ls -la'
# stdout full AND no descriptor to spare (imports done, then RLIMIT_NOFILE lowered to what is open): the drop path
# must not need a new descriptor. The source is compiled before the limit, then run as __main__.
for c in 'bw status:0' 'ls -la:1'; do
  python3 -I -c '
import os, re, shlex, sys, resource
p, cmd = sys.argv[1], sys.argv[2]
code = compile(open(p).read(), p, "exec")
sys.argv = [p, cmd]
n = len(os.listdir("/proc/self/fd")) - 1
resource.setrlimit(resource.RLIMIT_NOFILE, (n, resource.getrlimit(resource.RLIMIT_NOFILE)[1]))
exec(code, {"__name__": "__main__", "__file__": p})
' "$R/vault-gate-match.py" "${c%:*}" >/dev/full 2>"$T/v.err"; rc=$?
  [ "$rc" -eq "${c##*:}" ] && [ ! -s "$T/v.err" ] && ok "verdict: stdout full, no descriptor to spare, '${c%:*}': exit ${c##*:}, no stderr" \
    || bad "verdict: no descriptor to spare, '${c%:*}' (rc=$rc want ${c##*:}; stderr $(wc -c < "$T/v.err") bytes)"
done
# a short write (file size limit 2 bytes, set after compiling): part of the word, the exit code still the decision
for c in 'bw status:0:TR' 'ls -la:1:PA'; do
  w=${c#*:}; want_rc=${w%%:*}; want_out=${w#*:}; cmd=${c%%:*}
  python3 -I -c '
import os, re, shlex, sys, resource
p, cmd = sys.argv[1], sys.argv[2]
code = compile(open(p).read(), p, "exec")
sys.argv = [p, cmd]
resource.setrlimit(resource.RLIMIT_FSIZE, (2, resource.getrlimit(resource.RLIMIT_FSIZE)[1]))
exec(code, {"__name__": "__main__", "__file__": p})
' "$R/vault-gate-match.py" "$cmd" >"$T/short.out" 2>"$T/v.err"; rc=$?
  [ "$rc" -eq "$want_rc" ] && [ "$(cat "$T/short.out")" = "$want_out" ] && [ ! -s "$T/v.err" ] \
    && ok "verdict: short write, '$cmd': '$want_out' only, exit $want_rc, no stderr" \
    || bad "verdict: short write, '$cmd' (rc=$rc want $want_rc; out '$(cat "$T/short.out")'; stderr $(wc -c < "$T/v.err") bytes)"
done
# Control: a matcher that exits 1 before deciding prints no verdict, so the word is what tells the two apart.
sed 's/^def trips(text: str) -> bool:$/def trips(text: str) -> bool:\n    sys.exit(1)/' "$R/vault-gate-match.py" > "$T/early-exit-match.py"
grep -q '^    sys.exit(1)$' "$T/early-exit-match.py" && python3 -I -m py_compile "$T/early-exit-match.py" 2>/dev/null \
  || bad "verdict control: the early-exit copy was not made or does not compile"
VIN='ls -la'          verdict "control: an early exit 1 prints no verdict (and no stderr)" 1 "" "$T/early-exit-match.py"
# A stub keyring FIRST on every test PATH: it stores nothing and finds nothing, so no test can reach the real keyring
# (katana has /usr/bin/secret-tool: without this, the gate's stale-token test and vault-login's login test would read,
# replace or clear JP's real cached session token; Oracle 2026-11-17).
NOKEYRING='#!/bin/sh
echo "$1" >> "${STUB_KEYRING_LOG:-/dev/null}"
case "$1" in store) cat >/dev/null; exit 1 ;; lookup) exit 1 ;; clear) exit 0 ;; esac
exit 1'
printf '%s\n' "$NOKEYRING" > "$T/bin/secret-tool"; chmod +x "$T/bin/secret-tool"
cat > "$T/bin/loginctl" <<'S'
#!/bin/sh
case "$1" in list-sessions) printf '1 1000 jp - 2439  manager - no -\n4 1000 jp - 7983  user    - no -\n';;
  show-session) printf 'Name=jp\nSeat=\nType=tty\nActive=yes\n';; esac
S
cat > "$T/bin/bw" <<'S'
#!/bin/sh
echo '{"status":"locked"}'
S
cat > "$T/bin/ssh" <<'S'
#!/bin/sh
# canned desktops: katana idle 362 s unlocked, wakizashi idle 153 s unlocked, wakizashi wins; ghost unreachable
for a in "$@"; do h=$a; done; host=""
while [ $# -gt 0 ]; do case "$1" in -o) shift;; -*) ;; *) host=$1; break;; esac; shift; done
case "$host" in katana) printf '(uint64 362308,)\n(false,)\n';; wakizashi) printf '(uint64 153087,)\n(false,)\n';; *) exit 255;; esac
S
printf '#!/bin/sh\nexit 0\n' > "$T/bin/tmux"; # the real gateway exits 22 without --who/ASK_WHO (measured 2026-11-11 01:33: the card stayed "unfiled", silently)
printf '#!/bin/sh\ncase " $* " in *" --who "*) echo "ask abc123def456 filed"; exit 0;; esac\n[ -n "$ASK_WHO" ] && { echo "ask abc123def456 filed"; exit 0; }\necho "ask: add: say who you are with --who <lane> (or ASK_WHO)" >&2; exit 22\n' > "$T/bin/ask"
chmod +x "$T/bin"/*
run() { PATH="$T/bin:$PATH" XDG_RUNTIME_DIR="$T/run" HOME="$T" VAULT_GATE_BW="$T/bin/bw" VAULT_GATE_SSH="$T/bin/ssh" VAULT_GATE_MAX_WAIT=2 REMOTE_DESKTOPS="ghost katana wakizashi" "$@" bash "$R/vault-gate.sh" 2>&1; }
# dry run: only the explicit argument turns it on, never the environment (the hook passes no argument)
rundry() { PATH="$T/bin:$PATH" XDG_RUNTIME_DIR="$T/run" HOME="$T" VAULT_GATE_BW="$T/bin/bw" VAULT_GATE_SSH="$T/bin/ssh" VAULT_GATE_MAX_WAIT=2 REMOTE_DESKTOPS="ghost katana wakizashi" "$@" bash "$R/vault-gate.sh" --dry-run 2>&1; }
out=$(rundry env); rc=$?
grep -q "DRY-RUN: would open on wakizashi: systemd-run --user --collect --quiet /usr/bin/ghostty --title='Vault Unlock ($(hostname))' -e ssh -t $(hostname) tmux attach -t vault-unlock" <<<"$out" && [ $rc -eq 0 ] && ok "headless dry run picks the least idle desktop and would open ghostty via systemd-run" || bad "headless dry run: rc=$rc out=$out"
# logged OUT (status unauthenticated): the same window path, running vault-login.sh (2026-11-27: before this the hook
# printed a copy-paste "bw login" line and exited 2 while JP sat at katana with no window; never again)
printf '#!/bin/sh\necho %s\n' "'{\"status\":\"unauthenticated\"}'" > "$T/bin/bw"; chmod +x "$T/bin/bw"
mkdir -p "$T/.claude/scripts"; printf '#!/bin/bash\nexit 0\n' > "$T/.claude/scripts/vault-login.sh"; chmod +x "$T/.claude/scripts/vault-login.sh"
out=$(rundry env); rc=$?
[ $rc -eq 0 ] && grep -q "VAULT: not logged in: the window runs vault-login.sh" <<<"$out" && grep -q "DRY-RUN: would open on wakizashi" <<<"$out" \
  && ok "logged out: the unlock window path runs vault-login.sh instead of a copy-paste line" || bad "logged-out window: rc=$rc out=$out"
rm -f "$T/.claude/scripts/vault-login.sh"; out=$(rundry env); rc=$?
[ $rc -eq 0 ] && grep -q "VAULT: not logged in" <<<"$out" && ok "logged out with no installed copy: the repo's own vault-login.sh beside the hook is the fallback" || bad "logged-out repo fallback: rc=$rc out=$out"
# neither the installed copy nor one beside the hook (a gate copied away from the repo): a loud refusal naming the installer
mkdir -p "$T/gate"; cp "$R/vault-gate.sh" "$T/gate/vault-gate.sh"
out=$(PATH="$T/bin:$PATH" XDG_RUNTIME_DIR="$T/run" HOME="$T" VAULT_GATE_BW="$T/bin/bw" VAULT_GATE_SSH="$T/bin/ssh" VAULT_GATE_MAX_WAIT=2 REMOTE_DESKTOPS="ghost katana wakizashi" bash "$T/gate/vault-gate.sh" --dry-run 2>&1); rc=$?
[ $rc -eq 2 ] && grep -q "no vault-login.sh is installed" <<<"$out" && ok "logged out with no vault-login.sh anywhere: a loud refusal naming the installer" || bad "logged-out no-script: rc=$rc out=$out"
printf '#!/bin/sh\necho %s\n' "'{\"status\":\"locked\"}'" > "$T/bin/bw"; chmod +x "$T/bin/bw"   # back to the locked stub
mkdir -p "$T/run/vault-gate.remote-open"; printf 'wakizashi' > "$T/run/vault-gate.remote-open/desk"; printf 'abc123def456' > "$T/run/vault-gate.remote-open/card"
out=$(run env); rc=$?
grep -q "BLOCKED: unlock pending, card abc123def456: a Vault Unlock window is open on wakizashi" <<<"$out" && [ $rc -eq 2 ] && ok "a fresh lock refuses at once with the card id (exit 2)" || bad "fresh lock: rc=$rc out=$out"
touch -d '-11 minutes' "$T/run/vault-gate.remote-open"
out=$(rundry env); rc=$?
grep -q "DRY-RUN: would open on wakizashi" <<<"$out" && [ $rc -eq 0 ] && ok "a stale lock (11 min) opens again" || bad "stale lock: rc=$rc out=$out"
rm -rf "$T/run/vault-gate.remote-open"
( run env >"$T/a.out" 2>&1 & run env >"$T/b.out" 2>&1 & wait )
opened=$(cat "$T/a.out" "$T/b.out" | grep -c "VAULT: Unlock window opened on"); refused=$(cat "$T/a.out" "$T/b.out" | grep -c "BLOCKED: unlock pending")
[ "$opened" = 1 ] && [ "$refused" = 1 ] && ok "two concurrent callers: exactly one opens, one is refused (flock)" || bad "concurrency: opened=$opened refused=$refused: $(cat "$T/a.out" "$T/b.out" | tr '\n' ' ' | cut -c1-300)"
[ "$(cat "$T/run/vault-gate.remote-open/card")" = abc123def456 ] && ok "the card id is stored in the lock dir" || bad "card not stored"
rm -rf "$T/run/vault-gate.remote-open"; printf '#!/bin/sh\necho "ask: rejected: title too long" >&2; exit 22\n' > "$T/bin/ask"
out=$(run); rc=$?
grep -q "card unfiled" <<<"$out" && [ "$rc" -eq 2 ] && grep -q "card unfiled: ask add said: ask: rejected: title too long" "$T/run/vault-gate.log" && ok "a refused card leaves the gateway's words in the log and still blocks (rc 2)" || bad "a refused card is silent (log: $(grep -c 'card unfiled: ask add said' "$T/run/vault-gate.log" 2>/dev/null))"
printf '#!/bin/sh\ncase " $* " in *" --who "*) echo "ask abc123def456 filed"; exit 0;; esac\n[ -n "$ASK_WHO" ] && { echo "ask abc123def456 filed"; exit 0; }\necho "ask: add: say who you are with --who <lane> (or ASK_WHO)" >&2; exit 22\n' > "$T/bin/ask"
rm -rf "$T/run/vault-gate.remote-open"; printf 'unlocking' > "$T/run/bw-unlock-status"; touch -d '-11 minutes' "$T/run/bw-unlock-status"
out=$(rundry env); rc=$?
grep -q "DRY-RUN: would open on wakizashi" <<<"$out" && [ $rc -eq 0 ] && ok "an abandoned 'unlocking' status older than LOCK_TTL does not block a relaunch" || bad "stale status: rc=$rc out=$out"
rm -f "$T/run/bw-unlock-status"
# A present token is never touched unless bw says locked/unauthenticated for it, and never in a dry run (2026-11-06 13:06).
printf 'tok-12-42' > "$T/run/bw-session-token"; chmod 600 "$T/run/bw-session-token"; touch -d '-30 minutes' "$T/run/bw-session-token"
cat > "$T/bin/bw" <<'S'
#!/bin/sh
[ -n "$BW_SESSION" ] && { echo '{"status":"unlocked"}'; exit 0; }; echo '{"status":"locked"}'
S
chmod +x "$T/bin/bw"
out=$(run env); rc=$?; [ $rc -eq 0 ] && [ "$(cat "$T/run/bw-session-token")" = tok-12-42 ] && ok "a valid token: exit 0, token untouched" || bad "valid token: rc=$rc out=$out"
cat > "$T/bin/bw" <<'S'
#!/bin/sh
echo garbage
S
chmod +x "$T/bin/bw"
# A token the CLI cannot verify is treated like a stale one: cleared, the unlock window opens, the call blocks. Three
# ways the answer cannot be read: output that does not parse, a status call that does not answer in time, a CLI that
# cannot run. (A CLI that is not installed at all is refused before the token is looked at: below, the lane-host test.)
unverified() {  # label, then env for run
  local l=$1; shift
  printf 'tok-12-42' > "$T/run/bw-session-token"; chmod 600 "$T/run/bw-session-token"; rm -rf "$T/run/vault-gate.remote-open"
  local s0; s0=$(date +%s); out=$(run env VAULT_GATE_MAX_WAIT=1 "$@"); rc=$?; el=$(( $(date +%s) - s0 ))
  [ $rc -eq 2 ] && [ ! -f "$T/run/bw-session-token" ] && grep -q "could not verify the cached token" <<<"$out" && grep -q "VAULT: Unlock window opened on" <<<"$out" && [ "$el" -le 6 ] \
    && ok "an unverifiable token ($l): cleared, window opened, blocked (${el}s)" || bad "unverifiable token ($l): rc=$rc ${el}s token=$([ -f "$T/run/bw-session-token" ] && echo kept || echo cleared) out=$(tr '\n' ' ' <<<"$out" | cut -c1-250)"
  rm -rf "$T/run/vault-gate.remote-open"
}
unverified "the CLI answers garbage"
printf '#!/bin/sh\nsleep 8\necho %s\n' "'{\"status\":\"unlocked\"}'" > "$T/bin/bw"; chmod +x "$T/bin/bw"
unverified "the status call times out" VAULT_GATE_STATUS_TIMEOUT=1
printf '#!/bin/sh\necho "env: node: No such file or directory" >&2\nexit 127\n' > "$T/bin/bw"; chmod +x "$T/bin/bw"
unverified "the CLI cannot run (exit 127)"
# An answer counts only when the CLI itself exits 0 in time: "unlocked" followed by a timeout, or by a failing exit,
# is no answer.
printf '#!/bin/sh\necho %s\nsleep 8\n' "'{\"status\":\"unlocked\"}'" > "$T/bin/bw"; chmod +x "$T/bin/bw"
unverified "the CLI says unlocked, then times out" VAULT_GATE_STATUS_TIMEOUT=1
printf '#!/bin/sh\necho %s\nexit 127\n' "'{\"status\":\"unlocked\"}'" > "$T/bin/bw"; chmod +x "$T/bin/bw"
unverified "the CLI says unlocked, then exits 127"
# The same rule in the wait: a keyring that keeps returning the token, and a CLI whose "unlocked" is no answer. The
# first check clears and opens the window; the wait must not read that "unlocked" as a verified unlock.
mkdir -p "$T/krtok"; printf '#!/bin/sh\ncase "$1" in lookup) echo tok-kr; exit 0 ;; clear) exit 0 ;; store) cat >/dev/null; exit 1 ;; esac\nexit 1\n' > "$T/krtok/secret-tool"; chmod +x "$T/krtok/secret-tool"
waitcase() {  # label
  rm -rf "$T/run/vault-gate.remote-open"; rm -f "$T/run/bw-session-token"
  local out rc; out=$(run env PATH="$T/krtok:$T/bin:$PATH" VAULT_GATE_MAX_WAIT=2); rc=$?
  [ $rc -eq 2 ] && ! grep -q "Unlocked successfully" <<<"$out" && grep -q "timed out after 2s" <<<"$out" \
    && ok "the wait reads $1 as no answer: blocked on the timeout" || bad "wait accepted $1: rc=$rc out=$(tr '\n' ' ' <<<"$out" | cut -c1-250)"
  rm -rf "$T/run/vault-gate.remote-open"
}
waitcase "a CLI that says unlocked and exits 127"
# Only the exact word counts, read from the raw output: a status of "unlocked" plus a newline (which a shell would
# strip), or with a NUL inside (which a shell would drop), is not "unlocked". Both branches: the first check, the wait.
cat > "$T/bin/bw" <<'S'
#!/bin/sh
printf '{"status":"unlocked\\n"}\n'
S
chmod +x "$T/bin/bw"
unverified "the status is unlocked plus a newline"
waitcase "a status of unlocked plus a newline"
cat > "$T/bin/bw" <<'S'
#!/bin/sh
printf '{"status":"un\000locked"}\n'
S
chmod +x "$T/bin/bw"
unverified "the status has a NUL inside"
waitcase "a status with a NUL inside"
printf 'tok-12-42' > "$T/run/bw-session-token"; chmod 600 "$T/run/bw-session-token"
out=$(run env VAULT_GATE_BW="$T/bin/no-such-cli"); rc=$?
[ $rc -eq 2 ] && [ -f "$T/run/bw-session-token" ] && ! grep -q "Proceeding" <<<"$out" \
  && ok "the CLI not installed: refused (exit 2) before the token is looked at" || bad "CLI not installed with a token: rc=$rc out=$(tr '\n' ' ' <<<"$out" | cut -c1-200)"
printf 'tok-12-42' > "$T/run/bw-session-token"; chmod 600 "$T/run/bw-session-token"   # the next tests start from a token
cat > "$T/bin/bw" <<'S'
#!/bin/sh
echo '{"status":"locked"}'
S
chmod +x "$T/bin/bw"
out=$(rundry env); rc=$?; [ $rc -eq 0 ] && [ -f "$T/run/bw-session-token" ] && grep -q "Nothing touched" <<<"$out" && ok "dry run with bw saying locked: token kept" || bad "dry run stale: rc=$rc out=$out"
rm -rf "$T/run/vault-gate.remote-open"; out=$(run env VAULT_GATE_MAX_WAIT=1); rc=$?; [ ! -f "$T/run/bw-session-token" ] && grep -q "Cached token is locked" <<<"$out" && ok "a real run with bw saying locked clears the stale token and opens one window" || bad "real stale: rc=$rc files=$(ls "$T/run" | tr '\n' ' ') out=$out"
# The environment never turns on a dry run: a hook-shaped call (the PreToolUse JSON on stdin, no argument) with
# VAULT_GATE_DRY_RUN=1 runs for real: the stale token is cleared, the window opens, nothing says DRY-RUN, it blocks.
printf 'tok-12-42' > "$T/run/bw-session-token"; chmod 600 "$T/run/bw-session-token"; rm -rf "$T/run/vault-gate.remote-open"
out=$(printf '%s' '{"tool_input":{"command":"bw status"}}' | run env VAULT_GATE_DRY_RUN=1 VAULT_GATE_MAX_WAIT=1); rc=$?
[ $rc -eq 2 ] && [ ! -f "$T/run/bw-session-token" ] && grep -q "Cached token is locked" <<<"$out" && grep -q "VAULT: Unlock window opened on" <<<"$out" && ! grep -q "DRY-RUN" <<<"$out" \
  && ok "VAULT_GATE_DRY_RUN in a hook-shaped call changes nothing: token cleared, window opened, blocked" || bad "env dry run honoured: rc=$rc token=$([ -f "$T/run/bw-session-token" ] && echo kept || echo cleared) out=$(tr '\n' ' ' <<<"$out" | cut -c1-300)"
rm -rf "$T/run/vault-gate.remote-open"
# Nor can the config file: it is read as data, only for its known keys, and the flag is readonly.
mkdir -p "$T/.config/vault-gate"; printf 'VG_DRY_RUN=1\nDRY_RUN=1\n' > "$T/.config/vault-gate/config"
printf 'tok-12-42' > "$T/run/bw-session-token"; chmod 600 "$T/run/bw-session-token"
out=$(printf '%s' '{"tool_input":{"command":"bw status"}}' | run env VAULT_GATE_MAX_WAIT=1); rc=$?
[ $rc -eq 2 ] && [ ! -f "$T/run/bw-session-token" ] && grep -q "VAULT: Unlock window opened on" <<<"$out" && ! grep -q "DRY-RUN" <<<"$out" \
  && ok "a config file setting VG_DRY_RUN or DRY_RUN changes nothing: real run, blocked" || bad "config dry run honoured: rc=$rc out=$(tr '\n' ' ' <<<"$out" | cut -c1-300)"
rm -f "$T/.config/vault-gate/config"; rm -rf "$T/run/vault-gate.remote-open"
# Arguments: none (the hook) or exactly --dry-run. Anything else is refused (exit 2) before anything is touched.
runargs() { PATH="$T/bin:$PATH" XDG_RUNTIME_DIR="$T/run" HOME="$T" VAULT_GATE_BW="$T/bin/bw" VAULT_GATE_SSH="$T/bin/ssh" VAULT_GATE_MAX_WAIT=1 REMOTE_DESKTOPS="ghost katana wakizashi" bash "$R/vault-gate.sh" "$@" 2>&1; }
for args in "foo" "--dry-run|extra" "" "x|--dry-run"; do
  IFS='|' read -r -a av <<<"$args"; [ -z "$args" ] && av=("")   # "" is one empty argument
  out=$(runargs "${av[@]}"); rc=$?
  [ $rc -eq 2 ] && grep -q "takes no argument, or only --dry-run" <<<"$out" && ! grep -q "Unlock window\|DRY-RUN" <<<"$out" \
    && ok "argument(s) [${args//|/ }] (${#av[@]}): refused, exit 2" || bad "argument(s) [${args//|/ }]: rc=$rc out=$(tr '\n' ' ' <<<"$out" | cut -c1-200)"
done
# A dry run never enters the wait (the wait can clear a token): with an unlock already in progress (a fresh
# 'unlocking' status) it says so at once and exits, where a real run would wait MAX_WAIT (here 3 s).
rm -f "$T/run/bw-session-token"; rm -rf "$T/run/vault-gate.remote-open"; printf 'unlocking' > "$T/run/bw-unlock-status"
s0=$(date +%s); out=$(rundry env VAULT_GATE_MAX_WAIT=3); rc=$?; el=$(( $(date +%s) - s0 ))
[ $rc -eq 0 ] && grep -q "DRY-RUN: an unlock is already in progress" <<<"$out" && [ "$el" -le 2 ] \
  && ok "dry run with an unlock in progress: does not wait (${el}s)" || bad "dry run entered the wait: rc=$rc ${el}s out=$(tr '\n' ' ' <<<"$out" | cut -c1-200)"
rm -f "$T/run/bw-unlock-status"
# A local desktop (a seat0 session) in a dry run: it says so and opens nothing. The stub terminal leaves a mark if
# run. Skipped where a real /usr/bin/ghostty exists (the script prefers it to anything on PATH).
if [ -x /usr/bin/ghostty ]; then
  echo "ok:   local-desktop dry run NOT RUN on this host (a real /usr/bin/ghostty exists; run the suite on a lane host)"
else
  mkdir -p "$T/seat"
  printf '#!/bin/sh\ncase "$1" in list-sessions) printf "2 1000 %%s seat0 1 user - no -\\n" "$USER";; show-session) printf "Name=%%s\\nSeat=seat0\\nType=wayland\\nActive=yes\\n" "$USER";; esac\n' > "$T/seat/loginctl"
  printf '#!/bin/sh\ntouch "%s/terminal-ran"\n' "$T" > "$T/seat/gnome-terminal"; chmod +x "$T/seat/loginctl" "$T/seat/gnome-terminal"
  rm -f "$T/terminal-ran"; rm -rf "$T/run/vault-gate.remote-open"
  out=$(rundry env PATH="$T/seat:$T/bin:$PATH"); rc=$?; sleep 1
  [ $rc -eq 0 ] && grep -q "DRY-RUN: would open on this desktop" <<<"$out" && [ ! -e "$T/terminal-ran" ] \
    && ok "local-desktop dry run: says so, opens no terminal" || bad "local-desktop dry run: rc=$rc ran=$([ -e "$T/terminal-ran" ] && echo yes || echo no) out=$(tr '\n' ' ' <<<"$out" | cut -c1-200)"
  rm -rf "$T/run/vault-gate.remote-open"
fi
# MAX_WAIT is seconds by the clock: a slow keyring lookup on every poll (3 s here) must not stretch the wait. Counting
# polls, MAX_WAIT=3 took about 3 x (3 + 1) s plus the lookup before the wait; by the clock the wait ends after the
# first poll that passes the deadline.
mkdir -p "$T/slow"; printf '#!/bin/sh\ncase "$1" in lookup) sleep 3; exit 1 ;; store) cat >/dev/null; exit 1 ;; clear) exit 0 ;; esac\nexit 1\n' > "$T/slow/secret-tool"; chmod +x "$T/slow/secret-tool"
rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"; rm -f "$T/run/bw-session-token"
s0=$(date +%s); out=$(run env PATH="$T/slow:$T/bin:$PATH" VAULT_GATE_MAX_WAIT=3); rc=$?; el=$(( $(date +%s) - s0 ))
[ $rc -eq 2 ] && grep -q "timed out after 3s" <<<"$out" && [ "$el" -le 10 ] \
  && ok "MAX_WAIT is seconds by the clock: a 3 s keyring lookup per poll, MAX_WAIT=3, ended in ${el}s" \
  || bad "slow polls stretched the wait: MAX_WAIT=3 took ${el}s (limit 10) rc=$rc out=$(tail -n 2 <<<"$out" | tr '\n' ' ')"
# One poll is bounded by the time left: a 10 s lookup (unbounded before the wait, as before) is cut to MAX_WAIT=3 in
# the loop: about 10 + 3 + 1 s. An unbounded poll would take 10 + 10 + 1.
mkdir -p "$T/slow10"; printf '#!/bin/sh\ncase "$1" in lookup) sleep 10; exit 1 ;; store) cat >/dev/null; exit 1 ;; clear) exit 0 ;; esac\nexit 1\n' > "$T/slow10/secret-tool"; chmod +x "$T/slow10/secret-tool"
rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"; rm -f "$T/run/bw-session-token"
s0=$(date +%s); out=$(run env PATH="$T/slow10:$T/bin:$PATH" VAULT_GATE_MAX_WAIT=3); rc=$?; el=$(( $(date +%s) - s0 ))
[ $rc -eq 2 ] && grep -q "timed out after 3s" <<<"$out" && [ "$el" -le 17 ] \
  && ok "a poll's keyring lookup is bounded by the time left: 10 s lookup, MAX_WAIT=3, ended in ${el}s" \
  || bad "a slow poll ran past the deadline: took ${el}s (limit 17) rc=$rc out=$(tail -n 2 <<<"$out" | tr '\n' ' ')"
# MAX_WAIT that is not decimal seconds: never shell arithmetic (an error there exits 1, which does not block); no
# wait, exit 2, one line saying why. A leading zero is decimal.
for mw in 1x '1/0' 99999 -1; do
  rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"
  out=$(run env VAULT_GATE_MAX_WAIT="$mw" timeout -k 2 30); rc=$?   # 30 s cap: a value taken as a real wait fails, never hangs
  [ $rc -eq 2 ] && grep -q "not a whole number" <<<"$out" && grep -q "timed out after 0s" <<<"$out" \
    && ok "MAX_WAIT '$mw': no wait, blocked (exit 2), said so" || bad "MAX_WAIT '$mw': rc=$rc out=$(tail -n 2 <<<"$out" | tr '\n' ' ')"
done
rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"
out=$(run env VAULT_GATE_MAX_WAIT=01); rc=$?
[ $rc -eq 2 ] && grep -q "timed out after 1s" <<<"$out" && ! grep -q "not a whole number" <<<"$out" \
  && ok "MAX_WAIT '01' is 1 s (base 10)" || bad "MAX_WAIT 01: rc=$rc out=$(tail -n 2 <<<"$out" | tr '\n' ' ')"
# The rest of a poll is bounded too: a stale token whose keyring clear hangs (10 s), and a status call that takes 10 s.
# Before the wait the status call runs unbounded, as before (twice: 20 s), so its limit is that plus 3 + 1 s and a
# little: 27; unbounded in the wait it would add 10 s more. The clear before the wait is bounded since #40 (CLEAR_BOUND
# 5, + 2 x (1+1) for the call crossing it and the one after: 9 s, as install.sh derives) and a cut clear fails closed,
# so the hanging clear now ends there, BLOCKED with no window (tests/bounds.sh rows 2-3); the clear in the wait is
# bounded by the time left (the row after this loop).
mkdir -p "$T/hangclear" "$T/slowcli"
printf '#!/bin/sh\ncase "$1" in lookup) echo stale-tok; exit 0 ;; clear) sleep 10; exit 0 ;; store) cat >/dev/null; exit 1 ;; esac\nexit 1\n' > "$T/hangclear/secret-tool"
printf '#!/bin/sh\ncase "$1" in lookup) echo stale-tok; exit 0 ;; clear) exit 0 ;; store) cat >/dev/null; exit 1 ;; esac\nexit 1\n' > "$T/slowcli/secret-tool"
printf '#!/bin/sh\nsleep 10\necho %s\n' "'{\"status\":\"locked\"}'" > "$T/slowcli/bw"
chmod +x "$T/hangclear/secret-tool" "$T/slowcli/secret-tool" "$T/slowcli/bw"
for c in hangclear slowcli; do
  rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"; rm -f "$T/run/bw-session-token"
  if [ "$c" = slowcli ]; then bwx="$T/slowcli/bw"; lim=27; want="timed out after 3s"; else bwx="$T/bin/bw"; lim=9; want="could not clear the stale cached token within 5s"; fi
  s0=$(date +%s); out=$(run env PATH="$T/$c:$T/bin:$PATH" VAULT_GATE_BW="$bwx" VAULT_GATE_MAX_WAIT=3); rc=$?; el=$(( $(date +%s) - s0 ))
  [ $rc -eq 2 ] && grep -q "$want" <<<"$out" && [ "$el" -le "$lim" ] \
    && ok "a poll's $c is bounded: MAX_WAIT=3, ended in ${el}s ($want)" \
    || bad "a poll's $c ran past its bound or said the wrong thing: took ${el}s (limit $lim) rc=$rc out=$(tail -n 2 <<<"$out" | tr '\n' ' ')"
done
# The stale-token clear in the wait is bounded by the time left when EACH of its keyring calls starts, not by one
# reading taken before its lock (xreview r1 on #38): a lock wait (up to 5 s) and a slow lookup that still finds the
# stale token used to leave the clear the whole earlier reading, so one poll ran about LEFT + 7 s past the deadline,
# not the 14 s last-poll term install.sh derives the hook timeout from. Here the first lookup in the wait holds the
# token lock 4 s, the clear's own lookup takes 18 s and finds the stale token, the clear hangs 60 s, MAX_WAIT=24.
# From that first poll the gate must end within MAX_WAIT + the term (24 + 14 = 38). One reading: about
# 4 + 18 + (24 + 1) + 1 = 48 s; recomputed: about 24 + 1 + 1. The lookup before the wait finds nothing, so nothing
# runs unbounded before it.
LC="$T/lateclear"; mkdir -p "$LC"; rm -f "$LC/n" "$LC/t2" "$LC/cleared"
cat > "$LC/secret-tool" <<S
#!/bin/sh
case "\$1" in
  lookup) n=\$(( \$(cat "$LC/n" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$LC/n"
    case "\$n" in
      1) exit 1 ;;
      2) date +%s > "$LC/t2"; flock "$T/run/vault-gate.tokenlock" sleep 4 </dev/null >/dev/null 2>&1 & sleep 0.5; echo stale-tok; exit 0 ;;
      3) sleep 18; echo stale-tok; exit 0 ;;
      *) exit 1 ;;
    esac ;;
  clear) echo clear >> "$LC/cleared"; sleep 60; exit 0 ;;
  store) cat >/dev/null; exit 1 ;;
esac
exit 1
S
printf '#!/bin/sh\necho %s\n' "'{\"status\":\"locked\"}'" > "$LC/bw"; chmod +x "$LC/secret-tool" "$LC/bw"
lc_term=$(sed -n 's/^# *\([0-9][0-9]*\)  vault-gate\.sh: the last poll.*/\1/p' "$R/install.sh")
rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"; rm -f "$T/run/bw-session-token"
out=$(run env PATH="$LC:$T/bin:$PATH" VAULT_GATE_BW="$LC/bw" VAULT_GATE_MAX_WAIT=24); rc=$?; e1=$(date +%s)
el=$(( e1 - $(cat "$LC/t2" 2>/dev/null || echo "$e1") ))
if [ -z "$lc_term" ] || [ ! -s "$LC/t2" ] || [ ! -s "$LC/cleared" ]; then
  bad "late clear: the test did not run its path (term '${lc_term}', first poll $([ -s "$LC/t2" ] && echo seen || echo missing), clear $([ -s "$LC/cleared" ] && echo reached || echo 'not reached')) out=$(tail -n 2 <<<"$out" | tr '\n' ' ')"
elif [ $rc -eq 2 ] && grep -q "timed out after 24s" <<<"$out" && [ "$el" -le $(( 24 + lc_term )) ]; then
  ok "a slow stale-token clear is bounded by the time left at each call: lock 4 s, lookup 18 s, MAX_WAIT=24, ended ${el}s after the first poll (limit $(( 24 + lc_term )))"
else
  bad "a slow stale-token clear ran past the deadline + ${lc_term} s: ${el}s after the first poll (limit $(( 24 + lc_term ))) rc=$rc out=$(tail -n 2 <<<"$out" | tr '\n' ' ')"
fi
# A clock reading that is not a number blocks (exit 2, one line), never shell arithmetic: a garbage uptime file, and
# a missing one with a date that prints nothing.
printf 'garbage 1\n' > "$T/uptime-bad"; mkdir -p "$T/nodate"; printf '#!/bin/sh\nexit 1\n' > "$T/nodate/date"; chmod +x "$T/nodate/date"
for c in garbage nodate; do
  rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"
  if [ "$c" = garbage ]; then out=$(run env VAULT_GATE_UPTIME="$T/uptime-bad" VAULT_GATE_MAX_WAIT=3); rc=$?
  else out=$(run env PATH="$T/nodate:$T/bin:$PATH" VAULT_GATE_UPTIME="$T/no-such-uptime" VAULT_GATE_MAX_WAIT=3); rc=$?; fi
  [ $rc -eq 2 ] && grep -q "could not read the clock" <<<"$out" \
    && ok "clock $c: blocked (exit 2), said so" || bad "clock $c: rc=$rc out=$(tail -n 2 <<<"$out" | tr '\n' ' ')"
done
# A reading with a leading zero is decimal, never octal (08 in shell arithmetic is an error that exits 1), and an
# overlong one blocks. MAX_WAIT=0, so a fixed test clock cannot hold the loop open.
printf '08.00 1.00\n' > "$T/uptime-08"; printf '1234567890123 1\n' > "$T/uptime-long"
rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"
out=$(run env VAULT_GATE_UPTIME="$T/uptime-08" VAULT_GATE_MAX_WAIT=0 timeout -k 2 30); rc=$?
# (bash aborts the command on such an error rather than the script, so the exit code alone cannot tell: no shell
# error may appear at all)
[ $rc -eq 2 ] && grep -q "timed out after 0s" <<<"$out" && ! grep -q "could not read the clock" <<<"$out" \
  && ! grep -q -E "value too great|syntax error|integer expected|expression expected" <<<"$out" \
  && ok "clock reading 08 is decimal: exit 2 on the timeout, no arithmetic error" || bad "clock 08: rc=$rc out=$(tail -n 2 <<<"$out" | tr '\n' ' ')"
rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"
out=$(run env VAULT_GATE_UPTIME="$T/uptime-long" VAULT_GATE_MAX_WAIT=0 timeout -k 2 30); rc=$?
[ $rc -eq 2 ] && grep -q "could not read the clock" <<<"$out" \
  && ok "an overlong clock reading blocks (exit 2), said so" || bad "clock long: rc=$rc out=$(tail -n 2 <<<"$out" | tr '\n' ' ')"
rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"
chmod 755 "$T/run"; out=$(rundry env); rc=$?
grep -q "BLOCKED: .* not a private (0700, mine) runtime dir" <<<"$out" && [ $rc -eq 2 ] && ok "a runtime dir that is not 0700 is refused" || bad "runtime dir check: rc=$rc out=$out"
chmod 700 "$T/run"
# every directory from / down to the runtime dir (#36 r2 #3): a 0700 dir of ours is still refused under a parent others
# can write, through a linked ancestor, or under the sticky /tmp, and nothing is written there
mkdir -m 775 "$T/gwp"; mkdir -m 700 "$T/gwp/run"; out=$(rundry env XDG_RUNTIME_DIR="$T/gwp/run"); rc=$?
grep -q "BLOCKED: .* not a private (0700, mine) runtime dir" <<<"$out" && [ $rc -eq 2 ] && [ -z "$(ls -A "$T/gwp/run")" ] && ok "a 0700 runtime dir under a group-writable parent is refused" || bad "gate gw parent: rc=$rc out=$out"
mkdir -p "$T/realp/run"; chmod 700 "$T/realp/run"; ln -s "$T/realp" "$T/linkp"; out=$(rundry env XDG_RUNTIME_DIR="$T/linkp/run"); rc=$?
grep -q "BLOCKED: .* not a private (0700, mine) runtime dir" <<<"$out" && [ $rc -eq 2 ] && [ -z "$(ls -A "$T/realp/run")" ] && ok "a runtime dir reached through a linked ancestor is refused" || bad "gate linked ancestor: rc=$rc out=$out"
out=$(rundry env XDG_RUNTIME_DIR="$TMPRT/run"); rc=$?
grep -q "BLOCKED: .* not a private (0700, mine) runtime dir" <<<"$out" && [ $rc -eq 2 ] && [ -z "$(ls -A "$TMPRT/run")" ] && ok "a runtime dir under the sticky /tmp is refused" || bad "gate /tmp: rc=$rc out=$out"
# lane hosts never unlock (2026-11-17 serialhub: no vault CLI, an unlock window opened locally, its script failed, and
# the gate reported "too many wrong passwords"): no CLI, or a host config marking it a lane host → refuse at once, no
# window, no card, and say where secrets come from instead
rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"
out=$(run env VAULT_GATE_BW="$T/bin/no-such-cli"); rc=$?
[ $rc -eq 2 ] && grep -q "BLOCKED: no vault on this host" <<<"$out" && ! grep -q "Unlock window\|DRY-RUN\|wrong password" <<<"$out" && [ ! -e "$T/run/vault-gate.remote-open" ] \
  && ok "no vault CLI: refused at once (exit 2), no window, no card" || bad "no CLI: rc=$rc out=$out"
rm -rf "$T/run/vault-gate.remote-open" "$T/run/bw-unlock-status"
mkdir -p "$T/.config/vault-gate"; printf 'LANE_HOST=1\n' > "$T/.config/vault-gate/config"
out=$(run env); rc=$?
[ $rc -eq 2 ] && grep -q "BLOCKED: no vault on this host" <<<"$out" && ! grep -q "Unlock window\|wrong password" <<<"$out" && [ ! -e "$T/run/vault-gate.remote-open" ] \
  && ok "LANE_HOST=1 in the host's config: refused even with a CLI present" || bad "lane host: rc=$rc out=$out"
rm -f "$T/.config/vault-gate/config"
# The wrapper's cases below run a copy that reads a LOCAL login session (fixture /proc and loginctl), so the caller
# guard lets them through wherever this suite runs (an ssh or service-started run is itself a caller it would refuse).
# The guard's own cases are tests/caller-guard.sh.
mkdir -p "$T/wproc"; printf 7 > "$T/wproc/sessionid"; printf '0::/user.slice/session-7.scope\n' > "$T/wproc/cgroup"
printf '#!/bin/sh\nprintf "Remote=no\\nRemoteHost=\\nClass=user\\nState=active\\n"\n' > "$T/wloginctl"; chmod +x "$T/wloginctl"
printf '#!/bin/sh\nexit 1\n' > "$T/wsystemctl"; chmod +x "$T/wsystemctl"   # a local session never asks it
WR="$T/bw-wrapper.sh"
sed -e 's|^__vg_proc="/proc/\$\$"$|__vg_proc="'"$T"'/wproc"|' -e 's|^__vg_loginctl=/usr/bin/loginctl$|__vg_loginctl='"$T"'/wloginctl|' \
  -e 's|^__vg_systemctl=/usr/bin/systemctl$|__vg_systemctl='"$T"'/wsystemctl|' "$R/bw-wrapper.sh" > "$WR"
[ "$(diff "$R/bw-wrapper.sh" "$WR" | grep -c '^[<>]')" = 6 ] && ok "wrapper cases use a local-session copy (three fixture lines differ)" || bad "wrapper copy: not exactly three lines differ"
# the PATH wrapper says the same and exits 2, instead of exec'ing a CLI that is not there (HOME=$T has none)
out=$(PATH="$T/bin:$PATH" HOME="$T" bash "$WR" status 2>&1); rc=$?
[ $rc -eq 2 ] && grep -q "no vault on this host" <<<"$out" && ok "wrapper on a host with no CLI: exit 2, says why" || bad "wrapper no CLI: rc=$rc out=$out"
mkdir -p "$T/.npm-global/bin"; printf '#!/bin/sh\necho real-cli-ran\n' > "$T/.npm-global/bin/bw"; chmod +x "$T/.npm-global/bin/bw"
out=$(PATH="$T/bin:$PATH" HOME="$T" BW_SESSION=x bash "$WR" status 2>&1); rc=$?
[ $rc -eq 0 ] && [ "$out" = real-cli-ran ] && ok "wrapper with a CLI present: execs it" || bad "wrapper with CLI: rc=$rc out=$out"
# bw-wrapper.sh refuses an unlock whose stdout is a regular file (Flow 8e17a741): its own file, a stub CLI
bash "$R/tests/unlock-redirect.sh" > "$T/unlock-redirect.out" 2>&1 && ok "unlock-redirect: $(grep -c '^ok:' "$T/unlock-redirect.out") cases ALL PASS (tests/unlock-redirect.sh)" \
  || { bad "unlock-redirect: $(grep -c '^FAIL' "$T/unlock-redirect.out") failing (tests/unlock-redirect.sh)"; grep '^FAIL' "$T/unlock-redirect.out" | head -5; }
printf 'LANE_HOST=1\n' > "$T/.config/vault-gate/config"
out=$(PATH="$T/bin:$PATH" HOME="$T" BW_SESSION=x bash "$WR" status 2>&1); rc=$?
[ $rc -eq 2 ] && [[ "$out" != *real-cli-ran* ]] && ok "wrapper on a LANE_HOST=1 host: exit 2 even with a CLI" || bad "wrapper lane: rc=$rc out=$out"
rm -rf "$T/.npm-global" "$T/.config/vault-gate/config"
# vault-login.sh (Sen's re-login tool): public repo, so no account or server inside it; lane hosts refuse; status
# FIRST (the real CLI refuses `config server` while logged in: bw.js "Logout required before server config update");
# the token goes through the gate's token lock with a keyring read-back (a stale entry is cleared)
mkdir -p "$T/vl/bin" "$T/vl/.npm-global/bin" "$T/vl/.config/vault-gate" "$T/vl/run"; chmod 700 "$T/vl/run"
printf '#!/bin/sh\nexit 0\n' > "$T/vl/bin/sleep"
printf '%s\n' "$NOKEYRING" > "$T/vl/bin/secret-tool"; chmod +x "$T/vl/bin/secret-tool"
cat > "$T/vl/.npm-global/bin/bw" <<'S'
#!/bin/sh
echo "$1 session=${BW_SESSION:+set}" >> "$HOME/cli.log"
case "$1" in
  status) if [ "${BW_SESSION:-}" = tok-login-1 ]; then echo '{"status":"unlocked"}'; else echo "{\"status\":\"${FAKE_STATUS:-locked}\"}"; fi ;;
  config) [ "${FAKE_STATUS:-locked}" = unauthenticated ] || { echo "Logout required before server config update." >&2; exit 1; } ;;
  login) echo tok-login-1 ;;
  sync) [ "${BW_SESSION:-}" = tok-login-1 ] || exit 1 ;;
esac
S
chmod +x "$T/vl/bin/sleep" "$T/vl/.npm-global/bin/bw"
vl() { HOME="$T/vl" XDG_RUNTIME_DIR="$T/vl/run" PATH="$T/vl/bin:$PATH" "$@" bash "$R/vault-login.sh" 2>&1; }
! grep -qiE 'jphein|jphe\.in|@[a-z0-9.-]+\.(com|in|org)' "$R/vault-login.sh" && ok "vault-login.sh names no account or server (public repo)" || bad "vault-login.sh carries an account or server"
: > "$T/vl/cli.log"; out=$(vl env); rc=$?; [ $rc -eq 2 ] && grep -q "set VAULT_EMAIL and VAULT_SERVER" <<<"$out" && [ ! -s "$T/vl/cli.log" ] && ok "vault-login with no account configured: exit 2, the CLI untouched" || bad "vl unset: rc=$rc out=$out"
printf 'VAULT_EMAIL=someone@example.org\nVAULT_SERVER=https://vault.example.org\nLANE_HOST=1\n' > "$T/vl/.config/vault-gate/config"
: > "$T/vl/cli.log"; out=$(vl env); rc=$?; [ $rc -eq 2 ] && grep -q "no vault on this host" <<<"$out" && [ ! -s "$T/vl/cli.log" ] && ok "vault-login on a lane host: exit 2, the CLI untouched" || bad "vl lane: rc=$rc out=$out"
sed -i '/^LANE_HOST=1$/d' "$T/vl/.config/vault-gate/config"
: > "$T/vl/cli.log"; out=$(vl env FAKE_STATUS=locked); rc=$?
[ $rc -eq 0 ] && grep -q "not unauthenticated: use the normal unlock window" <<<"$out" && ! grep -qE '^(config|login)' "$T/vl/cli.log" \
  && ok "vault-login on a merely locked vault: status first, no config, no login (the real CLI refuses config while logged in)" || bad "vl locked: rc=$rc out=$out log=$(tr '\n' ' ' < "$T/vl/cli.log")"
chmod 755 "$T/vl/run"; out=$(vl env FAKE_STATUS=unauthenticated); rc=$?; chmod 700 "$T/vl/run"
[ $rc -eq 2 ] && grep -q "not a private (0700, mine) runtime dir" <<<"$out" && ok "vault-login refuses a runtime dir that is not 0700" || bad "vl 0700: rc=$rc out=$out"
: > "$T/vl/cli.log"; out=$(vl env FAKE_STATUS=unauthenticated XDG_RUNTIME_DIR="$TMPRT/vlrun"); rc=$?
[ $rc -eq 2 ] && grep -q "not a private (0700, mine) runtime dir" <<<"$out" && [ ! -s "$T/vl/cli.log" ] && [ -z "$(ls -A "$TMPRT/vlrun")" ] && ok "vault-login refuses a runtime dir under the sticky /tmp, the CLI untouched" || bad "vl /tmp: rc=$rc out=$out"
# the login path with the stub keyring (stores nothing): the read-back fails, so the token lands in a 0600 file;
# verify and sync run WITH the new session
rm -f "$T/vl/run/bw-session-token"; : > "$T/vl/cli.log"
out=$(PATH="$T/vl/bin:/usr/bin:/bin" vl env FAKE_STATUS=unauthenticated PATH="$T/vl/bin:/usr/bin:/bin"); rc=$?
[ $rc -eq 0 ] && [ "$(cat "$T/vl/run/bw-session-token" 2>/dev/null)" = tok-login-1 ] && [ "$(stat -c %a "$T/vl/run/bw-session-token")" = 600 ] \
  && grep -q '^sync session=set' "$T/vl/cli.log" && grep -q 'Vault status now: unlocked' <<<"$out" && grep -q '^synced' <<<"$out" \
  && ok "vault-login path: token in a 0600 file, verified unlocked, synced with the new session" || bad "vl login: rc=$rc out=$out log=$(tr '\n' ' ' < "$T/vl/cli.log")"
# keyring present but the store fails while a STALE token is there: the stale entry is cleared and the file holds the new one
cat > "$T/vl/bin/secret-tool" <<'S'
#!/bin/sh
echo "$1" >> "$HOME/st.log"
case "$1" in store) cat >/dev/null; exit 1 ;; lookup) echo old-token-before-logout ;; clear) exit 0 ;; esac
S
chmod +x "$T/vl/bin/secret-tool"; rm -f "$T/vl/run/bw-session-token" "$T/vl/st.log"
out=$(vl env FAKE_STATUS=unauthenticated); rc=$?
[ $rc -eq 0 ] && grep -q '^clear' "$T/vl/st.log" && [ "$(cat "$T/vl/run/bw-session-token" 2>/dev/null)" = tok-login-1 ] && grep -q 'token cached: file' <<<"$out" \
  && ok "vault-login: a failed keyring store with a stale entry clears it and falls back to the file" || bad "vl stale keyring: rc=$rc out=$out st=$(tr '\n' ' ' < "$T/vl/st.log" 2>/dev/null)"
printf '%s\n' "$NOKEYRING" > "$T/vl/bin/secret-tool"; chmod +x "$T/vl/bin/secret-tool"   # back to the refusing stub
# guard: no test reached a real secret-tool (every call above went to a stub)
rm -f "$T/vl/run/bw-session-token" "$T/kr.log"
out=$(vl env FAKE_STATUS=unauthenticated STUB_KEYRING_LOG="$T/kr.log"); rc=$?
[ $rc -eq 0 ] && [ "$(sort -u "$T/kr.log" 2>/dev/null | tr '\n' ' ')" = "clear lookup store " ] \
  && ok "positive control: vault-login's keyring calls (store, lookup, clear) all reached the stub, never the real keyring" || bad "keyring stub not used: rc=$rc log=$(tr '\n' ' ' < "$T/kr.log" 2>/dev/null)"
# cli-lock.sh + check-cli-state.sh (row 89ba0555): one vault CLI process at a time; a wiped state is refused and loud
CL="$T/cl"; mkdir -p "$CL/bin" "$CL/run" "$CL/checks" "$CL/data" "$CL/home/.local/bin"; chmod 700 "$CL/run"
printf '#!/bin/sh\necho "$*" >> "%s/raven.log"\n' "$CL" > "$CL/home/.local/bin/raven"; chmod +x "$CL/home/.local/bin/raven"
# a fake CLI entry shaped like familiar's wrapper: a shebang, then the program; it logs start/end around a 1 s run
mkentry() { rm -f "$CL/bin/cli"; printf '#!/bin/sh\n# Wrapper: pinned node\necho "start $$" >> "%s/order.log"; sleep 1; echo "end $$" >> "%s/order.log"\n' "$CL" "$CL" > "$CL/bin/cli"; chmod +x "$CL/bin/cli"; }
mkentry
E() { HOME="$CL/home" BITWARDENCLI_APPDATA_DIR="$CL/data" XDG_RUNTIME_DIR="$CL/run" "$@"; }
cl() { VAULT_CLI_ENTRY="$CL/bin/cli" XDG_RUNTIME_DIR="$CL/run" bash "$R/cli-lock.sh" "$@"; }
interleaved() { : > "$CL/order.log"; E "$CL/bin/cli" x & E "$CL/bin/cli" x & wait
  [ "$(cut -d' ' -f1 "$CL/order.log" | tr '\n' ' ')" != "start end start end " ]; }
cl check >/dev/null; r0=$?; interleaved; il0=$?
[ $r0 = 1 ] && [ $il0 = 0 ] && ok "control: an unwrapped entry reads UNLOCKED and two concurrent runs interleave" || bad "control: check=$r0 interleaved-rc=$il0"
cl install >/dev/null && cl check >/dev/null; r1=$?; interleaved; il1=$?
[ $r1 = 0 ] && [ $il1 = 1 ] && [ -f "$CL/bin/cli.pre-cli-lock" ] && ok "install: the wrapper is locked, two concurrent runs serialize, a backup is kept" || bad "install: check=$r1 order=$(tr '\n' ' ' < "$CL/order.log")"
sum1=$(sha256sum < "$CL/bin/cli"); cl install >/dev/null; [ "$(sha256sum < "$CL/bin/cli")" = "$sum1" ] && ok "install twice: unchanged (idempotent)" || bad "install not idempotent"
( exec 9>>"$CL/run/vault-cli.lock"; flock 9; sleep 3 ) & hp=$!; sleep 0.3
out=$(VAULT_CLI_LOCK_WAIT=1 E "$CL/bin/cli" x 2>&1); rc=$?; wait $hp
[ $rc = 75 ] && grep -q "vault CLI busy" <<<"$out" && ok "a lock held past VAULT_CLI_LOCK_WAIT: exit 75, says why" || bad "lock wait: rc=$rc out=$out"
# "Ran at once" is timed in milliseconds: whole seconds read 2 for a 1.1 s run that crosses two boundaries. Each
# holder below waits 2.5 s or more, so a run that waited on one lands far above the limit.
# Monotonic (/proc/uptime, 10 ms steps; a clock change cannot move it) and fail-closed: a timer that gives no number,
# or an interval that is negative, is a failure, never 0 ms.
ms() { local u _r; read -r u _r < /proc/uptime || return 1; [[ $u =~ ^([0-9]+)\.([0-9]{2})$ ]] || return 1
       echo $(( BASH_REMATCH[1] * 1000 + 10#${BASH_REMATCH[2]} * 10 )); }
# Each holder below holds for HOLD_S; a call that waited on it takes about that long. "At once" is half the hold:
# about 3x a call's measured ~1 s, and well under a wait.
# ready FILE: wait (at most 5 s) until a holder has signalled that it holds; a holder that never does fails the run
ready() { local n=0; until [ -e "$1" ]; do n=$((n + 1)); [ $n -gt 100 ] && { bad "holder never signalled: $1"; return 1; }; sleep 0.05; done; }
HOLD_S=${HOLD_S:-6}; AT_ONCE_MS=${AT_ONCE_MS:-$(( HOLD_S * 1000 / 2 ))}
at_once() { [[ $1 =~ ^[0-9]+$ && $2 =~ ^[0-9]+$ && $AT_ONCE_MS =~ ^[0-9]+$ ]] && [ $(( $2 - $1 )) -ge 0 ] && [ $(( $2 - $1 )) -le "$AT_ONCE_MS" ]; }
t0=$(ms); t1=$(ms)
at_once "$t0" "$t1" && ! at_once "" "" && ! at_once "$t0" "" && ! at_once 2000 1000 && ! at_once 0 $((AT_ONCE_MS + 1)) && at_once 0 "$AT_ONCE_MS" \
  && ok "timer: monotonic ms read; empty, negative and over-limit intervals fail ($t0 -> $t1)" || bad "timer controls: t0=$t0 t1=$t1"
rm -f "$CL/held"; ( exec 9>>"$CL/run/vault-cli.lock"; flock 9; : > "$CL/held"; sleep "$HOLD_S" ) & hp=$!; ready "$CL/held"
s0=$(ms); VAULT_CLI_LOCK_WAIT=2 E "$CL/bin/cli" unlock >/dev/null 2>&1; rcu=$?; s1=$(ms); wait $hp
[ $rcu = 0 ] && at_once "$s0" "$s1" && ok "unlock runs at once while another CLI holds the lock (no wait; $((s1 - s0)) ms)" || bad "unlock waited: rc=$rcu took ${s0:-?}->${s1:-?} ms"
# control: a call that DOES wait on the same hold is caught by the same limit (the timing can see a wait)
rm -f "$CL/held"; ( exec 9>>"$CL/run/vault-cli.lock"; flock 9; : > "$CL/held"; sleep "$HOLD_S" ) & hp=$!; ready "$CL/held"
s0=$(ms); VAULT_CLI_LOCK_WAIT=$(( HOLD_S + 4 )) E "$CL/bin/cli" status >/dev/null 2>&1; rcw=$?; s1=$(ms); wait $hp
[ $rcw = 0 ] && ! at_once "$s0" "$s1" && ok "control: a status that waits on the hold is not 'at once' ($((s1 - s0)) ms)" || bad "control: a waiting status read as at once: rc=$rcw ${s0:-?}->${s1:-?} ms"
# the stub guard (Sen 21:35): a wiped data.json refuses everything but the recovery set, and mails the lead ONCE
printf '{"stateVersion":67}' > "$CL/data/data.json"; : > "$CL/raven.log"; : > "$CL/order.log"
out=$(E "$CL/bin/cli" get item 2>&1); rc=$?; out2=$(E "$CL/bin/cli" list items 2>&1); rc2=$?
[ $rc = 76 ] && [ $rc2 = 76 ] && grep -q "state is WIPED" <<<"$out" && [ ! -s "$CL/order.log" ] && [ "$(grep -c 'state WIPED' "$CL/raven.log")" = 1 ] \
  && ok "stub guard: get/list on a wiped state exit 76 without running the CLI; the lead is mailed once" || bad "stub guard: rc=$rc/$rc2 ran=$(wc -l < "$CL/order.log") mails=$(grep -c . "$CL/raven.log") out=$out"
: > "$CL/order.log"; E "$CL/bin/cli" login >/dev/null 2>&1; E "$CL/bin/cli" status >/dev/null 2>&1
[ "$(grep -c '^start' "$CL/order.log")" = 2 ] && ok "stub guard: login and status still run on a wiped state (the recovery set)" || bad "stub recovery: $(tr '\n' ' ' < "$CL/order.log")"
# (Oracle r2) an argument value never reaches stderr or the mail; the mail never holds the host lock
rm -f "$CL/run/vault-cli-stub.told"; : > "$CL/raven.log"
out=$(E "$CL/bin/cli" --session=FAKE-TOKEN-123 list items 2>&1)
! grep -q 'FAKE-TOKEN' <<<"$out" && ! grep -q 'FAKE-TOKEN' "$CL/raven.log" && grep -q 'refusing "--session"' <<<"$out" \
  && ok "stub guard: an argument's value (--session=…) never reaches stderr or the lead's mail" || bad "arg leak: out=$out mail=$(cat "$CL/raven.log")"
printf '#!/bin/sh\n: > "%s/mailing"\nsleep %s\necho "$*" >> "%s/raven.log"\n' "$CL" "$HOLD_S" "$CL" > "$CL/home/.local/bin/raven"; rm -f "$CL/run/vault-cli-stub.told"
rm -f "$CL/mailing"; E "$CL/bin/cli" get item >/dev/null 2>&1 & gp=$!; ready "$CL/mailing"
s0=$(ms); E "$CL/bin/cli" status >/dev/null 2>&1; rcs=$?; s1=$(ms); wait $gp
[ $rcs = 0 ] && at_once "$s0" "$s1" && ok "stub guard: the lead's mail runs without the host lock (a concurrent status did not wait on it; $((s1 - s0)) ms)" || bad "mail held the lock: rc=$rcs status waited ${s0:-?}->${s1:-?} ms"
printf '#!/bin/sh\necho "$*" >> "%s/raven.log"\n' "$CL" > "$CL/home/.local/bin/raven"
printf '{"stateVersion":67,"global_account_activeAccountId":"x"}' > "$CL/data/data.json"; E "$CL/bin/cli" get item >/dev/null 2>&1
[ ! -e "$CL/run/vault-cli-stub.told" ] && ok "stub guard: a healthy state clears the told-stamp (the next wipe mails again)" || bad "stub stamp not cleared"
# row e57631f (Sen 12-14 13:25; squire on katana 13:1x): a pipeline of 2+ vault CLI calls deadlocked. The stage that took
# the lock first (seen: the LAST, `create item`, waiting on its stdin) held it while the upstream stages sat in flock and
# exited 75. A call that reads stdin (encode, create, edit) now reads a piped stdin to EOF BEFORE it takes the lock, so
# the upstream stages take the lock first, in order; every call still runs alone. A fake CLI shaped like the real one:
# get prints JSON, encode and create read stdin, slow holds the lock 3 s; each logs start and end.
cl remove >/dev/null 2>&1
mkpipe() { rm -f "$CL/bin/cli" "$CL/bin/cli.pre-cli-lock"; cat > "$CL/bin/cli" <<P
#!/bin/sh
# Wrapper: pinned node
v=; for a in "\$@"; do case "\$a" in -*|S1) ;; *) v=\$a; break ;; esac; done
echo "start \$v \$\$" >> "$CL/order.log"
case "\$v" in
  get) printf '{"name":"x"}\n' ;;
  encode) base64 -w0 ;;
  create) c=\$(cat); printf 'created:%s\n' "\$c" ;;
  slow) sleep 3 ;;
esac
echo "end \$v \$\$" >> "$CL/order.log"
P
chmod +x "$CL/bin/cli"; }
mkpipe; rm -f "$CL/data/data.json"; cl install >/dev/null || bad "install on the pipe-shaped entry failed"
want="created:$(printf '{"name":"x"}\n' | base64 -w0)"
: > "$CL/order.log"; s0=$(date +%s)
out=$( { sleep 1; VAULT_CLI_LOCK_WAIT=4 E "$CL/bin/cli" get template item; } | VAULT_CLI_LOCK_WAIT=4 E "$CL/bin/cli" encode | VAULT_CLI_LOCK_WAIT=4 E timeout 20 "$CL/bin/cli" create item 2>"$CL/pipe.err"); rc=$?; s1=$(date +%s)
[ $rc = 0 ] && [ "$out" = "$want" ] && ! grep -q 'vault CLI busy' "$CL/pipe.err" && [ $((s1 - s0)) -le 4 ] \
  && ok "e57631f: a pipeline get | encode | create whose downstream stages start first completes in order (no deadlock, no 75)" \
  || bad "pipeline deadlock: rc=$rc took $((s1 - s0)) s out=$out err=$(tr '\n' ' ' < "$CL/pipe.err" | cut -c1-200) order=$(tr '\n' ' ' < "$CL/order.log")"
o=$(cut -d' ' -f1,2 "$CL/order.log" | tr '\n' ' ')
[ "$o" = "start get end get start encode end encode start create end create " ] \
  && ok "e57631f: the pipeline's calls still run one at a time, upstream first" || bad "pipeline order: $o"
# the input reaches the CLI byte for byte: trailing newlines kept, an empty input stays empty
got=$(printf 'a\n\n' | E "$CL/bin/cli" encode); [ "$got" = "$(printf 'a\n\n' | base64 -w0)" ] \
  && got2=$(printf '' | E "$CL/bin/cli" encode) && [ -z "$got2" ] \
  && ok "e57631f: a buffered stdin reaches the CLI unchanged (trailing newlines kept; empty stays empty)" || bad "buffered bytes: got=$got got2=${got2:-}"
# two concurrent piped encodes never overlap (the lock still serializes them)
: > "$CL/order.log"; { sleep 0.2; echo one; } | E "$CL/bin/cli" encode >/dev/null & { sleep 0.2; echo two; } | E "$CL/bin/cli" encode >/dev/null & wait
o=$(cut -d' ' -f1 "$CL/order.log" | tr '\n' ' ')
[ "$o" = "start end start end " ] && ok "e57631f: two concurrent piped encodes still run one at a time" || bad "concurrent encodes: $(tr '\n' ' ' < "$CL/order.log")"
# a command that does not read stdin never waits for a pipe's EOF (a caller holding stdin open is not stalled)
# (timed alone: a shell waits for every member of a pipeline, so the stdin comes from a process substitution)
s0=$(ms); E "$CL/bin/cli" get item >/dev/null < <(sleep "$HOLD_S"); rcg=$?; s1=$(ms)
[ $rcg = 0 ] && at_once "$s0" "$s1" && ok "e57631f: get with a piped stdin that stays open runs at once (only stdin readers buffer; $((s1 - s0)) ms)" || bad "get waited on stdin: rc=$rcg ${s0:-?}->${s1:-?} ms"
# the buffered input never touches a file: nothing is left in the runtime dir but the lock and the holder note
left=$(ls -A "$CL/run" | grep -v -x -e vault-cli.lock -e vault-cli.holder -e vault-cli-stub.told | tr '\n' ' ')
[ -z "$left" ] && ok "e57631f: no file left behind in the runtime dir by a buffered call" || bad "left in run/: $left"
# a call that waits out the lock says who holds it (pid and subcommand) and names the pipeline deadlock
E "$CL/bin/cli" slow & bg=$!; sleep 0.5
out=$(VAULT_CLI_LOCK_WAIT=1 E "$CL/bin/cli" get item 2>&1); rc=$?; wait $bg
[ $rc = 75 ] && grep -q 'pipeline deadlock (row e57631f)' <<<"$out" && grep -q 'fuser -v' <<<"$out" \
  && ok "e57631f: exit 75 names the pipeline deadlock and how to find the holder" || bad "75 message: rc=$rc out=$out"
# xreview r1 item 1: an option before the verb still buffers (the verb is the first non-option; --session takes a value)
: > "$CL/order.log"
out=$( { sleep 1; VAULT_CLI_LOCK_WAIT=4 E "$CL/bin/cli" get template item; } | VAULT_CLI_LOCK_WAIT=4 E "$CL/bin/cli" --nointeraction --session S1 encode | VAULT_CLI_LOCK_WAIT=4 E timeout 20 "$CL/bin/cli" --session=S2 create item 2>"$CL/pipe.err"); rc=$?
[ $rc = 0 ] && [ "$out" = "$want" ] && ! grep -q 'vault CLI busy' "$CL/pipe.err" \
  && ok "e57631f: options before the verb (--nointeraction, --session X, --session=X) still buffer: no deadlock" || bad "options pipeline: rc=$rc out=$out err=$(tr '\n' ' ' < "$CL/pipe.err" | cut -c1-160)"
# NUL bytes pass (the copy is a file, not a shell variable); over 16 MiB is refused before the lock, nothing left
got=$(printf 'a\0b' | E "$CL/bin/cli" encode); [ "$got" = "$(printf 'a\0b' | base64 -w0)" ] && ok "e57631f: a NUL byte in the input reaches the CLI" || bad "NUL: got=$got"
out=$(head -c 16777217 /dev/zero | E "$CL/bin/cli" encode 2>&1 >/dev/null); rc=$?
[ $rc = 75 ] && grep -q 'over 16 MiB' <<<"$out" && [ -z "$(ls -A "$CL/run" | grep '^vault-cli-in')" ] && ok "e57631f: a piped input over 16 MiB is refused (75), no copy left" || bad "cap: rc=$rc out=$out"
# a call killed while it waits for the lock removes its copy (the trap; not on SIGKILL). A shell runs a trap only once its
# foreground child returns, so the TERM takes effect when flock returns (here: when the 3 s holder ends), as in v2
E "$CL/bin/cli" slow & bg=$!; sleep 0.3
( printf secret | VAULT_CLI_LOCK_WAIT=10 E "$CL/bin/cli" encode >/dev/null 2>&1 ) & sleep 0.5
cp=$(pgrep -f -n "$CL/bin/cli encode"); n1=$(ls -A "$CL/run" | grep -c '^vault-cli-in'); [ -n "$cp" ] && kill -TERM "$cp"; wait $bg; sleep 0.5; n2=$(ls -A "$CL/run" | grep -c '^vault-cli-in')
[ "$n1" = 1 ] && [ "$n2" = 0 ] && ok "e57631f: a TERM while it waits for the lock removes the copy (1 before, 0 after)" || bad "trap: pid=${cp:-none} before=$n1 after=$n2"
# a runtime dir that is not this user's own directory is refused for a piped stdin reader
mkdir -p "$CL/otherrt"; ln -sfn "$CL/run" "$CL/rtlink"
out=$(printf x | HOME="$CL/home" BITWARDENCLI_APPDATA_DIR="$CL/data" XDG_RUNTIME_DIR="$CL/rtlink" "$CL/bin/cli" encode 2>&1); rc=$?
[ $rc = 75 ] && grep -q "not a 0700 directory this user owns" <<<"$out" && ok "e57631f: a symlinked runtime dir is refused" || bad "rt symlink: rc=$rc out=$out"
# xreview r2: every locked call needs a 0700 runtime dir this user owns (a 0755 one is refused even for a plain get)
mkdir -p "$CL/rt755"; chmod 755 "$CL/rt755"; : > "$CL/order.log"
out=$(HOME="$CL/home" BITWARDENCLI_APPDATA_DIR="$CL/data" XDG_RUNTIME_DIR="$CL/rt755" "$CL/bin/cli" get item 2>&1); rc=$?
[ $rc = 75 ] && grep -q "not a 0700 directory" <<<"$out" && [ ! -s "$CL/order.log" ] && [ ! -e "$CL/rt755/vault-cli.lock" ] \
  && ok "e57631f: a 0755 runtime dir is refused for any locked call, before the lock file is made" || bad "rt 0755: rc=$rc out=$out"
# xreview r2: an unlink that fails refuses the call: the CLI never runs with its plaintext copy still named
mkdir -p "$CL/badrm"; printf '#!/bin/sh\nexit 1\n' > "$CL/badrm/rm"; chmod +x "$CL/badrm/rm"; : > "$CL/order.log"
out=$(printf secret | PATH="$CL/badrm:$PATH" E "$CL/bin/cli" encode 2>&1); rc=$?
left=$(ls "$CL/run" | grep '^vault-cli-in' | head -n 1)
[ $rc = 75 ] && [ -n "$left" ] && grep -q "cannot unlink the buffered copy $CL/run/$left" <<<"$out" && ! grep -q '^start encode' "$CL/order.log" \
  && ok "e57631f: a failing unlink refuses the call, the CLI never runs, and the refusal names the copy left behind (r3)" || bad "bad rm: rc=$rc left=${left:-none} out=$out order=$(tr '\n' ' ' < "$CL/order.log")"
rm -f "$CL/run"/vault-cli-in.*
# xreview r2 item 1: the wrapped entry run explicitly by dash (the entry's /bin/sh on Debian/Ubuntu), a piped encode
if command -v dash >/dev/null; then got=$(printf x | E dash "$CL/bin/cli" encode 2>&1); [ "$got" = "$(printf x | base64 -w0)" ] && ok "e57631f: a piped encode through the wrapped entry under dash explicitly" || bad "dash: got=$got"; else bad "dash is not installed: the entry's shell is untested"; fi
cl remove >/dev/null 2>&1; mkentry; cl install >/dev/null
cl remove >/dev/null && cl check >/dev/null; [ $? = 1 ] && ! grep -q 'cli-lock' "$CL/bin/cli" && ok "remove: the original entry is back" || bad "remove failed"
# npm's symlink shape; the Oracle's sequence: a SECOND install after the entry became a plain script must never write
# through the first install's backup symlink into the CLI's own code
if command -v node >/dev/null; then
  odd="$CL/odd dir 'q' é"; mkdir -p "$odd"; printf 'console.log("node-cli " + process.argv.slice(2).join(" "))\n' > "$odd/cli.js"
  js_sum=$(sha256sum < "$odd/cli.js"); rm -f "$CL/bin/cli" "$CL/bin/cli.pre-cli-lock"; ln -s "$odd/cli.js" "$CL/bin/cli"
  LC_ALL=C cl install >/dev/null; out=$(E "$CL/bin/cli" status 2>&1)
  cl check >/dev/null && [ "$out" = "node-cli status" ] && [ -L "$CL/bin/cli.pre-cli-lock" ] && head -1 "$CL/bin/cli" | grep -q '^#!/bin/sh' \
    && ok "install on npm's symlink to an odd path (space, quote, é; LC_ALL=C): a /bin/sh script that runs node on it" || bad "symlink install: out=$out"
  mkentry; cl install >/dev/null; [ "$(sha256sum < "$odd/cli.js")" = "$js_sum" ] && [ ! -L "$CL/bin/cli.pre-cli-lock" ] \
    && ok "a second install over a backup symlink replaces the backup, never writes through it (the CLI's code untouched)" || bad "second install damaged the CLI's code"
  printf 'echo hi\n' > "$CL/tool.sh"; rm -f "$CL/bin/cli" "$CL/bin/cli.pre-cli-lock"; ln -s "$CL/tool.sh" "$CL/bin/cli"
  cl install >/dev/null 2>&1; [ $? = 1 ] && [ -L "$CL/bin/cli" ] && ok "a symlink to a non-.js target is refused, nothing changed" || bad "non-js symlink accepted"
  # the native standalone build (wakizashi): a real ELF (perl; asserted ELF below) stays reachable under its OWN name
  # via a hard link in .cli-lock-real/, the backup is a second hard link, and the entry is never missing. A native build
  # is wrapped only when its sha256 is listed in VAULT_CLI_ELF_OK (xreview r3: directory independence is verified per
  # build by a person, never assumed)
  hexof() { sha256sum < "$1" | cut -d' ' -f1; }
  rm -rf "$CL/bin/cli" "$CL/bin/cli.pre-cli-lock" "$CL/bin/.cli-lock-real"; cp "$(readlink -f "$(command -v perl)")" "$CL/bin/cli"; elf_sum=$(sha256sum < "$CL/bin/cli"); elf_hex=$(hexof "$CL/bin/cli")
  [ "$(head -c 4 "$CL/bin/cli" | od -An -tx1 | tr -d ' \n')" = 7f454c46 ] && ok "fixture: the stand-in CLI is a real ELF (the ELF branch runs, not the shebang one)" || bad "fixture is not an ELF"
  out=$(cl install 2>&1); rc=$?
  [ $rc = 1 ] && grep -q 'not listed in VAULT_CLI_ELF_OK' <<<"$out" && [ "$(sha256sum < "$CL/bin/cli")" = "$elf_sum" ] && [ ! -e "$CL/bin/cli.pre-cli-lock" ] \
    && ok "a native build whose sha256 is not in VAULT_CLI_ELF_OK is refused, unchanged" || bad "unlisted elf: rc=$rc out=$out"
  VAULT_CLI_ELF_OK="0000 $elf_hex" cl install >/dev/null; out=$(E "$CL/bin/cli" -e 'print "@ARGV|" . $^X' hello elf 2>&1)
  cl check >/dev/null && [ "${out%%|*}" = "hello elf" ] && [ "${out##*/}" = cli ] && [ "$(stat -c %h "$CL/bin/.cli-lock-real/cli")" = 2 ] \
    && [ "$(sha256sum < "$CL/bin/cli.pre-cli-lock")" = "$elf_sum" ] && head -1 "$CL/bin/cli" | grep -q '^#!/bin/sh' \
    && ok "install on a listed native binary: it runs under its own name (argv basename 'cli'), args kept; real + backup are one inode (no copy)" || bad "elf install: out=$out"
  ( exec 9>>"$CL/run/vault-cli.lock"; flock 9; sleep 3 ) & hp=$!; sleep 0.3
  out=$(VAULT_CLI_LOCK_WAIT=1 E "$CL/bin/cli" x 2>&1); rc=$?; wait $hp
  [ $rc = 75 ] && ok "the native binary's entry waits on the host lock like the others" || bad "elf lock: rc=$rc out=$out"
  # an interrupted state (entry gone, backup there) is never a silent "nothing to wrap": install says to run remove
  mv "$CL/bin/cli" "$CL/bin/cli.moved"; out=$(cl install 2>&1); rc=$?; mv "$CL/bin/cli.moved" "$CL/bin/cli"
  [ $rc = 1 ] && grep -q "run cli-lock.sh remove" <<<"$out" && ok "a missing entry with a backup present: install says to run remove (no silent nothing-to-wrap)" || bad "interrupted: rc=$rc out=$out"
  # xreview r2+r3: a wrapper already waiting on the lock while remove, a NEW build landing (an update), and a re-install
  # run still runs a CLI afterwards (the real path is published by one rename, never unlinked first)
  ( exec 9>>"$CL/run/vault-cli.lock"; flock 9; sleep 1.5 ) & hp=$!; sleep 0.3
  E "$CL/bin/cli" -e 'print "inflight-ran"' > "$CL/inflight.out" 2>&1 & ip=$!; sleep 0.3
  cl remove >/dev/null; cp "$CL/bin/cli" "$CL/bin/cli.upd"; mv -f "$CL/bin/cli.upd" "$CL/bin/cli"   # same bytes, a new inode
  VAULT_CLI_ELF_OK="$elf_hex" cl install >/dev/null; r_inst=$?; wait $hp; wait $ip
  [ "$(cat "$CL/inflight.out")" = inflight-ran ] && [ $r_inst = 0 ] && cl check >/dev/null && [ "$CL/bin/.cli-lock-real/cli" -ef "$CL/bin/cli.pre-cli-lock" ] \
    && ok "a wrapper waiting on the lock through remove + an update + re-install still ran; the new build is the published one" || bad "inflight: install=$r_inst out=$(cat "$CL/inflight.out")"
  cl remove >/dev/null; VAULT_CLI_ELF_OK="$elf_hex" cl install >/dev/null && cl check >/dev/null \
    && ok "remove + re-install of the SAME build (same inode already published) succeeds" || bad "same-build reinstall failed"
  cl remove >/dev/null; [ "$(sha256sum < "$CL/bin/cli")" = "$elf_sum" ] && [ ! -e "$CL/bin/cli.pre-cli-lock" ] \
    && ok "remove on a native binary: the binary is back byte-identical" || bad "elf remove"
  # xreview r4: an update REPLACING the entry between the check and the publish never gets an unlisted build wrapped:
  # the checked candidate is what is published and backed up
  cl remove >/dev/null 2>&1; rm -rf "$CL/bin/.cli-lock-real" "$CL/bin/cli.pre-cli-lock"
  cp "$(readlink -f "$(command -v perl)")" "$CL/bin/cli"; listed=$(hexof "$CL/bin/cli")
  cp "$CL/bin/cli" "$CL/unlisted"; printf 'UNLISTED' >> "$CL/unlisted"; unl=$(hexof "$CL/unlisted")
  CLI_LOCK_TEST_AFTER_CANDIDATE="cp '$CL/unlisted' '$CL/bin/cli.x' && mv -f '$CL/bin/cli.x' '$CL/bin/cli'" VAULT_CLI_ELF_OK="$listed" cl install >/dev/null 2>&1
  [ "$(hexof "$CL/bin/.cli-lock-real/cli")" = "$listed" ] && [ "$(hexof "$CL/bin/cli.pre-cli-lock")" = "$listed" ] && cl check >/dev/null \
    && [ -z "$(ls "$CL/bin/.cli-lock-real" | grep -E 'cand|new')" ] \
    && ok "an entry replaced right after the candidate: the LISTED build is published and backed up, never the replacement; no temp links left" \
    || bad "race: real=$(hexof "$CL/bin/.cli-lock-real/cli" | cut -c1-8) bak=$(hexof "$CL/bin/cli.pre-cli-lock" 2>/dev/null | cut -c1-8) listed=${listed:0:8} unlisted=${unl:0:8}"
  cl remove >/dev/null 2>&1; rm -rf "$CL/bin/.cli-lock-real"
  # xreview r5: an entry swapped for a SYMLINK (to a listed ELF) right before the candidate is refused, nothing changed
  cp "$(readlink -f "$(command -v perl)")" "$CL/bin/cli"; cp "$CL/bin/cli" "$CL/listed.elf"; listed=$(hexof "$CL/listed.elf")
  out=$(CLI_LOCK_TEST_BEFORE_CANDIDATE="ln -sfn '$CL/listed.elf' '$CL/bin/cli.s' && mv -fT '$CL/bin/cli.s' '$CL/bin/cli'" VAULT_CLI_ELF_OK="$listed" cl install 2>&1); rc=$?
  [ $rc = 1 ] && grep -q "changed into a symlink" <<<"$out" && [ ! -e "$CL/bin/cli.pre-cli-lock" ] && [ -z "$(ls -A "$CL/bin/.cli-lock-real" 2>/dev/null | grep -vx cli)" ] \
    && ok "an entry swapped for a symlink right before the candidate: refused, nothing published or backed up" || bad "symlink swap: rc=$rc out=$out"
  rm -f "$CL/bin/cli"; rm -rf "$CL/bin/.cli-lock-real"
  # xreview r6: a planted symlink at the published path (back to the entry) is replaced by the real build, never kept
  cp "$(readlink -f "$(command -v perl)")" "$CL/bin/cli"; listed=$(hexof "$CL/bin/cli"); mkdir -p "$CL/bin/.cli-lock-real"
  ln -s ../cli "$CL/bin/.cli-lock-real/cli"
  VAULT_CLI_ELF_OK="$listed" cl install >/dev/null 2>&1; out=$(E timeout 10 "$CL/bin/cli" -e 'print "ran-real"' 2>&1)   # bounded: a self-exec loop must FAIL, not hang
  [ ! -L "$CL/bin/.cli-lock-real/cli" ] && [ "$(hexof "$CL/bin/.cli-lock-real/cli")" = "$listed" ] && [ "$out" = ran-real ] \
    && ok "a planted symlink at the published path is replaced by the listed build (the wrapper runs the CLI, never itself)" || bad "planted real symlink: out=$out"
  cl remove >/dev/null 2>&1; rm -rf "$CL/bin/.cli-lock-real"
  # and a .cli-lock-real that is itself a symlink is refused
  mkdir -p "$CL/elsewhere"; ln -s "$CL/elsewhere" "$CL/bin/.cli-lock-real"
  out=$(VAULT_CLI_ELF_OK="$listed" cl install 2>&1); rc=$?; rm -f "$CL/bin/.cli-lock-real"
  [ $rc = 1 ] && grep -q "is a symlink: refusing" <<<"$out" && [ -z "$(ls -A "$CL/elsewhere")" ] && ok "a .cli-lock-real dir that is a symlink is refused, nothing written through it" || bad "dir symlink: rc=$rc out=$out"
  # xreview r7: a DIRECTORY planted at the published path makes install fail, the entry unchanged (mv -T)
  cp "$(readlink -f "$(command -v perl)")" "$CL/bin/cli"; listed=$(hexof "$CL/bin/cli"); mkdir -p "$CL/bin/.cli-lock-real/cli"
  out=$(VAULT_CLI_ELF_OK="$listed" cl install 2>&1); rc=$?
  [ $rc = 1 ] && [ "$(hexof "$CL/bin/cli")" = "$listed" ] && [ ! -e "$CL/bin/cli.pre-cli-lock" ] && [ -z "$(ls -A "$CL/bin/.cli-lock-real/cli")" ] \
    && ok "a directory planted at the published path: install fails, the entry and the directory unchanged" || bad "planted dir: rc=$rc out=$out"
  rm -rf "$CL/bin/.cli-lock-real"
  # xreview r8: a directory planted at the STAGING path (cli.new.<pid>) makes install fail too (ln -T), nothing published
  cp "$(readlink -f "$(command -v perl)")" "$CL/bin/cli"; listed=$(hexof "$CL/bin/cli"); rm -rf "$CL/bin/.cli-lock-real"
  out=$(CLI_LOCK_TEST_AFTER_CANDIDATE='mkdir "$(dirname "$0")/x" 2>/dev/null; mkdir "'"$CL"'/bin/.cli-lock-real/cli.new.$PPID"' VAULT_CLI_ELF_OK="$listed" cl install 2>&1); rc=$?
  [ $rc = 1 ] && [ "$(hexof "$CL/bin/cli")" = "$listed" ] && [ ! -e "$CL/bin/cli.pre-cli-lock" ] && [ ! -e "$CL/bin/.cli-lock-real/cli" ] \
    && ok "a directory planted at the staging path: install fails, the entry unchanged, nothing published or backed up" || bad "staging dir: rc=$rc out=$out real=$(ls -la "$CL/bin/.cli-lock-real" 2>&1 | tail -2 | tr '\n' ' ')"
  rm -rf "$CL/bin/.cli-lock-real"
  # a directory planted at the BACKUP path: install fails before the entry is replaced (never a wrapper without a backup)
  cp "$(readlink -f "$(command -v perl)")" "$CL/bin/cli"; listed=$(hexof "$CL/bin/cli"); mkdir -p "$CL/bin/cli.pre-cli-lock"
  out=$(VAULT_CLI_ELF_OK="$listed" cl install 2>&1); rc=$?
  [ $rc = 1 ] && grep -qE "cannot write the backup|Is a directory" <<<"$out" && [ "$(hexof "$CL/bin/cli")" = "$listed" ] && [ -z "$(ls -A "$CL/bin/cli.pre-cli-lock")" ] \
    && ok "a directory planted at the backup path: install fails, the entry unchanged" || bad "backup dir: rc=$rc out=$out"
  rmdir "$CL/bin/cli.pre-cli-lock"; rm -rf "$CL/bin/.cli-lock-real"
  # xreview r9: remove recovers an install interrupted after the backup link (entry and backup are one inode)
  cp "$(readlink -f "$(command -v perl)")" "$CL/bin/cli"; listed=$(hexof "$CL/bin/cli"); ln -T "$CL/bin/cli" "$CL/bin/cli.pre-cli-lock"
  out=$(cl remove 2>&1); rc=$?
  [ $rc = 0 ] && [ ! -e "$CL/bin/cli.pre-cli-lock" ] && [ "$(hexof "$CL/bin/cli")" = "$listed" ] && [ "$(stat -c %h "$CL/bin/cli")" = 1 ] \
    && ok "remove after an install interrupted at the backup link: the extra link goes, the program stays" || bad "interrupted remove: rc=$rc out=$out"
  # second line: even a LISTED build that names $ORIGIN or ${ORIGIN}, or has the CLI's bw-data beside it, is refused
  for tok in '$ORIGIN' '${ORIGIN}'; do
    cp "$(readlink -f "$(command -v perl)")" "$CL/bin/cli"; printf 'RUNPATH=%s/lib' "$tok" >> "$CL/bin/cli"; sum_o=$(sha256sum < "$CL/bin/cli")
    out=$(VAULT_CLI_ELF_OK="$(hexof "$CL/bin/cli")" cl install 2>&1); rc=$?
    [ $rc = 1 ] && grep -q 'ORIGIN' <<<"$out" && [ "$(sha256sum < "$CL/bin/cli")" = "$sum_o" ] && ok "a listed ELF that names $tok is still refused, unchanged" || bad "origin $tok: rc=$rc out=$out"
  done
  cp "$(readlink -f "$(command -v perl)")" "$CL/bin/cli"; mkdir -p "$CL/bin/bw-data"
  out=$(VAULT_CLI_ELF_OK="$elf_hex" cl install 2>&1); rc=$?; rmdir "$CL/bin/bw-data"
  [ $rc = 1 ] && grep -q 'data dir sits beside' <<<"$out" && ok "a listed ELF with the CLI's bw-data beside it is still refused" || bad "bw-data: rc=$rc out=$out"
else
  bad "node is not on PATH: the symlink cases cannot run (never a silent skip)"
fi
# CHECK vault-cli-state: under the same lock; wiped/out/unreadable fail, in+locked ok, in+unlocked warn, busy warn
rm -f "$CL/bin/cli" "$CL/bin/cli.pre-cli-lock"; mkentry; cl install >/dev/null
cs() { VAULT_CLI_ENTRY="$CL/bin/cli" VAULT_CLI_DATA="$CL/data/data.json" CHECKS_DIR="$CL/checks" XDG_RUNTIME_DIR="$CL/run" "$@" bash "$R/check-cli-state.sh" >/dev/null 2>&1; cat "$CL/checks/vault-cli-state.line" 2>/dev/null; }
printf '{"stateVersion":67}' > "$CL/data/data.json"; l=$(cs env)
[[ "$l" == "CHECK vault-cli-state fail · "*"state was wiped"* ]] && ok "CHECK: stateVersion-only → fail (wiped)" || bad "CHECK stub: $l"
printf '{"stateVersion":67,"global_environment_x":{}}' > "$CL/data/data.json"; l=$(cs env)
[[ "$l" == "CHECK vault-cli-state fail · "*"no active account"* ]] && ok "CHECK: keys but no active account → fail (logged out), never ok" || bad "CHECK out: $l"
printf '{"stateVersion":67,"global_account_activeAccountId":"x"}' > "$CL/data/data.json"; l=$(cs env)
[[ "$l" == "CHECK vault-cli-state ok · "* ]] && ! grep -q '"x"\|· x' <<<"$l" && ok "CHECK: an active account + locked entry → ok (no value printed)" || bad "CHECK ok: $l"
( exec 9>>"$CL/run/vault-cli.lock"; flock 9; sleep 3 ) & hp=$!; sleep 0.3; l=$(cs env CHECK_LOCK_WAIT=1); wait $hp
[[ "$l" == "CHECK vault-cli-state warn · "*"held the host lock"* ]] && ok "CHECK: reads only under the lock (busy → warn, never a false fail)" || bad "CHECK busy: $l"
cl remove >/dev/null; l=$(cs env); [[ "$l" == "CHECK vault-cli-state warn · "*"not wrapped by cli-lock"* ]] && ok "CHECK: an unwrapped entry → warn" || bad "CHECK unwrapped: $l"
# Sen 2026-11-30 06:50: at 06:46 and 06:49 the line said "logged in, entry locked" while the cached session was valid,
# and JP and the lead read it as "vault locked". The line now names the VAULT's lock state from the cached session token
# and one non-printing status call (--nointeraction, stdin closed, the token in the environment only), and calls the
# cli-lock wrapper "wrapped", never "locked".
GOOD_SESSION="good-session-0123456789"
# a status-answering entry: unlocked only for the good session; logs its argv and whether a session came in the env
mkstatus() { rm -f "$CL/bin/cli"; cat > "$CL/bin/cli" <<EOF
#!/bin/sh
# Wrapper: pinned node
echo "args=\$* session=\${BW_SESSION:+set} stdin=\$(readlink /proc/\$\$/fd/0)" >> "$CL/status.log"
[ -n "\${FAKE_STATUS_RC:-}" ] && exit "\$FAKE_STATUS_RC"
if [ -n "\${FAKE_STATUS:-}" ]; then s="\$FAKE_STATUS"; elif [ "\${BW_SESSION:-}" = "$GOOD_SESSION" ]; then s=unlocked; else s=locked; fi
printf '{"serverUrl":"https://vault.example","userEmail":"person@example.org","userId":"u-1","status":"%s"}\n' "\$s"
# round 2 (Sen 07:10): valid JSON first, THEN a failure or a hang; neither may read as the printed status
[ -n "\${FAKE_AFTER_RC:-}" ] && exit "\$FAKE_AFTER_RC"
[ -n "\${FAKE_AFTER_HANG:-}" ] && sleep "\$FAKE_AFTER_HANG"
exit 0
EOF
  chmod +x "$CL/bin/cli"; }
mkdir -p "$CL/kr/bin"; printf '#!/bin/sh\necho "$*" >> "%s/kr.log"\n[ -n "${FAKE_KEYRING:-}" ] && printf "%%s" "$FAKE_KEYRING"\n[ -n "${FAKE_KEYRING:-}" ]\n' "$CL" > "$CL/kr/bin/secret-tool"; chmod +x "$CL/kr/bin/secret-tool"
csv() { HOME="$CL/home" PATH="$CL/kr/bin:$PATH" cs "$@"; }
printf '{"stateVersion":67,"global_account_activeAccountId":"x"}' > "$CL/data/data.json"
mkstatus; cl install >/dev/null; rm -f "$CL/run/bw-session-token"; : > "$CL/status.log"
l=$(csv env); [[ "$l" == "CHECK vault-cli-state ok · "*"vault locked (no cached session)"* ]] && ! grep -q 'entry locked' <<<"$l" \
  && ok "CHECK vault lock: no cached session → vault locked, said as such" || bad "CHECK no session: $l"
printf '%s' "$GOOD_SESSION" > "$CL/run/bw-session-token"; : > "$CL/status.log"; s0=$(date +%s)
l=$(echo "not-a-password" | csv env); s1=$(date +%s)
[[ "$l" == "CHECK vault-cli-state ok · "*"vault unlocked"* ]] && [[ "$l" == *"CLI entry wrapped by cli-lock"* ]] && ! grep -q 'entry locked' <<<"$l" \
  && ok "CHECK vault lock: a cached session the CLI accepts → vault unlocked" || bad "CHECK good session: $l"
[ "$(grep -c . "$CL/status.log")" = 1 ] && grep -qx 'args=--nointeraction status session=set stdin=/dev/null' "$CL/status.log" \
  && ! grep -q "$GOOD_SESSION" "$CL/status.log" && ok "CHECK vault lock: exactly one status call, --nointeraction, stdin /dev/null, the session in the env, never in argv" || bad "CHECK call shape: $(cat "$CL/status.log")"
! grep -q "$GOOD_SESSION\|person@example\|u-1\|vault.example" <<<"$l" && ! grep -q "$GOOD_SESSION\|person@example" "$CL/checks/vault-cli-state.line" \
  && ok "CHECK vault lock: the line carries no token, email, id or server" || bad "CHECK leak: $l"
[ $((s1 - s0)) -le 5 ] && ok "CHECK vault lock: the status call does not wait on the check's own host lock ($((s1 - s0)) s)" || bad "CHECK self-deadlock: took $((s1 - s0)) s"
printf 'stale-session-xyz-000000' > "$CL/run/bw-session-token"
l=$(csv env); [[ "$l" == *"vault locked (cached session rejected)"* ]] && ok "CHECK vault lock: a cached session the CLI rejects → vault locked" || bad "CHECK stale session: $l"
printf '%s' "$GOOD_SESSION" > "$CL/run/bw-session-token"
l=$(csv env FAKE_AFTER_RC=1); [[ "$l" == *"vault lock state unknown"* ]] && ! grep -q 'vault unlocked\|vault locked' <<<"$l" \
  && ok "CHECK vault lock: valid unlocked JSON then exit 1 → unknown (the CLI's exit is read, not the parser's)" || bad "CHECK json+rc1: $l"
s0=$(date +%s); l=$(csv env FAKE_AFTER_HANG=8 CHECK_STATUS_WAIT=1); s1=$(date +%s)
[[ "$l" == *"vault lock state unknown"* ]] && ! grep -q 'vault unlocked\|vault locked' <<<"$l" && [ $((s1 - s0)) -le 5 ] \
  && ok "CHECK vault lock: valid unlocked JSON then a hang past CHECK_STATUS_WAIT → unknown, in $((s1 - s0)) s" || bad "CHECK json+hang: took $((s1 - s0)) s: $l"
l=$(csv env FAKE_STATUS_RC=1); [[ "$l" == *"vault lock state unknown"* ]] && ! grep -q 'vault unlocked\|vault locked' <<<"$l" \
  && ok "CHECK vault lock: a failed status call → unknown, never locked or unlocked" || bad "CHECK failed call: $l"
for odd in Unlocked 'unlocked ' unlocking 'unlocked) · CHECK vault-cli-state ok'; do
  l=$(csv env FAKE_STATUS="$odd"); [[ "$l" == *"vault lock state unknown"* ]] && ! grep -qF "answered $odd" <<<"$l" \
    && ok "CHECK vault lock: a status word off the allowlist ('$odd') → unknown, and the word itself never reaches the line" || bad "CHECK odd status '$odd': $l"
done
l=$(csv env FAKE_STATUS=unauthenticated); [[ "$l" == *"vault lock state unknown"* || "$l" == *"not logged in"* ]] && ! grep -q 'vault unlocked' <<<"$l" \
  && ok "CHECK vault lock: unauthenticated is never read as unlocked" || bad "CHECK unauth: $l"
rm -f "$CL/run/bw-session-token"; : > "$CL/kr.log"
l=$(csv env FAKE_KEYRING="$GOOD_SESSION"); [[ "$l" == *"vault unlocked"* ]] && grep -q 'lookup service vault-gate account bw-session' "$CL/kr.log" \
  && ok "CHECK vault lock: the keyring's cached session counts, read like bw-wrapper.sh reads it" || bad "CHECK keyring: $l kr=$(cat "$CL/kr.log")"
cl remove >/dev/null; printf '%s' "$GOOD_SESSION" > "$CL/run/bw-session-token"
l=$(csv env); [[ "$l" == "CHECK vault-cli-state warn · "*"not wrapped by cli-lock"* ]] && [[ "$l" == *"vault unlocked"* ]] \
  && ok "CHECK vault lock: the unwrapped warn line names the vault's state too" || bad "CHECK unwrapped+vault: $l"
rm -f "$CL/run/bw-session-token" "$CL/kr/bin/secret-tool"; rmdir "$CL/kr/bin" "$CL/kr" 2>/dev/null
rm -f "$CL/bin/cli" "$CL/checks/vault-cli-state.line"; l=$(cs env); [ -z "$l" ] && ok "CHECK: no CLI on this host (a lane host) → no line" || bad "CHECK no CLI: $l"
# caller ledger (money c81d2860): one line per call in $XDG_RUNTIME_DIR/vault-calls.log; only allowlisted verb and
# object words, the item name as a sha prefix, the parent from /proc exe+comm (argv is never read); nothing from any argv
rm -f "$T/.config/vault-gate/config" "$T/run/vault-calls.log"; mkdir -p "$T/.npm-global/bin"
printf '#!/bin/sh\necho real-cli-ran\n' > "$T/.npm-global/bin/bw"; chmod +x "$T/.npm-global/bin/bw"
led() { PATH="$T/bin:$PATH" HOME="$T" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x "$@" >/dev/null 2>&1; cat "$T/run/vault-calls.log" 2>/dev/null; rm -f "$T/run/vault-calls.log"; }
sha=$(printf '%s' "fixture item name" | sha256sum | cut -c1-12)
# a real bash -c parent whose argv0 is forged with exec -a and whose command string carries a secret-looking token
l=$(led bash -c 'exec -a hunter2argv0 bash -c "bash \"$0\" get password \"fixture item name\"; X=hunter2zzzzzzzzzzzzzzzzzzzzzzzz; true"' "$WR")
[[ "$l" == *"verb=get obj=password item=$sha parent=bash"* ]] && ! grep -q "fixture item name\|hunter2\|zzzz" <<<"$l" \
  && ok "wrapper ledger: get password → verb, object, item sha, parent from /proc exe (forged argv0 ignored)" || bad "wrapper ledger get: $l"
l=$(led bash "$WR" unlock "hunter2-positional-secret")
[[ "$l" == *"verb=other obj=- item=-"* ]] && ! grep -q "hunter2" <<<"$l" && ok "wrapper ledger: unlock <secret> → verb other, no argument" || bad "wrapper ledger unlock: $l"
l=$(led bash "$WR" get "hunter2-as-object" "x")
[[ "$l" == *"verb=get obj=other item="* ]] && ! grep -q "hunter2" <<<"$l" && ok "wrapper ledger: unknown object word → other" || bad "wrapper ledger obj: $l"
l=$(led bash "$WR" get password)
[[ "$l" == *"verb=get obj=password item=-"* ]] && ok "wrapper ledger: get with no item → item -" || bad "wrapper ledger no item: $l"
# global options anywhere (the palace needle loader: `bw --nointeraction get password <id>`); a --session value is skipped whole
l=$(led bash "$WR" --nointeraction get password "fixture item name")
[[ "$l" == *"verb=get obj=password item=$sha "* ]] && ok "wrapper ledger: --nointeraction before the verb → still get password + item sha" || bad "wrapper ledger global opt: $l"
l=$(led bash "$WR" --session "hunter2-session-token" --raw get item "fixture item name" --nointeraction)
[[ "$l" == *"verb=get obj=item item=$sha "* ]] && ! grep -q "hunter2" <<<"$l" && ok "wrapper ledger: --session <v> skipped as a unit, --raw and a trailing option ignored" || bad "wrapper ledger session opt: $l"
l=$(led bash "$WR" --session=hunter2-inline-token status)
[[ "$l" == *"verb=status obj=- item=-"* ]] && ! grep -q "hunter2" <<<"$l" && ok "wrapper ledger: --session=<v> skipped, status still named" || bad "wrapper ledger session= opt: $l"
printf '#!/bin/sh\necho "real-cli-ran $#"\n' > "$T/.npm-global/bin/bw"; chmod +x "$T/.npm-global/bin/bw"
out=$(PATH="$T/bin:$PATH" HOME="$T" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x bash "$WR" --session "hunter2-session-token" --raw get item "fixture item name" --nointeraction 2>&1)
[ "$out" = "real-cli-ran 7" ] && ok "wrapper ledger: the CLI still execs with all 7 arguments after the option forms" || bad "wrapper ledger exec after opts: $out"
printf '#!/bin/sh\necho real-cli-ran\n' > "$T/.npm-global/bin/bw"; chmod +x "$T/.npm-global/bin/bw"
out=$(PATH="$T/bin:$PATH" HOME="$T" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x bash "$WR" get password 2>&1); [ "$out" = real-cli-ran ] && ok "wrapper ledger: the CLI still execs after a no-item get" || bad "wrapper ledger exec: $out"
# a sha256sum that fails: item becomes -, the CLI still runs
printf '#!/bin/sh\nexit 1\n' > "$T/bin/sha256sum"; chmod +x "$T/bin/sha256sum"
out=$(PATH="$T/bin:$PATH" HOME="$T" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x bash "$WR" get password "fixture item name" 2>&1); l=$(cat "$T/run/vault-calls.log" 2>/dev/null); rm -f "$T/run/vault-calls.log" "$T/bin/sha256sum"
[ "$out" = real-cli-ran ] && [[ "$l" == *"item=- "* ]] && ! grep -q "fixture" <<<"$l" && ok "wrapper ledger: a failing sha256sum → item -, CLI still runs" || bad "wrapper ledger sha fail: out=$out l=$l"
PATH="$T/bin:$PATH" HOME="$T" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x bash "$WR" status >/dev/null 2>&1
[ "$(stat -c %a "$T/run/vault-calls.log" 2>/dev/null)" = 600 ] && ok "wrapper ledger: 0600" || bad "wrapper ledger mode: $(stat -c %a "$T/run/vault-calls.log" 2>/dev/null)"
chmod 644 "$T/run/vault-calls.log"; PATH="$T/bin:$PATH" HOME="$T" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x bash "$WR" status >/dev/null 2>&1
[ "$(stat -c %a "$T/run/vault-calls.log" 2>/dev/null)" = 600 ] && ok "wrapper ledger: an existing 0644 file is forced back to 0600" || bad "wrapper ledger 0644: $(stat -c %a "$T/run/vault-calls.log" 2>/dev/null)"
rm -f "$T/run/vault-calls.log"; mkfifo "$T/run/vault-calls.log"
out=$(PATH="$T/bin:$PATH" HOME="$T" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x timeout 5 bash "$WR" status 2>&1); rc=$?
[ $rc -eq 0 ] && [ "$out" = real-cli-ran ] && ok "wrapper ledger: a planted FIFO is skipped, no hang, CLI runs" || bad "wrapper ledger fifo: rc=$rc out=$out"
rm -f "$T/run/vault-calls.log"; ln -s "$T/run/nowhere" "$T/run/vault-calls.log"
out=$(PATH="$T/bin:$PATH" HOME="$T" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x timeout 5 bash "$WR" status 2>&1); rc=$?
[ $rc -eq 0 ] && [ "$out" = real-cli-ran ] && [ ! -e "$T/run/nowhere" ] && ok "wrapper ledger: a dangling symlink is not followed, CLI runs" || bad "wrapper ledger dangling: rc=$rc target=$([ -e "$T/run/nowhere" ] && echo written)"
rm -f "$T/run/vault-calls.log"
out=$(PATH="$T/bin:$PATH" HOME="$T" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x VAULT_CALL_LEDGER=0 bash "$WR" status 2>&1)
[ ! -e "$T/run/vault-calls.log" ] && ok "wrapper ledger: VAULT_CALL_LEDGER=0 writes nothing" || bad "wrapper ledger off still wrote"

# vault-unlock-inline.sh (the no-tmux fallback): its own file, every case through a pty
bash "$R/tests/unlock-inline.sh" > "$T/unlock-inline.out" 2>&1 && ok "unlock-inline: $(grep -c '^ok:' "$T/unlock-inline.out") cases ALL PASS (tests/unlock-inline.sh)" \
  || { bad "unlock-inline: $(grep -c '^FAIL' "$T/unlock-inline.out") failing (tests/unlock-inline.sh)"; grep '^FAIL' "$T/unlock-inline.out" | head -5; }

# every step bounded, and a cut step fails closed (vault-gate #40): its own file, one stub held per row
bash "$R/tests/bounds.sh" > "$T/bounds.out" 2>&1 && ok "bounds: $(grep -c '^ok:' "$T/bounds.out") cases ALL PASS (tests/bounds.sh)" \
  || { bad "bounds: $(grep -c '^FAIL' "$T/bounds.out") failing (tests/bounds.sh)"; grep '^FAIL' "$T/bounds.out" | head -12; }

# the wrapper's caller guard (Flow 20f65e3e): its own file, fixture /proc and loginctl, a stub CLI
bash "$R/tests/caller-guard.sh" > "$T/caller-guard.out" 2>&1 && ok "caller guard: $(grep -c '^ok:' "$T/caller-guard.out") cases ALL PASS (tests/caller-guard.sh)" \
  || { bad "caller guard: $(grep -c '^FAIL' "$T/caller-guard.out") failing (tests/caller-guard.sh)"; grep '^FAIL' "$T/caller-guard.out" | head -5; }

# install.sh / uninstall.sh: its own file (temp HOME and checkout; executes neither the CLI nor the wrapper)
bash "$R/tests/install.sh" > "$T/install.out" 2>&1 && ok "install: $(grep -c '^ok:' "$T/install.out") cases ALL PASS (tests/install.sh)" \
  || { bad "install: tests/install.sh fails"; grep '^FAIL' "$T/install.out" | head -5; }

echo "$fails failure(s)"; [ "$fails" -eq 0 ]

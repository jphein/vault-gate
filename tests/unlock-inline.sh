#!/usr/bin/env bash
# Tests for vault-unlock-inline.sh, the no-tmux unlock fallback (ssh -t <host> bash vault-unlock-inline.sh). Moved here
# with the hardened script from claude-config tests/test-untracked-tools.sh (2026-12-11, Flow 6a8fdf6d): a throwaway
# HOME, a stub vault CLI, a pty from script(1); no vault and no keyring is touched.
#   tests/unlock-inline.sh
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"
t=$(mktemp -d "${TMPDIR:-/tmp}/vui.XXXXXX"); trap 'chmod -R u+w "$t" 2>/dev/null; rm -rf "$t"' EXIT
fails=0; ok(){ echo "ok:   $1"; }; bad(){ echo "FAIL: $1"; fails=$((fails+1)); }
SECRET="s3cr3t$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
H="$t/home"; mkdir -p "$H"
# --- vault-unlock-inline.sh: through a pty; writes the token mode 600 on success, nothing on failure
mkdir -p "$H/.npm-global/bin" "$t/run"; chmod 700 "$t/run"
printf '#!/usr/bin/env bash\n[ "$BW_FAIL" = 1 ] && { echo "Invalid master password." >&2; exit 1; }\nprintf "%%s" "%s"\n' "$SECRET" > "$H/.npm-global/bin/bw"
chmod +x "$H/.npm-global/bin/bw"
script -qec "env HOME='$H' XDG_RUNTIME_DIR='$t/run' BW_FAIL=0 bash '$R/vault-unlock-inline.sh'" /dev/null > "$t/vu.out" 2>&1; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$t/run/bw-session-token" 2>/dev/null)" = "$SECRET" ] && [ "$(stat -c %a "$t/run/bw-session-token")" = 600 ] \
  && ok "vault-unlock-inline: success writes the token, mode 600" || bad "unlock success rc=$rc"
! grep -qF "$SECRET" "$t/vu.out" && ok "vault-unlock-inline: the token is never echoed to the terminal" || bad "token echoed"
rm -f "$t/run/bw-session-token"
script -qec "env HOME='$H' XDG_RUNTIME_DIR='$t/run' BW_FAIL=1 bash '$R/vault-unlock-inline.sh'" /dev/null > "$t/vu.out" 2>&1; rc=$?
[ "$rc" = 1 ] && [ ! -e "$t/run/bw-session-token" ] && ok "vault-unlock-inline: a failed unlock exits 1 and writes nothing" || bad "unlock failure rc=$rc"
vu(){ script -qec "env HOME='$H' XDG_RUNTIME_DIR='$1' BW_FAIL=0 bash '$R/vault-unlock-inline.sh'" /dev/null > "$t/vu.out" 2>&1; echo $?; }
printf 'old' > "$t/run/bw-session-token"; chmod 644 "$t/run/bw-session-token"
rc=$(vu "$t/run"); [ "$rc" = 0 ] && [ "$(stat -c %a "$t/run/bw-session-token")" = 600 ] && [ "$(cat "$t/run/bw-session-token")" = "$SECRET" ] \
  && ok "vault-unlock-inline: an existing 0644 token file is replaced by a 0600 one" || bad "permissive existing file rc=$rc"
rm -f "$t/run/bw-session-token"; printf 'decoy' > "$t/decoy"; ln -s "$t/decoy" "$t/run/bw-session-token"
rc=$(vu "$t/run"); [ "$rc" = 0 ] && [ "$(cat "$t/decoy")" = "decoy" ] && [ ! -L "$t/run/bw-session-token" ] \
  && ok "vault-unlock-inline: a symlink at the destination is replaced, never followed" || bad "symlink followed rc=$rc"
mkdir -p "$t/run-open"; chmod 755 "$t/run-open"
rc=$(vu "$t/run-open"); [ "$rc" = 1 ] && [ ! -e "$t/run-open/bw-session-token" ] && grep -q "NOT cached" "$t/vu.out" \
  && ok "vault-unlock-inline: a non-private runtime dir refuses (exit 1, nothing written)" || bad "open dir rc=$rc"
rc=$(vu "$t/nonexistent"); [ "$rc" = 1 ] && grep -q "NOT cached" "$t/vu.out" && ok "vault-unlock-inline: a missing runtime dir exits 1, not success" || bad "missing dir rc=$rc"
# failures with an earlier token cached (PR-A #1, #3): exit 1, the earlier token unchanged, no temp file, no echo
vuf(){ script -qec "env HOME='$H' XDG_RUNTIME_DIR='$t/run' BW_FAIL=${2:-0} PATH='$1:$PATH' bash '$R/vault-unlock-inline.sh'" /dev/null > "$t/vu.out" 2>&1; echo $?; }
for f in chmod mv; do mkdir -p "$t/fail-$f"; printf '#!/bin/sh\nexit 1\n' > "$t/fail-$f/$f"; chmod +x "$t/fail-$f/$f"; done
mkdir -p "$t/nofail"
for c in "bw:$t/nofail:1" "chmod:$t/fail-chmod:0" "mv:$t/fail-mv:0"; do
  IFS=: read -r what dir bwf <<<"$c"
  rm -f "$t/run/bw-session-token" "$t/run"/.bw-session-token.*; printf 'earlier' > "$t/run/bw-session-token"; chmod 600 "$t/run/bw-session-token"
  rc=$(vuf "$dir" "$bwf")
  [ "$rc" = 1 ] && [ "$(cat "$t/run/bw-session-token")" = earlier ] && [ -z "$(ls -A "$t/run" | grep -v '^bw-session-token$')" ] \
    && ! grep -qF "$SECRET" "$t/vu.out" || bad "a failing $what: rc=$rc cache=$(cat "$t/run/bw-session-token") left=$(ls -A "$t/run" | tr '\n' ' ')"
done; ok "vault-unlock-inline: a failing bw, chmod or mv exits 1, keeps the earlier token, leaves no temp file, echoes nothing"
# a name collision (r3 #2; vault-gate 23 r1 #1, #2): whatever already holds the temp name (a regular file, a FIFO with
# a reader waiting, a symlink to a device or to a dir, a dangling symlink, a dir) is not this run's. Exit 1, the object
# unchanged, the earlier token kept, nothing new left in the runtime dir, no token sent to a FIFO reader. Bounded: each
# run is under timeout, and so is the FIFO reader.
X="$t/run/.bw-session-token.fixed"; mkdir -p "$t/elsewhere"; rm -rf "$t/run"/.bw-session-token.*
printf 'earlier' > "$t/run/bw-session-token"; chmod 600 "$t/run/bw-session-token"
# the cache as text, bounded: a FIFO renamed over it (the r1 #1 failure) must fail the case, never hang the suite
cache() { local f="$t/run/bw-session-token"; if [ -L "$f" ] || [ ! -f "$f" ]; then echo "not-a-file"; else timeout 5 cat "$f"; fi; }
plant() { rm -rf "$X"; case "$1" in
  regular) printf 'not-ours' > "$X" ;; fifo) mkfifo "$X" ;; devlink) ln -s /dev/null "$X" ;;
  dirlink) ln -s "$t/elsewhere" "$X" ;; dangling) ln -s "$t/nowhere" "$X" ;; dir) mkdir "$X" ;; esac; }
desc() { if [ -L "$X" ]; then echo "link:$(readlink "$X")"; elif [ -p "$X" ]; then echo fifo; elif [ -d "$X" ]; then echo "dir:$(ls -A "$X" | wc -l)"; else echo "file:$(cat "$X")"; fi; }
for k in regular fifo devlink dirlink dangling dir; do
  plant "$k"; before=$(desc); : > "$t/fifo.got"; rpid=""
  if [ "$k" = fifo ]; then timeout 10 cat "$X" > "$t/fifo.got" 2>/dev/null & rpid=$!; fi
  timeout 30 script -qec "env HOME='$H' XDG_RUNTIME_DIR='$t/run' BW_FAIL=0 VUI_TMP_SUFFIX=fixed bash '$R/vault-unlock-inline.sh'" /dev/null > "$t/vu.out" 2>&1; rc=$?
  if [ -n "$rpid" ]; then kill "$rpid" 2>/dev/null; wait "$rpid" 2>/dev/null; fi
  extra=$(ls -A "$t/run" | grep -v -e '^bw-session-token$' -e '^\.bw-session-token\.fixed$' | tr '\n' ' ')
  [ "$rc" = 1 ] && [ "$(desc)" = "$before" ] && [ "$(cache)" = earlier ] && [ -z "$extra" ] \
    && [ ! -s "$t/fifo.got" ] && [ -z "$(ls -A "$t/elsewhere")" ] && ! grep -qF "$SECRET" "$t/vu.out" \
    && ok "vault-unlock-inline: a colliding temp name held by a $k: exit 1, the $k as it was, earlier token kept, nothing sent" \
    || bad "collision ($k): rc=$rc before=$before after=$(desc) extra=$extra fifo-got=$(wc -c < "$t/fifo.got") cache=$( [ "$(cache)" = earlier ] && echo earlier || echo changed)"
done
rm -rf "$X"
# cleanup touches only what this run made: owned=0 removes nothing; owned=1 removes its file and its emptied dir
sed -n '/^cleanup() {/,/^}/p' "$R/vault-unlock-inline.sh" > "$t/cleanup.sh"
mkdir "$X"; printf 'not-ours' > "$X/token"
( . "$t/cleanup.sh"; tmpd="$X" tmp="$X/token" owned=0 committed=0; cleanup )
[ -s "$t/cleanup.sh" ] && [ "$(cat "$X/token" 2>/dev/null)" = not-ours ] && ok "vault-unlock-inline: cleanup never removes a name this run did not create (owned=0)" || bad "cleanup removed what it did not own"
( . "$t/cleanup.sh"; tmpd="$X" tmp="$X/token" owned=1 committed=0; cleanup )
[ ! -e "$X" ] && ok "vault-unlock-inline: cleanup removes this run's temp file and its dir (owned=1, not committed)" || bad "cleanup left the owned temp"
rm -rf "$X"
# an interruption mid-write (r2 #2): chmod blocks after the token is in the temp file; TERM reaches bash and chmod,
# as a process-group signal would. Exit 1, no temp file left, the earlier token unchanged.
mkdir -p "$t/block"; printf '#!/bin/sh
echo $$ > "%s/chmod.pid"; echo $PPID > "%s/bash.pid"; sleep 30
' "$t" "$t" > "$t/block/chmod"; chmod +x "$t/block/chmod"
rm -f "$t/chmod.pid" "$t/bash.pid"
( vuf "$t/block" 0 > "$t/int.rc" ) &
for _ in $(seq 100); do [ -s "$t/bash.pid" ] && [ -s "$t/chmod.pid" ] && break; sleep 0.1; done
left_mid=$(ls -A "$t/run" | grep -c '^\.bw-session-token\.')
kill -TERM "$(cat "$t/chmod.pid")" "$(cat "$t/bash.pid")" 2>/dev/null; wait
cat "$t/vu.out" >> "$t/vu.int"; echo "=== end of run" >> "$t/vu.int"   # each interruption run, for the no-echo check below
[ "$left_mid" = 1 ] && [ "$(cat "$t/int.rc")" = 1 ] && [ "$(cat "$t/run/bw-session-token")" = earlier ] && [ -z "$(ls -A "$t/run" | grep -v '^bw-session-token$')" ] \
  && ! grep -qF "$SECRET" "$t/vu.out" && grep -q Interrupted "$t/vu.out" \
  && ok "vault-unlock-inline: TERM mid-write exits 1, removes the temp file, keeps the earlier token (r2 #2)" || bad "interrupt: mid=$left_mid rc=$(cat "$t/int.rc") left=$(ls -A "$t/run" | tr '\n' ' ')"
mkdir -p "$t/open777/run"; chmod 777 "$t/open777"; chmod 700 "$t/open777/run"
rc=$(vu "$t/open777/run"); [ "$rc" = 1 ] && [ ! -e "$t/open777/run/bw-session-token" ] && ok "vault-unlock-inline: a private dir under a world-writable, non-sticky parent refuses (PR-A #2)" || bad "unsafe ancestry rc=$rc"
mkdir -p "$t/sticky/run"; chmod 1777 "$t/sticky"; chmod 700 "$t/sticky/run"
rc=$(vu "$t/sticky/run"); [ "$rc" = 0 ] && ok "vault-unlock-inline: a sticky world-writable parent (like /tmp) is accepted" || bad "sticky parent rc=$rc"
ln -s "$t/run" "$t/run-link"; rc=$(vu "$t/run-link"); [ "$rc" = 0 ] && [ ! -L "$t/run/bw-session-token" ] && ok "vault-unlock-inline: a symlinked runtime dir is resolved and checked as the real dir" || bad "symlinked dir rc=$rc"
# TERM around the commit (r4 #2/#3): an mv wrapper announces itself, pauses, then runs the real mv
REALMV=$(command -v mv); mkdir -p "$t/slowmv"
printf '#!/bin/sh\necho $PPID > "%s/bash.pid"; echo $$ > "%s/mv.pid"; sleep 1\nexec "%s" "$@"\n' "$t" "$t" "$REALMV" > "$t/slowmv/mv"; chmod +x "$t/slowmv/mv"
commit_case(){   # $1 = which pids get TERM during the pause
  rm -f "$t/run"/.bw-session-token.* "$t/bash.pid" "$t/mv.pid"; printf 'earlier' > "$t/run/bw-session-token"; chmod 600 "$t/run/bw-session-token"
  ( vuf "$t/slowmv" 0 > "$t/int.rc" ) &
  for _ in $(seq 100); do [ -s "$t/bash.pid" ] && [ -s "$t/mv.pid" ] && break; sleep 0.05; done
  case "$1" in parent) kill -TERM "$(cat "$t/bash.pid")" ;; group) kill -TERM "$(cat "$t/mv.pid")" "$(cat "$t/bash.pid")" ;; esac 2>/dev/null
  wait
  cat "$t/vu.out" >> "$t/vu.int"; echo "=== end of run" >> "$t/vu.int"
}
commit_case parent
[ "$(cat "$t/int.rc")" = 0 ] && [ "$(cat "$t/run/bw-session-token")" = "$SECRET" ] && grep -q "IS cached" "$t/vu.out" && [ -z "$(ls -A "$t/run" | grep -v '^bw-session-token$')" ] \
  && ok "vault-unlock-inline: TERM to the shell alone while mv runs: the rename happens and is reported as cached (exit 0)" || bad "parent TERM during mv: rc=$(cat "$t/int.rc") cache=$( [ "$(cat "$t/run/bw-session-token")" = "$SECRET" ] && echo new || echo old)"
commit_case group
[ "$(cat "$t/int.rc")" = 1 ] && [ "$(cat "$t/run/bw-session-token")" = earlier ] && grep -q "NOT cached" "$t/vu.out" && [ -z "$(ls -A "$t/run" | grep -v '^bw-session-token$')" ] \
  && ok "vault-unlock-inline: TERM to the group before the rename: exit 1, earlier token kept, temp removed" || bad "group TERM during mv: rc=$(cat "$t/int.rc") left=$(ls -A "$t/run" | tr '\n' ' ')"
# TERM after the commit (r5 #1): a hostname stub that pauses on its 2nd call (the success message)
mkdir -p "$t/slowhost"; printf '#!/bin/sh\nn=$(cat "%s/hn.count" 2>/dev/null || echo 0); n=$((n+1)); echo $n > "%s/hn.count"\n[ $n -ge 2 ] && { echo $PPID > "%s/bash.pid"; sleep 1; }\necho testhost\n' "$t" "$t" "$t" > "$t/slowhost/hostname"; chmod +x "$t/slowhost/hostname"
rm -f "$t/hn.count" "$t/bash.pid"; printf 'earlier' > "$t/run/bw-session-token"
( vuf "$t/slowhost" 0 > "$t/int.rc" ) &
for _ in $(seq 100); do [ -s "$t/bash.pid" ] && break; sleep 0.05; done
cached_mid=$( [ "$(cat "$t/run/bw-session-token")" = "$SECRET" ] && echo new || echo old )
kill -TERM "$(cat "$t/bash.pid")" 2>/dev/null; wait
cat "$t/vu.out" >> "$t/vu.int"; echo "=== end of run" >> "$t/vu.int"
[ "$cached_mid" = new ] && [ "$(cat "$t/int.rc")" = 0 ] && grep -q "IS cached" "$t/vu.out" && ! grep -q "NOT cached" "$t/vu.out" \
  && [ -z "$(ls -A "$t/run" | grep -v '^bw-session-token$')" ] \
  && ok "vault-unlock-inline: TERM after the rename reports cached, exits 0 and leaves no temp dir (r5 #1; #23 r2 item 5)" \
  || bad "post-commit TERM: mid=$cached_mid rc=$(cat "$t/int.rc") left=$(ls -A "$t/run" | tr '\n' ' ')"
# the no-echo check reads EVERY interruption run (#23 r2 item 5): four runs kept, each outcome visible in them
runs=$(grep -c '^=== end of run$' "$t/vu.int" 2>/dev/null)
[ "$runs" = 4 ] && grep -q Interrupted "$t/vu.int" && grep -q "IS cached" "$t/vu.int" && grep -q "NOT cached" "$t/vu.int" \
  && ok "vault-unlock-inline: all 4 interruption runs' output kept for the no-echo check" || bad "interruption outputs kept: runs=$runs (want 4)"
! grep -qF "$SECRET" "$t/vu.int" && ok "vault-unlock-inline: no interruption path echoes the token" || bad "token echoed on interruption"
echo "---"; [ "$fails" = 0 ] && echo "ALL PASS" || echo "$fails FAIL"; exit "$fails"

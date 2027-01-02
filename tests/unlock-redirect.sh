#!/usr/bin/env bash
# Tests for bw-wrapper.sh's refusal of an unlock whose stdout is a regular file (Flow 8e17a741): a throwaway HOME and a
# stub vault CLI that only prints real-cli-ran; no vault and no keyring is touched. run.sh runs this file.
#   tests/unlock-redirect.sh
set -uo pipefail
R="${UNLOCK_REDIRECT_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
T=$(mktemp -d "${TMPDIR:-/tmp}/vur.XXXXXX"); trap 'rm -rf "$T"' EXIT
fails=0; ok(){ echo "ok:   $1"; }; bad(){ echo "FAIL: $1"; fails=$((fails+1)); }
mkdir -p "$T/bin" "$T/.npm-global/bin"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/secret-tool"; chmod +x "$T/bin/secret-tool"   # no keyring is ever reached
printf '#!/bin/sh\necho real-cli-ran\n' > "$T/.npm-global/bin/bw"; chmod +x "$T/.npm-global/bin/bw"
# An unlock whose stdout is a regular file swallows the password prompt (Flow 8e17a741): the wrapper refuses it
# (exit 2, the rule and the tee form on stderr) and never runs the CLI. Pipes, /dev/null and stderr-only pass.
# Since the caller guard (#46) a call with no terminal from a session that is not local is refused first, and a run of
# this file under ssh or a service manager is such a caller: the cases run a copy that reads a LOCAL login session
# (fixture /proc and loginctl), as run.sh's wrapper cases do. The guard's own cases are tests/caller-guard.sh.
mkdir -p "$T/wproc" "$T/rproc" "$T/run"; chmod 700 "$T/run"
printf 7 > "$T/wproc/sessionid"; printf '0::/user.slice/session-7.scope\n' > "$T/wproc/cgroup"
printf 8 > "$T/rproc/sessionid"; printf '0::/user.slice/session-8.scope\n' > "$T/rproc/cgroup"
printf '#!/bin/sh\nprintf "Remote=no\\nRemoteHost=\\nClass=user\\nState=active\\n"\n' > "$T/wloginctl"
printf '#!/bin/sh\nprintf "Remote=yes\\nRemoteHost=elsewhere\\nClass=user\\nState=active\\n"\n' > "$T/rloginctl"
printf '#!/bin/sh\nexit 1\n' > "$T/wsystemctl"; chmod +x "$T/wloginctl" "$T/rloginctl" "$T/wsystemctl"
fixture() {   # fixture PROC LOGINCTL OUT: a copy of the wrapper that reads that session; exactly three lines differ
  sed -e 's|^__vg_proc="/proc/\$\$"$|__vg_proc="'"$1"'"|' -e 's|^__vg_loginctl=/usr/bin/loginctl$|__vg_loginctl='"$2"'|' \
    -e 's|^__vg_systemctl=/usr/bin/systemctl$|__vg_systemctl='"$T"'/wsystemctl|' "$R/bw-wrapper.sh" > "$3"
  [ "$(diff "$R/bw-wrapper.sh" "$3" | grep -c '^[<>]')" = 6 ] || { echo "FAIL: fixture copy $3: not exactly three lines differ"; exit 1; }
}
WR="$T/local-bw-wrapper.sh"; fixture "$T/wproc" "$T/wloginctl" "$WR"
RR="$T/remote-bw-wrapper.sh"; fixture "$T/rproc" "$T/rloginctl" "$RR"
W() { PATH="$T/bin:$PATH" HOME="$T" BW_SESSION=x VAULT_CALL_LEDGER=0 bash "$WR" "$@"; }
for how in '>' '>>' '&>'; do
  rm -f "$T/unl.out"
  case "$how" in '>') W unlock --raw > "$T/unl.out" 2>"$T/unl.err"; rc=$? ;; '>>') W unlock --raw >> "$T/unl.out" 2>"$T/unl.err"; rc=$? ;;
                 '&>') W unlock --raw &> "$T/unl.out"; rc=$?; cp "$T/unl.out" "$T/unl.err" ;; esac
  [ $rc -eq 2 ] && ! grep -q real-cli-ran "$T/unl.out" && grep -q "stdout is a file" "$T/unl.err" && grep -q "tee" "$T/unl.err" \
    && ok "wrapper: unlock with stdout $how a file is refused (exit 2, rule + tee form), the CLI never ran" \
    || bad "wrapper unlock $how file: rc=$rc out=$(cat "$T/unl.out") err=$(cat "$T/unl.err")"
done
W --nointeraction unlock > "$T/unl.out" 2>"$T/unl.err"; rc=$?
[ $rc -eq 2 ] && ! grep -q real-cli-ran "$T/unl.out" && ok "wrapper: a global option before unlock is still unlock (refused to a file)" || bad "wrapper global opt: rc=$rc"
out=$(W unlock --raw 2>/dev/null | tee "$T/unl.tee"); rc=$?
[ $rc -eq 0 ] && [ "$out" = real-cli-ran ] && [ "$(cat "$T/unl.tee")" = real-cli-ran ] && ok "wrapper: unlock through | tee runs the CLI" || bad "wrapper tee: rc=$rc out=$out"
out=$(W unlock --raw 2>"$T/unl.err2"); rc=$?
[ $rc -eq 0 ] && [ "$out" = real-cli-ran ] && ok "wrapper: unlock with only stderr to a file runs the CLI" || bad "wrapper 2>: rc=$rc out=$out"
W unlock --raw > /dev/null 2>"$T/unl.err"; rc=$?
[ $rc -eq 0 ] && [ ! -s "$T/unl.err" ] && ok "wrapper: unlock > /dev/null runs the CLI" || bad "wrapper devnull: rc=$rc err=$(cat "$T/unl.err")"
W status > "$T/st.out" 2>/dev/null; rc=$?
[ $rc -eq 0 ] && [ "$(cat "$T/st.out")" = real-cli-ran ] && ok "wrapper: another subcommand with stdout to a file runs the CLI" || bad "wrapper status > file: rc=$rc"
W get password "unlock" > "$T/st.out" 2>/dev/null; rc=$?
[ $rc -eq 0 ] && [ "$(cat "$T/st.out")" = real-cli-ran ] && ok "wrapper: the word unlock as an argument, not the subcommand, runs the CLI" || bad "wrapper unlock-as-arg: rc=$rc"
# The lead's vault helpers, by their command shapes (no unlock; every CLI stage writes into a pipe or a $( )). The
# stub CLI here drains its input before it answers (a stub that ignored it would kill the stage writing into it with
# SIGPIPE, 141, now and then), and the first stage reads /dev/null; cat stands in for jq. Each stage exits 0.
mkdir -p "$T/hh/.npm-global/bin"; printf '#!/bin/sh\ncat >/dev/null\necho real-cli-ran\n' > "$T/hh/.npm-global/bin/bw"
chmod +x "$T/hh/.npm-global/bin/bw"
H() { PATH="$T/bin:$PATH" HOME="$T/hh" BW_SESSION=x VAULT_CALL_LEDGER=0 bash "$WR" "$@"; }
n=$(H list items --search "x" </dev/null 2>"$T/h.err" | cat); rc=$?
[ $rc -eq 0 ] && [ "$n" = real-cli-ran ] && [ ! -s "$T/h.err" ] && ok "helper key-create: list items captured in \$( ) through a pipe runs the CLI" || bad "key-create list: rc=$rc n=$n"
rm -f "$T/h.out"; H get template item </dev/null 2>>"$T/h.err" | cat | H encode 2>>"$T/h.err" | H create item 2>>"$T/h.err" | cat > "$T/h.out"; ps=("${PIPESTATUS[@]}")
[ "${ps[*]}" = "0 0 0 0 0" ] && [ "$(cat "$T/h.out")" = real-cli-ran ] && [ ! -s "$T/h.err" ] \
  && ok "helper note-from-file: template | encode | create item, the pipeline's stdout to a file, runs every stage" || bad "note-from-file: status=${ps[*]} out=$(cat "$T/h.out")"
rm -f "$T/h.out"; H create item </dev/null > "$T/h.out" 2>>"$T/h.err"; rc=$?
[ $rc -eq 0 ] && [ "$(cat "$T/h.out")" = real-cli-ran ] && [ ! -s "$T/h.err" ] && ok "helper key-create: create item with its own stdout to a file runs the CLI (not unlock)" || bad "create > file: rc=$rc"
rm -f "$T/h.out"; H get item "id" </dev/null 2>>"$T/h.err" | cat | H encode 2>>"$T/h.err" | H edit item "id" > "$T/h.out" 2>>"$T/h.err"; ps=("${PIPESTATUS[@]}")
[ "${ps[*]}" = "0 0 0 0" ] && [ "$(cat "$T/h.out")" = real-cli-ran ] && [ ! -s "$T/h.err" ] \
  && ok "helper note-prepend: get item | encode | edit item, edit's stdout to a file, runs every stage" || bad "note-prepend: status=${ps[*]} out=$(cat "$T/h.out")"
# The merge with #46: both checks hold, the caller guard first. A remote caller with no terminal is refused by the guard
# (exit 77, a line in vault-refused.log) before the unlock check; with CALLER_GUARD=log the guard only writes its line
# ("would-refuse") and the unlock-to-a-file refusal still holds (exit 2).
RW() { PATH="$T/bin:$PATH" HOME="$T" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x VAULT_CALL_LEDGER=0 bash "$RR" "$@" </dev/null; }
rm -f "$T/unl.out" "$T/run/vault-refused.log"; RW unlock --raw > "$T/unl.out" 2>"$T/unl.err"; rc=$?
[ $rc -eq 77 ] && ! grep -q real-cli-ran "$T/unl.out" && grep -q 'refused (remote-session)' "$T/unl.err" && ! grep -q "stdout is a file" "$T/unl.err" \
  && grep -q ' refused reason=remote-session ' "$T/run/vault-refused.log" \
  && ok "merge: a remote caller's unlock to a file is refused by the caller guard first (exit 77, logged)" \
  || bad "merge guard first: rc=$rc err=$(cat "$T/unl.err") log=$(cat "$T/run/vault-refused.log" 2>/dev/null)"
mkdir -p "$T/.config/vault-gate"; printf 'CALLER_GUARD=log\n' > "$T/.config/vault-gate/config"; chmod 600 "$T/.config/vault-gate/config"
rm -f "$T/unl.out" "$T/run/vault-refused.log"; RW unlock --raw > "$T/unl.out" 2>"$T/unl.err"; rc=$?
[ $rc -eq 2 ] && ! grep -q real-cli-ran "$T/unl.out" && grep -q "stdout is a file" "$T/unl.err" \
  && grep -q ' would-refuse reason=remote-session ' "$T/run/vault-refused.log" \
  && ok "merge: with CALLER_GUARD=log the guard logs (would-refuse) and the unlock-to-a-file refusal still holds (exit 2)" \
  || bad "merge log mode: rc=$rc err=$(cat "$T/unl.err") log=$(cat "$T/run/vault-refused.log" 2>/dev/null)"
rm -f "$T/.config/vault-gate/config"
echo "---"; [ "$fails" = 0 ] && echo "ALL PASS" || echo "$fails FAIL"; exit "$fails"

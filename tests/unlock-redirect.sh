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
W() { PATH="$T/bin:$PATH" HOME="$T" BW_SESSION=x VAULT_CALL_LEDGER=0 bash "$R/bw-wrapper.sh" "$@"; }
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
echo "---"; [ "$fails" = 0 ] && echo "ALL PASS" || echo "$fails FAIL"; exit "$fails"

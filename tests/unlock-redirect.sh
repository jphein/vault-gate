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
# The lead's vault helpers, by their command shapes (no unlock; every CLI stage writes into a pipe or a $( )). The
# stub CLI here drains its input before it answers (a stub that ignored it would kill the stage writing into it with
# SIGPIPE, 141, now and then), and the first stage reads /dev/null; cat stands in for jq. Each stage exits 0.
mkdir -p "$T/hh/.npm-global/bin"; printf '#!/bin/sh\ncat >/dev/null\necho real-cli-ran\n' > "$T/hh/.npm-global/bin/bw"
chmod +x "$T/hh/.npm-global/bin/bw"
H() { PATH="$T/bin:$PATH" HOME="$T/hh" BW_SESSION=x VAULT_CALL_LEDGER=0 bash "$R/bw-wrapper.sh" "$@"; }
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
echo "---"; [ "$fails" = 0 ] && echo "ALL PASS" || echo "$fails FAIL"; exit "$fails"

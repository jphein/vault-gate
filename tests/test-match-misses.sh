#!/usr/bin/env bash
# Shapes the matcher used to miss (vault-gate #22, #7). install.sh leaves a foreign bw in the user bin directory in place
# (it never clobbers a non-symlink), so the bw-wrapper PATH shim is not guaranteed to be there; the gate's
# vault-gate-match.py is then the only thing that sees a bw call. Each case below is one command text and the
# verdict it must get: trip = the gate must fire, pass = it must not. Cases run through the CLI (argv), as the hook does.
#   tests/test-match-misses.sh
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"; fails=0; n=0
check() { # want (trip|pass), command text (<NL> = newline)
  local want=$1 cmd=${2//<NL>/$'\n'} out rc
  out=$(timeout 10 python3 -I "$R/vault-gate-match.py" "$cmd" 2>&1); rc=$?   # a hang is a failure, not a hung suite
  n=$((n+1))
  if { [ "$want" = trip ] && [ "$rc" = 0 ] && [ "$out" = TRIP ]; } || { [ "$want" = pass ] && [ "$rc" = 1 ] && [ "$out" = PASS ]; }; then
    echo "ok:   $want $cmd"
  else
    echo "FAIL: want $want, got rc=$rc '$out': $cmd"; fails=$((fails+1))
  fi
}
while IFS='|' read -r want cmd; do
  [ -n "$want" ] && [ "${want#\#}" = "$want" ] && check "$want" "$cmd"
done <<'CASES'
# a shell's long options before -c ("--norc" contains a c: it is not the -c flag)
trip|bash --norc -c 'bw status'
trip|bash --noprofile --norc -c 'bw status'
trip|bash --norc --noprofile -c "bw get password x"
trip|bash --rcfile /dev/null -c 'bw status'
trip|bash --init-file /dev/null -c 'bw status'
trip|bash -o pipefail -c 'bw status'
trip|bash -eu -c 'bw status'
trip|bash -O extglob -c 'bw status'
trip|env -i bash --norc -c 'bw status'
trip|sudo -u x bash --norc -c 'bw status'
pass|bash --norc -c 'echo hi'
pass|bash --norc script.sh bw
pass|bash --norc -c 'echo bw'
# xargs
trip|echo x | xargs bw get item
trip|echo x | xargs -I{} bw get item {}
trip|echo x | xargs -I {} bw get item {}
trip|echo x | xargs -n1 -P4 bw get item
trip|echo x | xargs -0 -r bw get item
trip|echo x | xargs --max-args=1 bw get item
trip|echo x | xargs sh -c 'bw get item "$1"' _
trip|echo x | xargs -I{} bash --norc -c 'bw get {}'
trip|echo x | xargs -n1 -- bw get item
pass|echo bw | xargs echo
pass|echo x | xargs -I{} echo bw {}
# a recursive clear: env -i / env - clear the environment, and wrappers nest
trip|env -i bw status
trip|env - bw status
trip|env -i env -i bw status
trip|env -i PATH=/usr/bin bw status
trip|env -i sudo env -i bw status
trip|env -i xargs -n1 env -i bw get item
trip|bash -c 'bash -c "bw status"'
trip|bash -c 'env -i bash --norc -c "bw status"'
trip|find . -maxdepth 1 -exec bw get item {} \;
trip|find ~ -name x -exec env -i bw get {} +
pass|env -i echo bw
pass|env -i env -i true
pass|find . -name bw -exec ls {} \;
# a function body (defining a function does not run it, but the body is the gate's only look at it)
trip|f() { bw status; }; f
trip|f() { bw status; }
trip|f () { bw status; }
trip|function f { bw status; }
trip|function f() { bw status; }
trip|function f { bw status; }; f
trip|f() {<NL>  bw status<NL>}<NL>f
trip|f() ( bw status )
trip|f() { echo hi; bw status; }
pass|f() { echo bw; }
pass|function bw_status { echo hi; }
pass|function f { echo "bw status"; }
pass|for bw in a b; do echo $bw; done
# an alias
trip|alias b=bw; b status
trip|alias b='bw'; b status
trip|alias b="bw"<NL>b status
trip|alias b='bw get'<NL>b item x
trip|alias b='sudo bw'; b status
trip|alias vault=$HOME/.npm-global/bin/bw; vault status
trip|alias -- b=bw; b status
trip|alias a=b b=bw; a status; b status
pass|alias b=bw
pass|alias b='bw status'
pass|alias b=ls; b status
pass|alias ll='ls -l'; ll
pass|unalias bw
pass|alias | grep bw
# an alias never hides bw: it only adds a trip (review of this change)
trip|alias bw=echo<NL>command bw status
trip|alias bw=echo<NL>env bw status
trip|alias bw=echo<NL>find . -exec bw status \;
trip|alias bw=echo; bw status
trip|f() { alias bw=echo; }; bw status
trip|shopt -s expand_aliases<NL>alias b='echo `bw status`'<NL>b
trip|alias b='echo $(bw status)'; b
trip|if function f { bw status; }; then f; fi
trip|while function f { bw status; }; do f; done
trip|if b status; then :; fi; alias b=bw; if b status; then :; fi
pass|alias b=ls; if b status; then :; fi
trip|alias b=bw; unalias b; b status
# alias state only grows: a definition or unalias that may never run forgets nothing
trip|shopt -s expand_aliases<NL>alias b=bw<NL>f() { alias b=echo; }<NL>b status
trip|shopt -s expand_aliases<NL>alias b=bw<NL>f() { unalias b; }<NL>b status
trip|shopt -s expand_aliases<NL>alias b=bw<NL>f() { unalias -a; }<NL>b status
trip|shopt -s expand_aliases<NL>alias b=bw<NL>bash -c 'unalias -a'<NL>b status
trip|alias b=bw; alias b=echo; b status
pass|alias b=echo; alias b=ls; b status
# shell options that may or may not take a word; zsh --emulate
trip|bash -o -c 'bw status'
trip|bash -O -c 'bw status'
trip|zsh --emulate sh -c 'bw status'
trip|bash -o pipefail -O extglob -lc 'bw status'
# an alias body is judged by the whole scanner: substitutions and paths
trip|shopt -s expand_aliases<NL>alias b='echo `/tmp/bw status`'<NL>b
trip|shopt -s expand_aliases<NL>alias b='echo "$(/tmp/bw status)"'<NL>b
trip|alias b='/opt/x/bw'; b status
# use before the definition a loop runs first; cycles end
trip|shopt -s expand_aliases<NL>for i in 1 2; do eval b; alias b=bw; done
trip|b status; alias b=bw
pass|alias a='eval a' a='eval a'; a
pass|alias a='b; b' b='a; a'; a
# discovery that needs an earlier discovery: each loop pass defines what the next one uses (xreview r6 on #34);
# two fixed passes stopped one short, so discovery runs to a fixed point under the work budget
trip|shopt -s expand_aliases<NL>for i in 1 2 3 4; do eval c; eval b; eval a; alias a='alias b="alias c=bw"'; done
trip|shopt -s expand_aliases<NL>for i in 1 2 3 4 5; do eval d; eval c; eval b; eval a; alias a='alias b="alias c=\"alias d=bw\""'; done
trip|shopt -s expand_aliases<NL>for i in 1 2 3; do "$X" status; eval a; alias a='X=/usr/bin/bw'; done
trip|shopt -s expand_aliases<NL>for i in 1 2 3 4; do c status; d; e; alias e='alias d="alias c=bw"'; done
pass|shopt -s expand_aliases<NL>for i in 1 2 3 4; do eval c; eval b; eval a; alias a='alias b="alias c=ls"'; done
pass|shopt -s expand_aliases<NL>for i in 1 2 3; do "$X" status; eval a; alias a='X=/usr/bin/ls'; done
trip|bash --norc -c -- '-; bw status'
trip|bash -c '+x; bw status'
# a wrapper's option cluster that ends in an operand letter takes the next word as its operand (xreview r6 on #34)
trip|echo x | xargs -rn 1 bw get item
trip|echo x | xargs -0rn 1 bw get item
trip|echo x | xargs -rP 4 bw get item
trip|sudo -Eu x bw status
trip|sudo -nEu root bw status
trip|env -iu HOME bw status
trip|ionice -tc 3 bw status
trip|sudo -Eu x xargs -rn 1 bw get item
# the operand stays inside the cluster when letters follow the operand letter (unchanged)
trip|echo x | xargs -rn1 bw get item
trip|sudo -Eux bw status
trip|sudo -ug bw status
trip|echo x | xargs -n1 bw get item
pass|echo x | xargs -rn 1 echo bw
pass|sudo -Eu x echo bw
pass|sudo -Eu bw echo hi
# env's string option in every spelling; its string goes in front of the words after it, and may hold env's own options
trip|env -S 'bw status'
trip|env -iS 'bw status'
trip|env -vS 'bw status'
trip|env -S'bw status'
trip|env -iS'bw status'
trip|env --split-string='bw status'
trip|env --split-string 'bw status'
trip|env --split 'bw status'
trip|env --split='bw status'
trip|env -S 'nice -n 5' bw status
trip|env -S '-u HOME bw status'
trip|env -S 'bw\_status'
trip|env -a x bw status
trip|env --argv0 x bw status
pass|env -iS 'echo hi'
pass|env -S'echo bw'
pass|env -S 'echo' bw status
pass|env -uS echo bw
trip|env -uSx bw status
pass|env -uSbw echo hi
# text in env's string that a shell would read another way: the words after the string still run
trip|env -S '#x' bw status
trip|env -S'#x' bw status
trip|env -iS '#x' bw status
trip|env -iS'#x' bw status
trip|env -vS '#x' bw status
trip|env --split='#x' bw status
trip|env --split-string '#x' bw status
trip|env --split-string='#x' bw status
trip|env -S '\c' bw status
trip|env -S'\c' bw status
trip|env -iS '\c' bw status
trip|env --split='\c' bw status
trip|env -S 'bw\c' status
trip|env -S '-i\_#x' bw status
trip|env -S 'nice #x' bw status
trip|env -S '\c' sh -c 'bw status'
trip|env -S '#x' sh -c 'bw status'
trip|env -S '#x' /x/bw status
trip|env -S '\c' /x/bw status
trip|env -S '-i\_#x' /x/bw status
trip|env -S '/x/bw\_status'
trip|env -S 'FOO=a#b /x/bw' status
trip|env -S '-u " #x" /x/bw status'
trip|env -S "-u 'a\' #x' bw status"
trip|env --s 'bw status'
trip|env -0S 'bw status'
trip|env --split-string= bw status
pass|env -S '#x' echo hi
pass|env -S 'echo a#b' hi
pass|env -S 'echo \_ hi'
# a long option that takes an operand, by the beginning of its name
trip|env --c / bw status
trip|env --u X bw status
trip|timeout --k 1 5 bw status
trip|nice --adj 3 bw status
trip|sudo --us root bw status
pass|env --u bw echo hi
pass|timeout --k 1 5 echo bw
# an option whose value is only ever attached (=value) leaves the next word alone
trip|xargs --rep bw status
trip|xargs --repl bw status
trip|xargs --e bw status
trip|xargs --eo bw status
trip|xargs --max-l bw status
trip|xargs --max-line bw status
trip|xargs --replace=X bw status
pass|xargs --rep echo bw
# operand letters the tables did not have
trip|time -o out bw status
trip|time -po out bw status
trip|time --output out bw status
trip|caffeinate -w 1 bw status
trip|sudo --chroot /x bw status
trip|sudo -R /x bw status
trip|sudo -ER /x bw status
trip|sudo --command-timeout 5 bw status
pass|time -o out echo bw
pass|caffeinate -w 1 echo bw
pass|sudo -R /x echo bw
CASES
# a deep acyclic alias chain (1200 links) ends in bw: deeper than the stack, so it gates
deep="shopt -s expand_aliases"$'\n'"alias"; for i in $(seq 0 1199); do deep="$deep a$i=a$((i+1))"; done; deep="$deep a1200=bw"$'\n'"a0 status"
out=$(timeout 20 python3 -I "$R/vault-gate-match.py" "$deep" 2>&1); rc=$?
n=$((n+1)); if [ "$rc" = 0 ] && [ "$out" = TRIP ]; then echo "ok:   trip deep alias chain"; else echo "FAIL: deep alias chain rc=$rc '$out'"; fails=$((fails+1)); fi
# a chain of aliases that each expand the next twice: 2^40 paths; the work budget ends it, and the end gates
blow="alias"; for i in $(seq 0 39); do blow="$blow a$i='a$((i+1)); a$((i+1))'"; done; blow="$blow; a0"
s=$(date +%s); out=$(timeout 20 python3 -I "$R/vault-gate-match.py" "$blow" 2>&1); rc=$?; e=$(( $(date +%s) - s ))
n=$((n+1)); if [ "$rc" = 0 ] && [ "$out" = TRIP ] && [ "$e" -le 10 ]; then echo "ok:   trip alias blow-up in ${e}s"; else echo "FAIL: alias blow-up rc=$rc '$out' ${e}s"; fails=$((fails+1)); fi
# the discovery passes are bounded: with PASS_MAX lowered to 2, a harmless chain that needs 4 passes runs past the
# bound, and running past it gates (fail closed); the same text under the real bound passes (a case above)
bound=$(timeout 20 python3 -I - "$R/vault-gate-match.py" 2>&1 <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("vgm", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
case = "shopt -s expand_aliases\nfor i in 1 2 3 4; do eval c; eval b; eval a; alias a='alias b=\"alias c=ls\"'; done"
real = m.trips(case)
m.PASS_MAX = 2
print("real", "TRIP" if real else "PASS", "low", "TRIP" if m.trips(case) else "PASS")
PY
)
n=$((n+1)); if [ "$bound" = "real PASS low TRIP" ]; then echo "ok:   pass bound: past PASS_MAX gates"; else echo "FAIL: pass bound '$bound'"; fails=$((fails+1)); fi
echo "$n checks, $fails failure(s)"
[ "$fails" = 0 ]

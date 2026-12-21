#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2059
# (ok() always returns 0, so A && ok || bad is if-then-else here; the single-quoted forms below are meant literally;
# the fixture formats carry %s and \n on purpose)
# borg-census.sh tests: a stub borg and a recording python3 wrapper on PATH, a fake backup script with a passphrase
# built at run time (never a real one). No repository, no root, no network.
#   tests/borg-census.sh
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"; fails=0
bad() { echo "FAIL: $*"; fails=$((fails+1)); }; ok() { echo "ok:   $*"; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin"
PASS="pw-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
REAL_PY=$(command -v python3)
backup() { # write the fake backup script: $1 = the passphrase line's value part (default: double quoted)
  printf '#!/bin/sh\n# BORG_PASSPHRASE= is read from the vault on the real host\nexport BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE=%s\nborg create ::x /\n' \
    "${1:-\"$PASS\"}" > "$T/backup.sh"
}
backup

cat > "$T/bin/borg" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_DIR/argv"
if [ "${BORG_PASSPHRASE+set}" = set ] && [ "$BORG_PASSPHRASE" = "$STUB_PASS" ] && [ "${BORG_REPO:-}" = /srv/fake-repo ]; then echo env-ok; else echo env-bad; fi >> "$STUB_DIR/env"
[ -t 0 ] && echo stdin-tty >> "$STUB_DIR/env"
[ -n "${STUB_HOSTILE:-}" ] && echo "borg: error at mnt/raid/backups/databases/mempalace-x.sql in $BORG_REPO with $BORG_PASSPHRASE" >&2
[ -n "${STUB_FAIL_LIST:-}" ] && [ "$*" = "list --json" ] && { echo "repo locked" >&2; exit 2; }
case "$*" in
  "info --json --glob-archives *")
    echo '{"archives":[{"name":"a1","start":"2026-08-31T03:00:00","stats":{"original_size":1000,"deduplicated_size":10}},
                       {"name":"a2","start":"2026-09-30T03:00:00","stats":{"original_size":2000,"deduplicated_size":20}}]}' ;;
  "list --json") echo '{"archives":[{"name":"a1"},{"name":"a2"}]}' ;;
  "list --json-lines ::a1")
    [ -n "${STUB_GARBAGE:-}" ] && { echo '100 mnt/raid/backups/databases/mempalace-20260801.sql.gz'; exit 0; }
    printf '%s\n' '{"path":"mnt/raid/backups/databases/mempalace-20260801.sql.gz","size":100}' \
      '{"path":"mnt/raid/home/notes.txt","size":50}' '{"path":"mnt/raid/backups/databases/other-20260801.sql.gz","size":7}' \
      '{"path":"mnt/raid/home/mempalace-20260801.sql.gz","size":9}' '{"path":"mnt/raid/backups","type":"d"}'
    [ -n "${STUB_WARN:-}" ] && exit 1
    true ;;
  "list --json-lines ::a2")
    printf '%s\n' '{"path":"mnt/raid/backups/databases/mempalace-20260901.sql.gz","size":200}'
    [ -n "${STUB_FAIL_A2:-}" ] && exit 2
    printf '%s\n' '{"path":"mnt/raid/backups/databases/mempalace-20260902.sql","size":300}' \
      '{"path":"mnt/raid/docker/mempalace-db/base/16384/2619","size":40}' '{"path":"mnt/raid/docker/mempalace-db/PG_VERSION","size":2}' \
      '{"path":"mnt/raid/docker/other-db/base/1/1","size":5}'
    [ -n "${STUB_NEWLINE:-}" ] && printf '%s\n' '{"path":"mnt/raid/home/x\nmnt/raid/backups/databases/mempalace-fake.sql","size":500}'
    [ -n "${STUB_BADSIZE:-}" ] && printf '%s\n' "{\"path\":\"mnt/raid/docker/mempalace-db/x\",\"size\":$STUB_BADSIZE}"
    true ;;
  *) echo "stub: unexpected $*" >&2; exit 9 ;;
esac
EOF
cat > "$T/bin/python3" <<EOF
#!/usr/bin/env bash
if [ -n "\${BORG_PASSPHRASE:-}\${BORG_REPO:-}" ] || { [ -n "\${STUB_PASS:-}" ] && env | grep -v ^STUB_PASS= | grep -q -F -- "\$STUB_PASS"; }; then echo py-env-bad; else echo py-env-ok; fi >> "\$STUB_DIR/pyenv"
[ -n "\${STUB_PY_FAIL:-}" ] && { cat >/dev/null; exit 1; }
case "\$*" in *"\${STUB_PY_FAIL_MATCH:-@@none@@}"*) cat >/dev/null; exit 1 ;; esac
exec "$REAL_PY" "\$@"
EOF
for w in ionice renice nice; do
  real=$(command -v "$w") || continue
  printf '#!/usr/bin/env bash\nif [ -n "${STUB_PASS:-}" ] && env | grep -v ^STUB_PASS= | grep -q -F -- "$STUB_PASS"; then echo %s-env-bad >> "$STUB_DIR/childenv"; fi\nexec %s "$@"\n' "$w" "$real" > "$T/bin/$w"
  chmod +x "$T/bin/$w"
done
chmod +x "$T/bin/borg" "$T/bin/python3"

run() { # label, want-rc, args...: runs the script with the stubs; stdout in $T/out, stderr in $T/err
  local l=$1 wr=$2; shift 2; local rc
  rm -f "$T/argv" "$T/env" "$T/pyenv" "$T/childenv"
  PATH="$T/bin:$PATH" STUB_DIR=$T STUB_PASS=${STUB_PASS-$PASS} BORG_ENV_SCRIPT=$T/backup.sh ${SHELL_CMD:-bash} "$R/borg-census.sh" "$@" >"$T/out" 2>"$T/err"; rc=$?
  [ "$rc" = "$wr" ] && ok "$l (rc $rc)" || bad "$l (rc=$rc want $wr)"
}
never_ran() { [ ! -e "$T/argv" ] && ok "$1: borg never ran" || bad "$1: borg ran"; }
no_output() { [ ! -s "$T/out" ] && ok "$1: nothing on stdout" || bad "$1: printed $(tr '\t\n' '|;' < "$T/out")"; }
absent() { # label, fixed string, files...: the string is in none of the files; a grep error is a failure
  local l=$1 s=$2; shift 2; grep -q -F -- "$s" "$@"; case $? in
    1) ok "$l" ;; 0) bad "$l: found" ;; *) bad "$l: grep could not read $*" ;; esac
}
no_path() { # label: no path-like text on stdout or stderr
  grep -q -E 'mnt/|mempalace-|\.sql' "$T/out" "$T/err"; case $? in
    1) ok "$1: no path printed" ;; 0) bad "$1: a path was printed" ;; *) bad "$1: grep error" ;; esac
}
env_each_call() { # every borg call got the two values, none got a terminal on stdin; no parser saw them
  local calls oks; calls=$(wc -l < "$T/argv" 2>/dev/null || echo 0); oks=$(grep -c -x env-ok "$T/env" 2>/dev/null || echo 0)
  [ "$calls" -gt 0 ] && [ "$oks" = "$calls" ] && ok "$1: each of $calls borg calls had the values in its environment" \
    || bad "$1: $oks of $calls borg calls had the values"
  grep -q -x -e env-bad -e stdin-tty "$T/env"; case $? in
    1) ok "$1: no borg call without the values" ;; 0) bad "$1: a borg call lacked the values or had a terminal" ;;
    *) bad "$1: grep could not read the borg env record" ;; esac
  if [ -s "$T/pyenv" ]; then grep -q -x py-env-bad "$T/pyenv"; case $? in
    1) ok "$1: no parser had the passphrase anywhere in its environment" ;; 0) bad "$1: a parser had it" ;;
    *) bad "$1: grep could not read the parser env record" ;; esac
  else bad "$1: no parser ran"; fi
  if [ -e "$T/childenv" ]; then bad "$1: a wrapper had the passphrase: $(tr '\n' ' ' < "$T/childenv")"
  else ok "$1: ionice, renice and nice never had the passphrase"; fi
}

# refused before borg runs
run "no argument" 22; never_ran "no argument"
run "a path argument" 22 count /mnt/raid/backups; never_ran "a path argument"
run "a path as the only argument" 22 /mnt/raid/backups; never_ran "a path as the only argument"
run "a pattern argument" 22 count 'sh:mnt/raid/**'; never_ran "a pattern argument"
run "a --pattern flag" 22 count --pattern='+ re:.*'; never_ran "a --pattern flag"
run "an archive name" 22 count ::a1; never_ran "an archive name"
run "an extract request" 22 extract; never_ran "an extract request"
run "two modes" 22 names count; never_ran "two modes"

# names
run "names" 0 names
printf 'a1\t2026-08-31T03:00:00\t1000\t10\na2\t2026-09-30T03:00:00\t2000\t20\n' > "$T/want"
cmp -s "$T/out" "$T/want" && ok "names: name, time, original and deduplicated bytes per archive" || bad "names output: $(cat "$T/out")"
env_each_call "names"

# count: only the dump pattern, numbers only
run "count" 0 count
printf 'a1\t1\t100\na2\t4\t542\n' > "$T/want"
cmp -s "$T/out" "$T/want" && ok "count: per archive, dumps under the backups dir and the old data dir only (not other files or databases)" \
  || bad "count output: $(tr '\t\n' '|;' < "$T/out")"
no_path "count"
env_each_call "count"
absent "the passphrase is in no argv and no output" "$PASS" "$T/argv" "$T/out" "$T/err"
grep -q -E '^(extract|mount|export-tar)' "$T/argv"; case $? in 1) ok "count never extracts, mounts or exports" ;; *) bad "count called extract, mount or export-tar (or grep error)" ;; esac

# a newline inside a file name cannot forge a record
STUB_NEWLINE=1 run "a file name holding a newline and a fake record" 0 count
cmp -s "$T/out" "$T/want" && ok "the forged record is not counted" || bad "forged: $(tr '\t\n' '|;' < "$T/out")"

# failures print nothing believable
STUB_FAIL_LIST=1 run "a failed archive list" 2 count; no_output "a failed archive list"
STUB_FAIL_A2=1 run "an archive listing that fails after partial output" 2 count; no_output "a partial listing"
STUB_WARN=1 run "an archive listing that ends with a warning (rc 1)" 1 count; no_output "a warning listing"
STUB_GARBAGE=1 run "a listing that is not JSON lines" 65 count; no_output "an unparsable listing"
STUB_BADSIZE='"9"' run "a listing whose size is a string" 65 count; no_output "a string size"
STUB_BADSIZE=-9 run "a listing whose size is negative" 65 count; no_output "a negative size"
STUB_PY_FAIL_MATCH='re.compile(os.environ["COPY_RE"]' run "the count parser failing after a good archive list" 65 count
no_output "a failed count parser"; [ -s "$T/argv" ] && grep -q -F -- "list --json-lines" "$T/argv" \
  && ok "the count parser failed after the archives were listed" || bad "the count parser case never reached a listing"
STUB_PY_FAIL=1 run "the archive-list parser failing" 65 count; no_output "a failed archive-list parser"
STUB_PY_FAIL=1 run "the names parser failing" 65 names; no_output "a failed names parser"

# borg's stderr never reaches ours
STUB_HOSTILE=1 run "borg writing a path and the passphrase on stderr" 0 count
no_path "hostile borg stderr"
absent "hostile borg stderr: the passphrase is not on our stderr" "$PASS" "$T/out" "$T/err"
absent "hostile borg stderr: the repository is not on our stderr" "/srv/fake-repo" "$T/out" "$T/err"

# tracing cannot show the passphrase
SHELL_CMD="bash -x" run "run under bash -x" 0 count
absent "bash -x: the passphrase is not on stderr" "$PASS" "$T/out" "$T/err"
SHELL_CMD="env SHELLOPTS=xtrace bash" run "run with xtrace in SHELLOPTS" 0 names
absent "SHELLOPTS=xtrace: the passphrase is not on stderr" "$PASS" "$T/out" "$T/err"

# the backup script's assignment forms
backup "'$PASS'"; run "a single-quoted passphrase" 0 names; env_each_call "single quoted"
backup "$PASS"; run "a bare passphrase" 0 names; env_each_call "bare"
printf 'export BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE="%s"' "$PASS" > "$T/backup.sh"
run "a last line with no newline" 0 names; env_each_call "no final newline"
for form in '"$HOME/x"' "\"$PASS\" # note" "'a'\"b\"" '"unterminated' 'a\ b' '$(cat /etc/key)' '"a`id`b"'; do
  backup "$form"; run "refused passphrase form: $form" 3 names; never_ran "form $form"
done
printf 'export BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE=%s\n  export BORG_PASSPHRASE=other\n' "$PASS" > "$T/backup.sh"
run "an indented second passphrase line" 3 names; never_ran "indented"
printf 'export BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE=%s\nBORG_PASSPHRASE=other borg list\n' "$PASS" > "$T/backup.sh"
run "a passphrase also set without export" 3 names; never_ran "no export"
backup '""'; STUB_PASS='' run "an empty passphrase (a repository with none)" 0 names; STUB_PASS='' env_each_call "empty passphrase"
printf 'export BORG_REPO=/srv/fake-repo\n' > "$T/backup.sh"
run "no passphrase line" 3 names; never_ran "no passphrase line"
printf 'export BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE=%s\nexport BORG_PASSPHRASE=%s\n' "$PASS" "$PASS" > "$T/backup.sh"
run "the passphrase set twice" 3 names; never_ran "twice"
backup

# allexport cannot hand the passphrase to children
SHELL_CMD="bash -a" run "run under bash -a" 0 count; env_each_call "bash -a"
SHELL_CMD="env SHELLOPTS=allexport bash" run "run with allexport in SHELLOPTS" 0 names; env_each_call "SHELLOPTS=allexport"

# forms bash would expand differently, and an export in a context the parser cannot see: all refused
for form in "~" "{a,b}" "a*" "pw?x" "x!y"; do
  backup "$form"; run "refused bare form: $form" 3 names; never_ran "form $form"
done
printf 'export BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE=%s\nborg create ::x /\nunset BORG_PASSPHRASE\n' "$PASS" > "$T/backup.sh"
run "an unset after the export" 3 names; never_ran "unset"
printf 'export BORG_REPO=/srv/fake-repo\ncat <<EOF\nexport BORG_PASSPHRASE=%s\nEOF\n' "$PASS" > "$T/backup.sh"
run "an export inside a here-document" 3 names; never_ran "here-document"
printf 'export BORG_REPO=/srv/fake-repo\nif false; then\nexport BORG_PASSPHRASE=%s\nfi\n' "$PASS" > "$T/backup.sh"
run "an export inside a conditional" 3 names; never_ran "conditional"
printf 'export BORG_REPO=/srv/fake-repo\nlogger start\nexport BORG_PASSPHRASE=%s\n' "$PASS" > "$T/backup.sh"
run "an export after a command" 3 names; never_ran "after a command"
printf '#!/bin/bash\n# header\nset -eu\nLOG=/var/log/x\nexport BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE="%s"\nborg create ::x /\n' "$PASS" > "$T/backup.sh"
run "a leading block with set and other assignments" 0 names; env_each_call "leading block"
backup

# round 3: exports the shell would never run are refused, and so is any later line naming BORG_
EXP='export BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE=%s\n'
i=0
for pre in 'LOG=/tmp/x; exit 0\n' "X='\n" 'set -n\n' 'set -e\nPROBE=$(false)\n'; do
  i=$((i+1)); printf "$pre$EXP" "$PASS" > "$T/backup.sh"
  run "an export the shell never runs ($i)" 3 names; never_ran "never runs ($i)"
done
for post in 'read -r BORG_PASSPHRASE < /dev/null\n' "unset BORG_'PASSPHRASE'\n"; do
  i=$((i+1)); printf "$EXP$post" "$PASS" > "$T/backup.sh"
  run "a later line naming BORG_ ($i)" 3 names; never_ran "later BORG_ ($i)"
done
printf '#!/bin/bash\n  # indented comment\n   \nset -euo pipefail\nLOG="/var/log/borg.log"\nexport BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE=%s\nborg create ::x /\n' "$PASS" > "$T/backup.sh"
run "an ordinary script: indented comment, blank, set -euo pipefail, a quoted literal" 0 names; env_each_call "ordinary"
backup

# BOUND: the leading block ends at its first line that is not a comment, a blank, an allowed set or a literal
# assignment. The same script, once with that line literal and once not: only the first is read.
printf '#!/bin/bash\nDEST=/srv/out\nexport BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE=%s\n' "$PASS" > "$T/backup.sh"
run "boundary: a literal assignment stays in the leading block" 0 names; env_each_call "boundary literal"
printf '#!/bin/bash\nDEST=$HOME/out\nexport BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE=%s\n' "$PASS" > "$T/backup.sh"
run "boundary: a non-literal assignment ends the leading block" 3 names; never_ran "boundary non-literal"
backup

# a priority that cannot be lowered stops the script before borg runs
mkdir -p "$T/failbin"; printf '#!/bin/sh\nexit 1\n' > "$T/failbin/ionice"; chmod +x "$T/failbin/ionice"
rm -f "$T/argv"; PATH="$T/failbin:$T/bin:$PATH" STUB_DIR=$T STUB_PASS=$PASS BORG_ENV_SCRIPT=$T/backup.sh bash "$R/borg-census.sh" names >"$T/out" 2>"$T/err"; rc=$?
[ "$rc" = 3 ] && ok "ionice failing: exit 3" || bad "ionice failing: rc=$rc"; never_ran "ionice failing"

# the backup script itself
BORG_ENV_SCRIPT=$T/missing PATH="$T/bin:$PATH" bash "$R/borg-census.sh" names >/dev/null 2>&1; rc=$?
[ "$rc" = 3 ] && ok "a missing backup script: exit 3" || bad "a missing backup script: rc=$rc"
printf 'export BORG_PASSPHRASE=x\n' > "$T/norepo.sh"
BORG_ENV_SCRIPT=$T/norepo.sh PATH="$T/bin:$PATH" bash "$R/borg-census.sh" names >/dev/null 2>&1; rc=$?
[ "$rc" = 3 ] && ok "a backup script naming no repository: exit 3" || bad "no repository: rc=$rc"

echo "$fails failure(s)"; [ "$fails" -eq 0 ]

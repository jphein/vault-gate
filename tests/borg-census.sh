#!/usr/bin/env bash
# borg-census.sh tests: a stub borg on PATH, a fake backup script with a passphrase built at run time (never a real
# one). No repository, no root, no network.
#   tests/borg-census.sh
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"; fails=0
bad() { echo "FAIL: $*"; fails=$((fails+1)); }; ok() { echo "ok:   $*"; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT; mkdir -p "$T/bin"
PASS="pw-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
printf '#!/bin/sh\nexport BORG_REPO=/srv/fake-repo\nexport BORG_PASSPHRASE="%s"\nborg create ::x /\n' "$PASS" > "$T/backup.sh"
cat > "$T/bin/borg" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_DIR/argv"
[ "${BORG_PASSPHRASE:-}" = "$STUB_PASS" ] && [ "${BORG_REPO:-}" = /srv/fake-repo ] && echo env-ok >> "$STUB_DIR/env"
[ -n "${STUB_FAIL_LIST:-}" ] && [ "$1 $2" = "list --short" ] && { echo "repo locked" >&2; exit 2; }
case "$*" in
  "info --json --glob-archives *")
    echo '{"archives":[{"name":"a1","start":"2026-08-31T03:00:00","stats":{"original_size":1000,"deduplicated_size":10}},
                       {"name":"a2","start":"2026-09-30T03:00:00","stats":{"original_size":2000,"deduplicated_size":20}}]}' ;;
  "list --short") printf 'a1\na2\n' ;;
  "list --format {size} {path}{NL} ::a1")
    printf '100 mnt/raid/backups/databases/mempalace-20260801.sql.gz\n50 mnt/raid/home/notes.txt\n7 mnt/raid/backups/databases/other-20260801.sql.gz\n9 mnt/raid/home/mempalace-20260801.sql.gz\n' ;;
  "list --format {size} {path}{NL} ::a2")
    printf '200 mnt/raid/backups/databases/mempalace-20260901.sql.gz\n300 mnt/raid/backups/databases/mempalace-20260902.sql\n40 mnt/raid/docker/mempalace-db/base/16384/2619\n2 mnt/raid/docker/mempalace-db/PG_VERSION\n5 mnt/raid/docker/other-db/base/1/1\n' ;;
  *) echo "stub: unexpected $*" >&2; exit 9 ;;
esac
EOF
chmod +x "$T/bin/borg"
run() { # label, want-rc, args...: runs the script with the stub; stdout in $T/out, stderr in $T/err
  local l=$1 wr=$2; shift 2; local rc
  rm -f "$T/argv" "$T/env"
  PATH="$T/bin:$PATH" STUB_DIR=$T STUB_PASS=$PASS BORG_ENV_SCRIPT=$T/backup.sh bash "$R/borg-census.sh" "$@" >"$T/out" 2>"$T/err"; rc=$?
  [ "$rc" = "$wr" ] && ok "$l (rc $rc)" || bad "$l (rc=$rc want $wr)"
}
never_ran() { [ ! -e "$T/argv" ] && ok "$1: borg never ran" || bad "$1: borg ran"; }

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

# count: only the dump pattern, numbers only
run "count" 0 count
printf 'a1\t1\t100\na2\t4\t542\n' > "$T/want"
cmp -s "$T/out" "$T/want" && ok "count: per archive, dumps under the backups dir and the old data dir only (not other files or databases)" \
  || bad "count output: $(tr '\t\n' '|;' < "$T/out")"
grep -q -E 'mnt/|mempalace-|\.sql' "$T/out" "$T/err" && bad "count printed a path" || ok "count prints no path"

# the passphrase: in borg's environment, never in argv or output
grep -q env-ok "$T/env" 2>/dev/null && ok "borg got the repository and passphrase in its environment" || bad "borg's environment"
grep -q -F "$PASS" "$T/argv" "$T/out" "$T/err" && bad "the passphrase reached argv or output" || ok "the passphrase is in no argv and no output"
grep -q -E '^(extract|mount|export-tar)' "$T/argv" && bad "count called extract, mount or export-tar" || ok "count never extracts, mounts or exports"

# failures
STUB_FAIL_LIST=1 run "a failed archive listing is not a clean empty count" 2 count
[ ! -s "$T/out" ] && ok "a failed archive listing prints no count" || bad "a failed listing printed $(cat "$T/out")"
BORG_ENV_SCRIPT=$T/missing PATH="$T/bin:$PATH" bash "$R/borg-census.sh" names >/dev/null 2>&1; rc=$?
[ "$rc" = 3 ] && ok "a missing backup script: exit 3" || bad "a missing backup script: rc=$rc"
printf 'export BORG_PASSPHRASE=x\n' > "$T/norepo.sh"
BORG_ENV_SCRIPT=$T/norepo.sh PATH="$T/bin:$PATH" bash "$R/borg-census.sh" names >/dev/null 2>&1; rc=$?
[ "$rc" = 3 ] && ok "a backup script naming no repository: exit 3" || bad "no repository: rc=$rc"

echo "$fails failure(s)"; [ "$fails" -eq 0 ]

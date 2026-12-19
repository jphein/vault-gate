#!/usr/bin/env bash
# borg-census.sh names|count: what the backup host's Borg archives hold, without opening one.
#
#   names  one line per archive: name, time, original bytes, deduplicated bytes (borg info --json).
#   count  one line per archive: name, then the count and total bytes of the entries whose path matches COPY_RE,
#          a constant below: copies of the memory palace's database (dumps under the backups dir, and the
#          Postgres data directory the database lived in on this host until 2026-05). A path is never printed:
#          borg's listing goes into awk, which reads the pattern from its environment and prints only two numbers.
#
# Exactly one argument, and only those two words: a path, a pattern, an archive name or a flag is refused (exit 22)
# before borg runs, so this script can never be pointed inside an archive or made to extract anything.
#
# Run it on the backup host as root (sudo): the repository and its passphrase are read from the host's own backup
# script (BORG_ENV_SCRIPT), from its `export BORG_REPO=` and `export BORG_PASSPHRASE=` lines only. The file is not
# executed; each value goes into borg's environment, never argv, never output. Every borg call runs at idle I/O
# priority (ionice -c3, nice 15).
#
# Exit: 0 ok · 22 usage · 3 the backup script is missing, unreadable or names no repository · borg's own status otherwise.
set -uo pipefail

COPY_RE='^mnt/raid/(backups/.*mempalace[^/]*[.]sql([.]gz)?|docker/mempalace-db/.*)$'
BORG_ENV_SCRIPT=${BORG_ENV_SCRIPT:-/usr/local/bin/borg-backup.sh}

usage() { echo "usage: borg-census.sh names|count  (no other argument is accepted)" >&2; exit 22; }
[ "$#" -eq 1 ] || usage
case "$1" in names|count) mode=$1 ;; *) usage ;; esac

[ -r "$BORG_ENV_SCRIPT" ] || { echo "borg-census: cannot read the backup script" >&2; exit 3; }
unquote() { # strip one pair of surrounding quotes, as the shell would for a plain assignment
  local v=$1
  case "$v" in \"*\") v=${v#\"}; v=${v%\"} ;; \'*\') v=${v#\'}; v=${v%\'} ;; esac
  printf '%s' "$v"
}
repo='' pass=''
while IFS= read -r line; do
  case "$line" in
    "export BORG_REPO="*) repo=$(unquote "${line#export BORG_REPO=}") ;;
    "export BORG_PASSPHRASE="*) pass=$(unquote "${line#export BORG_PASSPHRASE=}") ;;
  esac
done < "$BORG_ENV_SCRIPT"
[ -n "$repo" ] || { echo "borg-census: the backup script names no repository" >&2; exit 3; }
export BORG_REPO=$repo BORG_PASSPHRASE=$pass
unset pass

idle() { ionice -c3 nice -n 15 "$@"; }

if [ "$mode" = names ]; then
  idle borg info --json --glob-archives '*' | python3 -I -c '
import json, sys
for a in json.load(sys.stdin).get("archives", []):
    s = a.get("stats", {})
    print(a.get("name", "?"), a.get("start", "?"), s.get("original_size", "?"), s.get("deduplicated_size", "?"), sep="\t")'
  exit "${PIPESTATUS[0]}"
fi

archives=$(idle borg list --short) || exit $?
rc=0
while IFS= read -r archive; do
  [ -n "$archive" ] || continue
  idle borg list --format '{size} {path}{NL}' "::$archive" | COPY_RE=$COPY_RE awk -v name="$archive" '
    { sp = index($0, " "); size = substr($0, 1, sp - 1); path = substr($0, sp + 1)
      if (path ~ ENVIRON["COPY_RE"]) { n++; bytes += size } }
    END { printf "%s\t%d\t%.0f\n", name, n, bytes }'
  st=${PIPESTATUS[0]}; [ "$st" -eq 0 ] || rc=$st
done <<< "$archives"
exit "$rc"

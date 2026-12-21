#!/usr/bin/env bash
# borg-census.sh names|count: what the backup host's Borg archives hold, without opening one.
#
#   names  one line per archive: name, time, original bytes, deduplicated bytes (borg info --json).
#   count  one line per archive: name, then the count and total bytes of the entries whose path matches COPY_RE,
#          a constant below: copies of the memory palace's database (dumps under the backups dir, and the
#          Postgres data directory the database lived in on this host until 2026-05). Each archive's listing is
#          read as JSON lines (so a newline inside a file name cannot forge a record) by a parser that prints only
#          two numbers. A path is never printed.
#
# All or nothing: the output is held until every borg call and every parser has exited 0, so a failed, partial or
# warning (rc 1) listing prints no count at all, never a believable one. Borg's own stderr is dropped (it can name
# paths and the repository); failures print fixed messages only.
#
# Exactly one argument, and only those two words: a path, a pattern, an archive name or a flag is refused (exit 22)
# before borg runs, so this script can never be pointed inside an archive or made to extract anything.
#
# Run it on the backup host as root (sudo): the repository and its passphrase are read from the host's own backup
# script (BORG_ENV_SCRIPT), from the literal `export BORG_REPO=` and `export BORG_PASSPHRASE=` lines of its LEADING
# BLOCK: the lines from the top up to the first line that is not a comment, a blank line, `set` with -e, -u or
# -o pipefail, or an assignment whose whole value is one literal. The file is not executed. Only these value forms
# are accepted: bare (no space, quote, $, backquote, backslash, #, ; & | < > ( ), tilde, brace or glob character),
# 'single quoted' (no ' inside) or "double quoted" (no " $ backquote or backslash inside); each variable at most once.
# Any other form, an export of either name past the leading block, or a later non-comment line containing the
# literal text BORG_ is refused (exit 3) before borg runs. The leading block and these rules are a strict TEXTUAL
# grammar (particular spellings and spacing), not bash's.
#
# BOUND (stated, not modelled): the backup script is root-owned configuration under the operator's control, and
# this script does not model what bash does with its body or with the leading block's other assignments. A script
# whose shell would set different values (an assignment that stops it, a later change through quoting or
# indirection) can make census use a stale or wrong value. Then borg fails, or it lists another repository it can
# open and census exits 0 with plausible names and counts, zero included: a clean run does not prove which
# repository was read, nor whether that repository holds palace copies. Census never prints the two values or a
# listed entry's path on purpose, but it does print repository-supplied archive metadata (names, start times), which
# from the wrong repository can mislead. A declarative credential file read by both scripts removes this bound.
#
# The two values are handed to each borg call as that command's environment only: not exported to this shell, so
# the parsers never see them; never in argv, never in output. Tracing and allexport are turned off before the file is
# read, core dumps are off, and borg's stdin is closed (it cannot prompt). That keeps the passphrase out of argv,
# output and this script's other children; it does not hide it from root or the same user reading
# /proc/<pid>/environ of the running borg. The script lowers its own priority (ionice -c3, renice 15), and every
# borg call inherits it.
#
# Exit: 0 ok · 22 usage · 3 the backup script is missing, unreadable, names no repository, has no passphrase line
# (an empty value is allowed: a repository with no passphrase), or uses an unsupported form · 65 a listing borg returned could not be parsed · borg's own status otherwise (1 = a warning,
# also a failure here).
set +xv +a  # no trace, and no allexport (bash -a, or SHELLOPTS): nothing read below is exported
set -uo pipefail
ulimit -c 0 2>/dev/null || { echo "borg-census: cannot turn core dumps off" >&2; exit 3; }
unset BORG_REPO BORG_PASSPHRASE BORG_PASSCOMMAND BORG_PASSPHRASE_FD

COPY_RE='^mnt/raid/(backups/.*mempalace[^/]*[.]sql([.]gz)?|docker/mempalace-db/.*)$'
BORG_ENV_SCRIPT=${BORG_ENV_SCRIPT:-/usr/local/bin/borg-backup.sh}

usage() { echo "usage: borg-census.sh names|count  (no other argument is accepted)" >&2; exit 22; }
[ "$#" -eq 1 ] || usage
case "$1" in names|count) mode=$1 ;; *) usage ;; esac

refuse() { echo "borg-census: $1" >&2; exit 3; }
[ -r "$BORG_ENV_SCRIPT" ] || refuse "cannot read the backup script"
# Idle priority for this script itself, which every child inherits: borg is then the first program started with
# the two values in its environment (ionice and nice no longer run in front of it holding them).
if ! { ionice -c3 -p $$ >/dev/null 2>&1 && renice -n 15 -p $$ >/dev/null 2>&1; }; then
  refuse "cannot lower this script's priority"
fi

bc_repo='' bc_pass='' seen_repo=0 seen_pass=0
export -n bc_repo bc_pass
literal() { # the value of one accepted form, on stdout; status 1 for any other form
  local v=$1 bare='^[^][:space:]"'"'"'$`\\#;&|<>()~{}*?!]+$' sq="^'[^']*'\$" dq='^"[^"$`\\]*"$'
  if [[ $v =~ $sq ]]; then v=${v#\'}; printf '%s' "${v%\'}"
  elif [[ $v =~ $dq ]]; then v=${v#\"}; printf '%s' "${v%\"}"
  elif [[ $v =~ $bare ]]; then printf '%s' "$v"
  else return 1; fi
}
comment='^[[:space:]]*#' blank='^[[:space:]]*$'
# The two exports are read only from the script's leading block, which holds nothing but comments, blank lines,
# `set` with -e, -u or -o pipefail, and assignments whose whole value is one literal in the strict form above (so no
# command, no substitution, no `;`, no quote left open). This is textual: it does not prove that bash would run
# those assignments (a readonly name can still stop the script; see BOUND). The block ends at the first other line. After it, a line that so much as names BORG_ refuses the
# script (an export, an unset, a read, a quoted spelling): the backup script's body never needs to. This is a
# textual check, not a model of bash: see BOUND in the header.
set_ok='^set( -[eu]+| -o pipefail| -[eu]+o pipefail)+$'
assign='^(export )?([[:alpha:]_][[:alnum:]_]*)=(.*)$'
in_head=1
while IFS= read -r line || [ -n "$line" ]; do
  [[ $line =~ $comment || $line =~ $blank ]] && continue
  if [[ $in_head -eq 1 && $line =~ $set_ok ]]; then
    continue
  fi
  if [[ $in_head -eq 1 && $line =~ $assign ]]; then
    a_exp=${BASH_REMATCH[1]} a_name=${BASH_REMATCH[2]} a_val=${BASH_REMATCH[3]}
    if a_lit=$(literal "$a_val"); then
      case $a_name in
        BORG_REPO)
          [ -n "$a_exp" ] || refuse "the backup script sets the repository without export"
          [ "$seen_repo" -eq 0 ] || refuse "the backup script sets the repository more than once"
          bc_repo=$a_lit seen_repo=1 ;;
        BORG_PASSPHRASE)
          [ -n "$a_exp" ] || refuse "the backup script sets the passphrase without export"
          [ "$seen_pass" -eq 0 ] || refuse "the backup script sets the passphrase more than once"
          bc_pass=$a_lit seen_pass=1 ;;
      esac
      continue
    fi
    [[ $a_name == BORG_REPO || $a_name == BORG_PASSPHRASE ]] && refuse "unsupported form of the $a_name line"
  fi
  in_head=0
  [[ $line == *BORG_* ]] && refuse "the backup script names BORG_ after its leading block of assignments"
done < "$BORG_ENV_SCRIPT"
unset line a_exp a_name a_val a_lit
[ -n "$bc_repo" ] || refuse "the backup script names no repository"
[ "$seen_pass" -eq 1 ] || refuse "the backup script has no passphrase line"  # its value may be empty (no passphrase)

# One borg call: the two values in its environment only, idle I/O, no stdin, its stderr dropped.
borg_run() { BORG_REPO=$bc_repo BORG_PASSPHRASE=$bc_pass borg "$@" </dev/null 2>/dev/null; }

# Run "borg ... | python3 PARSER" and print the parser's output only when both exited 0.
# Status: borg's when it failed, 65 when the parser did; nothing printed then.
piped() { # parser-source, borg args...
  local parser=$1 out; shift
  out=$(borg_run "$@" | COPY_RE=$COPY_RE python3 -I -c "$parser" 2>/dev/null
        s=("${PIPESTATUS[@]}"); [ "${s[0]}" -eq 0 ] || exit "${s[0]}"; [ "${s[1]}" -eq 0 ] || exit 65)
  local st=$?
  [ "$st" -eq 0 ] || return "$st"
  printf '%s' "$out"
}
fail() { echo "borg-census: $1 failed (rc $2); no output" >&2; exit "$2"; }

NAMES_PY='
import json, sys
try:
    rows = []
    for a in json.load(sys.stdin)["archives"]:
        s = a["stats"]
        rows.append("%s\t%s\t%d\t%d\n" % (a["name"], a["start"], int(s["original_size"]), int(s["deduplicated_size"])))
except Exception:
    sys.exit(65)
sys.stdout.write("".join(rows))'

ARCHIVES_PY='
import json, re, sys
try:
    names = [a["name"] for a in json.load(sys.stdin)["archives"]]
except Exception:
    sys.exit(65)
if any(not isinstance(n, str) or not re.fullmatch(r"[A-Za-z0-9._:+@-]+", n) for n in names):
    sys.exit(65)
sys.stdout.write("".join(n + "\n" for n in names))'

COUNT_PY='
import json, os, re, sys
rx = re.compile(os.environ["COPY_RE"], re.DOTALL)
n = total = 0
try:
    for raw in sys.stdin.buffer:
        item = json.loads(raw)
        path, size = item["path"], item.get("size", 0)
        if not isinstance(path, str) or type(size) is not int or size < 0:
            sys.exit(65)
        if rx.fullmatch(path):
            n += 1
            total += size
except Exception:
    sys.exit(65)
sys.stdout.write("%d\t%d\n" % (n, total))'

if [ "$mode" = names ]; then
  out=$(piped "$NAMES_PY" info --json --glob-archives '*') || fail "the archive summary" $?
  printf '%s\n' "$out"
  exit 0
fi

archives=$(piped "$ARCHIVES_PY" list --json) || fail "the archive list" $?
result=''
while IFS= read -r archive; do
  [ -n "$archive" ] || continue
  nums=$(piped "$COUNT_PY" list --json-lines "::$archive") || fail "an archive listing" $?
  result+="$archive	$nums"$'\n'
done <<< "$archives"
printf '%s' "$result"
exit 0

#!/usr/bin/env bash
# perturb-caller-guard.sh: by hand, not under tests/run.sh. One mutation per rule of the caller guard in bw-wrapper.sh,
# each applied to a COPY of the wrapper; tests/caller-guard.sh run against that copy must go red on every one. A mutant
# whose text is not found exactly once ("NOT APPLIED") tests nothing and fails the runner like a survivor does.
# Exit 0 only when the unmutated copy is green and every mutant is killed. No vault, no real CLI, fixtures only.
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"
W=$(mktemp -d "${XDG_RUNTIME_DIR:-$HOME}/vg-perturb.XXXXXX") || exit 1; trap 'rm -rf "${W:?}"' EXIT
SRC="$R/bw-wrapper.sh"
cat > "$W/mut.py" <<'PYEOF'
import sys
src_path, out_path, old, new = sys.argv[1:5]
src = open(src_path).read()
if src.count(old) != 1:
    print("NOT APPLIED (%d matches)" % src.count(old)); sys.exit(3)
open(out_path, "w").write(src.replace(old, new))
PYEOF
suite() { bash "$R/tests/caller-guard.sh" "$1" > "$W/out" 2>&1; }
cp "$SRC" "$W/base.sh"; suite "$W/base.sh"; brc=$?
echo "baseline: rc=$brc $(grep -c '^ok' "$W/out") ok"
[ "$brc" = 0 ] || { echo "FAIL: the unmutated copy is not green"; grep '^FAIL' "$W/out" | head; exit 1; }
red=0; bad=0
m() {   # name old new
  python3 -I "$W/mut.py" "$SRC" "$W/m.sh" "$2" "$3" > "$W/mo" || { echo "$1: $(cat "$W/mo")"; bad=$((bad + 1)); return; }
  if suite "$W/m.sh"; then echo "$1: GREEN (survived)"; bad=$((bad + 1)); else echo "$1: red ($(grep -m1 '^FAIL' "$W/out" | cut -c1-140))"; red=$((red + 1)); fi
}
m M01-terminal-check-always-passes  'if [ -t 0 ] || [ -t 2 ]; then return 0; fi' 'if true; then return 0; fi'
m M02-stdin-terminal-ignored        'if [ -t 0 ] || [ -t 2 ]; then return 0; fi' 'if [ -t 2 ]; then return 0; fi'
m M03-stdout-counts-not-stderr      'if [ -t 0 ] || [ -t 2 ]; then return 0; fi' 'if [ -t 0 ] || [ -t 1 ]; then return 0; fi'
m M04-not-yes-means-local           'if [ "$remote" = no ]; then :' 'if [ "$remote" != yes ]; then :'
m M05-remote-list-not-read          'vg_in_list "$rhost" "${REMOTE_CALLERS_OK:-}"' 'true'
m M06-env-lists-kept                'REMOTE_CALLERS_OK="" CALLER_UNITS_OK="" CALLER_GUARD=""' ':'
m M07-unit-any-place-under-manager  '[[ "$cg" =~ ^/user\.slice/user-$UID\.slice/user@$UID\.service/[^/]+\.slice/[^/]+$ ]] || return 1' '[[ "$cg" == */user@"$UID".service/* ]] || return 1'
m M07b-unit-path-not-checked        '[[ "$cg" =~ ^/user\.slice/user-$UID\.slice/user@$UID\.service/[^/]+\.slice/[^/]+$ ]] || return 1' ':'
m M08-unit-list-not-read            'vg_in_list "$unit" "${CALLER_UNITS_OK:-}"' 'true'
m M09-ssh-signal-off                'if [ -n "$src" ] && ! vg_in_list' 'if false && ! vg_in_list'
m M10-unset-id-asks-loginctl        '""|4294967295|*[!0-9]*)' '""|*[!0-9]*)'
m M11-any-guard-value-logs-only     '[ "${CALLER_GUARD:-}" = log ] && return 0' '[ -n "${CALLER_GUARD:-}" ] && return 0'
m M12-no-line-written               'umask 077; printf "%s\n" "$line" >> "$log"'"'"' _ "$rt" "$msg"' 'umask 077; :'"'"' _ "$rt" "$msg"'
m M13-line-not-cleaned              'msg=${msg//[^A-Za-z0-9 ._@:=+-]/_}; ' ''
m M14-guard-not-called              $'# <<< caller_guard\nvg_caller_guard\n' $'# <<< caller_guard\n'
m M15-refusal-returns               $'    exit 77\n}' $'    return 0\n}'
m M16-loginctl-from-path            '__vg_loginctl=/usr/bin/loginctl' '__vg_loginctl=loginctl'
m M17-list-prefix-match             'for w in "${ws[@]}"; do [ "$w" = "$x" ] && return 0; done' 'for w in "${ws[@]}"; do [[ -n "$w" && "$x" == "$w"* ]] && return 0; done'
m M18-log-symlink-followed          $'log="$rt/vault-refused.log"\n        [ -d "$rt" ] || exit 0\n        [ -L "$log" ] && exit 0\n' $'log="$rt/vault-refused.log"\n        [ -d "$rt" ] || exit 0\n'
m M19-manager-class-as-user         'user|user-early)' 'user|user-early|manager)'
m M20-state-not-read                'if [ "$state" != active ] && [ "$state" != online ]; then why=closing-session' 'if false; then why=closing-session'
m M21-online-refused                ' && [ "$state" != online ]; then why=closing-session' '; then why=closing-session'
m M22-no-class-as-user              'user|user-early)' 'user|user-early|"")'
m M23-unknown-class-allowed         '*) why=unknown-session ;;' '*) : ;;'
m M24-manager-remote-not-refused    $'if [ "$remote" = yes ]; then why=remote-session\n                        elif vg_unit_ok' $'if false; then why=remote-session\n                        elif vg_unit_ok'
m M25-manager-unit-not-checked      'elif vg_unit_ok; then :' 'elif true; then :'
m M26-no-session-unit-not-checked   'vg_unit_ok || why=no-session ;;' 'true || why=no-session ;;'
m M27-transient-allowed             '[ "$tr" = no ] && ' ''
m M28-run-fragment-allowed          ' && "$frag" != /run/*' ''
m M29-no-fragment-allowed           '"$frag" == /* && ' ''
m M30-cgroup-not-compared           '[ "$cgp" = "$cg" ] && ' ''
m M31-inactive-allowed              ' && [ "$act" = active ]' ''
m M32-systemctl-from-path           '__vg_systemctl=/usr/bin/systemctl' '__vg_systemctl=systemctl'
m M33-unit-name-not-after-dashdash  '-p ActiveState -- "$unit"' '-p ActiveState "$unit"'
# No mutant for systemctl's own failure (`|| return 1` after it): with no output every field is empty, and an empty
# ControlGroup never equals the caller's, so the unit is refused with or without it.
# No mutant for `[ -n "$rhost" ]`: vg_in_list never yields an empty word (read -a drops them), so an empty RemoteHost
# matches no list with or without it; the check stays as a plain statement of the rule.
echo "mutants: $red red, $bad survived or not applied"
[ "$bad" = 0 ]

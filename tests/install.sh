#!/usr/bin/env bash
# install.sh / uninstall.sh against a temp HOME and a temp checkout. Neither the CLI nor the wrapper is ever executed:
# files are only hashed, stat'ed and their links read.
#   tests/install.sh
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"; fails=0
bad() { echo "FAIL: $*"; fails=$((fails+1)); }; ok() { echo "ok:   $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
REALHOME="$HOME"
T="$(mktemp -d)"; trap 'rm -rf "${T:?}"' EXIT
mkdir -p "$T/bin" "$T/run" "$T/repo"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/secret-tool"; chmod +x "$T/bin/secret-tool"   # uninstall never reaches the keyring

cp "$R/install.sh" "$R/uninstall.sh" "$R/bw-wrapper.sh" "$T/repo/"
g() { git -C "$T/repo" -c user.email=t@t -c user.name=t -c core.hooksPath=/dev/null "$@"; }
g init -q && g add -A && g commit -qm seed
WANT="$(g cat-file blob HEAD:bw-wrapper.sh | sha256sum)"

inenv() { env HOME="$H" XDG_RUNTIME_DIR="$T/run" PATH="$T/bin:/usr/bin:/bin" VAULT_GATE_NO_HOOK=1 VAULT_GATE_FROM_CLAUDE=1 \
  bash "$T/repo/$1" > "$T/out" 2>&1; RC=$?; }
newhome() { H="$T/home.$1"; mkdir -p "$H/.local/bin"; COPY="$H/.local/lib/vault-gate/bw"; LINK="$H/.local/bin/bw"; }
digest() { sha256sum < "$1"; }

# the synced roots of a host whose home is $1: the two the fleet always syncs, and every folder in its Syncthing config
synced_roots() {
  printf '%s\n' "$1/Projects" "$1/.claude"
  local c; for c in "$1/.local/state/syncthing/config.xml" "$1/.config/syncthing/config.xml"; do
    [ -f "$c" ] || continue
    python3 -I -c 'import sys, xml.etree.ElementTree as E
for f in E.parse(sys.argv[1]).getroot().findall("folder"):
    p = f.get("path", "")
    print(sys.argv[2] + p[1:] if p == "~" or p.startswith("~/") else p)' "$c" "$1" || echo /   # unreadable: assume all
  done
}
# true when path $1 lies in (or resolves into) a synced root of the host whose home is $2
under_synced_root() {
  local p r; p="$(realpath -m "$1")"
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    r="$(realpath -m "$r")"
    case "$p/" in "${r%/}"/*) return 0 ;; esac
  done < <(synced_roots "$2")
  return 1
}

# positive controls: the checker sees each kind of root
mkdir -p "$T/fake/.config/syncthing"
printf '<configuration><folder id="a" path="~/.local"/><folder id="b" path="/srv/shared"/></configuration>\n' > "$T/fake/.config/syncthing/config.xml"
check "checker: ~/Projects counts" 'under_synced_root "$T/fake/Projects/vault-gate/bw-wrapper.sh" "$T/fake"'
check "checker: a config.xml folder under home counts" 'under_synced_root "$T/fake/.local/lib/vault-gate/bw" "$T/fake"'
check "checker: an absolute config.xml folder counts" 'under_synced_root /srv/shared/x "$T/fake"'
check "checker: a path in no root does not" '! under_synced_root /opt/x "$T/fake"'

newhome fresh; inenv install.sh
check "install: exit 0" '[ $RC -eq 0 ]'
check "install: ~/.local/bin/bw points at the installed copy" '[ "$(readlink "$LINK")" = "$COPY" ]'
check "install: the copy is a regular file, 0755 in a 0755 directory" '[ ! -L "$COPY" ] && [ "$(stat -c %a "$COPY")" = 755 ] && [ "$(stat -c %a "${COPY%/*}")" = 755 ]'
check "install: the copy is the committed wrapper" '[ "$(digest "$COPY")" = "$WANT" ]'
check "install: its sha256 is recorded" '[ "$(cd "${COPY%/*}" && sha256sum -c --quiet bw.sha256 2>&1)" = "" ] && grep -q "${WANT%% *}" "$COPY.sha256"'
# the same place under the REAL home of the host running this, against that host's own Syncthing folders
REL="$(readlink "$LINK")"; REL="${REL#"$H"/}"
check "the installed path is under no synced root of this host ($REL)" '[ "$REL" = .local/lib/vault-gate/bw ] && ! under_synced_root "$REALHOME/$REL" "$REALHOME"'

inenv install.sh
check "again: exit 0, same link, same copy, nothing left behind" '[ $RC -eq 0 ] && [ "$(readlink "$LINK")" = "$COPY" ] && [ "$(digest "$COPY")" = "$WANT" ] && [ "$(ls -A "${COPY%/*}" | wc -l)" = 2 ]'

# the working file changed under the checkout (what a synced tree can do)
echo '# edited elsewhere' >> "$T/repo/bw-wrapper.sh"
inenv install.sh
check "uncommitted wrapper: refused, the installed copy unchanged" '[ $RC -ne 0 ] && [ "$(digest "$COPY")" = "$WANT" ]'
newhome dirty; inenv install.sh
check "uncommitted wrapper, first install: nothing at all written" '[ $RC -ne 0 ] && [ -z "$(find "$H" ! -type d)" ] && [ ! -e "$H/.config" ] && [ ! -e "$H/.claude" ]'
g checkout -q -- bw-wrapper.sh

newhome foreign; printf 'mine\n' > "$LINK"; inenv install.sh
check "a non-symlink ~/.local/bin/bw is left alone" '[ $RC -eq 0 ] && [ ! -L "$LINK" ] && [ "$(cat "$LINK")" = mine ]'
inenv uninstall.sh
check "uninstall leaves it too, and removes the copy" '[ $RC -eq 0 ] && [ "$(cat "$LINK")" = mine ] && [ ! -e "$COPY" ]'

newhome legacy; ln -s "$T/repo/bw-wrapper.sh" "$LINK"; inenv install.sh
check "an older install's link into the checkout is repointed" '[ $RC -eq 0 ] && [ "$(readlink "$LINK")" = "$COPY" ]'
inenv uninstall.sh
check "uninstall: link, copy, record and directory gone" '[ $RC -eq 0 ] && [ ! -L "$LINK" ] && [ ! -e "${COPY%/*}" ]'
check "uninstall: the checkout's wrapper is untouched" '[ "$(digest "$T/repo/bw-wrapper.sh")" = "$WANT" ]'
inenv uninstall.sh
check "uninstall again: exit 0" '[ $RC -eq 0 ]'

newhome linkdir; mkdir -p "$H/.local/lib" "$H/Projects/x"; ln -s "$H/Projects/x" "$H/.local/lib/vault-gate"; inenv install.sh
check "an install directory that is a link elsewhere: refused, nothing written there" '[ $RC -ne 0 ] && [ -z "$(ls -A "$H/Projects/x")" ] && [ ! -L "$LINK" ]'

newhome linkfile; mkdir -p "$H/.local/lib/vault-gate"; echo keep > "$T/victim"; ln -s "$T/victim" "$COPY"; inenv install.sh
check "a link at the installed path is replaced, its target untouched" '[ $RC -eq 0 ] && [ ! -L "$COPY" ] && [ "$(cat "$T/victim")" = keep ]'

newhome linktodir; mkdir -p "$H/.local/lib/vault-gate" "$H/Projects/y"; ln -s "$H/Projects/y" "$COPY"; inenv install.sh
check "a link to a directory at the installed path: replaced, nothing moved into the directory" '[ $RC -eq 0 ] && [ ! -L "$COPY" ] && [ -f "$COPY" ] && [ -z "$(ls -A "$H/Projects/y")" ]'

echo "$fails failure(s)"; [ "$fails" -eq 0 ]

#!/usr/bin/env bash
# install.sh / uninstall.sh against a temp HOME and a temp checkout. Neither the CLI nor the wrapper is ever executed:
# files are only hashed, stat'ed and their links read.
#   tests/install.sh
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"; fails=0
bad() { echo "FAIL: $*"; fails=$((fails+1)); }; ok() { echo "ok:   $*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
REALHOME="$HOME"
umask 022
# the installer refuses a HOME under a /tmp-style directory, so the fake ones live in the runtime dir (or HOME)
T="$(mktemp -d "${XDG_RUNTIME_DIR:-$HOME}/vg-test.XXXXXX")"; STICKY="$(mktemp -d /tmp/vg-sticky.XXXXXX)"
trap 'rm -rf "${T:?}" "${STICKY:?}"' EXIT
mkdir -p "$T/bin" "$T/run" "$T/repo"
printf '#!/bin/sh\nexit 0\n' > "$T/bin/secret-tool"; chmod +x "$T/bin/secret-tool"   # uninstall never reaches the keyring

printf '#!/bin/sh\necho familiar\n' > "$T/bin/hostname"
cat > "$T/bin/ssh" <<EOF
#!/usr/bin/env bash
while [ "\$1" = -o ]; do shift 2; done
echo "\$1" >> "$T/ssh.calls"
[ -d "$T/hosts/\$1" ] || exit 255
HOME="$T/hosts/\$1" bash -c "\$2"
EOF
chmod +x "$T/bin/hostname" "$T/bin/ssh"
cp "$R/install.sh" "$R/uninstall.sh" "$R/bw-wrapper.sh" "$R"/vault-gate.sh "$R"/vault-gate-match.py "$R"/vault-unlock.sh \
  "$R"/vault-unlock-inline.sh "$R"/vault-login.sh "$R"/check-cli-state.sh "$R"/cli-lock.sh "$T/repo/"
cp -r "$R/systemd" "$T/repo/"
printf '#!/bin/sh\necho "$@" >> "%s/systemctl.calls"\n' "$T" > "$T/bin/systemctl"; chmod +x "$T/bin/systemctl"   # never the real user manager
[ ! -f "$R/install-paths.sh" ] || cp "$R/install-paths.sh" "$T/repo/"   # only an older installer has one
g() { git -C "$T/repo" -c user.email=t@t -c user.name=t -c core.hooksPath=/dev/null "$@"; }
g init -q && g add -A && g commit -qm seed
WANT="$(g cat-file blob HEAD:bw-wrapper.sh | sha256sum)"

# hosts: katana and serialhub with the committed files; this host's own copies come from a plain install
fleet() {
  rm -rf "${T:?}/hosts" "${T:?}/ssh.calls"
  local h f
  for h in katana serialhub; do
    mkdir -p "$T/hosts/$h/.local/lib/vault-gate"
    for f in vault-gate.sh vault-gate-match.py vault-unlock.sh vault-unlock-inline.sh vault-login.sh; do
      g cat-file blob "HEAD:$f" > "$T/hosts/$h/.local/lib/vault-gate/$f"
    done
    g cat-file blob HEAD:bw-wrapper.sh > "$T/hosts/$h/.local/lib/vault-gate/bw"
    chmod 755 "$T/hosts/$h/.local/lib/vault-gate/"*   # as install.sh leaves them
    mkdir -p "$T/hosts/$h/.local/state/syncthing"   # each host's own Syncthing roots: ~/Projects only
    echo '<configuration><folder path="~/Projects"/></configuration>' > "$T/hosts/$h/.local/state/syncthing/config.xml"
  done
}
# inenv SCRIPT [VAR=value ...]
inenv() { local s="$1"; shift; env -u VAULT_GATE_SYNC_ROOTS_OK HOME="$H" XDG_RUNTIME_DIR="$T/run" PATH="$T/bin:/usr/bin:/bin" \
  VAULT_GATE_NO_HOOK=1 VAULT_GATE_FROM_CLAUDE=1 "$@" bash "$T/repo/$s" > "$T/out" 2>&1; RC=$?; }
# roots FOLDER...: the fake host's Syncthing config (its <defaults> folder is "~", which shares nothing)
roots() { mkdir -p "$H/.local/state/syncthing"
  { echo '<configuration><defaults><folder path="~"/></defaults>'; local r; for r in "$@"; do echo "<folder path=\"$r\"/>"; done; echo '</configuration>'; } \
    > "$H/.local/state/syncthing/config.xml"; }
newhome() { H="$T/home.$1"; mkdir -p "$H/.local/bin"; COPY="$H/.local/lib/vault-gate/bw"; LINK="$H/.local/bin/bw"; roots '~/Projects'; }
synced() { roots '~/Projects' '~/.claude'; }
# nothing of the install exists under $H
untouched() { [ ! -e "$COPY" ] && [ ! -L "$LINK" ] && [ ! -e "$H/.config" ] && [ ! -e "$H/.claude" ]; }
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
check "again: exit 0, same link, same copy, nothing left behind" '[ $RC -eq 0 ] && [ "$(readlink "$LINK")" = "$COPY" ] && [ "$(digest "$COPY")" = "$WANT" ] && [ "$(ls -A "${COPY%/*}" | wc -l)" = 9 ]'

# the working file changed under the checkout (what a synced tree can do)
echo '# edited elsewhere' >> "$T/repo/bw-wrapper.sh"
inenv install.sh
check "uncommitted wrapper: refused, the installed copy unchanged" '[ $RC -ne 0 ] && [ "$(digest "$COPY")" = "$WANT" ]'
newhome dirty; inenv install.sh
check "uncommitted wrapper, first install: nothing at all written" '[ $RC -ne 0 ] && untouched'
g checkout -q -- bw-wrapper.sh

newhome foreign; printf 'mine\n' > "$LINK"; inenv install.sh
check "a foreign file at ~/.local/bin/bw: install fails, writes nothing" '[ $RC -ne 0 ] && [ "$(cat "$LINK")" = mine ] && [ ! -e "$COPY" ] && [ ! -e "$H/.claude" ] && grep -q "not vault-gate.s" "$T/out"'
inenv uninstall.sh
check "uninstall leaves it too" '[ $RC -eq 0 ] && [ "$(cat "$LINK")" = mine ]'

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

# the synced folders, as this host's config lists them
for root in '~/.local' '~/.local/lib' '~/.local/bin' '~'; do
  newhome "synced$((n=${n:-0}+1))"; roots '~/Projects' "$root"; inenv install.sh
  check "a synced folder $root: refused, nothing written" '[ $RC -ne 0 ] && grep -q "inside the synced folder" "$T/out" && untouched'
done
newhome noconfig; rm -r "$H/.local/state"; inenv install.sh
check "no Syncthing config: refused, nothing written" '[ $RC -ne 0 ] && grep -q "synced folders are unknown" "$T/out" && untouched'
inenv install.sh VAULT_GATE_SYNC_ROOTS_OK="this host runs no Syncthing"
check "no config, with a stated reason: installs and prints the reason" '[ $RC -eq 0 ] && [ -f "$COPY" ] && grep -q "this host runs no Syncthing" "$T/out"'
newhome badconfig; echo '<configuration><folder' > "$H/.local/state/syncthing/config.xml"; inenv install.sh VAULT_GATE_SYNC_ROOTS_OK=x
check "an unreadable config: refused even with a reason" '[ $RC -ne 0 ] && untouched'

# the destination chain
newhome gwlib; mkdir -p "$H/.local/lib"; chmod g+w "$H/.local/lib"; inenv install.sh
check "a group-writable ancestor: refused, nothing written" '[ $RC -ne 0 ] && grep -q "group- or world-writable" "$T/out" && untouched'
newhome gwbin; chmod g+w "$H/.local/bin"; inenv install.sh
check "a group-writable ~/.local/bin: refused" '[ $RC -ne 0 ] && untouched'
newhome wwhome; chmod o+w "$H"; inenv install.sh
check "a world-writable HOME: refused" '[ $RC -ne 0 ] && untouched'
newhome linklocal; mv "$H/.local" "$H/real-local"; ln -s "$H/real-local" "$H/.local"; inenv install.sh
check "a symlinked ancestor: refused, nothing written through it" '[ $RC -ne 0 ] && grep -q "is a symlink" "$T/out" && [ ! -e "$H/real-local/lib" ]'
newhome otherowner; mkdir -p "$H/.local/lib" "$T/otherbin"
printf '#!/bin/sh\nfor a; do p=$a; done\ncase "$p" in */.local/lib) echo "12345 755";; *) exec /usr/bin/stat "$@";; esac\n' > "$T/otherbin/stat"; chmod +x "$T/otherbin/stat"
inenv install.sh PATH="$T/otherbin:$T/bin:/usr/bin:/bin"
check "an ancestor owned by someone else: refused" '[ $RC -ne 0 ] && grep -q "neither root nor this user" "$T/out" && untouched'
newhome umask; rmdir "$H/.local/bin"; ( umask 002; inenv install.sh; exit $RC ); RC=$?
check "under umask 002 the directories it makes are 0755" '[ $RC -eq 0 ] && [ "$(stat -c %a "$H/.local/bin" "$H/.local/lib" "${COPY%/*}" | sort -u)" = 755 ]'

# the record is never written through a link
newhome record; mkdir -p "${COPY%/*}"; echo precious > "$T/victim.rc"; ln -s "$T/victim.rc" "$COPY.sha256"; inenv install.sh
check "a link at bw.sha256: replaced by a file, its target intact" '[ $RC -eq 0 ] && [ "$(cat "$T/victim.rc")" = precious ] && [ -f "$COPY.sha256" ] && [ ! -L "$COPY.sha256" ]'

newhome foreignlink; ln -s /usr/bin/true "$LINK"; inenv install.sh
check "a link to something else at ~/.local/bin/bw: install fails, writes nothing" '[ $RC -ne 0 ] && [ "$(readlink "$LINK")" = /usr/bin/true ] && [ ! -e "$COPY" ]'
inenv uninstall.sh
check "and uninstall leaves it" '[ $RC -eq 0 ] && [ "$(readlink "$LINK")" = /usr/bin/true ]'

# uninstall removes only what is provably its own
newhome unlinkdir; mkdir -p "$H/.local/lib" "$H/other"; echo a > "$H/other/bw"; echo b > "$H/other/bw.sha256"; ln -s "$H/other" "${COPY%/*}"; inenv uninstall.sh
check "uninstall through a linked directory: refused, the files there intact" '[ $RC -ne 0 ] && [ "$(cat "$H/other/bw")" = a ] && [ "$(cat "$H/other/bw.sha256")" = b ]'
newhome changed; inenv install.sh; echo '# someone changed it' >> "$COPY"; inenv uninstall.sh
check "uninstall keeps a copy that no longer matches its record" '[ $RC -eq 0 ] && [ -f "$COPY" ] && [ -f "$COPY.sha256" ] && grep -q "skipped" "$T/out"'
newhome links; inenv install.sh; ln -sfn /usr/bin/true "$H/.claude/scripts/vault-login.sh"; inenv uninstall.sh
check "uninstall removes its script links and keeps the one repointed elsewhere" '[ $RC -eq 0 ] && [ "$(ls -A "$H/.claude/scripts")" = vault-login.sh ]'

# above HOME too: whoever can write a parent can swap the whole HOME
under() { H="$1/home"; mkdir -p "$H/.local/bin"; COPY="$H/.local/lib/vault-gate/bw"; LINK="$H/.local/bin/bw"; roots '~/Projects'; }
under "$T/wparent"; chmod g+w "$T/wparent"; inenv install.sh
check "a HOME under a group-writable parent: refused, nothing written" '[ $RC -ne 0 ] && grep -q "group- or world-writable" "$T/out" && untouched'
inenv uninstall.sh
check "and uninstall refuses there" '[ $RC -ne 0 ] && grep -q "nothing removed" "$T/out"'
under "$STICKY"; inenv install.sh
check "a HOME under a sticky /tmp: refused" '[ $RC -ne 0 ] && untouched'

# the two embedded copies of the chain check are one text
helper() { sed -n '/^# >>> chain_safe/,/^# <<< chain_safe/p' "$T/repo/$1"; }
check "install.sh and uninstall.sh carry the same chain check" '[ -n "$(helper install.sh)" ] && [ "$(helper install.sh)" = "$(helper uninstall.sh)" ]'
# nothing else from the working tree runs before the commit check: a planted helper is not loaded
newhome planted; printf 'touch "%s/planted-ran"\nchain_safe() { :; }\n' "$T" > "$T/repo/install-paths.sh"; inenv install.sh
check "a helper file planted in the checkout is never run" '[ $RC -eq 0 ] && [ ! -e "$T/planted-ran" ]'
rm -f "$T/repo/install-paths.sh"

# a link that only shares the wrapper's file name is someone else's
newhome samename; mkdir -p "$T/elsewhere"; echo other > "$T/elsewhere/bw-wrapper.sh"; ln -s "$T/elsewhere/bw-wrapper.sh" "$LINK"; inenv install.sh
check "a link to another bw-wrapper.sh: install fails and leaves it" '[ $RC -ne 0 ] && [ "$(readlink "$LINK")" = "$T/elsewhere/bw-wrapper.sh" ] && [ ! -e "$COPY" ]'
inenv uninstall.sh
check "and uninstall leaves it" '[ $RC -eq 0 ] && [ "$(readlink "$LINK")" = "$T/elsewhere/bw-wrapper.sh" ]'

# uninstall: the other places it touches
BEGIN='# >>> vault-gate PATH (added by ~/Projects/vault-gate/install.sh) >>>'
rc_with_block() { printf 'keep-before\n%s\nexport X=1\n# <<< vault-gate PATH <<<\nkeep-after\n' "$BEGIN" > "$1"; }
HOOKS='{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"bash vault-gate.sh"}]}]}}'

newhome claude; inenv install.sh; mv "$H/.claude" "$H/real-claude"; ln -s "$H/real-claude" "$H/.claude"; inenv uninstall.sh
check "a linked .claude: uninstall refuses and removes nothing" '[ $RC -ne 0 ] && [ -L "$H/real-claude/scripts/vault-gate.sh" ] && [ -f "$COPY" ] && [ -L "$LINK" ]'

newhome config; inenv install.sh; printf 'touch "%s/config-ran"\nSTORAGE=keyring\n' "$T" > "$H/.config/vault-gate/config"; inenv uninstall.sh
check "a config holding commands is not executed" '[ $RC -eq 0 ] && [ ! -e "$T/config-ran" ] && [ ! -e "$COPY" ]'

newhome rcfiles; rc_with_block "$H/.bashrc"; chmod 600 "$H/.bashrc"; rc_with_block "$T/dotfiles.profile"; ln -s "$T/dotfiles.profile" "$H/.profile"
mkdir -p "$H/.claude"; printf '%s' "$HOOKS" > "$H/.claude/settings.local.json"; inenv uninstall.sh
check "a plain rc file loses the block and keeps its mode" '[ $RC -eq 0 ] && [ "$(cat "$H/.bashrc")" = "$(printf "keep-before\nkeep-after")" ] && [ "$(stat -c %a "$H/.bashrc")" = 600 ]'
check "a linked rc file and its target are left alone" '[ -L "$H/.profile" ] && grep -qF "$BEGIN" "$T/dotfiles.profile"'
check "the hook leaves a plain settings.local.json" '! grep -q vault-gate "$H/.claude/settings.local.json" && grep -q PreToolUse "$H/.claude/settings.local.json"'
newhome settingslink; mkdir -p "$H/.claude"; printf '%s' "$HOOKS" > "$T/victim.json"; ln -s "$T/victim.json" "$H/.claude/settings.local.json"; inenv uninstall.sh
check "a linked settings.local.json is not written through" '[ $RC -eq 0 ] && [ "$(cat "$T/victim.json")" = "$HOOKS" ] && [ -L "$H/.claude/settings.local.json" ]'

HELPERS="vault-gate.sh vault-gate-match.py vault-unlock.sh vault-unlock-inline.sh vault-login.sh"
for_all_links() { local f; for f in $HELPERS bw; do [ "$(readlink "$H/.claude/scripts/$f")" = "$H/.local/lib/vault-gate/$f" ] || return 1; done; }
# install's own writes: no linked directory or file is written through, and no planted module runs
hooked() { inenv install.sh VAULT_GATE_NO_HOOK=; }
SET='{"model":"x","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"keep-me"}]}]}}'
nothing() { [ ! -e "$COPY" ] && [ ! -L "$LINK" ] && [ ! -e "$H/.config/vault-gate/config" ]; }

newhome jsonplant; mkdir -p "$T/cwd"; printf 'open("%s/json-ran","w").close()\nraise SystemExit(0)\n' "$T" > "$T/cwd/json.py"
pushd "$T/cwd" >/dev/null; hooked; popd >/dev/null
check "a json.py in the current directory is not run by hook registration" '[ $RC -eq 0 ] && [ ! -e "$T/json-ran" ] && grep -q "vault-gate.sh" "$H/.claude/settings.local.json"'
check "the registered command keeps its own expansions" 'python3 -I -c "import json,sys; c=json.load(open(sys.argv[1]))[\"hooks\"][\"PreToolUse\"][0][\"hooks\"][0][\"command\"]; sys.exit(0 if \"\$(cat)\" in c and \"\$HOME/.local/lib/vault-gate\" in c and \"\$L/vault-gate-match.py\" in c and \"\$(printf\" in c else 1)" "$H/.claude/settings.local.json"'

newhome dotclaude; mkdir -p "$T/dotclaude.real"; ln -s "$T/dotclaude.real" "$H/.claude"; hooked
check "a linked ~/.claude: refused, nothing written" '[ $RC -ne 0 ] && nothing && [ -z "$(ls -A "$T/dotclaude.real")" ]'
newhome dotconfig; mkdir -p "$T/dotconfig.real"; ln -s "$T/dotconfig.real" "$H/.config"; hooked
check "a linked ~/.config: refused, nothing written" '[ $RC -ne 0 ] && [ ! -e "$COPY" ] && [ -z "$(ls -A "$T/dotconfig.real")" ]'
newhome setlink; mkdir -p "$H/.claude"; printf '%s' "$SET" > "$T/set.victim"; ln -s "$T/set.victim" "$H/.claude/settings.local.json"; hooked
check "a linked settings file: refused, nothing written" '[ $RC -ne 0 ] && nothing && [ "$(cat "$T/set.victim")" = "$SET" ]'
inenv install.sh
check "a linked settings file that would not be written is no obstacle" '[ $RC -eq 0 ] && [ "$(cat "$T/set.victim")" = "$SET" ]'
newhome cfglink; mkdir -p "$H/.config/vault-gate"; ln -s "$T/cfg.victim" "$H/.config/vault-gate/config"; inenv install.sh
check "a linked config file: refused, its target not created" '[ $RC -ne 0 ] && [ ! -e "$T/cfg.victim" ] && [ ! -e "$COPY" ]'
newhome rclink; echo mine > "$T/rc.victim"; ln -s "$T/rc.victim" "$H/.bashrc"; inenv install.sh
check "a linked rc file: refused, nothing written" '[ $RC -ne 0 ] && nothing && [ "$(cat "$T/rc.victim")" = mine ]'
newhome rcsrc; : > "$H/.bashrc"; inenv install.sh; cp "$H/.bashrc" "$T/rc.current"
newhome rcdone; cp "$T/rc.current" "$T/rc.done"; before="$(cat "$T/rc.done")"; ln -s "$T/rc.done" "$H/.bashrc"; inenv install.sh
check "a linked rc file that already has the block is only read" '[ $RC -eq 0 ] && [ -L "$H/.bashrc" ] && [ "$(cat "$T/rc.done")" = "$before" ]'

newhome replace; echo mine > "$H/.bashrc"; chmod 600 "$H/.bashrc"; mkdir -p "$H/.claude"; printf '%s' "$SET" > "$H/.claude/settings.local.json"; chmod 640 "$H/.claude/settings.local.json"
ln "$H/.bashrc" "$T/rc.hard"; ln "$H/.claude/settings.local.json" "$T/set.hard"; hooked
check "the rc file is replaced by rename, mode kept" '[ $RC -eq 0 ] && [ "$(cat "$T/rc.hard")" = mine ] && grep -qF "$BEGIN" "$H/.bashrc" && [ "$(stat -c %a "$H/.bashrc")" = 600 ]'
check "settings are replaced by rename, mode and other keys kept" '[ "$(cat "$T/set.hard")" = "$SET" ] && [ "$(stat -c %a "$H/.claude/settings.local.json")" = 640 ] && grep -q keep-me "$H/.claude/settings.local.json" && grep -q vault-gate "$H/.claude/settings.local.json"'
check "no temporary file is left beside them" '[ -z "$(find "$H" -name ".vault-gate.*")" ]'

newhome umask002; old="$(umask)"; umask 002; inenv install.sh; rc1=$RC; inenv install.sh; umask "$old"
check "under umask 002 what install creates passes its own check on a second run" '[ $rc1 -eq 0 ] && [ $RC -eq 0 ]'

# the hook runs the installed copies, never the checkout or a synced path
HELPERS="vault-gate.sh vault-gate-match.py vault-unlock.sh vault-unlock-inline.sh vault-login.sh"
L() { printf '%s' "$H/.local/lib/vault-gate"; }
newhome helpers; hooked
check "every helper is a checked copy, 0755, and recorded" '( [ $RC -eq 0 ] && for f in $HELPERS; do [ ! -L "$(L)/$f" ] && [ "$(stat -c %a "$(L)/$f")" = 755 ] && [ "$(digest "$(L)/$f")" = "$(g cat-file blob HEAD:$f | sha256sum)" ] && grep -q "  $f\$" "$(L)/bw.sha256" || exit 1; done )'
check "no hook link points into the checkout" '( for f in $HELPERS; do [ "$(readlink "$H/.claude/scripts/$f")" = "$(L)/$f" ] || exit 1; done )'
cmd="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["PreToolUse"][0]["hooks"][0]["command"])' "$H/.claude/settings.local.json")"
# the hook names one directory (L=…) and runs two files from it: the matcher and the gate
paths="$(grep -oE '\$HOME/[^"\\ ]+' <<<"$cmd" | sed "s|^\$HOME|$H|")"; uses="$(grep -oE '\$L/[a-z.-]+' <<<"$cmd" | sort -u | tr '\n' ' ')"
check "the registered hook names the install directory, and runs the gate and the matcher from it, under no synced root" '( [ "$paths" = "$(L)" ] && [ "$uses" = "\$L/vault-gate-match.py \$L/vault-gate.sh " ] && for p in "$(L)/vault-gate.sh" "$(L)/vault-gate-match.py"; do [ -f "$p" ] && ! under_synced_root "$p" "$H" || exit 1; done )'
check "the gate takes its companions from beside itself when installed" 'grep -q "SCRIPTS=\"\$HOME/.local/lib/vault-gate\"" "$(L)/vault-gate.sh" && ! grep -v "^ *#" "$(L)/vault-gate.sh" | grep -q "\.claude/scripts/vault-"'
echo tamper >> "$(L)/vault-gate.sh"; inenv uninstall.sh
check "uninstall keeps a helper copy whose hash does not match, and the record" '[ $RC -eq 0 ] && grep -q tamper "$(L)/vault-gate.sh" && [ -f "$(L)/bw.sha256" ] && [ ! -e "$(L)/vault-login.sh" ]'
inenv install.sh
check "install replaces a tampered helper copy" '[ $RC -eq 0 ] && ! grep -q tamper "$(L)/vault-gate.sh"'
inenv uninstall.sh
check "uninstall removes every copy and link" '[ $RC -eq 0 ] && [ ! -e "$(L)" ] && [ -z "$(ls -A "$H/.claude/scripts")" ]'

newhome dirtyhelper; echo '# local edit' >> "$T/repo/vault-gate-match.py"; inenv install.sh; g checkout -q -- vault-gate-match.py
check "a helper that differs from HEAD: nothing installed, not even a partial copy" '[ $RC -ne 0 ] && [ ! -e "$H/.local/lib" ] && [ ! -e "$H/.claude" ]'

newhome oldlinks; mkdir -p "$H/.claude/scripts"; for f in $HELPERS; do ln -s "$T/repo/$f" "$H/.claude/scripts/$f"; done; inenv uninstall.sh
check "uninstall knows the older checkout links as ours" '[ $RC -eq 0 ] && [ -z "$(ls -A "$H/.claude/scripts")" ]'

# a synced ~/.claude: its links reach other hosts, so they change only on request
newhome shared; synced; mkdir -p "$H/.claude/scripts"; ln -s "$T/repo/vault-gate.sh" "$H/.claude/scripts/vault-gate.sh"
inenv install.sh VAULT_GATE_REPOINT_SHARED=
check "synced ~/.claude: copies installed, links untouched, and it says so" '[ $RC -eq 0 ] && [ -f "$(L)/vault-gate.sh" ] && [ "$(readlink "$H/.claude/scripts/vault-gate.sh")" = "$T/repo/vault-gate.sh" ] && [ "$(ls -A "$H/.claude/scripts")" = vault-gate.sh ] && grep -q "links were NOT changed" "$T/out"'
newhome unshared; roots '~/Projects'; inenv install.sh VAULT_GATE_REPOINT_SHARED=
check "an unsynced ~/.claude: links point at the copies" '[ $RC -eq 0 ] && [ "$(readlink "$H/.claude/scripts/vault-gate.sh")" = "$(L)/vault-gate.sh" ]'

# local bin first in PATH, not merely present: a real CLI directory ahead of it must lose
mkdir -p "$T/realcli"; printf '#!/bin/sh\n' > "$T/realcli/bw"; chmod +x "$T/realcli/bw"
first() { env -i HOME="$H" PATH="$1" bash --norc --noprofile -c '. "$HOME/.bashrc"; command -v bw'; }
newhome order; echo 'keep-me' > /dev/null; : > "$H/.bashrc"; inenv install.sh
check "a real CLI dir ahead of local bin: the block puts local bin first" '[ "$(first "$T/realcli:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'
printf '# mine\n%s\ncase ":$PATH:" in\n    *":$HOME/.local/bin:"*) ;;\n    *) export PATH="$HOME/.local/bin:$PATH" ;;\nesac\n# <<< vault-gate PATH <<<\nexport PATH="%s:$PATH"\n' "$BEGIN" "$T/realcli" > "$H/.bashrc"
inenv install.sh
check "an older block, overtaken by a later line, is rewritten first and last" '[ $RC -eq 0 ] && [ "$(first "$H/.local/bin:/usr/bin:/bin")" = "$LINK" ] && [ "$(grep -c "vault-gate PATH (added" "$H/.bashrc")" = 2 ] && [ "$(head -1 "$H/.bashrc")" = "$BEGIN" ] && grep -q "^# mine\$" "$H/.bashrc"'
sum="$(digest "$H/.bashrc")"; inenv install.sh
check "and a further run leaves the rc file as it is" '[ "$(digest "$H/.bashrc")" = "$sum" ]'
printf '%s\nexport KEEP=1\n' "$BEGIN" > "$H/.bashrc"; inenv install.sh
check "a block with no end line: refused, the file untouched" '[ $RC -ne 0 ] && grep -q KEEP "$H/.bashrc"'

# --- the shared repoint: only when every vault host has the copies ----------------------------------------------
old_links() { mkdir -p "$H/.claude/scripts"; local f; for f in $HELPERS; do ln -sfn "$T/repo/$f" "$H/.claude/scripts/$f"; done; ln -sfn "$T/repo/bw-wrapper.sh" "$H/.claude/scripts/bw"; }
pointing_old() { local f; for f in $HELPERS; do [ "$(readlink "$H/.claude/scripts/$f")" = "$T/repo/$f" ] || return 1; done; [ "$(readlink "$H/.claude/scripts/bw")" = "$T/repo/bw-wrapper.sh" ]; }
flip() { inenv install.sh VAULT_GATE_REPOINT_SHARED=1; }
ready() { newhome "$1"; synced; old_links; fleet; inenv install.sh; rm -f "$T/ssh.calls"; rm -rf "$T/hosts/familiar"; ln -s "$H" "$T/hosts/familiar"; }

newhome flipfirst; synced; old_links; fleet; flip
check "repoint before this host has the copies: refused, naming it, nothing written" '[ $RC -ne 0 ] && grep -q "familiar: bw is missing" "$T/out" && pointing_old && [ ! -e "$COPY" ]'
ready flipmissing; rm -rf "$T/hosts/katana/.local"; flip
check "repoint with a host missing the copies: refused and named" '[ $RC -ne 0 ] && grep -q "katana: vault-gate.sh is missing" "$T/out" && pointing_old'
ready flipgone; rm -rf "$T/hosts/serialhub"; flip
check "repoint with a host that cannot be read: refused and named" '[ $RC -ne 0 ] && grep -q "serialhub: could not be read" "$T/out" && pointing_old'
ready flipbad; echo x >> "$T/hosts/serialhub/.local/lib/vault-gate/vault-login.sh"; flip
check "repoint with a mismatched copy: refused and named" '[ $RC -ne 0 ] && grep -q "serialhub: vault-login.sh is .*mismatched" "$T/out" && pointing_old'
ready fliplink; ln -sfn "$T/repo/bw-wrapper.sh" "$T/hosts/katana/.local/lib/vault-gate/bw"; flip
check "repoint where a host's copy is a link to equal bytes: refused" '[ $RC -ne 0 ] && grep -q "katana: bw is missing" "$T/out" && pointing_old'
ready flipgood; flip
check "repoint with all three good: the six links move" '[ $RC -eq 0 ] && for_all_links'
check "it asked the two other hosts over ssh" '[ "$(sort -u "$T/ssh.calls" | tr "\n" " ")" = "katana serialhub " ]'
check "it logs each host and file hash and each link change, and commits nothing" 'log="$(ls "$H"/.local/state/vault-gate/repoint-*)" && [ "$(grep -cE "^(familiar|katana|serialhub) [^ ]+ [0-9a-f]{64}\$" "$log")" = 18 ] && [ "$(grep -c " -> " "$log")" = 6 ] && grep -q "vault-links.sh" "$T/out"'

# --- the other name login shells try first ----------------------------------------------------------------------
newhome altname; mkdir -p "$H/.local/share/vault-gate/bin"; ln -s "$T/repo/bw-wrapper.sh" "$H/.local/share/vault-gate/bin/bw"; : > "$H/.profile"; inenv install.sh
check "claude-config's first-on-PATH link moves to the copy" '[ $RC -eq 0 ] && [ "$(readlink "$H/.local/share/vault-gate/bin/bw")" = "$COPY" ]'
lead() { env -i HOME="$H" PATH="$H/.local/share/vault-gate/bin:$T/realcli:$H/.local/bin:/usr/bin:/bin" bash --norc --noprofile -c '. "$HOME/.profile"; command -v bw'; }
check "local bin goes first even with that directory already leading" '[ "$(lead)" = "$H/.local/share/vault-gate/bin/bw" ] || [ "$(lead)" = "$LINK" ]'
rm "$H/.local/share/vault-gate/bin/bw"
check "a leading alternate directory with no wrapper does not let a real CLI win" '[ "$(lead)" = "$LINK" ]'
ln -s "$COPY" "$H/.local/share/vault-gate/bin/bw"
inenv uninstall.sh
check "uninstall removes it too" '[ ! -L "$H/.local/share/vault-gate/bin/bw" ]'
newhome altforeign; mkdir -p "$H/.local/share/vault-gate/bin"; ln -s /usr/bin/true "$H/.local/share/vault-gate/bin/bw"; inenv install.sh
check "a foreign link there: install fails, writes nothing" '[ $RC -ne 0 ] && [ ! -e "$COPY" ]'

# --- --check ------------------------------------------------------------------------------------------------------
checkrun() { inenv_check "$@"; }
inenv_check() { env -u VAULT_GATE_SYNC_ROOTS_OK HOME="$H" XDG_RUNTIME_DIR="$T/run" PATH="$T/bin:/usr/bin:/bin" bash "$T/repo/install.sh" --check > "$T/out" 2>&1; RC=$?; }
clean() { newhome "$1"; hooked; }
snap() { find "$H" -printf '%P %y %s %T@ %l\n' | LC_ALL=C sort; }
clean chk; before="$(snap)"; inenv_check
check "--check after a clean install: exit 0, one line per copy, writes nothing" '[ $RC -eq 0 ] && [ "$(grep -cE "^ok    $H/.local/lib/vault-gate/[^ :]+ [0-9a-f]{64}\$" "$T/out")" = 8 ] && ! grep -qE "^(DRIFT|PENDING)" "$T/out" && [ "$(snap)" = "$before" ]'
echo x >> "$H/.local/lib/vault-gate/vault-unlock.sh"; inenv_check
check "--check: a modified copy is drift, named" '[ $RC -eq 1 ] && grep -q "^DRIFT .*vault-unlock.sh differs from HEAD" "$T/out"'
clean chkmiss; rm "$COPY"; inenv_check
check "--check: a missing copy is drift, named" '[ $RC -eq 1 ] && grep -q "^DRIFT .*vault-gate/bw is missing" "$T/out"'
clean chkhook; sed -i "s|\$L/vault-gate.sh|$T/repo/vault-gate.sh|g" "$H/.claude/settings.local.json"; inenv_check
check "--check: a hook that points back into the checkout is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*$T/repo/vault-gate.sh" "$T/out"'
clean chklink; ln -sfn "$T/repo/vault-gate.sh" "$H/.claude/scripts/vault-gate.sh"; inenv_check
check "--check: an unsynced link back into the checkout is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate.sh" "$T/out"'
clean chknohook; rm "$H/.claude/settings.local.json"; inenv_check
check "--check: no hook at all is drift" '[ $RC -eq 1 ] && grep -q "no vault-gate PreToolUse hook" "$T/out"'
newhome chkshared; synced; old_links; inenv install.sh
# the shared settings.json carries the shared-links form of the hook, as install.sh --print-hook shared prints it
bash "$T/repo/install.sh" --print-hook shared > "$T/shared.cmd"
python3 -I -c 'import json,sys; json.dump({"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":open(sys.argv[2]).read().rstrip("\n"),"timeout":130000}]}]}}, open(sys.argv[1],"w"))' "$H/.claude/settings.json" "$T/shared.cmd"
inenv_check
check "--check: shared links awaiting the repoint are PENDING, not drift and not green" '[ $RC -eq 3 ] && grep -q "^PENDING shared links still point into the checkout: rollout pending" "$T/out" && ! grep -q "^DRIFT" "$T/out"'
fleet; rm -rf "$T/hosts/familiar"; ln -s "$H" "$T/hosts/familiar"; flip; inenv_check
check "--check after the repoint: exit 0" '[ $RC -eq 0 ] && ! grep -qE "^(DRIFT|PENDING)" "$T/out"'

# --- installing from another clone than the one today's links point into --------------------------------------
legacy() { newhome "$1"; synced; local U="$H/Projects/vault-gate" f; mkdir -p "$H/.claude/scripts" "$H/.local/share/vault-gate/bin"
  mkdir -p "$U"; for f in $HELPERS bw-wrapper.sh; do cp "$T/repo/$f" "$U/$f"; done   # that clone, at HEAD
  for f in $HELPERS; do ln -s "$U/$f" "$H/.claude/scripts/$f"; done
  ln -s "$U/bw-wrapper.sh" "$H/.claude/scripts/bw"; ln -s "$U/bw-wrapper.sh" "$LINK"; ln -s "$U/bw-wrapper.sh" "$H/.local/share/vault-gate/bin/bw"; }
legacy elsewhere; hooked
check "links into ~/Projects/vault-gate are ours from any clone" '[ $RC -eq 0 ] && [ "$(readlink "$LINK")" = "$COPY" ] && [ "$(readlink "$H/.local/share/vault-gate/bin/bw")" = "$COPY" ]'
inenv_check
check "--check there: the six shared links are pending" '[ $RC -eq 3 ] && grep -q "^PENDING .*(bw vault-gate.sh vault-gate-match.py vault-unlock.sh vault-unlock-inline.sh vault-login.sh)" "$T/out"'
fleet; rm -rf "$T/hosts/familiar"; ln -s "$H" "$T/hosts/familiar"; flip
check "the repoint from another clone moves all six" '[ $RC -eq 0 ] && for_all_links'
legacy elseun; inenv uninstall.sh
check "uninstall knows them too" '[ $RC -eq 0 ] && [ -z "$(ls -A "$H/.claude/scripts" | grep -vx bw)" ] && [ ! -L "$LINK" ]'

# a host that is not in the list is still checked before it moves the links
ready otherhost; printf '#!/bin/sh\necho gpu9\n' > "$T/bin/hostname"; rm -rf "$T/hosts/familiar"; mv "$H/.local/lib/vault-gate" "$T/lib.off"
mkdir -p "$T/hosts/familiar/.local/lib"; cp -r "$T/lib.off" "$T/hosts/familiar/.local/lib/vault-gate"; flip
check "an unlisted host without its own copies: refused, naming it" '[ $RC -ne 0 ] && grep -q "gpu9: bw is missing" "$T/out" && pointing_old'
printf '#!/bin/sh\necho familiar\n' > "$T/bin/hostname"

# hooks that name something else beside the right paths
addhook() { python3 -I -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)); s["hooks"]["PreToolUse"][0]["hooks"].append({"type":"command","command":sys.argv[2]}); json.dump(s,open(p,"w"))' "$H/.claude/settings.local.json" "$1"; }
clean chkextra; addhook "bash $T/repo/bw-wrapper.sh # /vault-gate/"; sed -i "s|$T/repo/bw-wrapper.sh|$T/vault-gate/bw-wrapper.sh|" "$H/.claude/settings.local.json"; inenv_check
check "--check: a second hook running a checkout file is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*$T/vault-gate/bw-wrapper.sh" "$T/out"'
clean chkother; ln -s "$T/repo/vault-gate.sh" "$H/.claude/scripts/vault-other.sh"; addhook "bash \$HOME/.claude/scripts/vault-other.sh # vault-gate"; inenv_check
check "--check: a hook naming a link that is not one of ours is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*vault-other.sh" "$T/out"'

# --- round 5a: the config is data, never shell, and its directory is checked like the rest --------------------------
READERS="vault-gate.sh bw-wrapper.sh vault-login.sh vault-unlock.sh check-cli-state.sh"
block() { sed -n '/^# >>> vg_config/,/^# <<< vg_config/p' "$R/$1"; }
check "the five readers of the config carry one and the same parser" '( one="$(block vault-gate.sh)"; [ -n "$one" ] || exit 1; for f in $READERS; do [ "$(block "$f")" = "$one" ] || exit 1; done )'
check "no shipped script sources the config" '! grep -nE "(^|[;&|{(]|then|do)[[:space:]]*(source|\.)[[:space:]]+[^#]*(CONFIG_FILE|CFG\b|vault-gate/config)" "$R"/*.sh'
cat > "$T/evil.conf" <<EOF
touch "$T/conf-line"
STORAGE=file
VAULT_EMAIL=\$(touch "$T/conf-subst")
VAULT_SERVER="https://vault.example.org"   # a comment
LANE_HOST=1; touch "$T/conf-semi"
  export LANE_HOST=1
REMOTE_DESKTOPS="katana -oProxyCommand=$T/x bad;word a@[b] user@host.lan"  # order
PATH=/nowhere
BW=$T/bw-stub
x[\$(touch "$T/conf-index")]=1
EOF
parsed() { env -i PATH=/usr/bin:/bin bash -c "$(block vault-gate.sh)"'
  STORAGE=keyring; BW=keep; vg_config "$1"; printf "%s|" "$STORAGE" "${LANE_HOST:-}" "${VAULT_EMAIL:-}" "${VAULT_SERVER:-}" "${REMOTE_DESKTOPS:-}" "$BW" "$PATH"' _ "$1" 2>/dev/null; }
check "the parser takes the six keys as text and nothing else" '[ "$(parsed "$T/evil.conf")" = "file|1|\$(touch \"$T/conf-subst\")|https://vault.example.org|katana user@host.lan|keep|/usr/bin:/bin|" ]'
check "and evaluates nothing in it" '[ -z "$(ls "$T"/conf-* 2>/dev/null)" ]'
printf 'STORAGE="keyring"\nLANE_HOST=0 # no\nVAULT_EMAIL=%s\nREMOTE_DESKTOP=%s' "'a@example.org'" katana > "$T/plain.conf"
plain() { env -i PATH=/usr/bin:/bin bash -c "$(block vault-gate.sh)"'
  vg_config "$1"; echo "$STORAGE $LANE_HOST $VAULT_EMAIL $REMOTE_DESKTOP"' _ "$1"; }
check "quoted values, comments and a last line with no newline are read" '[ "$(plain "$T/plain.conf")" = "keyring 0 a@example.org katana" ]'
# the hook itself, on a lane host of a fake HOME: it refuses before any CLI or window
mkdir -p "$T/gatehome/.config/vault-gate" "$T/gaterun"; chmod 700 "$T/gaterun"
printf 'touch "%s/gate-ran-config"\nLANE_HOST=1\n' "$T" > "$T/gatehome/.config/vault-gate/config"
env -i HOME="$T/gatehome" XDG_RUNTIME_DIR="$T/gaterun" PATH=/usr/bin:/bin bash "$R/vault-gate.sh" </dev/null > "$T/out" 2>&1; RC=$?
check "the gate run as a hook evaluates nothing in the config" '[ $RC -eq 2 ] && grep -q "LANE_HOST=1" "$T/out" && [ ! -e "$T/gate-ran-config" ]'

for root in '~/.config' '~/.config/vault-gate'; do
  newhome "cfgsync$((m=${m:-0}+1))"; roots '~/Projects' "$root"; inenv install.sh
  check "a synced config folder $root: refused, nothing written" '[ $RC -ne 0 ] && grep -q "inside the synced folder" "$T/out" && untouched'
done
newhome cfggw; mkdir -p "$H/.config/vault-gate"; chmod g+w "$H/.config/vault-gate"; inenv install.sh
check "a group-writable config directory: refused" '[ $RC -ne 0 ] && [ ! -e "$COPY" ]'
newhome cfgumask; ( umask 000; inenv install.sh; exit $RC ); RC=$?
check "under umask 000 the config it creates is not writable by others" '[ $RC -eq 0 ] && [ "$(stat -c %a "$H/.config/vault-gate/config")" = 644 ]'
newhome cfgfile; mkdir -p "$H/.config/vault-gate"; echo STORAGE=file > "$H/.config/vault-gate/config"; chmod 660 "$H/.config/vault-gate/config"; inenv install.sh
check "a group-writable config file: refused" '[ $RC -ne 0 ] && [ ! -e "$COPY" ] && grep -q "writable by others" "$T/out"'
clean chkcfgsync; roots '~/Projects' '~/.config'; inenv_check
check "--check: a config directory that became synced is drift" '[ $RC -eq 1 ] && grep -q "vault-gate is inside the synced folder" "$T/out"'

# --- round 5c: --check reads modes and the saved PATH block ---------------------------------------------------------
clean chkx; chmod 644 "$H/.local/lib/vault-gate/bw"; inenv_check
check "--check: a copy without its exec bit is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*vault-gate/bw has mode 644" "$T/out"'
clean chkgw; chmod 775 "$H/.local/lib/vault-gate/vault-gate.sh"; inenv_check
check "--check: a group-writable copy is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*vault-gate.sh has mode 775" "$T/out"'
clean chkrec; chmod 646 "$H/.local/lib/vault-gate/bw.sha256"; inenv_check
check "--check: a world-writable record is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*bw.sha256 " "$T/out"'
clean chkdir; chmod 775 "$H/.local/lib/vault-gate"; inenv_check
check "--check: a group-writable install directory is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*vault-gate" "$T/out"'
clean chkcfgmode; chmod 666 "$H/.config/vault-gate/config"; inenv_check
check "--check: a config others can write is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*vault-gate/config" "$T/out"'
rcclean() { newhome "$1"; : > "$H/.bashrc"; hooked; }
rcclean chkrc; inenv_check
check "--check: the current PATH block is ok" '[ $RC -eq 0 ] && grep -q "^ok    $H/.bashrc" "$T/out"'
printf '%s\ncase ":$PATH:" in\n    *":$HOME/.local/bin:"*) ;;\n    *) export PATH="$HOME/.local/bin:$PATH" ;;\nesac\n# <<< vault-gate PATH <<<\n' "$BEGIN" > "$H/.bashrc"; inenv_check
check "--check: the old anywhere-in-PATH block is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.bashrc" "$T/out"'
rcclean chkrcgone; : > "$H/.bashrc"; inenv_check
check "--check: a removed PATH block is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.bashrc" "$T/out"'
rcclean chkrclate; printf 'export PATH="/opt/x:$PATH"\n' >> "$H/.bashrc"; inenv_check
check "--check: a line after the block is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.bashrc" "$T/out"'

# --- the health check runs installed copies only: it reads the cached session token --------------------------------
UD() { printf '%s' "$H/.config/systemd/user"; }
SVC() { printf '%s' "$(UD)/vault-cli-state.service"; }
TMR() { printf '%s' "$(UD)/vault-cli-state.timer"; }
EXEC='ExecStart=/usr/bin/bash %h/.local/lib/vault-gate/check-cli-state.sh'
check "no shipped unit names a synced path" '! grep -rnE "%h/(Projects|\.claude)|/Projects/" "$R/systemd"'
newhome unit; hooked
check "the check and its lock script are checked copies" '( [ $RC -eq 0 ] && for f in check-cli-state.sh cli-lock.sh; do [ ! -L "$(L)/$f" ] && [ "$(stat -c %a "$(L)/$f")" = 755 ] && [ "$(digest "$(L)/$f")" = "$(g cat-file blob HEAD:$f | sha256sum)" ] || exit 1; done )'
check "the units are regular files and run the installed copy" '[ ! -L "$(SVC)" ] && [ ! -L "$(TMR)" ] && [ -f "$(TMR)" ] && [ "$(grep "^Exec" "$(SVC)")" = "$EXEC" ]'
check "the record covers copies and units" '(cd "$(L)" && sha256sum -c --quiet bw.sha256) >/dev/null 2>&1 && grep -q "vault-cli-state.service\$" "$(L)/bw.sha256"'
env -i HOME="$H" XDG_RUNTIME_DIR="$T/run" PATH=/usr/bin:/bin bash "$(L)/check-cli-state.sh" </dev/null > "$T/out" 2>&1; RC=$?
check "the installed check runs from its directory, and on a host with no CLI writes nothing" '[ $RC -eq 0 ] && [ ! -s "$T/out" ] && [ ! -e "$H/.local/state/checks" ]'
inenv_check
check "--check: copies and units are ok" '[ $RC -eq 0 ] && grep -q "^ok    $(SVC)" "$T/out" && grep -q "^ok    $(TMR)" "$T/out"'
inenv uninstall.sh
check "uninstall removes the copies and the units" '[ $RC -eq 0 ] && [ ! -e "$(SVC)" ] && [ ! -e "$(TMR)" ] && [ ! -e "$(L)" ]'
newhome unitkeep; hooked; echo '# mine' >> "$(SVC)"; inenv uninstall.sh
check "uninstall keeps a unit whose hash does not match" '[ $RC -eq 0 ] && grep -q "# mine" "$(SVC)" && [ ! -e "$(TMR)" ] && [ -f "$(L)/bw.sha256" ]'

# what familiar has today: units and the enablement link pointing into the checkout
oldunits() { mkdir -p "$(UD)/timers.target.wants"; ln -s "$H/Projects/vault-gate/systemd/vault-cli-state.service" "$(SVC)"
  ln -s "$H/Projects/vault-gate/systemd/vault-cli-state.timer" "$(TMR)"; ln -s "$H/Projects/vault-gate/systemd/vault-cli-state.timer" "$(UD)/timers.target.wants/vault-cli-state.timer"; }
newhome unitold; mkdir -p "$H/Projects/vault-gate/systemd"; echo old > "$H/Projects/vault-gate/systemd/vault-cli-state.service"; oldunits; inenv install.sh
check "linked units from an older setup are replaced by files, their targets untouched" '[ $RC -eq 0 ] && [ ! -L "$(SVC)" ] && [ ! -L "$(TMR)" ] && [ "$(cat "$H/Projects/vault-gate/systemd/vault-cli-state.service")" = old ]'
check "the enablement link now names the installed timer" '[ "$(readlink "$(UD)/timers.target.wants/vault-cli-state.timer")" = "$(TMR)" ]'
newhome unituninst; oldunits; inenv uninstall.sh
check "uninstall knows the older linked units as ours" '[ $RC -eq 0 ] && [ ! -L "$(SVC)" ] && [ ! -L "$(TMR)" ] && [ ! -L "$(UD)/timers.target.wants/vault-cli-state.timer" ]'

newhome unitforeign; mkdir -p "$(UD)"; ln -s "$T/elsewhere.service" "$(SVC)"; inenv install.sh
check "a foreign link at the unit path: refused, nothing written" '[ $RC -ne 0 ] && [ "$(readlink "$(SVC)")" = "$T/elsewhere.service" ] && [ ! -e "$T/elsewhere.service" ] && [ ! -e "$COPY" ]'
newhome unitdirlink; mkdir -p "$H/.config/systemd" "$T/units.real"; ln -s "$T/units.real" "$(UD)"; inenv install.sh
check "a linked unit directory: refused, nothing written through it" '[ $RC -ne 0 ] && [ -z "$(ls -A "$T/units.real")" ] && [ ! -e "$COPY" ]'
for root in '~/.config/systemd' '~/.config/systemd/user'; do
  newhome "unitsync$((k=${k:-0}+1))"; roots '~/Projects' "$root"; inenv install.sh
  check "a synced unit folder $root: refused, nothing written" '[ $RC -ne 0 ] && grep -q "inside the synced folder" "$T/out" && untouched'
done
newhome unitdrop; mkdir -p "$(SVC).d"; printf '[Service]\nExecStart=\nExecStart=/bin/true\n' > "$(SVC).d/x.conf"; inenv install.sh
check "a drop-in for the unit: refused" '[ $RC -ne 0 ] && grep -q "drop-in" "$T/out" && [ ! -e "$COPY" ]'

clean chkunit; sed -i "s|%h/.local/lib/vault-gate/check-cli-state.sh|$T/repo/check-cli-state.sh|" "$(SVC)"; inenv_check
check "--check: a unit running the checkout is drift, named" '[ $RC -eq 1 ] && grep -q "^DRIFT $(SVC) runs .*$T/repo/check-cli-state.sh" "$T/out"'
clean chkunitlink; ln -sfn "$T/repo/systemd/vault-cli-state.service" "$(SVC)"; inenv_check
check "--check: a linked unit is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $(SVC) is a link" "$T/out"'
for f in check-cli-state.sh cli-lock.sh; do
  clean "chk-$f"; echo x >> "$(L)/$f"; inenv_check
  check "--check: a changed copy of $f is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*vault-gate/$f differs from HEAD" "$T/out"'
done
clean chktimer; echo '# x' >> "$(TMR)"; inenv_check
check "--check: a changed timer is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $(TMR) differs" "$T/out"'
clean chkdrop; mkdir -p "$(SVC).d"; printf '[Service]\n' > "$(SVC).d/x.conf"; inenv_check
check "--check: a drop-in is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*drop-in" "$T/out"'
clean chkwants; mkdir -p "$(UD)/timers.target.wants"; ln -s "$T/repo/systemd/vault-cli-state.timer" "$(UD)/timers.target.wants/vault-cli-state.timer"; inenv_check
check "--check: an enablement link into the checkout is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*timers.target.wants" "$T/out"'

# --- round 6: ownership, beside every mode and link check ---------------------------------------------------------
printf '#!/bin/sh\nfor a; do p=$a; done\nif [ -n "${VG_FOREIGN:-}" ] && [ "$p" = "$VG_FOREIGN" ]; then case "$*" in *"%%u %%a"*) echo "12345 644"; exit 0 ;; *"%%u"*) echo 12345; exit 0 ;; esac; fi\nexec /usr/bin/stat "$@"\n' > "$T/bin/stat"; chmod +x "$T/bin/stat"
foreign_check() { export VG_FOREIGN="$1"; inenv_check; unset VG_FOREIGN; }
for rel in .config/vault-gate/config .local/lib/vault-gate/bw .local/lib/vault-gate/vault-gate.sh .local/lib/vault-gate/cli-lock.sh \
    .local/lib/vault-gate/bw.sha256 .config/systemd/user/vault-cli-state.service .config/systemd/user/vault-cli-state.timer \
    .local/bin/bw .claude/scripts/vault-gate.sh .claude/settings.local.json .bashrc; do
  newhome "own${rel//\//-}"; : > "$H/.bashrc"; hooked; foreign_check "$H/$rel"
  check "--check: $rel owned by someone else is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*$rel" "$T/out"'
done
for rel in .config/vault-gate/config .bashrc .claude/settings.local.json; do
  newhome "inst${rel//\//-}"; : > "$H/.bashrc"; mkdir -p "$H/.config/vault-gate" "$H/.claude"
  echo STORAGE=file > "$H/.config/vault-gate/config"; echo '{}' > "$H/.claude/settings.local.json"
  inenv install.sh VAULT_GATE_NO_HOOK= VG_FOREIGN="$H/$rel"
  check "install: $rel owned by someone else: refused, nothing installed" '[ $RC -ne 0 ] && [ ! -e "$COPY" ]'
done
newhome rcgw; : > "$H/.bashrc"; chmod g+w "$H/.bashrc"; inenv install.sh
check "install: a group-writable rc file: refused" '[ $RC -ne 0 ] && [ ! -e "$COPY" ]'
clean chkbin; chmod 777 "$H/.local/bin"; inenv_check
check "--check: a writable ~/.local/bin is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*/.local/bin" "$T/out"'
newhome chkalt; mkdir -p "$H/.local/share/vault-gate/bin"; ln -s "$T/repo/bw-wrapper.sh" "$H/.local/share/vault-gate/bin/bw"; hooked; chmod 777 "$H/.local/share/vault-gate/bin"; inenv_check
check "--check: a writable alternate bin directory is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*share/vault-gate/bin" "$T/out"'
clean chkscripts; chmod 775 "$H/.claude/scripts"; inenv_check
check "--check: a group-writable ~/.claude/scripts is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*.claude/scripts" "$T/out"'
ready hostown; chmod g+w "$T/hosts/katana/.local/lib/vault-gate/vault-gate.sh"; flip
check "repoint with another host's copy writable by others: refused" '[ $RC -ne 0 ] && grep -q "katana: vault-gate.sh is missing" "$T/out" && pointing_old'
newhome unown; hooked; export VG_FOREIGN="$H/.local/lib/vault-gate/vault-login.sh"; inenv uninstall.sh VG_FOREIGN="$VG_FOREIGN"; unset VG_FOREIGN
check "uninstall keeps a copy owned by someone else" '[ $RC -eq 0 ] && [ -f "$H/.local/lib/vault-gate/vault-login.sh" ]'
# the config is used only when it is root's or this user's and nobody else can write it
printf 'STORAGE=file\n' > "$T/own.conf"
used() { env -i PATH="$T/bin:/usr/bin:/bin" VG_FOREIGN="${1:-}" bash -c "$(block vault-gate.sh)"'
  STORAGE=keyring; vg_config "$1" 2>/dev/null; echo "$STORAGE"' _ "$T/own.conf"; }
check "the parser reads a config of ours" '[ "$(used)" = file ]'
check "the parser ignores a config owned by someone else" '[ "$(used "$T/own.conf")" = keyring ]'
chmod 664 "$T/own.conf"
check "the parser ignores a config others can write" '[ "$(used)" = keyring ]'

printf '# MARK\n' > "$T/entry"
locked() { env -i PATH="$T/bin:/usr/bin:/bin" VG_FOREIGN="${1:-}" bash -c "$(grep -E '^(owned|has_lock)\(\)' "$T/repo/cli-lock.sh")"'
  ENTRY="$1" MARK="# MARK"; has_lock' _ "$T/entry"; }
check "the lock test accepts an entry of ours" 'locked'
check "the lock test refuses an entry owned by someone else" '! locked "$T/entry"'
newhome unrec; hooked; export VG_FOREIGN="$H/.local/lib/vault-gate/bw.sha256"; inenv uninstall.sh VG_FOREIGN="$VG_FOREIGN"; unset VG_FOREIGN
check "uninstall does not act on a hash record owned by someone else" '[ -f "$H/.local/lib/vault-gate/vault-login.sh" ]'

# --- #36 r1 #1: every other host's install directory is checked from / like this host's, before the repoint ----------
ready hostgwlib; chmod g+w "$T/hosts/katana/.local/lib"; flip
check "repoint with a group-writable ancestor on another host: refused and named" '[ $RC -ne 0 ] && grep -q "katana: .*group- or world-writable" "$T/out" && pointing_old'
ready hostgwdir; chmod 775 "$T/hosts/serialhub/.local/lib/vault-gate"; flip
check "repoint with a group-writable install directory on another host: refused and named" '[ $RC -ne 0 ] && grep -q "serialhub: .*group- or world-writable" "$T/out" && pointing_old'
ready hostlinked; mv "$T/hosts/katana/.local" "$T/hosts/katana/real-local"; ln -s "$T/hosts/katana/real-local" "$T/hosts/katana/.local"; flip
check "repoint with a linked ancestor on another host: refused and named" '[ $RC -ne 0 ] && grep -q "katana: .*is a symlink" "$T/out" && pointing_old'
ready hostnox; chmod 644 "$T/hosts/serialhub/.local/lib/vault-gate/bw"; flip
check "repoint with another host's copy not executable: refused and named" '[ $RC -ne 0 ] && grep -q "serialhub: bw is missing or not a safe copy" "$T/out" && pointing_old'
ready hostfine; flip
check "and with every host's chain clean the repoint still goes through" '[ $RC -eq 0 ] && for_all_links'

# --- #36 r1 #2: vault-unlock.sh writes nothing until its runtime dir is private, and its token files are private -------
# A stub CLI under a fake HOME (the script runs $HOME/.npm-global/bin/bw), fake token values only. The stub prints the
# unlock line, waits for it to reach a file, and records the mode of everything in the runtime dir at that moment.
UH="$T/unlockhome"; mkdir -p "$UH/.npm-global/bin" "$UH/.config/vault-gate"; printf 'STORAGE=file\n' > "$UH/.config/vault-gate/config"
FAKE_TOKEN="fake-session-0000-not-a-token"
cat > "$UH/.npm-global/bin/bw" <<EOF
#!/bin/sh
echo "\$*" >> "$T/unlock.calls"
case "\$1" in
  unlock)
    echo 'export BW_SESSION="$FAKE_TOKEN"'
    i=0; while [ \$i -lt 50 ] && ! grep -rqs "$FAKE_TOKEN" "\$XDG_RUNTIME_DIR"; do sleep 0.1; i=\$((i+1)); done
    find "\$XDG_RUNTIME_DIR" -mindepth 1 -printf '%m %y %P\n' > "$T/unlock.seen" ;;
esac
exit 0
EOF
chmod 755 "$UH/.npm-global/bin/bw"
unlock() { rm -f "$T/unlock.calls" "$T/unlock.seen"; ( umask 022; env -i HOME="$UH" XDG_RUNTIME_DIR="$1" PATH="$T/bin:/usr/bin:/bin" \
  bash "$R/vault-unlock.sh" </dev/null > "$T/out" 2>&1 ); RC=$?; }
URUN="$T/urun.open"; mkdir -m 755 "$URUN"; unlock "$URUN"
check "unlock: a runtime dir others can read: refused before the CLI runs or anything is written" '[ $RC -ne 0 ] && [ ! -e "$T/unlock.calls" ] && [ -z "$(ls -A "$URUN")" ]'
mkdir -m 700 "$T/urun.target"; ln -s "$T/urun.target" "$T/urun.link"; unlock "$T/urun.link"
check "unlock: a runtime dir that is a link: refused, nothing written through it" '[ $RC -ne 0 ] && [ ! -e "$T/unlock.calls" ] && [ -z "$(ls -A "$T/urun.target")" ]'
URUN="$T/urun.private"; mkdir -m 700 "$URUN"; unlock "$URUN"
check "unlock: a private runtime dir under umask 022: the fake token is cached" '[ $RC -eq 0 ] && [ "$(cat "$URUN/bw-session-token")" = "$FAKE_TOKEN" ] && [ ! -L "$URUN/bw-session-token" ] && [ "$(stat -c %a "$URUN/bw-session-token")" = 600 ]'
check "unlock: while the CLI ran, nothing in the runtime dir was open to group or others" '[ -s "$T/unlock.seen" ] && ! grep -vE "^[0-7]00 " "$T/unlock.seen"'
check "unlock: the CLI output was written to a private file, and no copy of it is left" '[ -n "$(grep -rls "$FAKE_TOKEN" "$URUN")" ] && [ "$(grep -rls "$FAKE_TOKEN" "$URUN")" = "$URUN/bw-session-token" ]'
URUN="$T/urun.planted"; mkdir -m 700 "$URUN"; echo keep > "$T/victim.token"; ln -s "$T/victim.token" "$URUN/bw-session-token"; unlock "$URUN"
check "unlock: a link planted at the token file is replaced, its target never written" '[ $RC -eq 0 ] && [ "$(cat "$T/victim.token")" = keep ] && [ ! -L "$URUN/bw-session-token" ] && [ "$(cat "$URUN/bw-session-token")" = "$FAKE_TOKEN" ]'
check "login: the same private-dir check and umask before any write" 'grep -q "umask 077" "$R/vault-login.sh" && grep -q "not a private (0700, mine) runtime dir" "$R/vault-login.sh"'

# --- #36 r1 #3: local bin first in every shell that reads the rc files, or install and --check say unsupported -------
newhome early; printf 'case $- in\n    *i*) ;;\n      *) return;;\nesac\nexport PATH="%s:$PATH"\n' "$T/realcli" > "$H/.bashrc"; hooked
check "an early return in .bashrc: install exits 0" '[ $RC -eq 0 ]'
check "a non-interactive shell that returns early has local bin first" '[ "$(first "$T/realcli:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'
# (its last line: an interactive shell may print a greeting first, as Ubuntu's /etc/bash.bashrc does on serialhub)
check "an interactive shell that reads the whole file has local bin first" '[ "$(env -i HOME="$H" TERM=dumb PATH="$T/realcli:$H/.local/bin:/usr/bin:/bin" bash -i -c "command -v bw" 2>/dev/null </dev/null | tail -n 1)" = "$LINK" ]'
inenv_check
check "--check: that .bashrc is ok" 'grep -q "^ok    $H/.bashrc" "$T/out"'
printf 'export PATH="%s:$PATH"\n[ -z "$PS1" ] && return\n' "$T/realcli" >> "$H/.bashrc"; inenv_check
check "--check: a PATH change ahead of an early return is reported unsupported, non-zero" '[ $RC -eq 1 ] && grep -q "^UNSUPPORTED $H/.bashrc" "$T/out"'
newhome pathret; printf 'export PATH="%s:$PATH"\n[ -z "$PS1" ] && return\n' "$T/realcli" > "$H/.bashrc"; cp "$H/.bashrc" "$T/pathret.before"; inenv install.sh
check "install: a PATH change ahead of an early return: refused as unsupported, nothing written" '[ $RC -ne 0 ] && grep -q "unsupported" "$T/out" && untouched && cmp -s "$H/.bashrc" "$T/pathret.before"'

newhome nobashrc; hooked
check "a missing .bashrc: install creates it with the block, 0644" '[ $RC -eq 0 ] && [ -f "$H/.bashrc" ] && grep -qxF "$BEGIN" "$H/.bashrc" && [ "$(stat -c %a "$H/.bashrc")" = 644 ]'
check "and a shell that reads it has local bin first" '[ "$(first "$T/realcli:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'
rm "$H/.bashrc"; inenv_check
check "--check: a missing .bashrc is drift, not skipped" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.bashrc" "$T/out"'

login_first() { env -i HOME="$H" PATH="$T/realcli:$H/.local/bin:/usr/bin:/bin" bash -l -c 'command -v bw' 2>/dev/null </dev/null; }
newhome bprofile; printf 'export PATH="%s:$PATH"\n' "$T/realcli" > "$H/.bash_profile"; hooked
check "a login shell that reads only .bash_profile has local bin first" '[ $RC -eq 0 ] && [ "$(login_first)" = "$LINK" ]'
printf 'export PATH="%s:$PATH"\n' "$T/realcli" >> "$H/.bash_profile"; inenv_check
check "--check: a .bash_profile whose block was overtaken is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.bash_profile" "$T/out"'
inenv uninstall.sh
check "uninstall takes the blocks out of .bash_profile too" '[ $RC -eq 0 ] && ! grep -qF "$BEGIN" "$H/.bash_profile" && grep -q realcli "$H/.bash_profile"'

# --- #36 r2 #1: each host's copies are outside that host's own synced folders, or the repoint is refused ---------------
ready hostsynced; echo '<configuration><folder path="~/.local"/></configuration>' > "$T/hosts/katana/.local/state/syncthing/config.xml"; flip
check "repoint with another host's copies in its synced folder: refused and named" '[ $RC -ne 0 ] && grep -q "katana: .*inside the synced folder" "$T/out" && pointing_old'
ready hostnoroots; rm "$T/hosts/serialhub/.local/state/syncthing/config.xml"; flip
check "repoint with a host whose synced folders cannot be known: refused and named" '[ $RC -ne 0 ] && grep -q "serialhub: .*synced folders are unknown" "$T/out" && pointing_old'
ready hostbadroots; echo '<configuration><folder' > "$T/hosts/katana/.local/state/syncthing/config.xml"; flip
check "repoint with a host whose Syncthing config cannot be read: refused and named" '[ $RC -ne 0 ] && grep -q "katana: .*cannot read" "$T/out" && pointing_old'

# --- #36 r2 #2: code a file sources or evals ahead of a return is not verified, so it is unsupported too ---------------
printf 'export PATH="%s:$PATH"\n' "$T/realcli" > "$T/envfile"
newhome srcret; printf '. "%s"\n[ -z "$PS1" ] && return\n' "$T/envfile" > "$H/.bashrc"; cp "$H/.bashrc" "$T/srcret.before"; inenv install.sh
check "install: a sourced file ahead of an early return: refused as unsupported, nothing written" '[ $RC -ne 0 ] && grep -q "unsupported" "$T/out" && untouched && cmp -s "$H/.bashrc" "$T/srcret.before"'
newhome evalret; printf 'eval "$(cat %s)"\nreturn\n' "$T/envfile" > "$H/.bashrc"; inenv install.sh
check "install: an eval ahead of a return: refused as unsupported" '[ $RC -ne 0 ] && grep -q "unsupported" "$T/out" && untouched'
rcclean chksrcret; printf 'source "%s"\n[ -z "$PS1" ] && return\n' "$T/envfile" >> "$H/.bashrc"; inenv_check
check "--check: a sourced file ahead of a return is reported unsupported" '[ $RC -eq 1 ] && grep -q "^UNSUPPORTED $H/.bashrc" "$T/out"'
newhome srcafter; printf 'case $- in\n    *i*) ;;\n      *) return;;\nesac\n. "%s"\n' "$T/envfile" > "$H/.bashrc"; hooked
check "a file sourced after the early return (the Ubuntu shape) is supported, and local bin stays first" '[ $RC -eq 0 ] && [ "$(first "$T/realcli:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'

# --- #36 r2 #3: the unlock and login helpers check every directory from / down to the runtime dir before any write ----
mkdir -m 775 "$T/gwparent"; mkdir -m 700 "$T/gwparent/run"; unlock "$T/gwparent/run"
check "unlock: a private runtime dir under a group-writable parent: refused before the CLI runs, nothing written" '[ $RC -ne 0 ] && [ ! -e "$T/unlock.calls" ] && [ -z "$(ls -A "$T/gwparent/run")" ]'
mkdir -p "$T/realparent"; mkdir -m 700 "$T/realparent/run"; ln -s "$T/realparent" "$T/linkparent"; unlock "$T/linkparent/run"
check "unlock: a runtime dir reached through a linked ancestor: refused, nothing written" '[ $RC -ne 0 ] && [ ! -e "$T/unlock.calls" ] && [ -z "$(ls -A "$T/realparent/run")" ]'
printf 'VAULT_EMAIL=user@example.org\nVAULT_SERVER=https://vault.example.org\nSTORAGE=file\n' > "$UH/.config/vault-gate/config"
rm -f "$T/unlock.calls"; ( umask 022; env -i HOME="$UH" XDG_RUNTIME_DIR="$T/gwparent/run" PATH="$T/bin:/usr/bin:/bin" bash "$R/vault-login.sh" </dev/null > "$T/out" 2>&1 ); RC=$?
check "login: a private runtime dir under a group-writable parent: refused before the CLI runs, nothing written" '[ $RC -ne 0 ] && [ ! -e "$T/unlock.calls" ] && [ -z "$(ls -A "$T/gwparent/run")" ]'
mkdir -m 700 "$STICKY/run"; unlock "$STICKY/run"
check "unlock: a private runtime dir under the sticky /tmp: refused before the CLI runs" '[ $RC -ne 0 ] && [ ! -e "$T/unlock.calls" ] && [ -z "$(ls -A "$STICKY/run")" ]'
rblock() { sed -n '/^# >>> runtime_safe/,/^# <<< runtime_safe/p' "$R/$1"; }
check "vault-unlock.sh, vault-login.sh and vault-gate.sh carry the same runtime check" '[ -n "$(rblock vault-unlock.sh)" ] && [ "$(rblock vault-unlock.sh)" = "$(rblock vault-login.sh)" ] && [ "$(rblock vault-unlock.sh)" = "$(rblock vault-gate.sh)" ]'

# --- #36 r2 #4: a hook may name only a verified hook helper in the install directory ----------------------------------
clean chkevil; cp "$(L)/vault-gate.sh" "$(L)/evil.sh"; addhook "bash $(L)/evil.sh # vault-gate"; inenv_check
check "--check: a hook naming vault-gate/evil.sh (a file no check covers) is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*vault-gate/evil.sh" "$T/out"'
clean chkhookbw; addhook "bash $(L)/bw # vault-gate"; inenv_check
check "--check: a hook naming the wrapper copy, which is no hook helper, is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*vault-gate/bw," "$T/out"'
clean chkhooktamper; echo '# changed' >> "$(L)/vault-gate.sh"; inenv_check
check "--check: a hook naming a helper copy that fails its hash check is not reported ok" '[ $RC -eq 1 ] && ! grep -q "^ok    hook in .*vault-gate/vault-gate.sh" "$T/out" && grep -q "^DRIFT hook in .*vault-gate/vault-gate.sh" "$T/out"'

# --- #36 r3 #1: before the last return, only lines of a known safe shape; anything else is unsupported ---------------
for shape in 'if source "$HOME/envfile"; then return; fi' 'true && . "$HOME/envfile"\nreturn' 'x=1; source "$HOME/envfile"\nreturn' \
    'x="$(. "$HOME/envfile")"\nreturn' '( . "$HOME/envfile" )\nreturn' 'f() { . "$HOME/envfile"; }\nf\nreturn' 'command . "$HOME/envfile"\nreturn'; do
  newhome "shape$((q=${q:-0}+1))"; cp "$T/envfile" "$H/envfile"; printf "$shape\\n" > "$H/.bashrc"; cp "$H/.bashrc" "$T/shape.before"; inenv install.sh
  check "install: unsupported before a return: $(printf "$shape" | head -1)" '[ $RC -ne 0 ] && grep -q "unsupported" "$T/out" && untouched && cmp -s "$H/.bashrc" "$T/shape.before"'
done
rcclean chkifsrc; printf 'if source "%s"; then return; fi\n' "$T/envfile" >> "$H/.bashrc"; inenv_check
check "--check: 'if source …; then return; fi' is reported unsupported" '[ $RC -eq 1 ] && grep -q "^UNSUPPORTED $H/.bashrc" "$T/out"'
for shape in 'case $- in\n    *i*) ;;\n      *) return;;\nesac' '[ -z "$PS1" ] && return' '[ -z "${PS1-}" ] && return' '[[ $- != *i* ]] && return'; do
  newhome "safe$((w=${w:-0}+1))"; printf "$shape\\nexport PATH=\"%s:\$PATH\"\\n" "$T/realcli" > "$H/.bashrc"; hooked
  check "supported, local bin first: $(printf "$shape" | head -1)…" '[ $RC -eq 0 ] && [ "$(first "$T/realcli:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'
done

# --- #36 r3 #2: the registered hook tells match, no match and a matcher failure apart; a failure runs the gate, and a
# gate that cannot run blocks (exit 2). The gate copy is replaced by a stub here: no vault-gate.sh, no CLI.
newhome hookrun; hooked
HOOKCMD="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["PreToolUse"][0]["hooks"][0]["command"])' "$H/.claude/settings.local.json")"
printf '#!/bin/sh\necho ran >> "%s/gate.calls"\nexit "${GATE_RC:-0}"\n' "$T" > "$(L)/vault-gate.sh"
mkdir -p "$T/nopy"; for c in cat jq bash timeout; do ln -sf "$(command -v "$c")" "$T/nopy/$c"; done
hook() { rm -f "$T/gate.calls"; printf '%s' "$1" | env -i HOME="$H" PATH="${2:-$T/bin:/usr/bin:/bin}" GATE_RC="${GATE_RC:-0}" /bin/sh -c "$HOOKCMD" > "$T/hook.out" 2>&1; RC=$?; }
LS='{"tool_input":{"command":"ls -la"}}'; CLI='{"tool_input":{"command":"bw status"}}'
hook "$LS"
check "hook: no match: exit 0, the gate not run" '[ $RC -eq 0 ] && [ ! -e "$T/gate.calls" ]'
hook "$CLI"
check "hook: a match runs the gate" '[ $RC -eq 0 ] && [ -e "$T/gate.calls" ]'
check "--print-hook prints the command install registers" '[ "$(bash "$R/install.sh" --print-hook)" = "$HOOKCMD" ]'
mv "$(L)/vault-gate-match.py" "$T/matcher.off"; hook "$LS"
check "hook: the matcher missing: the gate runs (fail closed), said so" '[ -e "$T/gate.calls" ] && grep -q "matcher failed" "$T/hook.out"'
mv "$T/matcher.off" "$(L)/vault-gate-match.py"; chmod 000 "$(L)/vault-gate-match.py"; hook "$LS"
check "hook: the matcher unreadable: the gate runs" '[ -e "$T/gate.calls" ]'
chmod 755 "$(L)/vault-gate-match.py"; hook "$LS" "$T/nopy"
check "hook: no python3: the gate runs" '[ -e "$T/gate.calls" ]'
hook 'not json'
check "hook: input jq cannot read: the gate runs" '[ -e "$T/gate.calls" ]'
GATE_RC=1 hook "$CLI"
check "hook: a gate that fails (rc 1) blocks with exit 2" '[ $RC -eq 2 ] && grep -q "BLOCKED" "$T/hook.out"'
GATE_RC=2 hook "$CLI"
check "hook: a gate that blocks still blocks (exit 2)" '[ $RC -eq 2 ]'
mv "$(L)/vault-gate.sh" "$T/gate.off"; hook "$CLI"
check "hook: the gate missing: blocked with exit 2, said so" '[ $RC -eq 2 ] && grep -q "BLOCKED: vault-gate: .*missing" "$T/hook.out"'

# --- #36 r3 #3: --check accepts a hook only as the exact command install writes, under the Bash matcher ---------------
sethook() { python3 -I -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)); e=s["hooks"]["PreToolUse"][0]; e["matcher"]=sys.argv[2]; e["hooks"][0]["command"]=sys.argv[3] if len(sys.argv)>3 else e["hooks"][0]["command"]; json.dump(s,open(p,"w"))' "$H/.claude/settings.local.json" "$@"; }
clean chkecho; sethook Bash 'echo "$HOME/.local/lib/vault-gate/vault-gate.sh"'; inenv_check
check "--check: a hook that only mentions the verified path is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*not the command install.sh writes" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
clean chkmatcher; sethook Write; inenv_check
check "--check: the exact command under a non-Bash matcher is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*matcher .Write., not Bash" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
clean chkexact; inenv_check
check "--check: the exact command under Bash is ok" '[ $RC -eq 0 ] && grep -q "^ok    hook in .*the command install.sh writes" "$T/out"'

# --- #36 r4 #1: the rc verdict is measured: real shells (-ic, -lc, -lic), a decoy bw first on PATH --------------------
check "--check: the measured verdict is reported" 'grep -q "^ok    bash -ic, -lc and -lic .*(measured)" "$T/out"'
evalret() { cat <<'RC'
export PATH="$HOME/.npm-global/bin:$PATH"
eval "$(printf '\162\145\164\165\162\156')"
RC
}
newhome r4eval; mkdir -p "$H/.npm-global/bin"; printf '#!/bin/sh\n' > "$H/.npm-global/bin/bw"; chmod 755 "$H/.npm-global/bin/bw"
evalret > "$H/.bashrc"; cp "$H/.bashrc" "$T/r4eval.before"; inenv install.sh
check "install: a return built at run time (eval of printf-encoded text) is caught by measuring: refused, untouched" '[ $RC -ne 0 ] && grep -q "bash -ic .*npm-global/bin/bw, not ~/.local/bin/bw" "$T/out" && untouched && cmp -s "$H/.bashrc" "$T/r4eval.before"'
rcclean chkr4eval; mkdir -p "$H/.npm-global/bin"; printf '#!/bin/sh\n' > "$H/.npm-global/bin/bw"; chmod 755 "$H/.npm-global/bin/bw"; evalret >> "$H/.bashrc"; inenv_check
check "--check: the same appended to an installed .bashrc is unsupported (measured)" '[ $RC -eq 1 ] && grep -q "^UNSUPPORTED bash -ic .*npm-global/bin/bw" "$T/out"'
newhome r4alias; printf 'alias bw=true\n' > "$H/.bashrc"; inenv install.sh
check "install: a bw alias in .bashrc is refused (measured), untouched" '[ $RC -ne 0 ] && grep -q "bash -ic .*runs alias" "$T/out" && untouched'
newhome r4exec; printf 'exec /bin/true\n' > "$H/.bashrc"; inenv install.sh
check "install: a .bashrc that execs away gives no answer: refused, untouched" '[ $RC -ne 0 ] && grep -q "printed no answer" "$T/out" && untouched'
printf 'PATH="%s:$PATH"\n' "$T/realcli" > "$T/r4benv"; newhome r4benv; inenv install.sh BASH_ENV="$T/r4benv"
check "install: a BASH_ENV that puts the real CLI first is refused (measured), untouched" '[ $RC -ne 0 ] && grep -q "bash -c with BASH_ENV=.*realcli/bw" "$T/out" && untouched'
newhome r4benvok; printf '. "$HOME/.bashrc"\n' > "$T/r4benvok"; inenv install.sh BASH_ENV="$T/r4benvok"
check "install: a BASH_ENV that reads .bashrc passes (the first block runs before any return)" '[ $RC -eq 0 ]'

# --- #36 r4 #2: the shared form needs both its links, leading to verified copies; pending only on HEAD's files -------
sharedhook() { bash "$T/repo/install.sh" --print-hook shared > "$T/shared.cmd"
  python3 -I -c 'import json,sys; json.dump({"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":open(sys.argv[2]).read().rstrip("\n"),"timeout":130000}]}]}}, open(sys.argv[1],"w"))' "$H/.claude/settings.json" "$T/shared.cmd"; }
repointed() { newhome "$1"; synced; old_links; inenv install.sh; sharedhook; fleet; rm -rf "$T/hosts/familiar"; ln -s "$H" "$T/hosts/familiar"; flip; }
repointed r4sh; inenv_check
check "--check: shared form, links repointed to verified copies: ok" '[ $RC -eq 0 ] && grep -q "^ok    hook in $H/.claude/settings.json: .*shared-links form, under Bash, its links leading to verified copies" "$T/out"'
rm "$H/.claude/scripts/vault-gate-match.py"; inenv_check
check "--check: shared form with its matcher link missing is drift, not ok" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate-match.py is missing" "$T/out" && grep -q "^DRIFT hook in $H/.claude/settings.json runs .*not both good" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
repointed r4shgate; rm "$H/.claude/scripts/vault-gate.sh"; inenv_check
check "--check: shared form with its gate link missing is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate.sh is missing" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
repointed r4shbad; echo x >> "$(L)/vault-gate-match.py"; inenv_check
check "--check: shared form whose link leads to a copy that fails its hash is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate-match.py links to .*did not pass" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
legacy r4legmod; hooked; sharedhook; echo x >> "$H/Projects/vault-gate/vault-gate.sh"; inenv_check
check "--check: a pending link to a checkout file that is not HEAD's is drift, not pending" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate.sh links to .*not HEAD" "$T/out"'
legacy r4leggone; hooked; sharedhook; rm "$H/Projects/vault-gate/vault-gate-match.py"; inenv_check
check "--check: a pending link whose checkout file is gone is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate-match.py links to" "$T/out"'
legacy r4legok; hooked; sharedhook; inenv_check
check "--check: pending links on HEAD's files, shared hook: exit 3, the hook pending, not ok" '[ $RC -eq 3 ] && grep -q "^PENDING hook in $H/.claude/settings.json" "$T/out" && ! grep -q "^DRIFT" "$T/out" && ! grep -q "^ok    hook in $H/.claude/settings.json" "$T/out"'

# --- #36 r4 #3: the whole hook entry is judged (type, async, timeout), and settings that turn hooks off are drift -----
setentry() { python3 -I -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)); h=s["hooks"]["PreToolUse"][0]["hooks"][0]; h.update(json.loads(sys.argv[2])); json.dump(s,open(p,"w"))' "$H/.claude/settings.local.json" "$1"; }
setkey() { python3 -I -c 'import json,os,sys; p=sys.argv[1]; s=json.load(open(p)) if os.path.exists(p) else {}; s[sys.argv[2]]=json.loads(sys.argv[3]); json.dump(s,open(p,"w"))' "$@"; }
clean r4prompt; setentry '{"type":"prompt"}'; inenv_check
check "--check: the exact command as a prompt hook is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*its entry is .*prompt" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
clean r4async; setentry '{"async":true}'; inenv_check
check "--check: the exact command as an async hook is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*its entry is .*async" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
clean r4timeout; setentry '{"timeout":5}'; inenv_check
check "--check: the exact command with a 5 s timeout is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*its entry is .*\"timeout\": 5" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
clean r4disg; setkey "$H/.claude/settings.json" disableAllHooks true; inenv_check
check "--check: disableAllHooks in settings.json is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/settings.json sets disableAllHooks" "$T/out"'
clean r4disl; setkey "$H/.claude/settings.local.json" disableAllHooks true; inenv_check
check "--check: disableAllHooks in settings.local.json is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/settings.local.json sets disableAllHooks" "$T/out"'
clean r4disx; setkey "$T/r4extra.json" disableAllHooks 1
env -u VAULT_GATE_SYNC_ROOTS_OK HOME="$H" XDG_RUNTIME_DIR="$T/run" PATH="$T/bin:/usr/bin:/bin" VAULT_GATE_EXTRA_SETTINGS="$T/r4extra.json" bash "$T/repo/install.sh" --check > "$T/out" 2>&1; RC=$?
check "--check: a truthy disableAllHooks in a further settings file is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $T/r4extra.json sets disableAllHooks" "$T/out"'
clean r4disoff; setkey "$H/.claude/settings.json" disableAllHooks false; inenv_check
check "--check: disableAllHooks false changes nothing" '[ $RC -eq 0 ]'
# self-review: two more ways the checks pass while the protection is off
clean r4zsh; SHELL=/bin/zsh inenv_check
check "--check: a SHELL that is not bash is drift (its start files are not measured)" '[ $RC -eq 1 ] && grep -q "^DRIFT SHELL is ./bin/zsh., not bash" "$T/out"'
clean r4ccdir; CLAUDE_CONFIG_DIR="$T/elsewhere" inenv_check
check "--check: a CLAUDE_CONFIG_DIR other than ~/.claude is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT CLAUDE_CONFIG_DIR is $T/elsewhere" "$T/out"'
echo "$fails failure(s)"; [ "$fails" -eq 0 ]

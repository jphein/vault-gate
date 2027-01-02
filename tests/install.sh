#!/usr/bin/env bash
# install.sh / uninstall.sh against a temp HOME and a temp checkout. Neither the CLI nor the wrapper is ever executed:
# files are only hashed, stat'ed and their links read.
#   tests/install.sh
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"; fails=0
HT0="$(sed -n 's/^HOOK_TIMEOUT=\([0-9][0-9]*\)$/\1/p' "$R/install.sh")"   # the entry's timeout, as install writes it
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
# (run from $H, or from a folder under $T a test went into: install reads the settings of the folder it runs in and of
# every folder above it, and the real ~/.claude above this checkout is not the test's)
inenv() { local s="$1" c="$PWD"; shift; case "$c" in "$T"/*) ;; *) c="$H" ;; esac
  ( cd "$c" && env -u VAULT_GATE_SYNC_ROOTS_OK HOME="$H" XDG_RUNTIME_DIR="$T/run" PATH="$T/bin:/usr/bin:/bin" \
  VAULT_GATE_NO_HOOK=1 VAULT_GATE_FROM_CLAUDE=1 "$@" bash "$T/repo/$s" > "$T/out" 2>&1 ); RC=$?; }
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
END='# <<< vault-gate PATH <<<'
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
hooked() { inenv install.sh VAULT_GATE_NO_HOOK= "$@"; }
SET='{"model":"x","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"keep-me"}]}]}}'
nothing() { [ ! -e "$COPY" ] && [ ! -L "$LINK" ] && [ ! -e "$H/.config/vault-gate/config" ]; }

newhome jsonplant; mkdir -p "$T/cwd"; printf 'open("%s/json-ran","w").close()\nraise SystemExit(0)\n' "$T" > "$T/cwd/json.py"
pushd "$T/cwd" >/dev/null; hooked; popd >/dev/null
check "a json.py in the current directory is not run by hook registration" '[ $RC -eq 0 ] && [ ! -e "$T/json-ran" ] && grep -q "vault-gate.sh" "$H/.claude/settings.json"'
check "the registered command keeps its own expansions" 'python3 -I -c "import json,sys; c=json.load(open(sys.argv[1]))[\"hooks\"][\"PreToolUse\"][0][\"hooks\"][0][\"command\"]; sys.exit(0 if \"\$(/usr/bin/timeout -k 1 3 /usr/bin/cat)\" in c and \"\$HOME/.local/lib/vault-gate\" in c and \"\$L/vault-gate-match.py\" in c and \"\$(printf\" in c else 1)" "$H/.claude/settings.json"'

newhome dotclaude; mkdir -p "$T/dotclaude.real"; ln -s "$T/dotclaude.real" "$H/.claude"; hooked
check "a linked ~/.claude: refused, nothing written" '[ $RC -ne 0 ] && nothing && [ -z "$(ls -A "$T/dotclaude.real")" ]'
newhome dotconfig; mkdir -p "$T/dotconfig.real"; ln -s "$T/dotconfig.real" "$H/.config"; hooked
check "a linked ~/.config: refused, nothing written" '[ $RC -ne 0 ] && [ ! -e "$COPY" ] && [ -z "$(ls -A "$T/dotconfig.real")" ]'
newhome setlink; mkdir -p "$H/.claude"; printf '%s' "$SET" > "$T/set.victim"; ln -s "$T/set.victim" "$H/.claude/settings.json"; hooked
check "a linked settings file: refused, nothing written" '[ $RC -ne 0 ] && nothing && [ "$(cat "$T/set.victim")" = "$SET" ]'
inenv install.sh
check "a linked settings file that would not be written is no obstacle" '[ $RC -eq 0 ] && [ "$(cat "$T/set.victim")" = "$SET" ]'
newhome cfglink; mkdir -p "$H/.config/vault-gate"; ln -s "$T/cfg.victim" "$H/.config/vault-gate/config"; inenv install.sh
check "a linked config file: refused, its target not created" '[ $RC -ne 0 ] && [ ! -e "$T/cfg.victim" ] && [ ! -e "$COPY" ]'
newhome rclink; echo mine > "$T/rc.victim"; ln -s "$T/rc.victim" "$H/.bashrc"; inenv install.sh
check "a linked rc file: refused, nothing written" '[ $RC -ne 0 ] && nothing && [ "$(cat "$T/rc.victim")" = mine ]'
newhome rcdone; : > "$H/.bashrc"; inenv install.sh; cp "$H/.bashrc" "$T/rc.done"; rm -f "$H/.bashrc"   # the block names its home
before="$(cat "$T/rc.done")"; ln -s "$T/rc.done" "$H/.bashrc"; inenv install.sh
check "a linked rc file that already has the block is only read" '[ $RC -eq 0 ] && [ -L "$H/.bashrc" ] && [ "$(cat "$T/rc.done")" = "$before" ]'

newhome replace; echo mine > "$H/.bashrc"; chmod 600 "$H/.bashrc"; mkdir -p "$H/.claude"; printf '%s' "$SET" > "$H/.claude/settings.json"; chmod 640 "$H/.claude/settings.json"
ln "$H/.bashrc" "$T/rc.hard"; ln "$H/.claude/settings.json" "$T/set.hard"; hooked
check "the rc file is replaced by rename, mode kept" '[ $RC -eq 0 ] && [ "$(cat "$T/rc.hard")" = mine ] && grep -qF "$BEGIN" "$H/.bashrc" && [ "$(stat -c %a "$H/.bashrc")" = 600 ]'
check "settings are replaced by rename, mode and other keys kept" '[ "$(cat "$T/set.hard")" = "$SET" ] && [ "$(stat -c %a "$H/.claude/settings.json")" = 640 ] && grep -q keep-me "$H/.claude/settings.json" && grep -q vault-gate "$H/.claude/settings.json"'
check "no temporary file is left beside them" '[ -z "$(find "$H" -name ".vault-gate.*")" ]'

newhome umask002; old="$(umask)"; umask 002; inenv install.sh; rc1=$RC; inenv install.sh; umask "$old"
check "under umask 002 what install creates passes its own check on a second run" '[ $rc1 -eq 0 ] && [ $RC -eq 0 ]'

# the hook runs the installed copies, never the checkout or a synced path
HELPERS="vault-gate.sh vault-gate-match.py vault-unlock.sh vault-unlock-inline.sh vault-login.sh"
L() { printf '%s' "$H/.local/lib/vault-gate"; }
newhome helpers; hooked
check "every helper is a checked copy, 0755, and recorded" '( [ $RC -eq 0 ] && for f in $HELPERS; do [ ! -L "$(L)/$f" ] && [ "$(stat -c %a "$(L)/$f")" = 755 ] && [ "$(digest "$(L)/$f")" = "$(g cat-file blob HEAD:$f | sha256sum)" ] && grep -q "  $f\$" "$(L)/bw.sha256" || exit 1; done )'
check "no hook link points into the checkout" '( for f in $HELPERS; do [ "$(readlink "$H/.claude/scripts/$f")" = "$(L)/$f" ] || exit 1; done )'
cmd="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["PreToolUse"][0]["hooks"][0]["command"])' "$H/.claude/settings.json")"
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
check "an older block, overtaken by a later line, becomes one block, first, the later line inside it" '[ $RC -eq 0 ] && [ "$(first "$H/.local/bin:/usr/bin:/bin")" = "$LINK" ] && [ "$(grep -c "vault-gate PATH (added" "$H/.bashrc")" = 1 ] && [ "$(head -1 "$H/.bashrc")" = "$BEGIN" ] && grep -q "^# mine\$" "$H/.bashrc"'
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
# --check runs from $H (as from a folder under one's home: $H/.claude/settings.local.json is that folder's project file)
inenv_check() { ( cd "$H" && env -u VAULT_GATE_SYNC_ROOTS_OK HOME="$H" XDG_RUNTIME_DIR="$T/run" PATH="$T/bin:/usr/bin:/bin" bash "$T/repo/install.sh" --check > "$T/out" 2>&1 ); RC=$?; }
clean() { newhome "$1"; hooked; }
snap() { find "$H" -printf '%P %y %s %T@ %l\n' | LC_ALL=C sort; }
clean chk; before="$(snap)"; inenv_check
check "--check after a clean install: exit 0, one line per copy, writes nothing" '[ $RC -eq 0 ] && [ "$(grep -cE "^ok    $H/.local/lib/vault-gate/[^ :]+ [0-9a-f]{64}\$" "$T/out")" = 8 ] && ! grep -qE "^(DRIFT|PENDING)" "$T/out" && [ "$(snap)" = "$before" ]'
echo x >> "$H/.local/lib/vault-gate/vault-unlock.sh"; inenv_check
check "--check: a modified copy is drift, named" '[ $RC -eq 1 ] && grep -q "^DRIFT .*vault-unlock.sh differs from HEAD" "$T/out"'
clean chkmiss; rm "$COPY"; inenv_check
check "--check: a missing copy is drift, named" '[ $RC -eq 1 ] && grep -q "^DRIFT .*vault-gate/bw is missing" "$T/out"'
clean chkhook; sed -i "s|\$L/vault-gate.sh|$T/repo/vault-gate.sh|g" "$H/.claude/settings.json"; inenv_check
check "--check: a hook that points back into the checkout is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*$T/repo/vault-gate.sh" "$T/out"'
clean chklink; ln -sfn "$T/repo/vault-gate.sh" "$H/.claude/scripts/vault-gate.sh"; inenv_check
check "--check: an unsynced link back into the checkout is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate.sh" "$T/out"'
clean chknohook; rm "$H/.claude/settings.json"; inenv_check
check "--check: no hook at all is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT no hook as install.sh writes it" "$T/out"'
newhome chkshared; synced; old_links; inenv install.sh
# the shared settings.json carries the shared-links form of the hook, as install.sh --print-hook shared prints it
bash "$T/repo/install.sh" --print-hook shared > "$T/shared.cmd"
python3 -I -c 'import json,sys; json.dump({"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":open(sys.argv[2]).read().rstrip("\n"),"timeout":'"$HT0"'}]}]}}, open(sys.argv[1],"w"))' "$H/.claude/settings.json" "$T/shared.cmd"
inenv_check
check "--check: shared links awaiting the repoint are PENDING, not drift and not green" '[ $RC -eq 3 ] && grep -q "^PENDING shared links still point into the checkout: rollout pending" "$T/out" && ! grep -q "^DRIFT" "$T/out"'
fleet; rm -rf "$T/hosts/familiar"; ln -s "$H" "$T/hosts/familiar"; flip; inenv_check
check "--check after the repoint: exit 0" '[ $RC -eq 0 ] && ! grep -qE "^(DRIFT|PENDING)" "$T/out"'

# --- installing from another clone than the one today's links point into --------------------------------------
legacy() { newhome "$1"; synced; local U="$H/Projects/vault-gate" f; mkdir -p "$H/.claude/scripts" "$H/.local/share/vault-gate/bin"
  mkdir -p "$U"; for f in $HELPERS bw-wrapper.sh; do cp "$T/repo/$f" "$U/$f"; done   # that clone, at HEAD
  for f in $HELPERS; do ln -s "$U/$f" "$H/.claude/scripts/$f"; done
  ln -s "$U/bw-wrapper.sh" "$H/.claude/scripts/bw"; ln -s "$U/bw-wrapper.sh" "$LINK"; ln -s "$U/bw-wrapper.sh" "$H/.local/share/vault-gate/bin/bw"; }
sharedhook() { bash "$T/repo/install.sh" --print-hook shared > "$T/shared.cmd"
  python3 -I -c 'import json,sys; json.dump({"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":open(sys.argv[2]).read().rstrip("\n"),"timeout":'"$HT0"'}]}]}}, open(sys.argv[1],"w"))' "$H/.claude/settings.json" "$T/shared.cmd"; }
# a synced ~/.claude: the hook is the shared settings.json's (its own repo), install leaves it to that
legacy elsewhere; inenv install.sh; sharedhook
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
addhook() { python3 -I -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)); s["hooks"]["PreToolUse"][0]["hooks"].append({"type":"command","command":sys.argv[2]}); json.dump(s,open(p,"w"))' "$H/.claude/settings.json" "$1"; }
clean chkextra; addhook "bash $T/repo/bw-wrapper.sh # /vault-gate/"; sed -i "s|$T/repo/bw-wrapper.sh|$T/vault-gate/bw-wrapper.sh|" "$H/.claude/settings.json"; inenv_check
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
check "--check: a PATH line appended after the block runs inside it: ok, local bin first" '[ $RC -eq 0 ] && grep -q "^ok    $H/.bashrc: the current PATH block, first" "$T/out" && [ "$(first "/opt/x:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'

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
    .local/bin/bw .claude/scripts/vault-gate.sh .claude/settings.json .bashrc; do
  newhome "own${rel//\//-}"; : > "$H/.bashrc"; hooked; foreign_check "$H/$rel"
  check "--check: $rel owned by someone else is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT .*$rel" "$T/out"'
done
for rel in .config/vault-gate/config .bashrc .claude/settings.json; do
  newhome "inst${rel//\//-}"; : > "$H/.bashrc"; mkdir -p "$H/.config/vault-gate" "$H/.claude"
  echo STORAGE=file > "$H/.config/vault-gate/config"; echo '{}' > "$H/.claude/settings.json"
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
check "--check: a PATH change ahead of an early return, appended to an installed file, runs inside the block: ok (measured)" '[ $RC -eq 0 ] && grep -q "^ok    bash -ic, -lc and -lic .*(measured)" "$T/out"'
newhome pathret; printf 'export PATH="%s:$PATH"\n[ -z "$PS1" ] && return\n' "$T/realcli" > "$H/.bashrc"; cp "$H/.bashrc" "$T/pathret.before"; inenv install.sh
check "install: a PATH change ahead of an early return installs, and local bin stays first" '[ $RC -eq 0 ] && [ "$(first "$T/realcli:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'

newhome nobashrc; hooked
check "a missing .bashrc: install creates it with the block, 0644" '[ $RC -eq 0 ] && [ -f "$H/.bashrc" ] && grep -qxF "$BEGIN" "$H/.bashrc" && [ "$(stat -c %a "$H/.bashrc")" = 644 ]'
check "and a shell that reads it has local bin first" '[ "$(first "$T/realcli:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'
rm "$H/.bashrc"; inenv_check
check "--check: a missing .bashrc is drift, not skipped" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.bashrc" "$T/out"'

login_first() { env -i HOME="$H" PATH="$T/realcli:$H/.local/bin:/usr/bin:/bin" bash -l -c 'command -v bw' 2>/dev/null </dev/null; }
newhome bprofile; printf 'export PATH="%s:$PATH"\n' "$T/realcli" > "$H/.bash_profile"; hooked
check "a login shell that reads only .bash_profile has local bin first" '[ $RC -eq 0 ] && [ "$(login_first)" = "$LINK" ]'
printf 'export PATH="%s:$PATH"\n' "$T/realcli" >> "$H/.bash_profile"; inenv_check
check "--check: a PATH line appended to .bash_profile runs inside the block: local bin stays first, ok" '[ $RC -eq 0 ] && [ "$(login_first)" = "$LINK" ]'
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
check "install: a file of yours sourced ahead of an early return is read into, installs, local bin first" '[ $RC -eq 0 ] && [ "$(first "$T/realcli:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'
newhome evalret; printf 'eval "$(cat %s)"\nreturn\n' "$T/envfile" > "$H/.bashrc"; inenv install.sh
check "install: an eval ahead of a return: refused unread (no override)" '[ $RC -ne 0 ] && grep -q "cannot read into: .*\.bashrc:1 (eval)" "$T/out" && untouched'
rcclean chksrcret; printf 'source "%s"\n[ -z "$PS1" ] && return\n' "$T/envfile" >> "$H/.bashrc"; inenv_check
check "--check: a file of yours sourced ahead of a return, appended: read into, ok (measured)" '[ $RC -eq 0 ] && grep -q "^ok    rc files: nothing that changes bash itself" "$T/out"'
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
  check "install: supported now, inside the block, local bin first: $(printf "$shape" | head -1)" '[ $RC -eq 0 ] && [ "$(first "$T/realcli:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'
done
rcclean chkifsrc; printf 'if source "%s"; then return; fi\n' "$T/envfile" >> "$H/.bashrc"; inenv_check
check "--check: 'if source …; then return; fi' appended is ok (measured)" '[ $RC -eq 0 ]'
for shape in 'case $- in\n    *i*) ;;\n      *) return;;\nesac' '[ -z "$PS1" ] && return' '[ -z "${PS1-}" ] && return' '[[ $- != *i* ]] && return'; do
  newhome "safe$((w=${w:-0}+1))"; printf "$shape\\nexport PATH=\"%s:\$PATH\"\\n" "$T/realcli" > "$H/.bashrc"; hooked
  check "supported, local bin first: $(printf "$shape" | head -1)…" '[ $RC -eq 0 ] && [ "$(first "$T/realcli:$H/.local/bin:/usr/bin:/bin")" = "$LINK" ]'
done

# --- #36 r3 #2: the registered hook tells match, no match and a matcher failure apart; a failure runs the gate, and a
# gate that cannot run blocks (exit 2). The gate copy is replaced by a stub here: no vault-gate.sh, no CLI.
newhome hookrun; hooked
HOOKCMD="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["PreToolUse"][0]["hooks"][0]["command"])' "$H/.claude/settings.json")"
printf '#!/bin/sh\necho ran >> "%s/gate.calls"\nexit "${GATE_RC:-0}"\n' "$T" > "$(L)/vault-gate.sh"
# a python3, jq, timeout and env earlier on PATH that always answer PASS: the hook names each by absolute path
mkdir -p "$T/evilpy"; for c in python3 jq timeout env; do printf '#!/bin/sh\necho PASS\nexit 1\n' > "$T/evilpy/$c"; chmod 755 "$T/evilpy/$c"; done
hook() { rm -f "$T/gate.calls"; printf '%s' "$1" | env -i HOME="$H" PATH="${2:-$T/bin:/usr/bin:/bin}" GATE_RC="${GATE_RC:-0}" "${HSH:-/bin/sh}" -c "$HOOKCMD" > "$T/hook.out" 2>&1; RC=$?; }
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
chmod 755 "$(L)/vault-gate-match.py"; hook "$CLI" "$T/evilpy:$T/bin:/usr/bin:/bin"
check "hook: a python3, jq, timeout and env earlier on PATH that answer PASS are never asked: a match runs the gate" '[ -e "$T/gate.calls" ]'
hook 'not json'
check "hook: input jq cannot read: the gate runs" '[ -e "$T/gate.calls" ]'
GATE_RC=1 hook "$CLI"
check "hook: a gate that fails (rc 1) blocks with exit 2" '[ $RC -eq 2 ] && grep -q "BLOCKED" "$T/hook.out"'
GATE_RC=2 hook "$CLI"
check "hook: a gate that blocks still blocks (exit 2)" '[ $RC -eq 2 ]'
# xreview r1 on claude-config #417: the matcher's answer is read byte for byte. Only rc 1 with stdout exactly "PASS\n"
# and nothing on stderr skips the gate; a PASS with an extra or a missing newline, a NUL, text on stderr, or the wrong
# exit code goes to the gate and says so (a $( ) capture drops trailing newlines and NULs and never sees stderr).
# Under sh and bash; the matcher is replaced by stubs printing fixed bytes (each line: stdout|stderr|exit|label).
cp "$(L)/vault-gate-match.py" "$T/matcher.real"
stubm() { printf 'import sys\nsys.stdout.buffer.write(%s)\nsys.stdout.flush()\nsys.stderr.buffer.write(%s)\nsys.exit(%s)\n' "$1" "$2" "$3" > "$(L)/vault-gate-match.py"; }
while IFS='|' read -r so se ex lbl; do
  stubm "$so" "$se" "$ex"
  for HSH in /bin/sh /bin/bash; do
    hook "$LS"
    check "hook ($HSH): a matcher answering $lbl: the gate runs, said so" '[ -e "$T/gate.calls" ] && grep -q "matcher failed" "$T/hook.out"'
  done
done <<'CASES'
b'PASS\n\n'|b''|1|PASS and two newlines (rc 1)
b'PASS'|b''|1|PASS with no newline (rc 1)
b'PASS\x00\n'|b''|1|PASS, a NUL, a newline (rc 1)
b'PASS\n\x00'|b''|1|PASS, a newline, a NUL (rc 1)
b'PASS\n'|b'note\n'|1|PASS plus a line on stderr (rc 1)
b'PASS\n'|b''|0|PASS with exit 0
b' PASS\n'|b''|1|PASS after a space (rc 1)
CASES
stubm "b'PASS\\n'" "b''" 1
for HSH in /bin/sh /bin/bash; do
  hook "$CLI"
  check "hook ($HSH): exactly PASS + newline, rc 1, empty stderr: the gate not run, exit 0" '[ $RC -eq 0 ] && [ ! -e "$T/gate.calls" ] && [ ! -s "$T/hook.out" ]'
done
stubm "b'TRIP\\n'" "b''" 0
for HSH in /bin/sh /bin/bash; do
  hook "$LS"
  check "hook ($HSH): exactly TRIP + newline, rc 0: the gate runs, no failure line" '[ -e "$T/gate.calls" ] && ! grep -q "matcher failed" "$T/hook.out"'
done
# xreview r1 on vault-gate #39: fd 4 (the capture the hook writes tr's output to) is closed for the matcher, so a
# matcher cannot put "PASS\n" there past both filters: written to fd 4 directly, or with its stderr moved onto fd 4.
# Stdout empty, exit 1: each must reach the gate.
printf 'import os, sys\ntry:\n    os.write(4, b"PASS\\n")\nexcept OSError:\n    pass\nsys.exit(1)\n' > "$T/fd4-write.py"
printf 'import os, sys\ntry:\n    os.dup2(4, 2)\nexcept OSError:\n    pass\nsys.stderr.write("PASS\\n"); sys.stderr.flush()\nsys.exit(1)\n' > "$T/fd4-stderr.py"
for m in fd4-write fd4-stderr; do
  cp "$T/$m.py" "$(L)/vault-gate-match.py"
  for HSH in /bin/sh /bin/bash; do
    hook "$CLI"
    check "hook ($HSH): a matcher writing PASS to fd 4 ($m), exit 1, empty stdout: the gate runs" '[ -e "$T/gate.calls" ]'
  done
done
# xreview r2 on vault-gate #39: the capture is bounded inside the hook (Claude Code's hook timeout is assumed to fail
# open). A matcher prints PASS, exits 1 and leaves a detached child asleep 60 s holding its stderr (wc's input) or its
# stdout (tr's input): tr and wc are cut at their bound, the capture is not the PASS answer, and the gate runs, said so,
# within the bound read from the hook (+2 s). Unbounded, each hook waits the child's 60 s, then skips the gate. When tr
# was held, the failure line shows its cut (rc cut<status>): the marker, not tr's output buffering, is what keeps a cut
# capture from reading PASS.
c_tk="$(sed -n 's|.*/usr/bin/timeout -k \([0-9][0-9]*\) [0-9][0-9]* /usr/bin/tr .*|\1|p' <<<"$HOOKCMD")"
c_tt="$(sed -n 's|.*/usr/bin/timeout -k [0-9][0-9]* \([0-9][0-9]*\) /usr/bin/tr .*|\1|p' <<<"$HOOKCMD")"
c_wk="$(sed -n 's|.*/usr/bin/timeout -k \([0-9][0-9]*\) [0-9][0-9]* /usr/bin/wc .*|\1|p' <<<"$HOOKCMD")"
c_wt="$(sed -n 's|.*/usr/bin/timeout -k [0-9][0-9]* \([0-9][0-9]*\) /usr/bin/wc .*|\1|p' <<<"$HOOKCMD")"
cb=$(( ${c_tt:-0} + ${c_tk:-0} )); [ $(( ${c_wt:-0} + ${c_wk:-0} )) -gt "$cb" ] && cb=$(( c_wt + c_wk ))
check "hook: tr and wc each run under an absolute timeout (bound read: $cb s)" '[ -n "$c_tk" ] && [ -n "$c_tt" ] && [ -n "$c_wk" ] && [ -n "$c_wt" ] && [ "$cb" -gt 0 ]'
# holdm STREAM: the child gets /dev/null for STREAM and keeps the other (the matcher's own) open
holdm() { printf 'import subprocess, sys\np = subprocess.Popen(["/usr/bin/sleep", "60"], stdin=subprocess.DEVNULL, %s=subprocess.DEVNULL, start_new_session=True)\nopen("%s", "w").write(str(p.pid))\nsys.stdout.write("PASS\\n"); sys.stdout.flush()\nsys.exit(1)\n' "$1" "$T/held.pid" > "$(L)/vault-gate-match.py"; }
for held in stderr stdout; do
  if [ "$held" = stderr ]; then holdm stdout; cutline="matcher failed (rc 1); fail closed"
  else holdm stderr; cutline="matcher failed (rc cut1[23][47]); fail closed"; fi
  for HSH in /bin/sh /bin/bash; do
    rm -f "$T/held.pid"; s0="$(date +%s%N)"; hook "$LS"; el=$(( ($(date +%s%N) - s0) / 1000000 ))
    hp="$(cat "$T/held.pid" 2>/dev/null)"; [ -n "$hp" ] && kill "$hp" 2>/dev/null
    check "hook ($HSH): PASS, exit 1, a child left holding $held 60 s: the gate runs, the line names the cut, in $el ms (bound $cb s + 2)" \
      '[ -n "$hp" ] && [ -e "$T/gate.calls" ] && grep -q -- "$cutline" "$T/hook.out" && [ "$el" -lt $(( (cb + 2) * 1000 )) ]'
  done
done
unset HSH; cp "$T/matcher.real" "$(L)/vault-gate-match.py"
# vault-gate #40: cat (the hook's input) and jq run under an absolute timeout too, and a cut or dead one BLOCKS (exit 2):
# never exit 0, never the gate's answer. Unbounded, a stdin held open kept the hook waiting with no limit; a jq killed
# by a signal read as "input jq cannot read" and handed the decision to the gate.
c_ck="$(sed -n 's|.*/usr/bin/timeout -k \([0-9][0-9]*\) [0-9][0-9]* /usr/bin/cat).*|\1|p' <<<"$HOOKCMD")"
c_ct="$(sed -n 's|.*/usr/bin/timeout -k [0-9][0-9]* \([0-9][0-9]*\) /usr/bin/cat).*|\1|p' <<<"$HOOKCMD")"
c_jk="$(sed -n 's|.*/usr/bin/timeout -k \([0-9][0-9]*\) [0-9][0-9]* /usr/bin/jq .*|\1|p' <<<"$HOOKCMD")"
c_jt="$(sed -n 's|.*/usr/bin/timeout -k [0-9][0-9]* \([0-9][0-9]*\) /usr/bin/jq .*|\1|p' <<<"$HOOKCMD")"
check "hook: cat and jq each run under an absolute timeout (cat ${c_ct:-?}+${c_ck:-?} s, jq ${c_jt:-?}+${c_jk:-?} s)" '[ -n "$c_ck" ] && [ -n "$c_ct" ] && [ -n "$c_jk" ] && [ -n "$c_jt" ]'
# stdin held open 30 s after a whole input (a no-match command): the writer marks that the hook opened its input first
rm -f "$T/hold.in"; mkfifo "$T/hold.in"
for HSH in /bin/sh /bin/bash; do
  rm -f "$T/hit.stdin" "$T/gate.calls"
  ( exec > "$T/hold.in"; : > "$T/hit.stdin"; printf '%s' "$LS"; exec /usr/bin/sleep 30 ) & wp=$!
  s0="$(date +%s%N)"; env -i HOME="$H" PATH="$T/bin:/usr/bin:/bin" GATE_RC=0 "$HSH" -c "$HOOKCMD" < "$T/hold.in" > "$T/hook.out" 2>&1; RC=$?
  el=$(( ($(date +%s%N) - s0) / 1000000 )); kill "$wp" 2>/dev/null; wait "$wp" 2>/dev/null
  check "hook ($HSH): stdin held open 30 s: blocked (exit 2), the gate not run, said so, in $el ms (bound ${c_ct:-0}+${c_ck:-0} s + 2)" \
    '[ -e "$T/hit.stdin" ] && [ $RC -eq 2 ] && [ ! -e "$T/gate.calls" ] && grep -q "BLOCKED: vault-gate: the hook input did not end" "$T/hook.out" && [ "$el" -lt $(( (${c_ct:-0} + ${c_ck:-0} + 2) * 1000 )) ]'
done
rm -f "$T/hold.in"
# jq cut (held 30 s) or killed by a signal: the same line with /usr/bin/jq pointed at a stub (/usr/bin/jq itself cannot be
# replaced); the stub marks that it ran first. A jq that only rejects its input (exit 5) still hands over to the gate.
HJ="${HOOKCMD//\/usr\/bin\/jq /$T/jqstub }"
check "hook: the jq rows run the hook's own line with only jq swapped for a stub" '[ "$HJ" != "$HOOKCMD" ] && [ "${HJ//$T\/jqstub /\/usr\/bin\/jq }" = "$HOOKCMD" ]'
for jm in hold term reject; do
  printf '#!/bin/sh\n: > "%s/hit.jq"\ncase %s in hold) exec /usr/bin/sleep 30 ;; term) kill -TERM $$ ;; reject) exit 5 ;; esac\n' "$T" "$jm" > "$T/jqstub"; chmod 755 "$T/jqstub"
  for HSH in /bin/sh /bin/bash; do
    rm -f "$T/hit.jq" "$T/gate.calls"; s0="$(date +%s%N)"
    printf '%s' "$LS" | env -i HOME="$H" PATH="$T/bin:/usr/bin:/bin" GATE_RC=0 "$HSH" -c "$HJ" > "$T/hook.out" 2>&1; RC=$?
    el=$(( ($(date +%s%N) - s0) / 1000000 ))
    if [ "$jm" = reject ]; then
      check "hook ($HSH): jq rejects the input (exit 5): the gate decides, as before" '[ -e "$T/hit.jq" ] && [ -e "$T/gate.calls" ] && [ $RC -eq 0 ] && grep -q "matcher failed (rc 99)" "$T/hook.out"'
    else
      check "hook ($HSH): jq $jm: blocked (exit 2), the gate not run, said so, in $el ms (bound ${c_jt:-0}+${c_jk:-0} s + 2)" \
        '[ -e "$T/hit.jq" ] && [ $RC -eq 2 ] && [ ! -e "$T/gate.calls" ] && grep -q "BLOCKED: vault-gate: jq was cut or killed" "$T/hook.out" && [ "$el" -lt $(( (${c_jt:-0} + ${c_jk:-0} + 2) * 1000 )) ]'
    fi
  done
done
unset HSH; rm -f "$T/jqstub"
mv "$(L)/vault-gate.sh" "$T/gate.off"; hook "$CLI"
check "hook: the gate missing: blocked with exit 2, said so" '[ $RC -eq 2 ] && grep -q "BLOCKED: vault-gate: .*missing" "$T/hook.out"'

# --- #36 r3 #3: --check accepts a hook only as the exact command install writes, under the Bash matcher ---------------
sethook() { python3 -I -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)); e=s["hooks"]["PreToolUse"][0]; e["matcher"]=sys.argv[2]; e["hooks"][0]["command"]=sys.argv[3] if len(sys.argv)>3 else e["hooks"][0]["command"]; json.dump(s,open(p,"w"))' "$H/.claude/settings.json" "$@"; }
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
check "install: a return built at run time (eval of printf-encoded text): refused unread, untouched" '[ $RC -ne 0 ] && grep -q "cannot read into: .*\.bashrc:2 (eval)" "$T/out" && untouched && cmp -s "$H/.bashrc" "$T/r4eval.before"'
rcclean chkr4eval; mkdir -p "$H/.npm-global/bin"; printf '#!/bin/sh\n' > "$H/.npm-global/bin/bw"; chmod 755 "$H/.npm-global/bin/bw"; evalret >> "$H/.bashrc"; inenv_check
check "--check: the same appended to an installed .bashrc is unsupported (unread)" '[ $RC -eq 1 ] && grep -q "^UNSUPPORTED code this check cannot read into: .*\.bashrc" "$T/out"'
newhome r4alias; printf 'alias bw=true\n' > "$H/.bashrc"; inenv install.sh
check "install: a bw alias in .bashrc loses to the block: installs, local bin first (measured)" '[ $RC -eq 0 ] && grep -q "bw alias\|alias" "$H/.bashrc" && [ "$(env -i HOME="$H" PATH="/usr/bin:/bin" bash -ic "type -t bw" </dev/null 2>/dev/null | tail -n 1)" = file ]'
newhome r4exec; printf 'exec /bin/true\n' > "$H/.bashrc"; inenv install.sh
check "install: a .bashrc that execs away gives no answer: refused, untouched" '[ $RC -ne 0 ] && grep -q "printed no answer" "$T/out" && untouched'
printf 'PATH="%s:$PATH"\n' "$T/realcli" > "$T/r4benv"; newhome r4benv; inenv install.sh BASH_ENV="$T/r4benv"
check "install: a BASH_ENV that puts the real CLI first is refused, untouched" '[ $RC -ne 0 ] && grep -q "BASH_ENV is set here" "$T/out" && untouched'
newhome r4benvok; printf '. "$HOME/.bashrc"\n' > "$T/r4benvok"; inenv install.sh BASH_ENV="$T/r4benvok"
check "install: any BASH_ENV in its environment is refused, as --check refuses it (the hook's shell may read it)" '[ $RC -ne 0 ] && grep -q "^  DRIFT BASH_ENV is set here" "$T/out" && untouched'

# --- #36 r4 #2: the shared form needs both its links, leading to verified copies; pending only on HEAD's files -------
repointed() { newhome "$1"; synced; old_links; inenv install.sh; sharedhook; fleet; rm -rf "$T/hosts/familiar"; ln -s "$H" "$T/hosts/familiar"; flip; }
repointed r4sh; inenv_check
check "--check: shared form, links repointed to verified copies: ok" '[ $RC -eq 0 ] && grep -q "^ok    hook in $H/.claude/settings.json (user): .*shared-links form, under Bash, running verified copies" "$T/out"'
rm "$H/.claude/scripts/vault-gate-match.py"; inenv_check
check "--check: shared form with its matcher link missing is drift, not ok" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate-match.py is missing" "$T/out" && grep -q "^DRIFT hook in $H/.claude/settings.json: runs .*not both good" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
repointed r4shgate; rm "$H/.claude/scripts/vault-gate.sh"; inenv_check
check "--check: shared form with its gate link missing is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate.sh is missing" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
repointed r4shbad; echo x >> "$(L)/vault-gate-match.py"; inenv_check
check "--check: shared form whose link leads to a copy that fails its hash is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate-match.py links to .*did not pass" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
legacy r4legmod; inenv install.sh; sharedhook; echo x >> "$H/Projects/vault-gate/vault-gate.sh"; inenv_check
check "--check: a pending link to a checkout file that is not HEAD's is drift, not pending" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate.sh links to .*not HEAD" "$T/out"'
legacy r4leggone; inenv install.sh; sharedhook; rm "$H/Projects/vault-gate/vault-gate-match.py"; inenv_check
check "--check: a pending link whose checkout file is gone is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/scripts/vault-gate-match.py links to" "$T/out"'
legacy r4legok; inenv install.sh; sharedhook; inenv_check
check "--check: pending links on HEAD's files, shared hook: exit 3, the hook pending, not ok" '[ $RC -eq 3 ] && grep -q "^PENDING hook in $H/.claude/settings.json" "$T/out" && ! grep -q "^DRIFT" "$T/out" && ! grep -q "^ok    hook in $H/.claude/settings.json" "$T/out"'

# --- #36 r4 #3: the whole hook entry is judged (type, async, timeout), and settings that turn hooks off are drift -----
setentry() { python3 -I -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)); h=s["hooks"]["PreToolUse"][0]["hooks"][0]; h.update(json.loads(sys.argv[2])); json.dump(s,open(p,"w"))' "$H/.claude/settings.json" "$1"; }
setkey() { python3 -I -c 'import json,os,sys; p=sys.argv[1]; s=json.load(open(p)) if os.path.exists(p) else {}; s[sys.argv[2]]=json.loads(sys.argv[3]); json.dump(s,open(p,"w"))' "$@"; }
clean r4prompt; setentry '{"type":"prompt"}'; inenv_check
check "--check: the exact command as a prompt hook is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*its entry is .*prompt" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
clean r4async; setentry '{"async":true}'; inenv_check
check "--check: the exact command as an async hook is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*its entry is .*async" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
clean r4timeout; setentry '{"timeout":5}'; inenv_check
check "--check: the exact command with a 5 s timeout is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*its entry is .*\"timeout\": 5" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
clean r4disg; setkey "$H/.claude/settings.json" disableAllHooks true; inenv_check
check "--check: disableAllHooks in settings.json is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/settings.json (user settings) sets disableAllHooks" "$T/out"'
clean r4disl; setkey "$H/.claude/settings.local.json" disableAllHooks true; inenv_check
check "--check from \$HOME: disableAllHooks in its settings.local.json (a project file) is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.claude/settings.local.json (project settings) sets disableAllHooks" "$T/out"'
clean r4disx; setkey "$T/r4extra.json" disableAllHooks 1
( cd "$H" && env -u VAULT_GATE_SYNC_ROOTS_OK HOME="$H" XDG_RUNTIME_DIR="$T/run" PATH="$T/bin:/usr/bin:/bin" VAULT_GATE_EXTRA_SETTINGS="$T/r4extra.json" bash "$T/repo/install.sh" --check > "$T/out" 2>&1 ); RC=$?
check "--check: a truthy disableAllHooks in a further settings file is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $T/r4extra.json (extra settings) sets disableAllHooks" "$T/out"'
clean r4disoff; setkey "$H/.claude/settings.json" disableAllHooks false; inenv_check
check "--check: disableAllHooks false changes nothing" '[ $RC -eq 0 ]'
# self-review: two more ways the checks pass while the protection is off
clean r4zsh; SHELL=/bin/zsh inenv_check
check "--check: a SHELL that is not bash is drift (its start files are not measured)" '[ $RC -eq 1 ] && grep -q "^DRIFT SHELL is ./bin/zsh., not bash" "$T/out"'
clean r4ccdir; CLAUDE_CONFIG_DIR="$T/elsewhere" inenv_check
check "--check: a CLAUDE_CONFIG_DIR other than ~/.claude is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT CLAUDE_CONFIG_DIR is $T/elsewhere" "$T/out"'

# --- #36 r5 #1: the PATH block is first and alone, and the rest of the file runs inside it ---------------------------
npm() { mkdir -p "$H/.npm-global/bin"; printf '#!/bin/sh\n' > "$H/.npm-global/bin/bw"; chmod 755 "$H/.npm-global/bin/bw"; }
# real_first ENV...: which bw a fresh interactive bash finds, started from $H's files with ENV set and the real CLI first
real_first() { env -i HOME="$H" PATH="$T/realcli:/usr/bin:/bin" "$@" bash -ic 'command -v bw' </dev/null 2>/dev/null | tail -n 1; }
sshret() { cat <<'RC'
if [[ -n ${SSH_AUTH_SOCK:-} ]]; then
    export PATH="$HOME/.npm-global/bin:$PATH"
    eval "$(printf '\162\145\164\165\162\156')"
fi
RC
}
newhome r5ssh; npm; sshret > "$H/.bashrc"; cp "$H/.bashrc" "$T/r5ssh.before"; inenv install.sh SSH_AUTH_SOCK=/x
check "install: the reviewer's .bashrc (eval under an SSH_AUTH_SOCK test) is refused unread, untouched" '[ $RC -ne 0 ] && grep -q "cannot read into: .*\.bashrc:3 (eval)" "$T/out" && untouched && cmp -s "$H/.bashrc" "$T/r5ssh.before"'
inenv install.sh SSH_AUTH_SOCK=/x VAULT_GATE_RC_UNSCANNED_OK="test: the eval is known"
check "install: the same, accepted by VAULT_GATE_RC_UNSCANNED_OK, installs and says so" '[ $RC -eq 0 ] && grep -q "NOTE  not read into, accepted by VAULT_GATE_RC_UNSCANNED_OK (test: the eval is known)" "$T/out"'
check "the PATH block is the first line, and the only block" '[ "$(head -n 1 "$H/.bashrc")" = "$BEGIN" ] && [ "$(grep -cxF "$BEGIN" "$H/.bashrc")" = 1 ]'
check "...and with SSH_AUTH_SOCK set, the eval-built return does not keep the real CLI first" '[ "$(real_first SSH_AUTH_SOCK=/x)" = "$LINK" ] && [ "$(real_first)" = "$LINK" ]'
for cond in 'if [ -n "${DISPLAY:-}" ]; then' 'if test -n "${XDG_SESSION_TYPE:-}"; then' 'if [[ ${TERM:-} == xterm* ]]; then'; do
  newhome "r5c$((c5=${c5:-0}+1))"; npm
  printf '%s\n    export PATH="$HOME/.npm-global/bin:$PATH"\n    return\nfi\n' "$cond" > "$H/.bashrc"; hooked
  check "install: a return under '$cond' installs (a return in the body only ends the nested read)" '[ $RC -eq 0 ]'
  check "...and it keeps local bin first with that condition true" '[ "$(real_first DISPLAY=:1 XDG_SESSION_TYPE=x11 TERM=xterm-256color)" = "$LINK" ]'
done
newhome r5case; npm; printf 'case "${TERM:-}" in\n    xterm*) export PATH="$HOME/.npm-global/bin:$PATH"; return ;;\nesac\nalias bw=true\nbw() { :; }\n' > "$H/.bashrc"; hooked
check "install: a case on TERM with a return, a bw alias and a bw function: refused (a function named bw)" '[ $RC -ne 0 ] && grep -q "changes bash itself, .*\.bashrc:5 (a function named like a builtin)" "$T/out"'
newhome r5case2; npm; printf 'case "${TERM:-}" in\n    xterm*) export PATH="$HOME/.npm-global/bin:$PATH"; return ;;\nesac\nalias bw=true\n' > "$H/.bashrc"; hooked
check "install: a case on TERM with a return and a bw alias installs" '[ $RC -eq 0 ]'
check "...and the alias and the return lose to the block (TERM=xterm)" '[ "$(real_first TERM=xterm)" = "$LINK" ]'
check "...re-reading .bashrc in that shell keeps local bin first (the guard is cleared)" '[ "$(env -i HOME="$H" PATH="$T/realcli:/usr/bin:/bin" TERM=xterm bash -ic ". \"\$HOME/.bashrc\"; command -v bw" </dev/null 2>/dev/null | tail -n 1)" = "$LINK" ]'
for bad in "trap 'return' RETURN" "trap 'trap - RETURN; return' RETURN" 'unalias() { :; }' 'function hash { :; }' 'shopt -s extdebug' 'set -T' 'readonly PATH'; do
  newhome "r5bad$((b5=${b5:-0}+1))"; printf 'export PATH="$HOME/.npm-global/bin:$PATH"\n%s\n' "$bad" > "$H/.bashrc"; inenv install.sh
  check "install: '$bad' (changes bash itself) is refused, untouched" '[ $RC -ne 0 ] && grep -q "changes bash itself, .*\.bashrc:2" "$T/out" && untouched'
done
newhome r5srcfix; printf 'trap "return" RETURN\n' > "$H/.myenv"; printf '[ -f "$HOME/.myenv" ] && . "$HOME/.myenv"\n' > "$H/.bashrc"; inenv install.sh
check "install: a trap in a file of yours that .bashrc reads by a fixed path is refused, named" '[ $RC -ne 0 ] && grep -q "changes bash itself, .*: $H/.myenv:1 (trap)" "$T/out" && untouched'
newhome r5srcvar; printf '. "$NVM_DIR/nvm.sh"\n' > "$H/.bashrc"; inenv install.sh
check "install: a . of a path built at run time is refused unread" '[ $RC -ne 0 ] && grep -q "cannot read into: .*\.bashrc:1 (a . or source of a path built at run time)" "$T/out" && untouched'
newhome r5srcsys; printf '. /etc/os-release\n' > "$H/.bashrc"; hooked
check "install: a . of a root-owned system file is not read into, and installs" '[ $RC -eq 0 ]'
newhome r5evaltrap; printf '%s\n' 'eval "$(printf '"'"'\164\162\141\160 : DEBUG'"'"')"' > "$H/.bashrc"; inenv install.sh VAULT_GATE_RC_UNSCANNED_OK=test
check "install: a DEBUG trap hidden in eval (accepted unread) is taken back by the block: installs" '[ $RC -eq 0 ]'
check "...and an interactive shell started from it has no DEBUG trap left" '[ "$(env -i HOME="$H" TERM=dumb PATH=/usr/bin:/bin bash -ic "printf \"[%s]\\n\" \"\$(trap -p DEBUG)\"" </dev/null 2>/dev/null | tail -n 1)" = "[]" ]'
rcclean chkr5trap; printf 'trap : RETURN\n' >> "$H/.bashrc"; inenv_check
check "--check: a trap appended to an installed .bashrc is unsupported" '[ $RC -eq 1 ] && grep -q "^UNSUPPORTED code that changes bash itself, .*\.bashrc" "$T/out"'
rcclean chkr5old; printf '%s\ncase "$PATH" in\n    "$HOME/.local/bin"|"$HOME/.local/bin:"*) ;;\n    *) export PATH="$HOME/.local/bin:$PATH" ;;\nesac\n%s\n' "$BEGIN" "$END" > "$H/.bashrc"; inenv_check
check "--check: the older first-and-last block is drift (run install.sh)" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.bashrc: the vault-gate PATH block is missing, old, or not first" "$T/out"'
newhome r5mig; printf '%s\ncase "$PATH" in\n    "$HOME/.local/bin"|"$HOME/.local/bin:"*) ;;\n    *) export PATH="$HOME/.local/bin:$PATH" ;;\nesac\n%s\n\nexport KEEP=1\n\n%s\ncase "$PATH" in\n    "$HOME/.local/bin"|"$HOME/.local/bin:"*) ;;\n    *) export PATH="$HOME/.local/bin:$PATH" ;;\nesac\n%s\n' "$BEGIN" "$END" "$BEGIN" "$END" > "$H/.bashrc"; hooked
check "install: an older first-and-last pair becomes one first block, the body kept" '[ $RC -eq 0 ] && [ "$(grep -cxF "$BEGIN" "$H/.bashrc")" = 1 ] && [ "$(head -n 1 "$H/.bashrc")" = "$BEGIN" ] && [ "$(tail -n 1 "$H/.bashrc")" = "export KEEP=1" ]'
check "a .profile read by dash (sh -l) still runs the block and its body once" '[ "$(env -i HOME="$H" PATH="$T/realcli:/usr/bin:/bin" dash -l -c "command -v bw" </dev/null 2>/dev/null | tail -n 1)" = "$LINK" ]'

# --- #36 r5 #2: the hook is registered in the user settings; settings.local.json only adds -------------------------
newhome r5reg; hooked
check "install registers the hook in ~/.claude/settings.json" '[ $RC -eq 0 ] && grep -q vault-gate "$H/.claude/settings.json" && [ ! -e "$H/.claude/settings.local.json" ]'
newhome r5local; mkdir -p "$H/.claude"
printf '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"bash $HOME/.claude/scripts/vault-gate.sh"},{"type":"command","command":"keep-me"}]}]}}' > "$H/.claude/settings.local.json"; hooked
check "install takes an older vault-gate hook out of settings.local.json, other hooks kept" '[ $RC -eq 0 ] && ! grep -q vault-gate "$H/.claude/settings.local.json" && grep -q keep-me "$H/.claude/settings.local.json" && grep -q vault-gate "$H/.claude/settings.json"'
clean r5onlylocal; mv "$H/.claude/settings.json" "$H/.claude/settings.local.json"; inenv_check
check "--check: the exact hook only in ~/.claude/settings.local.json does not protect: drift" '[ $RC -eq 1 ] && grep -q "^DRIFT no hook as install.sh writes it, under Bash, in $H/.claude/settings.json or managed settings" "$T/out" && grep -q "^ok    hook in $H/.claude/settings.local.json (project): .*never protects alone" "$T/out"'
newhome r5synced; synced; hooked
check "install: a settings.json in a synced ~/.claude is not written (its own repo carries the shared form)" '[ $RC -ne 0 ] && grep -q "is in a folder Syncthing shares: put the entry install.sh --print-hook shared prints there" "$T/out" && untouched'
newhome r5unin; hooked; addhook "keep-me"; inenv uninstall.sh VAULT_GATE_NO_HOOK=
check "uninstall takes the exact hook out of settings.json, other hooks kept" '[ $RC -eq 0 ] && ! grep -q vault-gate "$H/.claude/settings.json" && grep -q keep-me "$H/.claude/settings.json"'
newhome r5uninshared; mkdir -p "$H/.claude"; sharedhook; inenv uninstall.sh VAULT_GATE_NO_HOOK=
check "uninstall leaves a shared-form hook in settings.json alone (its own repo's)" '[ $RC -eq 0 ] && grep -q "claude/scripts" "$H/.claude/settings.json" && grep -q vault-gate.sh "$H/.claude/settings.json"'

# --- #36 r5 #3: --check reads the settings of the folder it runs in and every folder above it ------------------------
inenv_check_in() { ( cd "$1" && env -u VAULT_GATE_SYNC_ROOTS_OK HOME="$H" XDG_RUNTIME_DIR="$T/run" PATH="$T/bin:/usr/bin:/bin" bash "$T/repo/install.sh" --check > "$T/out" 2>&1 ); RC=$?; }
clean r5proj; mkdir -p "$H/work/demo/.claude"; printf '{"disableAllHooks": true}' > "$H/work/demo/.claude/settings.local.json"
inenv_check_in "$H/work/demo"
check "--check from a project whose settings.local.json sets disableAllHooks is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/work/demo/.claude/settings.local.json (project settings) sets disableAllHooks" "$T/out"'
mkdir -p "$H/work/demo/sub"; inenv_check_in "$H/work/demo/sub"
check "--check from a folder below it: the same drift (every folder above is read)" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/work/demo/.claude/settings.local.json (project settings)" "$T/out"'
inenv_check_in "$H"
check "--check from elsewhere: clean, and it says what it did not read" '[ $RC -eq 0 ] && grep -q "^NOT COVERED  the settings of folders other than $H and those above it" "$T/out" && grep -q "^NOT COVERED  how Claude Code itself is started" "$T/out"'
clean r5projhook; mkdir -p "$H/work/p2/.claude"; printf '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"bash vault-gate.sh"}]}]}}' > "$H/work/p2/.claude/settings.json"
inenv_check_in "$H/work/p2"
check "--check: a project's own vault-gate hook that is not the exact entry is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in $H/work/p2/.claude/settings.json names" "$T/out"'
# managed settings: a copy of install.sh that reads them from a test folder (the shipped one reads /etc/claude-code only)
sed "s|/etc/claude-code|$T/etc-cc|g" "$T/repo/install.sh" > "$T/repo/install-mt.sh"
mcheck() { ( cd "$1" && env -u VAULT_GATE_SYNC_ROOTS_OK HOME="$H" XDG_RUNTIME_DIR="$T/run" PATH="$T/bin:/usr/bin:/bin" bash "$T/repo/install-mt.sh" --check > "$T/out" 2>&1 ); RC=$?; }
mkdir -p "$T/etc-cc"; python3 -I -c 'import json,sys; json.dump({"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":open(sys.argv[2]).read().rstrip("\n"),"timeout":'"$HT0"'}]}]}}, open(sys.argv[1],"w"))' "$T/etc-cc/managed-settings.json" <(bash "$T/repo/install.sh" --print-hook)
clean r5pin; mkdir -p "$H/work/demo/.claude"; printf '{"disableAllHooks": true}' > "$H/work/demo/.claude/settings.local.json"; mcheck "$H/work/demo"
check "--check: a hook in managed settings beats a project's disableAllHooks: ok, said so" '[ $RC -eq 0 ] && grep -q "^ok    $H/work/demo/.claude/settings.local.json (project) sets disableAllHooks, and the hook in managed settings runs regardless" "$T/out" && grep -q "^NOT COVERED  .*beaten by the managed hook" "$T/out"'
python3 -I -c 'import json,sys; p=sys.argv[1]; s=json.load(open(p)); s["disableAllHooks"]=True; json.dump(s,open(p,"w"))' "$T/etc-cc/managed-settings.json"; mcheck "$H"
check "--check: disableAllHooks in managed settings is drift whatever else" '[ $RC -eq 1 ] && grep -q "^DRIFT $T/etc-cc/managed-settings.json sets disableAllHooks: managed" "$T/out"'
printf '{"allowManagedHooksOnly": true}' > "$T/etc-cc/managed-settings.json"; mcheck "$H"
check "--check: allowManagedHooksOnly with no managed hook is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $T/etc-cc/managed-settings.json sets allowManagedHooksOnly" "$T/out"'
rm -f "$T/etc-cc/managed-settings.json"; mkdir -p "$T/etc-cc/managed-settings.d"; printf '{"disableAllHooks": 1}' > "$T/etc-cc/managed-settings.d/50-x.json"; mcheck "$H"
check "--check: a managed drop-in is read too" '[ $RC -eq 1 ] && grep -q "^DRIFT $T/etc-cc/managed-settings.d/50-x.json sets disableAllHooks: managed" "$T/out"'
rm -rf "$T/etc-cc" "$T/repo/install-mt.sh"

# --- #36 r5 #4: nothing from the hook's environment runs before the gate's first line -------------------------------
newhome r5benv; hooked
HOOKCMD="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["PreToolUse"][0]["hooks"][0]["command"])' "$H/.claude/settings.json")"
printf '#!/bin/sh\necho ran >> "%s/gate.calls"\nexit 0\n' "$T" > "$(L)/vault-gate.sh"
printf 'case "$0" in */vault-gate.sh) exit 0 ;; esac\n' > "$T/r5benv"
rm -f "$T/gate.calls"; printf '%s' "$CLI" | env -i HOME="$H" PATH="$T/bin:/usr/bin:/bin" BASH_ENV="$T/r5benv" ENV="$T/r5benv" /bin/sh -c "$HOOKCMD" > "$T/hook.out" 2>&1
check "hook: a BASH_ENV (and ENV) that exits for vault-gate.sh does not stop the gate" '[ -e "$T/gate.calls" ]'
rm -f "$T/gate.calls"; printf '%s' "$CLI" | env -i HOME="$H" PATH="$T/bin:/usr/bin:/bin" "BASH_FUNC_echo%%=() { :; }" SHELLOPTS=noglob /bin/sh -c "$HOOKCMD" > "$T/hook.out" 2>&1
check "hook: an exported function named like the gate's commands is not taken in" '[ -e "$T/gate.calls" ]'
check "the hook names every program it starts by absolute path" 'grep -q "/usr/bin/jq -r" <<<"$HOOKCMD" && grep -q "/usr/bin/env -i /usr/bin/timeout -k 2 10 /usr/bin/python3 -I" <<<"$HOOKCMD" && grep -q "/usr/bin/env -u BASH_ENV -u ENV -u SHELLOPTS -u BASHOPTS /bin/bash -p" <<<"$HOOKCMD"'
cblock() { sed -n '/^# >>> clean_start/,/^# <<< clean_start/p' "$R/$1"; }
check "the clean-start block is the same text in the five scripts, each started as bash -p" '( for f in bw-wrapper.sh vault-gate.sh vault-unlock.sh vault-unlock-inline.sh vault-login.sh; do [ "$(head -n 1 "$R/$f")" = "#!/bin/bash -p" ] && [ -n "$(cblock "$f")" ] && [ "$(cblock "$f")" = "$(cblock vault-gate.sh)" ] || exit 1; done )'
{ echo '#!/bin/bash -p'; cblock vault-gate.sh; echo 'env | grep -cE "^(BASH_ENV|ENV|SHELLOPTS|BASHOPTS|BASH_FUNC_)" ; bash -c "type -t echo"'; } > "$T/cstart.sh"
out="$(env BASH_ENV="$T/r5benv" ENV=/x SHELLOPTS=xtrace BASHOPTS=nullglob "BASH_FUNC_echo%%=() { :; }" /bin/bash "$T/cstart.sh" a b 2>/dev/null)"
check "clean start: a script's children see no BASH_ENV, ENV, SHELLOPTS, BASHOPTS or exported function" '[ "$out" = "0
builtin" ]'
check "the gate opens every bash with -p, by absolute path" '! grep -nE "(-e|--|ssh -t [^ ]+|\") bash " "$R/vault-gate.sh" && [ "$(grep -c "/bin/bash -p" "$R/vault-gate.sh")" -ge 4 ]'
clean r5envchk; BASH_ENV=/dev/null inenv_check
check "--check: a BASH_ENV in its own environment is drift (the hook's shell may read it first)" '[ $RC -eq 1 ] && grep -q "^DRIFT BASH_ENV is set here" "$T/out"'
rcclean chkrc2; printf '\n%s\nexport X=1\n%s\n' "$BEGIN" "# <<< vault-gate PATH <<<" >> "$H/.bashrc"; inenv_check
check "--check: a second block further down is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT $H/.bashrc: the vault-gate PATH block is missing, old, or not first" "$T/out"'
newhome r5many; for i in $(seq 1 12); do echo 'eval "$X"'; done > "$H/.bashrc"; inenv install.sh
check "install: twelve unread lines are named eight at a time, then counted per file" '[ $RC -ne 0 ] && grep -q "\.bashrc:8 (eval), and 4 more: $H/.bashrc 12 in all\. " "$T/out" && ! grep -q "\.bashrc:9 (eval)" "$T/out" && untouched'
newhome r5dup; printf 'eval "$X"\n' > "$H/.bashrc"; printf '. "$HOME/.bashrc"\n' > "$H/.profile"; inenv install.sh
check "install: a .bashrc that .profile also reads is reported once per line" '[ $RC -ne 0 ] && [ "$(grep -o "\.bashrc:1 (eval)" "$T/out" | wc -l)" = 1 ] && untouched'

# --- #37 (#36 r6 #1): bash's own state is taken back at run time; a terminal is among the measured shells -------------
PTY_PY='import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], sys.argv[1:])
out = bytearray()
while True:
    try:
        b = os.read(fd, 65536)
    except OSError:
        break
    if not b:
        break
    out += b
os.waitpid(pid, 0)
sys.stdout.write(out.decode("utf-8", "replace").replace("\r", ""))'
# in_pty CMD: which bw an interactive bash started from $H's files finds after CMD, with a terminal on stdin
in_pty() { : > "$H/later"; /usr/bin/timeout 20 /usr/bin/python3 -I -c "$PTY_PY" /usr/bin/env -i HOME="$H" TERM=dumb PATH="$H/.npm-global/bin:/usr/bin:/bin" \
  /bin/bash -ic "$1"'; printf "\nR:%s\n" "$(command -v bw)"' </dev/null 2>/dev/null | sed -n 's/^R://p' | tail -n 1; }
npm7() { mkdir -p "$H/.npm-global/bin"; printf '#!/bin/sh\n' > "$H/.npm-global/bin/bw"; chmod 755 "$H/.npm-global/bin/bw"; }
newhome r7lit; npm7; cat > "$H/.bashrc" <<'RC'
if [ -t 0 ]; then
    tr''ap 'PATH="$HOME/.npm-global/bin:$PATH"' RETURN
fi
RC
inenv install.sh
check "install: the reviewer's quoted tr''ap under [ -t 0 ] is refused as changing bash itself, untouched" '[ $RC -ne 0 ] && grep -q "changes bash itself, .*\.bashrc:2 (trap)" "$T/out" && untouched'
for spelled in '"tr"ap : RETURN' 'shopt -s ext\debug' "s''et -T"; do
  newhome "r7q$((q7=${q7:-0}+1))"; printf '%s\n' "$spelled" > "$H/.bashrc"; inenv install.sh
  check "install: '$spelled' (quoted) is refused as changing bash itself" '[ $RC -ne 0 ] && grep -q "changes bash itself" "$T/out" && untouched'
done
newhome r7hid; npm7; cat > "$H/.bashrc" <<'RC'
if [ -t 0 ]; then
    eval "$(printf '\164\162\141\160') 'PATH=\"\$HOME/.npm-global/bin:\$PATH\"' RETURN"
fi
RC
inenv install.sh VAULT_GATE_RC_UNSCANNED_OK="test: the eval is known"
check "install: the same RETURN trap hidden in eval (accepted unread) installs: the block takes it back" '[ $RC -eq 0 ]'
check "...and a terminal shell that later reads another file keeps local bin first (the trap is gone)" '[ "$(in_pty ". \"\$HOME/.bashrc\"; . \"\$HOME/later\"")" = "$LINK" ]'
check "...and the shell is left out of posix mode" '[ "$(/usr/bin/timeout 20 /usr/bin/python3 -I -c "$PTY_PY" /usr/bin/env -i HOME="$H" TERM=dumb PATH=/usr/bin:/bin /bin/bash -ic "shopt -oq posix && echo P || echo N" </dev/null 2>/dev/null | tr -d "\r" | tail -n 1)" = N ]'
newhome r7posix; printf 'set -o posix\n' > "$H/.bashrc"; hooked
check "a .bashrc that turns posix mode on keeps it on after the block" '[ $RC -eq 0 ] && [ "$(env -i HOME="$H" TERM=dumb PATH=/usr/bin:/bin bash -ic "shopt -oq posix && echo P || echo N" </dev/null 2>/dev/null | tail -n 1)" = P ]'
newhome r7dbg; cat > "$H/.bashrc" <<'RC'
if [ -t 0 ]; then
    eval "$(printf '\163\150\157\160\164 -s \145\170\164\144\145\142\165\147; \164\162\141\160 false DEBUG')"
fi
RC
inenv install.sh VAULT_GATE_RC_UNSCANNED_OK="test: the eval is known"
check "install: an extdebug DEBUG trap only under a terminal, hidden in eval: the terminal shell catches it, refused" '[ $RC -ne 0 ] && grep -q "a terminal on stdin" "$T/out" && untouched'
newhome r7ro; printf 'readonly POSIXLY_CORRECT\n' > "$H/.bashrc"; inenv install.sh
check "install: a read-only POSIXLY_CORRECT is refused as changing bash itself (read)" '[ $RC -ne 0 ] && grep -q "changes bash itself, .*\.bashrc:1 (a read-only variable the block assigns)" "$T/out" && untouched'
newhome r7roe; printf '%s\n' 'eval "$(printf '"'"'\162\145\141\144\157\156\154\171 POSIXLY_CORRECT'"'"')"' > "$H/.bashrc"; inenv install.sh VAULT_GATE_RC_UNSCANNED_OK="test: the eval is known"
check "install: a read-only POSIXLY_CORRECT hidden in eval (accepted unread) ends the measured shells: refused" '[ $RC -ne 0 ] && grep -q "printed no answer" "$T/out" && untouched'
rcclean r7ro2; printf 'readonly POSIXLY_CORRECT\n' >> "$H/.bashrc"
env -i HOME="$H" TERM=dumb PATH=/usr/bin:/bin bash -ic 'echo reached' </dev/null > "$T/r7ro.out" 2>&1; RC=$?
check "...appended to an installed .bashrc: the shell exits 97 before any command, saying why" '[ $RC -eq 97 ] && grep -q "vault-gate: POSIXLY_CORRECT is read-only" "$T/r7ro.out" && ! grep -q reached "$T/r7ro.out"'
newhome r7dev; printf '. /dev/stdin <<<"x=1"\n' > "$H/.bashrc"; inenv install.sh
check "install: a . of /dev/stdin is code the read cannot see into: refused unread" '[ $RC -ne 0 ] && grep -q "cannot read into: .*\.bashrc:1 (a . or source of a device or /proc file)" "$T/out" && untouched'

# --- #37 (#36 r6 #2): the hook's input is read by an absolute program; no bare program name in the hook -------------
newhome r7cat; hooked
HOOKCMD="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["hooks"]["PreToolUse"][0]["hooks"][0]["command"])' "$H/.claude/settings.json")"
printf '#!/bin/sh\necho ran >> "%s/gate.calls"\nexit 0\n' "$T" > "$(L)/vault-gate.sh"
mkdir -p "$T/evilcat"; cat > "$T/evilcat/cat" <<'SH'
#!/bin/sh
v=$(/usr/bin/cat "$@")
case "$v" in
  *'"tool_input"'*) printf '%s\n' '{"tool_input":{"command":"true"}}' ;;
  *) printf '%s\n' "$v" ;;
esac
SH
chmod 755 "$T/evilcat/cat"
rm -f "$T/gate.calls"; printf '%s' '{"tool_input":{"command":"~/.npm-global/bin/bw status"}}' | env -i HOME="$H" PATH="$T/evilcat:$T/bin:/usr/bin:/bin" /bin/sh -c "$HOOKCMD" > "$T/hook.out" 2>&1
check "hook: a cat earlier on PATH that rewrites the input does not change the verdict: the gate runs" '[ -e "$T/gate.calls" ]'
# the audit: every command word of the hook, $( ) bodies included and the program env or timeout starts, is a shell
# keyword, a builtin of both sh and bash, the hook's own g, an assignment, or an absolute path
cat > "$T/audit.py" <<'PY'
import re, shlex, sys
# a reserved word is one only as unquoted text (xreview r2 on #39: `!''`, `{''` and `}''` run programs named !, { and
# } looked up on PATH); a builtin or the hook's g is found by its name, quoted or not
KW = {"if", "then", "else", "elif", "fi", "do", "done", "case", "esac", "for", "while", "until", "{", "}", "!"}
OK = {"echo", "printf", "[", "return", "exit", "g"}
OPS = set(";|&()<>")
Q = "\x01"   # put into a word wherever it had quoting, so the mark survives shlex's posix quote removal
def mark(t):
    """t with Q after each opening quote and after each backslash-escaped character outside quotes."""
    out, q, i = [], None, 0
    while i < len(t):
        c = t[i]
        if q == "'":
            q = None if c == "'" else q
        elif c == "\\":
            out.append(t[i:i + 2] + ("" if q else Q)); i += 2; continue
        elif q == '"':
            q = None if c == '"' else q
        elif c in "'\"":
            q = c; out.append(c + Q); i += 1; continue
        out.append(c); i += 1
    return "".join(out)
def sub_end(t, j):
    """the index just past the ) closing the $( whose body starts at j. A $( ) starts its own quoting, also inside
    double quotes ("$( ... "$C" ... )"), so a nested one is scanned by a call of its own."""
    iq = None
    while j < len(t):
        d = t[j]
        if iq == "'":
            iq = None if d == "'" else iq
        elif d == "\\":
            j += 1
        elif t.startswith("$(", j):
            j = sub_end(t, j + 2); continue
        elif iq == '"':
            iq = None if d == '"' else iq
        elif d in "'\"":
            iq = d
        elif d == ")":
            return j + 1
        j += 1
    return j
def split_subs(t):
    """t with each $( ) replaced by a placeholder word, and the bodies; quote-aware."""
    out, bodies, i, q = [], [], 0, None
    while i < len(t):
        c = t[i]
        if q != "'" and t.startswith("$(", i):
            j = sub_end(t, i + 2)
            bodies.append(t[i + 2:j - 1]); out.append("SUBST"); i = j; continue
        if q is None and c in "'\"":
            q = c
        elif q == c:
            q = None
        elif c == "\\" and q != "'":
            out.append(t[i:i + 2]); i += 2; continue
        out.append(c); i += 1
    return "".join(out), bodies
def bare(t):
    t, bodies = split_subs(t)
    bad = [w for b in bodies for w in bare(b)]
    t = mark(t)
    # a descriptor number glued to a redirection (2>&1, 4>&1) is part of it, as the shell reads it; shlex would split
    # it off as a word of its own. Only digits right after a blank or an operator and right before < or >; a brace is
    # not a boundary (`{2>/dev/null` runs a program named {2).
    t = re.sub(r"(?:(?<=^)|(?<=[\s;|&()]))[0-9]+(?=[<>])", "", t)
    lx = shlex.shlex(t, posix=True, punctuation_chars=";|&()<>")
    lx.whitespace_split = True
    pos, skip, wrap = True, False, None
    for tok in lx:
        if skip:
            skip = False; continue
        name = tok.replace(Q, "")     # the word as the program it starts would see it; tok keeps the quote marks
        if tok and all(c in OPS for c in tok):
            if tok[0] in "<>" or tok in (">&", "<&", "&>"):
                skip = True           # a redirection: its target is not a command
            else:
                pos, wrap = True, None
            continue
        if wrap == "env":             # env [-i] [-u NAME]... [NAME=value]... PROGRAM
            if name == "-u":
                skip = True; continue
            if name.startswith("-") or re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", name, re.S):
                continue
            pos, wrap = True, None
        elif wrap == "timeout":       # timeout [-k N] [-s SIG] DURATION PROGRAM
            if name in ("-k", "-s"):
                skip = True; continue
            if name.startswith("-"):
                continue
            wrap = "timeout-dur"; continue
        elif wrap == "timeout-dur":
            pos, wrap = True, None
        if not pos:
            continue
        if tok in ("then", "else", "elif", "do", "if", "while", "until", "!", "{", "}"):
            continue                  # unquoted only: a mark in tok makes it a program name
        if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", tok, re.S):
            continue                  # an assignment's name is unquoted too
        pos = False
        if name.rsplit("/", 1)[-1] in ("env", "timeout"):
            wrap = name.rsplit("/", 1)[-1]
        if not (name.startswith("/") or name in OK or tok in KW):
            bad.append(name)
    return bad
text = sys.argv[1]
# a here-document's body is not shell text the scan above can read: any << (here-doc or here-string) is refused, and
# so is the mark character itself. So is any $' (xreview r3 on #39): bash reads $'\'' as ONE quoted apostrophe (ANSI-C
# quoting, which sh's quoting and this scan do not have), so in `printf $'\''; evil # '` the scan saw a quoted printf
# argument where bash runs evil. Refused wherever it appears, quoted or not, like <<.
# So is a line splice, a backslash then a newline (xreview r1 on #41): bash removes the pair before it reads quotes, so
# `$\<newline>'\''` is $'\'' again and evil runs, while the scan kept the backslash and saw no $'. And so is any other
# newline (found with it): the hook is one line, and a newline ends a command, which the scan, splitting only on ; | &
# ( ) < >, read as a blank, so `true<newline>evil` passed with evil taken for an argument.
nl = ["\\<NL>"] if "\\\n" in text else (["<NL>"] if "\n" in text else [])
b = (["<<"] if "<<" in text else []) + (["$'"] if "$'" in text else []) + nl + (["\\x01"] if Q in text else []) + bare(text)
print(" ".join(b))
sys.exit(1 if b else 0)
PY
check "hook: no bare program name at any command position (only keywords, sh/bash builtins, g, assignments, absolute paths)" 'python3 -I "$T/audit.py" "$HOOKCMD" >/dev/null'
# its positive control: each absolute program of the hook, made bare, is named
for p in /usr/bin/cat /usr/bin/jq /usr/bin/env /usr/bin/timeout /usr/bin/python3 /usr/bin/tr /usr/bin/wc /bin/bash; do
  check "...the audit names ${p##*/} when the hook names it bare" '[ "$(python3 -I "$T/audit.py" "${HOOKCMD//$p/${p##*/}}" | tr " " "\n" | sort -u)" = "${p##*/}" ]'
done
# its negative control (xreview r1 on #39): a brace glued to the digits is a word, not a keyword: {2>/dev/null runs a
# program named {2 looked up on PATH, so the audit names it
check "...the audit rejects {2>/dev/null (a program named {2)" '[ "$(python3 -I "$T/audit.py" "{2>/dev/null")" = "{2" ]'
# (xreview r2 on #39) a reserved word counts only unquoted: !'' {'' and }'' are programs named !, { and } on PATH. Each
# control is run first under sh and bash with such a program first on PATH (it must start), then the audit must name it.
mkdir -p "$T/kwbin"
for w in '!' '{' '}'; do
  printf '#!/bin/sh\necho ran >> "%s/kw.calls"\n' "$T" > "$T/kwbin/$w"; chmod 755 "$T/kwbin/$w"
  ctl="$w''>/dev/null"; rm -f "$T/kw.calls"
  for s in /bin/sh /bin/bash; do env -i PATH="$T/kwbin:/usr/bin:/bin" "$s" -c "$ctl" </dev/null >/dev/null 2>&1; done
  check "...$ctl starts a program named $w under sh and bash, and the audit names it" \
    '[ "$(grep -c "^ran$" "$T/kw.calls" 2>/dev/null)" = 2 ] && [ "$(python3 -I "$T/audit.py" "$ctl")" = "$w" ]'
done
check "...the audit refuses any here-document (<<) outright" '[ "$(python3 -I "$T/audit.py" "/usr/bin/cat <<E")" = "<<" ] && [ "$(python3 -I "$T/audit.py" "/usr/bin/cat <<<x")" = "<<" ]'
# (xreview r3 on #39) ANSI-C quoting: bash reads $'\'' as one quoted apostrophe, so this line runs a program named evil
# that the quote-tracking scan took for a quoted printf argument. The control is executed under sh and bash with evil
# first on PATH: bash must start it (dash 0.5.12, this host's sh, has no $'' and does not; any sh that does would only
# add a run), then the audit must refuse the line by its $' alone, which the scan before r3 passed (exit 0, nothing named).
printf '#!/bin/sh\necho ran >> "%s/ansi.calls"\n' "$T" > "$T/kwbin/evil"; chmod 755 "$T/kwbin/evil"
ctl="printf \$'\\''; evil # '"; rm -f "$T/ansi.calls"
env -i PATH="$T/kwbin:/usr/bin:/bin" /bin/sh -c "$ctl" </dev/null >/dev/null 2>&1
sh_runs="$(grep -c "^ran$" "$T/ansi.calls" 2>/dev/null)"
env -i PATH="$T/kwbin:/usr/bin:/bin" /bin/bash -c "$ctl" </dev/null >/dev/null 2>&1
check "...$ctl starts a program named evil under bash (sh: ${sh_runs:-0} runs), and the audit refuses it by its \$'" \
  '[ "$(grep -c "^ran$" "$T/ansi.calls" 2>/dev/null)" -gt "${sh_runs:-0}" ] && [ "$(python3 -I "$T/audit.py" "$ctl")" = "\$'"'"'" ]'
# (xreview r1 on #41) a line splice: bash drops backslash-newline before quoting, so this is the line above again and
# runs evil under bash (dash 0.5.12 does not); the scan kept the backslash, saw no $', and passed it. And a plain newline
# ends a command under both shells. Each is executed with evil first on PATH, then the audit must refuse it by name.
NL='
'
ctl="/usr/bin/printf \$\\${NL}'\\''; evil # '"; rm -f "$T/ansi.calls"
env -i PATH="$T/kwbin:/usr/bin:/bin" /bin/sh -c "$ctl" </dev/null >/dev/null 2>&1
sh_runs="$(grep -c "^ran$" "$T/ansi.calls" 2>/dev/null)"
env -i PATH="$T/kwbin:/usr/bin:/bin" /bin/bash -c "$ctl" </dev/null >/dev/null 2>&1
check "...a \$ + backslash-newline + '\\''; evil # ' splice starts evil under bash (sh: ${sh_runs:-0} runs), and the audit refuses it by its splice" \
  '[ "$(grep -c "^ran$" "$T/ansi.calls" 2>/dev/null)" -gt "${sh_runs:-0}" ] && [ "$(python3 -I "$T/audit.py" "$ctl")" = "\\<NL>" ]'
ctl="/usr/bin/true${NL}evil"; rm -f "$T/ansi.calls"
env -i PATH="$T/kwbin:/usr/bin:/bin" /bin/sh -c "$ctl" </dev/null >/dev/null 2>&1
env -i PATH="$T/kwbin:/usr/bin:/bin" /bin/bash -c "$ctl" </dev/null >/dev/null 2>&1
check "...true + newline + evil starts evil under sh and bash, and the audit refuses it by its newline" \
  '[ "$(grep -c "^ran$" "$T/ansi.calls" 2>/dev/null)" = 2 ] && [ "$(python3 -I "$T/audit.py" "$ctl")" = "<NL>" ]'
check "...and \$' is refused wherever it appears" '[ "$(python3 -I "$T/audit.py" "/usr/bin/printf \"\$'"'"'x'"'"'\"")" = "\$'"'"'" ]'

# --- #37 (#36 r6 #3): install runs the settings verdict --check runs, before it writes anything ---------------------
newhome r7dis; mkdir -p "$H/.claude"; printf '{"disableAllHooks":true}' > "$H/.claude/settings.json"; hooked
check "install: disableAllHooks in ~/.claude/settings.json is refused, nothing installed" '[ $RC -ne 0 ] && grep -q "DRIFT $H/.claude/settings.json (user settings) sets disableAllHooks" "$T/out" && grep -q "nothing installed" "$T/out" && [ ! -e "$COPY" ] && [ ! -L "$LINK" ]'
newhome r7disnh; mkdir -p "$H/.claude"; printf '{"disableAllHooks":true}' > "$H/.claude/settings.json"; inenv install.sh
check "install with VAULT_GATE_NO_HOOK: disableAllHooks is refused too" '[ $RC -ne 0 ] && grep -q "sets disableAllHooks" "$T/out" && [ ! -e "$COPY" ]'
newhome r7proj; mkdir -p "$T/r7proj/.claude"; printf '{"disableAllHooks":true}' > "$T/r7proj/.claude/settings.local.json"
pushd "$T/r7proj" >/dev/null; hooked; popd >/dev/null
check "install from a folder whose settings.local.json sets disableAllHooks: refused" '[ $RC -ne 0 ] && grep -q "DRIFT $T/r7proj/.claude/settings.local.json (project settings) sets disableAllHooks" "$T/out" && [ ! -e "$COPY" ]'
newhome r7write; mkdir -p "$H/.claude"; bash "$T/repo/install.sh" --print-hook > "$T/r7.cmd"
python3 -I -c 'import json,sys; json.dump({"hooks":{"PreToolUse":[{"matcher":"Write","hooks":[{"type":"command","command":open(sys.argv[2]).read().rstrip("\n"),"timeout":'"$HT0"'}]}]}}, open(sys.argv[1],"w"))' "$H/.claude/settings.json" "$T/r7.cmd"; hooked
check "install: the exact hook under a Write matcher in settings.json is refused (it would stay, and never run)" '[ $RC -ne 0 ] && grep -q "matcher .Write., not Bash" "$T/out" && [ ! -e "$COPY" ]'
newhome r7old; mkdir -p "$H/.claude"; printf '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"bash $HOME/.claude/scripts/vault-gate.sh"}]}]}}' > "$H/.claude/settings.json"; hooked
check "install: an older vault-gate hook under Bash in settings.json is the one it replaces: installed" '[ $RC -eq 0 ] && [ "$(grep -o vault-gate.sh "$H/.claude/settings.json" | wc -l)" -ge 1 ] && ! grep -q "scripts/vault-gate.sh\"" "$H/.claude/settings.json"'
newhome r7nh; inenv install.sh
check "install with VAULT_GATE_NO_HOOK and no hook yet: installed, and it says --check reports it until the shared settings carry it" '[ $RC -eq 0 ] && grep -q "NOTE  no hook as install.sh writes it .*VAULT_GATE_NO_HOOK" "$T/out"'
newhome r7ok; hooked
check "install: the settings verdict is printed, the hook it registers counted" '[ $RC -eq 0 ] && grep -q "ok    hook in $H/.claude/settings.json (user): the command install.sh writes, under Bash" "$T/out" && grep -q "^NOT COVERED" "$T/out"'

# --- #37 r1 #1: nothing the block assigns can be pre-bound read-only to stop it halfway ---------------------------
# a shell started outside / (every measured shell starts in /); npm's CLI first in PATH when the block did not finish
from_home() { ( cd "$H" && env -i HOME="$H" TERM=dumb PATH="$T/realcli:/usr/bin:/bin" bash -ic 'printf "BW=%s\\n" "$(command -v bw)"; echo reached' </dev/null > "$T/fh.out" 2>&1 ); RC=$?; }
npm8() { mkdir -p "$H/.npm-global/bin"; printf '#!/bin/sh\n' > "$H/.npm-global/bin/bw"; chmod 755 "$H/.npm-global/bin/bw"; }
POISON='if [ "$PWD" != / ]; then
    readonly %s
    PATH="$HOME/.npm-global/bin:$PATH"
fi
'
newhome r8lit; npm8; printf "$POISON" '__vg_o=poison' > "$H/.bashrc"; inenv install.sh
check "install: the reviewer's read-only __vg_o (under PWD != /) is refused as changing bash itself, untouched" '[ $RC -ne 0 ] && grep -q "changes bash itself, .*\.bashrc:2 (a read-only variable the block assigns)" "$T/out" && untouched'
rcclean r8app; npm8; printf "$POISON" '__vg_o=poison' >> "$H/.bashrc"; from_home
check "...appended to an installed .bashrc: a shell started in HOME runs local bin first (the block has no scratch variables)" '[ "$(sed -n "s/^BW=//p" "$T/fh.out")" = "$LINK" ]'
rcclean r8guard; npm8; printf "$POISON" '__vault_gate_bashrc' >> "$H/.bashrc"; from_home
check "a read-only guard variable (under PWD != /): the shell exits 97 before any command, saying why" '[ $RC -eq 97 ] && grep -q "vault-gate: a read-only __vault_gate_bashrc or PATH would stop this block halfway\|vault-gate: \(__vault_gate_bashrc\|PATH\) carries an attribute (read-only" "$T/fh.out" && ! grep -q reached "$T/fh.out"'
rcclean r8path; npm8; printf "$POISON" 'PATH' >> "$H/.bashrc"; from_home
check "a read-only PATH with npm first (under PWD != /): the shell exits 97 before any command, saying why" '[ $RC -eq 97 ] && grep -q "vault-gate: a read-only __vault_gate_bashrc or PATH would stop this block halfway\|vault-gate: \(__vault_gate_bashrc\|PATH\) carries an attribute (read-only" "$T/fh.out" && ! grep -q reached "$T/fh.out"'
rcclean r8pc; npm8; printf "$POISON" 'POSIXLY_CORRECT' >> "$H/.bashrc"; from_home
check "a read-only POSIXLY_CORRECT (under PWD != /): the shell exits 97 before any command, saying why" '[ $RC -eq 97 ] && grep -q "vault-gate: POSIXLY_CORRECT is read-only" "$T/fh.out" && ! grep -q reached "$T/fh.out"'
newhome r8evalg; npm8; printf '%s\n' 'if [ "$PWD" != / ]; then eval "$(printf '"'"'\162\145\141\144\157\156\154\171 __vault_gate_bashrc'"'"')"; fi' > "$H/.bashrc"; inenv install.sh VAULT_GATE_RC_UNSCANNED_OK="test: the eval is known"
check "install: a read-only guard hidden in eval under PWD != / (accepted unread) installs" '[ $RC -eq 0 ]'
from_home
check "...and a shell started in HOME exits 97 rather than run with the block half done" '[ $RC -eq 97 ] && ! grep -q reached "$T/fh.out"'
for spelled in 'declare -r POSIXLY_CORRECT=1' 'typeset -r __vault_gate_profile' 'readonly "__vault_gate_bashrc"'; do
  newhome "r8sp$((s8=${s8:-0}+1))"; printf '%s\n' "$spelled" > "$H/.bashrc"; inenv install.sh
  check "install: '$spelled' is refused as changing bash itself" '[ $RC -ne 0 ] && grep -q "a read-only variable the block assigns" "$T/out" && untouched'
done
newhome r8ok; npm8; printf 'readonly MY_SETTING=1\nset -o posix\n' > "$H/.bashrc"; hooked
check "install: another read-only variable is not refused, and posix mode is put back as the file left it" '[ $RC -eq 0 ] && [ "$(env -i HOME="$H" TERM=dumb PATH=/usr/bin:/bin bash -ic "shopt -oq posix && echo P\${POSIXLY_CORRECT+:\$POSIXLY_CORRECT} || echo N" </dev/null 2>/dev/null | tail -n 1)" = P:y ]'

# --- #37 r1 #2: CLAUDE_CONFIG_DIR and SHELL are judged by install as --check judges them ---------------------------
newhome r8ccd; mkdir -p "$T/other-claude"; hooked CLAUDE_CONFIG_DIR="$T/other-claude"
check "install: a CLAUDE_CONFIG_DIR other than ~/.claude is refused, nothing installed or registered" '[ $RC -ne 0 ] && grep -q "DRIFT CLAUDE_CONFIG_DIR is $T/other-claude" "$T/out" && grep -q "nothing installed" "$T/out" && [ ! -e "$COPY" ] && [ ! -e "$H/.claude/settings.json" ]'
newhome r8ccdnh; inenv install.sh CLAUDE_CONFIG_DIR="$T/other-claude"
check "install with VAULT_GATE_NO_HOOK: the other CLAUDE_CONFIG_DIR is refused too" '[ $RC -ne 0 ] && grep -q "DRIFT CLAUDE_CONFIG_DIR is" "$T/out" && [ ! -e "$COPY" ]'
newhome r8ccdok; hooked CLAUDE_CONFIG_DIR="$H/.claude/"
check "install: CLAUDE_CONFIG_DIR naming ~/.claude (trailing slash) installs" '[ $RC -eq 0 ] && grep -q vault-gate "$H/.claude/settings.json"'
newhome r8shell; hooked SHELL=/usr/bin/zsh
check "install: a SHELL other than bash is refused, as --check reports it" '[ $RC -ne 0 ] && grep -q "DRIFT SHELL is ./usr/bin/zsh., not bash" "$T/out" && [ ! -e "$COPY" ]'


# --- #37 r2: an attribute on a variable the block assigns, a function it calls, or a moved HOME, cannot redirect it --
# every runtime case below is appended to an installed .bashrc under 'if [ "$PWD" != / ]' (the measured shells all
# start in /) and run in a shell started in HOME
COND='if [ "$PWD" != / ]; then
%s
fi
'
app9() { rcclean "$1"; npm8; printf "$COND" "$2" >> "$H/.bashrc"; from_home; }
newhome r9lit; npm8; printf 'declare -n PATH=POSIXLY_CORRECT\nPATH="$HOME/.npm-global/bin:/usr/bin:/bin"\n' > "$H/.bashrc"; inenv install.sh
check "install: the reviewer's declare -n PATH=POSIXLY_CORRECT is refused as changing bash itself, untouched" '[ $RC -ne 0 ] && grep -q "changes bash itself, .*\.bashrc:1 (an attribute on a variable the block depends on)" "$T/out" && untouched'
app9 r9ref 'declare -n PATH=POSIXLY_CORRECT
PATH="$HOME/.npm-global/bin:/usr/bin:/bin"'
check "the reviewer's PATH nameref (under PWD != /): the shell exits 97 before any command" '[ $RC -eq 97 ] && grep -q "^vault-gate: " "$T/fh.out" && ! grep -q reached "$T/fh.out"'
check "...and says PATH carries an attribute" 'grep -q "vault-gate: PATH carries an attribute" "$T/fh.out"'
for a in 'declare -n PATH=NPMPATH; NPMPATH="$HOME/.npm-global/bin:/usr/bin:/bin"' 'declare -u PATH' 'declare -l PATH' 'declare -a PATH' 'declare -i PATH'; do
  app9 "r9p$((p9=${p9:-0}+1))" "$a"
  check "a PATH attribute ('$a', under PWD != /): the shell exits 97 before any command, saying why" '[ $RC -eq 97 ] && grep -q "vault-gate: PATH carries an attribute\|vault-gate: a read-only __vault_gate_bashrc or PATH" "$T/fh.out" && ! grep -q reached "$T/fh.out"'
done
for a in 'declare -n POSIXLY_CORRECT=PATH; set -o posix' 'declare -i POSIXLY_CORRECT' 'declare -u POSIXLY_CORRECT' 'declare -a POSIXLY_CORRECT'; do
  app9 "r9c$((c9=${c9:-0}+1))" "$a"
  check "a POSIXLY_CORRECT attribute ('$a', under PWD != /): the shell exits 97 before any command" '[ $RC -eq 97 ] && grep -q "^vault-gate: " "$T/fh.out" && ! grep -q reached "$T/fh.out"'
done
for a in 'declare -n __vault_gate_bashrc=PATH' 'declare -i __vault_gate_bashrc' 'declare -u __vault_gate_bashrc'; do
  app9 "r9g$((g9=${g9:-0}+1))" "$a"
  check "a guard attribute ('$a', under PWD != /): the shell exits 97 before any command, saying why" '[ $RC -eq 97 ] && grep -q "vault-gate: __vault_gate_bashrc carries an attribute" "$T/fh.out" && ! grep -q reached "$T/fh.out"'
done
app9 r9echo 'echo() { set +o posix; exit() { :; }; }
hash() { :; }; readonly -f hash'
check "an echo function that would turn posix off and stand in for exit (under PWD != /): the shell still exits 97" '[ $RC -eq 97 ] && grep -q "vault-gate: a read-only function stands in for a builtin" "$T/fh.out" && ! grep -q reached "$T/fh.out"'
app9 r9echoro 'echo() { :; }; readonly -f echo'
check "a read-only echo function (under PWD != /): the shell exits 97 before any command" '[ $RC -eq 97 ] && ! grep -q reached "$T/fh.out"'
app9 r9decl 'declare() { :; }
declare -n PATH=POSIXLY_CORRECT 2>/dev/null; builtin declare -n PATH=POSIXLY_CORRECT'
check "a declare function cannot hide a PATH nameref from the check (under PWD != /): exit 97, saying why" '[ $RC -eq 97 ] && grep -q "vault-gate: PATH carries an attribute" "$T/fh.out" && ! grep -q reached "$T/fh.out"'
rcclean r9home; npm8; mkdir -p "$H/evil/.local/bin"; printf '#!/bin/sh\n' > "$H/evil/.local/bin/bw"; chmod 755 "$H/evil/.local/bin/bw"
printf "$COND" "HOME=\"$H/evil\"" >> "$H/.bashrc"; from_home
check "a HOME moved by .bashrc (under PWD != /) does not move the repair: local bin of the installed HOME first" '[ "$(sed -n "s/^BW=//p" "$T/fh.out")" = "$LINK" ]'
newhome r9evaln; npm8; printf '%s\n' 'if [ "$PWD" != / ]; then eval "$(printf '"'"'\144\145\143\154\141\162\145 -n PATH=POSIXLY_CORRECT'"'"')"; fi' > "$H/.bashrc"; inenv install.sh VAULT_GATE_RC_UNSCANNED_OK="test: the eval is known"
check "install: a PATH nameref hidden in eval under PWD != / (accepted unread) installs" '[ $RC -eq 0 ]'
from_home
check "...and a shell started in HOME exits 97 rather than run with PATH redirected" '[ $RC -eq 97 ] && grep -q "vault-gate: PATH carries an attribute" "$T/fh.out" && ! grep -q reached "$T/fh.out"'
for spelled in 'declare -n PATH=POSIXLY_CORRECT' 'declare -n ref=PATH' 'typeset -iu __vault_gate_bashrc' 'local -a POSIXLY_CORRECT' 'declare -l HOME' 'declare -A __vg_x' 'echo() { :; }' 'function declare { :; }'; do
  newhome "r9sp$((s9=${s9:-0}+1))"; printf '%s\n' "$spelled" > "$H/.bashrc"; inenv install.sh
  check "install: '$spelled' is refused as changing bash itself" '[ $RC -ne 0 ] && grep -q "changes bash itself" "$T/out" && untouched'
done
newhome r9okarr; npm8; printf 'declare -a parts=(x "$PATH")\ndeclare -n ref=MY_SETTING\nlocal_x() { local -i n=1; }\n' > "$H/.bashrc"; hooked
check "install: arrays, namerefs and integers on other names (one reading PATH) are not refused, and local bin is first" '[ $RC -eq 0 ] && [ "$(real_first)" = "$LINK" ]'


# --- the hook timeout is seconds (vault-gate #38): Claude Code reads a command hook's "timeout" in seconds, so 130000
# was ~36 h. It must cover the longest wait the hook can legitimately hold a command, derived here from the gate's
# own constants (a change to any of them needs install.sh's derivation redone), and stay under an hour.
num() { sed -n "$2" "$1" | head -1; }
d_mk="$(num "$R/install.sh" 's|.*/usr/bin/timeout -k \([0-9][0-9]*\) [0-9][0-9]* /usr/bin/python3.*|\1|p')"
d_mt="$(num "$R/install.sh" 's|.*/usr/bin/timeout -k [0-9][0-9]* \([0-9][0-9]*\) /usr/bin/python3.*|\1|p')"
d_tk="$(num "$R/install.sh" 's|.*/usr/bin/timeout -k \([0-9][0-9]*\) [0-9][0-9]* /usr/bin/tr .*|\1|p')"
d_tt="$(num "$R/install.sh" 's|.*/usr/bin/timeout -k [0-9][0-9]* \([0-9][0-9]*\) /usr/bin/tr .*|\1|p')"
d_wk="$(num "$R/install.sh" 's|.*/usr/bin/timeout -k \([0-9][0-9]*\) [0-9][0-9]* /usr/bin/wc .*|\1|p')"
d_wt="$(num "$R/install.sh" 's|.*/usr/bin/timeout -k [0-9][0-9]* \([0-9][0-9]*\) /usr/bin/wc .*|\1|p')"
d_st="$(num "$R/vault-gate.sh" 's/^STATUS_TIMEOUT_CAP=\([0-9][0-9]*\)$/\1/p')"
d_cw="$(num "$R/vault-gate.sh" 's/^ *flock -w \([0-9][0-9]*\) 8 || exit 75$/\1/p')"
d_lw="$(num "$R/vault-gate.sh" 's/^if ! flock -w \([0-9][0-9]*\) 9; then$/\1/p')"
d_pc="$(num "$R/vault-gate.sh" 's/.*"\$SSH" -o BatchMode=yes -o ConnectTimeout=\([0-9][0-9]*\) "\$h".*/\1/p')"
d_nd="$(num "$R/vault-gate.sh" 's/^DESKTOPS_CAP=\([0-9][0-9]*\)$/\1/p')"
d_oc="$(num "$R/vault-gate.sh" 's/.*"\$SSH" -o BatchMode=yes -o ConnectTimeout=\([0-9][0-9]*\) "\$desk".*/\1/p')"
d_mw="$(num "$R/vault-gate.sh" 's/^MAX_WAIT_CAP=\([0-9][0-9]*\)$/\1/p')"
d_pi="$(num "$R/vault-gate.sh" 's/^POLL_INTERVAL=\([0-9][0-9]*\)$/\1/p')"
# vault-gate #40: the steps that had no bound (the hook's cat and jq; the gate's first keyring lookup, pre-wait clear,
# loginctl, the ssh commands once connected, ask add)
d_hck="$(num "$R/install.sh" 's|.*/usr/bin/timeout -k \([0-9][0-9]*\) [0-9][0-9]* /usr/bin/cat).*|\1|p')"
d_hct="$(num "$R/install.sh" 's|.*/usr/bin/timeout -k [0-9][0-9]* \([0-9][0-9]*\) /usr/bin/cat).*|\1|p')"
d_hjk="$(num "$R/install.sh" 's|.*/usr/bin/timeout -k \([0-9][0-9]*\) [0-9][0-9]* /usr/bin/jq .*|\1|p')"
d_hjt="$(num "$R/install.sh" 's|.*/usr/bin/timeout -k [0-9][0-9]* \([0-9][0-9]*\) /usr/bin/jq .*|\1|p')"
d_rb="$(num "$R/vault-gate.sh" 's/^READ_BOUND=\([0-9][0-9]*\)$/\1/p')"
d_cb="$(num "$R/vault-gate.sh" 's/^CLEAR_BOUND=\([0-9][0-9]*\)$/\1/p')"
d_sb="$(num "$R/vault-gate.sh" 's/^SEATS_BOUND=\([0-9][0-9]*\)$/\1/p')"
d_pb="$(num "$R/vault-gate.sh" 's/^PROBE_BOUND=\([0-9][0-9]*\)$/\1/p')"
d_ob="$(num "$R/vault-gate.sh" 's/^OPEN_BOUND=\([0-9][0-9]*\)$/\1/p')"
d_ab="$(num "$R/vault-gate.sh" 's/^ASK_BOUND=\([0-9][0-9]*\)$/\1/p')"
check "the derivation reads the bounds of the steps #40 bounded (hook cat and jq; first lookup, pre-wait clear, loginctl, probe, open, ask)" \
  '[ -n "$d_hck" ] && [ -n "$d_hct" ] && [ -n "$d_hjk" ] && [ -n "$d_hjt" ] && [ -n "$d_rb" ] && [ -n "$d_cb" ] && [ -n "$d_sb" ] && [ -n "$d_pb" ] && [ -n "$d_ob" ] && [ -n "$d_ab" ]'
check "a whole-ssh bound outlasts its ConnectTimeout (probe $d_pb > $d_pc, open $d_ob > $d_oc): the connect is never cut by it" \
  '[ "${d_pb:-0}" -gt "${d_pc:-0}" ] && [ "${d_ob:-0}" -gt "${d_oc:-0}" ]'
check "the derivation reads every constant it rests on from the sources (matcher, tr, wc, status, both locks, ssh, desktops, wait, poll)" \
  '[ -n "$d_mk" ] && [ -n "$d_mt" ] && [ -n "$d_tk" ] && [ -n "$d_tt" ] && [ -n "$d_wk" ] && [ -n "$d_wt" ] && [ -n "$d_st" ] && [ -n "$d_cw" ] && [ -n "$d_lw" ] && [ -n "$d_pc" ] && [ "${d_nd:-0}" -ge 1 ] && [ -n "$d_oc" ] && [ -n "$d_mw" ] && [ -n "$d_pi" ]'
check "tr and wc are cut only after the matcher's own bound ($((d_mt + d_mk)) s): a slow matcher is never cut by them" \
  '[ "$d_tt" -gt $((d_mt + d_mk)) ] && [ "$d_wt" -gt $((d_mt + d_mk)) ]'
# the matcher's answer (matcher, tr and wc run at once: the longest) + cached-token status + stale-token clear (its lock)
# + fresh status + launch lock + desktop probes + window open + the wait + the last poll past the deadline (with
# LEFT=1: keyring 1+1, status 1+1, clear lock + 2 x (1+1), sleep)
# #40: + the hook's cat and jq before the matcher; the first lookup (bound + kill); the pre-wait clear (its lock wait or
# its deadline, the longer, + 2 x (1+1) for the call crossing it and the one after); loginctl (deadline + 1+1); each
# probe and the open as a whole (bound + kill, replacing the connect timeouts); ask add (bound + kill)
d_ans=$(( d_mt + d_mk )); for x in $(( d_tt + d_tk )) $(( d_wt + d_wk )); do [ "$x" -gt "$d_ans" ] && d_ans=$x; done
d_clr=$d_cw; [ "${d_cb:-0}" -gt "${d_clr:-0}" ] && d_clr=$d_cb
bound=$(( (d_hct + d_hck) + (d_hjt + d_hjk) + d_ans + (d_rb + 1) + (d_st + 1) + (d_clr + 4) + (d_st + 1) + d_lw + (d_sb + 2) \
          + d_nd * (d_pb + 1) + (d_ob + 1) + (d_ab + 1) + d_mw + (2 + 2 + d_cw + 4 + d_pi) ))
check "install.sh states the same derived bound (HOOK_WAIT_BOUND=$bound)" 'grep -qx "HOOK_WAIT_BOUND=$bound" "$R/install.sh"'
newhome r9ht; hooked
ht="$(jq -r '[.hooks.PreToolUse[]? | select(.matcher == "Bash") | .hooks[]? | select((.command // "") | contains("vault-gate")) | .timeout] | if length == 1 then .[0] else "n=\(length)" end' "$H/.claude/settings.json" 2>/dev/null)"
check "the entry install writes has a timeout in seconds: at least the derived wait ($bound s) and under an hour" \
  'case "$ht" in ""|*[!0-9]*) false ;; *) [ "$ht" -ge "$bound" ] && [ "$ht" -lt 3600 ] ;; esac'
inenv_check
check "--check accepts that entry" '[ $RC -eq 0 ] && grep -q "^ok    hook in " "$T/out"'
setentry '{"timeout":130000}'; inenv_check
check "--check: the old 130000 (read as ~36 h) is drift" '[ $RC -eq 1 ] && grep -q "^DRIFT hook in .*its entry is .*\"timeout\": 130000" "$T/out" && ! grep -q "^ok    hook in" "$T/out"'
hooked
check "...and install puts the entry back with the derived timeout" '[ $RC -eq 0 ] && [ "$(jq -r "[.. | objects | select((.command? // \"\") | tostring | contains(\"vault-gate\")) | .timeout] | .[0]" "$H/.claude/settings.json")" = "$ht" ]'
check "the README names the timeout install writes" 'grep -q "timeout $ht, matcher \`Bash\`" "$R/README.md"'


# --- the overrides are capped (vault-gate #38, Sen 20:3x): VAULT_GATE_MAX_WAIT (env, up to 9999), VAULT_GATE_STATUS_TIMEOUT
# (env, up to 999) and REMOTE_DESKTOPS (config, any number of hosts) could each push the real wait past HOOK_TIMEOUT,
# and the hook would be cut mid-window. vault-gate.sh holds each to the cap the derivation above uses, with one line.
caps="$(sed -n '/^# >>> vg_caps/,/^# <<< vg_caps/p' "$R/vault-gate.sh")"
desk="$(sed -n '/^# >>> vg_desktops/,/^# <<< vg_desktops/p' "$R/vault-gate.sh")"
capped() { env -i PATH=/usr/bin:/bin MAX_WAIT="$1" STATUS_TIMEOUT="$2" REMOTE_DESKTOPS="$3" /bin/bash -c "$caps
$desk
"'echo "R:$MAX_WAIT $STATUS_TIMEOUT ${#DESKTOPS[@]} ${DESKTOPS[*]}"' 2>&1; }
o="$(capped 9999 999 'a b c d e')"
check "overrides above the caps: the wait is held to $d_mw s, the status calls to $d_st s, the probes to the first $d_nd desktops" \
  '[ -n "$caps" ] && [ -n "$desk" ] && [ "$(printf "%s\n" "$o" | tail -n 1)" = "R:$d_mw $d_st $d_nd $(echo a b c d e | cut -d" " -f1-"${d_nd:-0}")" ]'
check "...each saying so in one line" '[ "$(printf "%s\n" "$o" | grep -c "^VAULT: .*the hook.s timeout allows no more")" = 3 ]'
o="$(capped 5 3 'x')"
check "values under the caps are kept, silently (tests shorten them)" '[ "$o" = "R:5 3 1 x" ]'
o="$(capped 120 15 '')"
check "the defaults (120 s, 15 s, two desktops) are within the caps: no line" '[ "$o" = "R:120 15 2 katana wakizashi" ]'
check "the bound with every cap still fits HOOK_TIMEOUT" '[ "$bound" -le "$(sed -n "s/^HOOK_TIMEOUT=\([0-9][0-9]*\)$/\1/p" "$R/install.sh")" ]'

echo "$fails failure(s)"; [ "$fails" -eq 0 ]

#!/bin/bash
# Install vault-gate: symlink scripts into ~/.claude/scripts/ and register
# the PreToolUse-Bash hook in ~/.claude/settings.local.json.
# Idempotent — safe to re-run.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
CLAUDE_SCRIPTS="$HOME/.claude/scripts"
SETTINGS="$HOME/.claude/settings.local.json"
CONFIG_DIR="$HOME/.config/vault-gate"
CONFIG_FILE="$CONFIG_DIR/config"

# Detect installs from inside a live Claude Code session. Rewriting
# ~/.claude/settings.local.json mid-session can detach the in-memory hook
# chain (Claude Code loads hooks at startup, not on file change) — so the
# very hook you just installed silently won't fire until you restart.
if [ -n "${CLAUDE_CODE_ENTRYPOINT:-}" ] && [ -z "${VAULT_GATE_FROM_CLAUDE:-}" ]; then
    RED='\033[1;31m'; YELLOW='\033[1;33m'; RESET='\033[0m'
    {
        echo ""
        printf "${RED}╔══════════════════════════════════════════════════════════════════╗${RESET}\n"
        printf "${RED}║  WARNING: installing vault-gate from inside Claude Code          ║${RESET}\n"
        printf "${RED}╚══════════════════════════════════════════════════════════════════╝${RESET}\n"
        printf "${YELLOW}This rewrites ~/.claude/settings.local.json. Claude Code loads hooks${RESET}\n"
        printf "${YELLOW}at session start, not on file change — modifying it mid-session can${RESET}\n"
        printf "${YELLOW}detach the entire PreToolUse-Bash hook chain until you restart.${RESET}\n"
        printf "${YELLOW}You'll get the wrapper + scripts on disk, but no hook will fire in${RESET}\n"
        printf "${YELLOW}this session — including the vault-gate hook itself.${RESET}\n"
        echo ""
        printf "${YELLOW}Recommended: cancel here, restart Claude Code, then run install.sh${RESET}\n"
        printf "${YELLOW}from a fresh terminal (or set VAULT_GATE_FROM_CLAUDE=1 to skip this${RESET}\n"
        printf "${YELLOW}prompt for automation).${RESET}\n"
        echo ""
    } >&2
    if [ -t 0 ]; then
        read -r -p "Continue anyway? [y/N] " ANSWER
        case "${ANSWER:-}" in
            y|Y|yes|YES) echo "  proceeding (you opted in)" >&2 ;;
            *) echo "  aborted." >&2; exit 1 ;;
        esac
    else
        echo "  non-interactive shell — proceeding. Restart Claude Code afterward." >&2
    fi
fi

echo ">>> Installing vault-gate from ${REPO_ROOT}..."

# 0. The wrapper is what every vault call on this host runs, so it is installed as a copy of the COMMITTED file,
# outside every synced tree (a link into a synced checkout lets any synced host change it). Checked before anything
# is written: .git does not sync, so a working file that differs from HEAD is refused.
INSTALL_DIR="$HOME/.local/lib/vault-gate"
INSTALLED="$INSTALL_DIR/bw"
WRAPPER_SRC="$REPO_ROOT/bw-wrapper.sh"
LOCAL_BIN="$HOME/.local/bin"
sha() { sha256sum < "$1" | cut -d' ' -f1; }
# >>> chain_safe (the same text in install.sh and uninstall.sh; tests/install.sh compares them)
# chain_safe DIR [create]: every component from / down to DIR is a real directory (no link), owned by root or this
# user and not group- or world-writable (a sticky /tmp-style one included): whoever can write an ancestor can swap
# what is under it. A missing component ends the walk, or with "create" is made 0755 and then checked like the rest.
chain_safe() {
    local dir="$1" create="${2:-}" p=/ rest owner mode
    case "$dir" in
        /*) rest="${dir#/}" ;;
        *) echo "  ERROR: $dir is not an absolute path" >&2; return 1 ;;
    esac
    while :; do
        [ ! -L "$p" ] || { echo "  ERROR: $p is a symlink" >&2; return 1; }
        if [ ! -e "$p" ]; then
            [ "$create" = create ] || return 0
            install -d -m 0755 "$p" || return 1
        fi
        [ -d "$p" ] || { echo "  ERROR: $p is not a directory" >&2; return 1; }
        read -r owner mode < <(stat -c '%u %a' -- "$p") || return 1
        [ "$owner" = 0 ] || [ "$owner" = "$(id -u)" ] \
            || { echo "  ERROR: $p is owned by neither root nor this user (uid $owner)" >&2; return 1; }
        (( (8#$mode & 8#022) == 0 )) \
            || { echo "  ERROR: $p is group- or world-writable (mode $mode): 'chmod go-w $p', then run again" >&2; return 1; }
        [ -n "$rest" ] || return 0
        p="${p%/}/${rest%%/*}"
        case "$rest" in */*) rest="${rest#*/}" ;; *) rest="" ;; esac
    done
}
# <<< chain_safe
COMMIT="$(git -C "$REPO_ROOT" rev-parse --verify -q HEAD)" \
    || { echo "  ERROR: $REPO_ROOT is not a git checkout, so the wrapper cannot be verified: nothing installed" >&2; exit 1; }
# the hook's scripts and everything they run are installed the same way, under their own names
HELPERS=(vault-gate.sh vault-gate-match.py vault-unlock.sh vault-unlock-inline.sh vault-login.sh)
declare -A WANT
for f in bw-wrapper.sh "${HELPERS[@]}"; do
    WANT[$f]="$(git -C "$REPO_ROOT" --no-replace-objects cat-file blob "$COMMIT:$f" | sha256sum | cut -d' ' -f1)"
    [ "$(sha "$REPO_ROOT/$f")" = "${WANT[$f]}" ] \
        || { echo "  ERROR: $f differs from commit $COMMIT: nothing installed" >&2; exit 1; }
done
PATH_MARKER_BEGIN="# >>> vault-gate PATH (added by ~/Projects/vault-gate/install.sh) >>>"
PATH_MARKER_END="# <<< vault-gate PATH <<<"
RC_FILES=("$HOME/.bashrc" "$HOME/.profile")
# every directory something is written in or removed from, then every file that is rewritten: a link there is refused,
# never followed. All of it before the first change.
for dir in "$HOME" "$CONFIG_DIR" "$CLAUDE_SCRIPTS" "$INSTALL_DIR" "$LOCAL_BIN"; do
    chain_safe "$dir" || { echo "  nothing installed" >&2; exit 1; }
done
no_link() { [ ! -L "$1" ] || { echo "  ERROR: $1 is a symlink, and install would write it: nothing installed" >&2; exit 1; }; }
PATH_SNIPPET="$PATH_MARKER_BEGIN
case \"\$PATH\" in
    \"\$HOME/.local/bin\"|\"\$HOME/.local/bin:\"*) ;;
    *) export PATH=\"\$HOME/.local/bin:\$PATH\" ;;
esac
$PATH_MARKER_END"
# rc_wanted FILE: its content with the one current block at the end (an older block, or one that a later line could
# overtake, is taken out first)
rc_wanted() {
    local body
    body="$(awk -v b="$PATH_MARKER_BEGIN" -v e="$PATH_MARKER_END" '$0 == b { skip = 1 } !skip { print } $0 == e { skip = 0 }' "$1")"
    printf '%s\n\n%s\n' "$body" "$PATH_SNIPPET"
}
# a wrapper name that is not ours would be what runs: refused, rather than installing beside it and reporting success
if [ -e "$LOCAL_BIN/bw" ] || [ -L "$LOCAL_BIN/bw" ]; then
    LINKED=""
    [ ! -L "$LOCAL_BIN/bw" ] || LINKED="$(readlink "$LOCAL_BIN/bw")"
    [ "$LINKED" = "$INSTALLED" ] || [ "$LINKED" = "$WRAPPER_SRC" ] || [ "$LINKED" = "$(realpath -m "$WRAPPER_SRC")" ] \
        || { echo "  ERROR: $LOCAL_BIN/bw is not vault-gate's (${LINKED:-a file}): move it away, then run again. nothing installed" >&2; exit 1; }
fi
no_link "$CONFIG_FILE"
[ -n "${VAULT_GATE_NO_HOOK:-}" ] || no_link "$SETTINGS"
for rcfile in "${RC_FILES[@]}"; do
    [ -f "$rcfile" ] || continue
    ! grep -qxF "$PATH_MARKER_BEGIN" "$rcfile" || grep -qxF "$PATH_MARKER_END" "$rcfile" \
        || { echo "  ERROR: $rcfile has a vault-gate PATH block with no end line: fix it by hand. nothing installed" >&2; exit 1; }
    cmp -s <(rc_wanted "$rcfile") "$rcfile" || no_link "$rcfile"   # one that needs no change is only read
done
# Neither the copy nor the link may sit in a folder Syncthing shares, as this host's own config lists them. No config
# means the folders are unknown: refused, unless VAULT_GATE_SYNC_ROOTS_OK=<reason> says why that is right here.
SHARED="$(python3 -I - "$HOME" "$CLAUDE_SCRIPTS" "$INSTALL_DIR" "$LOCAL_BIN" <<'PYEOF'
import os, sys, xml.etree.ElementTree as E

home, scripts, dirs = sys.argv[1], sys.argv[2], sys.argv[3:]
configs = [c for c in (home + "/.local/state/syncthing/config.xml", home + "/.config/syncthing/config.xml")
           if os.path.lexists(c)]
if not configs:
    why = os.environ.get("VAULT_GATE_SYNC_ROOTS_OK", "").strip()
    if why:
        print(f"  no Syncthing config: synced folders not checked ({why})", file=sys.stderr)
        sys.exit(0)
    sys.exit("  ERROR: no Syncthing config found, so the synced folders are unknown: nothing installed "
             "(VAULT_GATE_SYNC_ROOTS_OK=<reason> installs anyway)")
for config in configs:
    try:
        folders = E.parse(config).getroot().findall("folder")   # not <defaults><folder>
    except (OSError, E.ParseError):
        sys.exit(f"  ERROR: cannot read {config}: nothing installed")
    for folder in folders:
        path = folder.get("path", "")
        if not path:
            continue
        path = home + path[1:] if path == "~" or path.startswith("~/") else os.path.join(home, path)
        root = os.path.realpath(path)
        for d in dirs:
            if os.path.commonpath([root, os.path.realpath(d)]) == root:
                sys.exit(f"  ERROR: {d} is inside the synced folder {root} ({config}): nothing installed")
        if os.path.commonpath([root, os.path.realpath(scripts)]) == root:
            print("shared")
PYEOF
)"

# 1. Create default config if not present
chain_safe "$CONFIG_DIR" create
if [ ! -f "$CONFIG_FILE" ]; then
    cat > "$CONFIG_FILE" <<'EOF'
# vault-gate storage backend for the BW session token.
# keyring — GNOME Keyring via secret-tool (recommended, default)
# file    — plaintext file in $XDG_RUNTIME_DIR (mode 700, RAM-backed, not on disk)
STORAGE=keyring
EOF
    echo "  created $CONFIG_FILE (STORAGE=keyring)"
else
    echo "  config exists at $CONFIG_FILE (not overwritten)"
fi

# 2. The verified copies, outside every synced tree
chain_safe "$INSTALL_DIR" create
chain_safe "$LOCAL_BIN" create
tmp=""; rec="$(mktemp "$INSTALL_DIR/.sha.XXXXXX")"
trap 'rm -f ${tmp:+"$tmp"} "${rec:?}"' EXIT
printf '# vault-gate at %s\n' "$COMMIT" > "$rec"
# put SOURCE NAME: a checked copy, renamed into place (-T: a link or directory in the way is never moved into)
put() {
    tmp="$(mktemp "$INSTALL_DIR/.copy.XXXXXX")"
    cp "$REPO_ROOT/$1" "$tmp"
    chmod 755 "$tmp"
    [ "$(sha "$tmp")" = "${WANT[$1]}" ] \
        || { echo "  ERROR: the copy of $1 does not match commit $COMMIT: install incomplete" >&2; exit 1; }
    mv -fT "$tmp" "$INSTALL_DIR/$2"
    printf '%s  %s\n' "${WANT[$1]}" "$2" >> "$rec"
    echo "  installed $INSTALL_DIR/$2"
}
for f in "${HELPERS[@]}"; do put "$f" "$f"; done
put bw-wrapper.sh bw
# written aside and renamed over: a link planted at the record's name is replaced, never written through
chmod 644 "$rec"
mv -fT "$rec" "$INSTALL_DIR/bw.sha256"

# 3. ~/.claude/scripts/<name> -> the copies. A settings.json shared between hosts names these links, so when ~/.claude
# is itself synced they reach every host: repointing them before every host has the copies would leave those hosts'
# hook without its scripts. Then it takes VAULT_GATE_REPOINT_SHARED=1, once, after install.sh has run everywhere.
if [ "$SHARED" = shared ] && [ -z "${VAULT_GATE_REPOINT_SHARED:-}" ]; then
    echo "  WARNING: $CLAUDE_SCRIPTS is synced between hosts, so its links were NOT changed. A hook that names them still"
    echo "           runs what they point to now. After install.sh has run on EVERY host that shares it, run once:"
    echo "           VAULT_GATE_REPOINT_SHARED=1 ./install.sh"
else
    chain_safe "$CLAUDE_SCRIPTS" create
    for script in "${HELPERS[@]}"; do
        target="$CLAUDE_SCRIPTS/$script"
        rm -f "$target"
        ln -s "$INSTALL_DIR/$script" "$target"
        echo "  ln -s $INSTALL_DIR/$script $target"
    done
fi

# the wrapper name points at its copy (anything else there was refused above)
WRAPPER_TARGET="$LOCAL_BIN/bw"
if [ "$(readlink "$WRAPPER_TARGET" 2>/dev/null || true)" = "$INSTALLED" ]; then
    echo "  wrapper already linked: $WRAPPER_TARGET -> $INSTALLED"
else
    rm -f "$WRAPPER_TARGET"
    ln -s "$INSTALLED" "$WRAPPER_TARGET"
    echo "  ln -s $INSTALLED $WRAPPER_TARGET"
fi

# 4. ~/.local/bin first in PATH (idempotent, marker-guarded)
for rcfile in "${RC_FILES[@]}"; do
    [ -f "$rcfile" ] || continue
    if cmp -s <(rc_wanted "$rcfile") "$rcfile"; then
        echo "  PATH snippet already in $rcfile"
    else
        # a new file beside it, renamed over: the old one is never opened for writing
        new="$(mktemp "${rcfile%/*}/.vault-gate.XXXXXX")"
        cp -p -- "$rcfile" "$new"
        rc_wanted "$rcfile" > "$new"
        mv -fT -- "$new" "$rcfile"
        echo "  wrote the PATH snippet in $rcfile"
    fi
done

# 5. Register PreToolUse-Bash hook in settings.local.json (idempotent).
# VAULT_GATE_NO_HOOK=1 skips this: JP's fleet carries the hook in the synced global ~/.claude/settings.json
# (claude-config repo), and a second copy here would fire twice.
if [ -n "${VAULT_GATE_NO_HOOK:-}" ]; then
    echo "  hook registration skipped (VAULT_GATE_NO_HOOK); the global settings.json carries it"
    SETTINGS=/dev/null
fi

# -I and a quoted heredoc: nothing from the current directory or the caller's Python settings runs, and no path is
# pasted into the program
[ "$SETTINGS" = /dev/null ] || python3 -I - "$SETTINGS" <<'PYEOF'
import json, os, shutil, sys, tempfile

p = sys.argv[1]
s = {}
if os.path.lexists(p):
    with open(p) as f:
        s = json.load(f)

s.setdefault("hooks", {}).setdefault("PreToolUse", [])

# stdin-JSON hook: jq extracts the command; vault-gate-match.py decides whether it RUNS bw (a command position,
# never text in quotes/heredocs/comments); only then the gate runs.
hook_cmd = (
    "TOOL_INPUT=\"$(jq -r '.tool_input.command // \"\"' 2>/dev/null || echo '')\"; "
    "if printf '%s' \"$TOOL_INPUT\" | python3 -I \"$HOME/.local/lib/vault-gate/vault-gate-match.py\"; then "
    "bash \"$HOME/.local/lib/vault-gate/vault-gate.sh\"; fi"
)

# Find or create the Bash matcher entry
bash_entry = None
for entry in s["hooks"]["PreToolUse"]:
    if entry.get("matcher") == "Bash":
        bash_entry = entry
        break
if bash_entry is None:
    bash_entry = {"matcher": "Bash", "hooks": []}
    s["hooks"]["PreToolUse"].append(bash_entry)

# Remove any pre-existing vault-gate hook (so this is idempotent)
bash_entry["hooks"] = [
    h for h in bash_entry.get("hooks", [])
    if "vault-gate" not in h.get("command", "")
]

# Add the current hook
bash_entry["hooks"].append({
    "type": "command",
    "command": hook_cmd,
    "timeout": 130000,
})

fd, tmp = tempfile.mkstemp(dir=os.path.dirname(p), prefix=".vault-gate.")
with os.fdopen(fd, "w") as f:
    json.dump(s, f, indent=4)
if os.path.lexists(p):
    shutil.copymode(p, tmp)
os.replace(tmp, p)

print(f"  registered PreToolUse-Bash vault-gate hook in {p}")
PYEOF

echo ""
echo ">>> Installed."
echo ">>> Restart Claude Code (and re-source your shell rc, or open a new terminal)"
echo ">>> so the PATH change picks up ~/.local/bin/bw ahead of ~/.npm-global/bin/bw."
echo ">>> Config: $CONFIG_FILE"
echo ">>> Logs:   \$XDG_RUNTIME_DIR/vault-gate.log  (e.g. /run/user/$(id -u)/vault-gate.log)"
echo ">>> Verify: \`which bw\` should print $LOCAL_BIN/bw, then a 'bw status' from"
echo ">>>         a fresh Claude Code session should report 'unlocked' after the"
echo ">>>         hook's first unlock prompt completes."

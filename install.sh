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
WANT="$(git -C "$REPO_ROOT" --no-replace-objects cat-file blob "$COMMIT:bw-wrapper.sh" | sha256sum | cut -d' ' -f1)"
[ "$(sha "$WRAPPER_SRC")" = "$WANT" ] \
    || { echo "  ERROR: bw-wrapper.sh differs from commit $COMMIT: nothing installed" >&2; exit 1; }
PATH_MARKER_BEGIN="# >>> vault-gate PATH (added by ~/Projects/vault-gate/install.sh) >>>"
PATH_MARKER_END="# <<< vault-gate PATH <<<"
RC_FILES=("$HOME/.bashrc" "$HOME/.profile")
# every directory something is written in or removed from, then every file that is rewritten: a link there is refused,
# never followed. All of it before the first change.
for dir in "$HOME" "$CONFIG_DIR" "$CLAUDE_SCRIPTS" "$INSTALL_DIR" "$LOCAL_BIN"; do
    chain_safe "$dir" || { echo "  nothing installed" >&2; exit 1; }
done
no_link() { [ ! -L "$1" ] || { echo "  ERROR: $1 is a symlink, and install would write it: nothing installed" >&2; exit 1; }; }
no_link "$CONFIG_FILE"
[ -n "${VAULT_GATE_NO_HOOK:-}" ] || no_link "$SETTINGS"
for rcfile in "${RC_FILES[@]}"; do
    # one that already carries the block is only read
    [ ! -f "$rcfile" ] || grep -qF "$PATH_MARKER_BEGIN" "$rcfile" || no_link "$rcfile"
done
# Neither the copy nor the link may sit in a folder Syncthing shares, as this host's own config lists them. No config
# means the folders are unknown: refused, unless VAULT_GATE_SYNC_ROOTS_OK=<reason> says why that is right here.
python3 -I - "$HOME" "$INSTALL_DIR" "$LOCAL_BIN" <<'PYEOF'
import os, sys, xml.etree.ElementTree as E

home, dirs = sys.argv[1], sys.argv[2:]
configs = [c for c in (home + "/.local/state/syncthing/config.xml", home + "/.config/syncthing/config.xml")
           if os.path.lexists(c)]
if not configs:
    why = os.environ.get("VAULT_GATE_SYNC_ROOTS_OK", "").strip()
    if why:
        print(f"  no Syncthing config: synced folders not checked ({why})")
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
PYEOF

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

# 2. Symlink scripts
chain_safe "$CLAUDE_SCRIPTS" create
for script in vault-gate.sh vault-unlock.sh vault-unlock-inline.sh vault-login.sh vault-gate-match.py; do
    target="$CLAUDE_SCRIPTS/$script"
    src="$REPO_ROOT/$script"
    # Replace existing symlink / file so updates propagate
    rm -f "$target"
    ln -s "$src" "$target"
    echo "  ln -s $src $target"
done

# 3. Install the bw wrapper (so the cached BW_SESSION reaches the real bw): the verified copy, and ~/.local/bin/bw
# pointing at it
chain_safe "$INSTALL_DIR" create
chain_safe "$LOCAL_BIN" create
tmp="$(mktemp "$INSTALL_DIR/.bw.XXXXXX")"
rec="$(mktemp "$INSTALL_DIR/.sha.XXXXXX")"
trap 'rm -f "${tmp:?}" "${rec:?}"' EXIT
cp "$WRAPPER_SRC" "$tmp"
chmod 755 "$tmp"
[ "$(sha "$tmp")" = "$WANT" ] \
    || { echo "  ERROR: the copy does not match commit $COMMIT: nothing installed" >&2; exit 1; }
mv -fT "$tmp" "$INSTALLED"   # -T: a link or directory in the way is never moved into
# written aside and renamed over: a link planted at the record's name is replaced, never written through
printf '# bw-wrapper.sh at %s\n%s  bw\n' "$COMMIT" "$WANT" > "$rec"
chmod 644 "$rec"
mv -fT "$rec" "$INSTALL_DIR/bw.sha256"
echo "  installed $INSTALLED (sha256 $WANT, commit $COMMIT)"

WRAPPER_TARGET="$LOCAL_BIN/bw"
LINKED=""
[ ! -L "$WRAPPER_TARGET" ] || LINKED="$(readlink "$WRAPPER_TARGET")"
if [ -e "$WRAPPER_TARGET" ] && [ ! -L "$WRAPPER_TARGET" ]; then
    echo "  WARNING: $WRAPPER_TARGET exists and is not a symlink — leaving it alone."
    echo "           Move or remove it, then re-run install.sh."
elif [ "$LINKED" = "$INSTALLED" ]; then
    echo "  wrapper already linked: $WRAPPER_TARGET -> $INSTALLED"
elif [ -n "$LINKED" ] && [ "$LINKED" != "$WRAPPER_SRC" ] && [ "$LINKED" != "$(realpath -m "$WRAPPER_SRC")" ]; then
    echo "  WARNING: $WRAPPER_TARGET is a link to $LINKED, not this checkout's wrapper — leaving it alone."
    echo "           It does NOT run the installed copy. Remove it, then re-run install.sh."
else
    rm -f "$WRAPPER_TARGET"
    ln -s "$INSTALLED" "$WRAPPER_TARGET"
    echo "  ln -s $INSTALLED $WRAPPER_TARGET"
fi

# 4. Ensure ~/.local/bin precedes the real bw in PATH (idempotent, marker-guarded)
PATH_SNIPPET="$PATH_MARKER_BEGIN
case \":\$PATH:\" in
    *\":\$HOME/.local/bin:\"*) ;;
    *) export PATH=\"\$HOME/.local/bin:\$PATH\" ;;
esac
$PATH_MARKER_END"

for rcfile in "${RC_FILES[@]}"; do
    [ -f "$rcfile" ] || continue
    if grep -qF "$PATH_MARKER_BEGIN" "$rcfile"; then
        echo "  PATH snippet already in $rcfile"
    else
        # a new file beside it, renamed over: the old one is never opened for writing
        new="$(mktemp "${rcfile%/*}/.vault-gate.XXXXXX")"
        cp -p -- "$rcfile" "$new"
        printf '\n%s\n' "$PATH_SNIPPET" >> "$new"
        mv -fT -- "$new" "$rcfile"
        echo "  appended PATH snippet to $rcfile"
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
    "if printf '%s' \"$TOOL_INPUT\" | python3 -I \"$HOME/.claude/scripts/vault-gate-match.py\"; then "
    "bash \"$HOME/.claude/scripts/vault-gate.sh\"; fi"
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

#!/bin/bash
# Uninstall vault-gate: remove symlinks and de-register the hook.
set -euo pipefail

CLAUDE_SCRIPTS="$HOME/.claude/scripts"
SETTINGS="$HOME/.claude/settings.local.json"
REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"

INSTALL_DIR="$HOME/.local/lib/vault-gate"
LOCAL_BIN="$HOME/.local/bin"
# shellcheck source=install-paths.sh
. "$REPO_ROOT/install-paths.sh"

echo ">>> Uninstalling vault-gate..."
# nothing is removed through a link or from a directory someone else can write
for dir in "$INSTALL_DIR" "$LOCAL_BIN"; do
    chain_safe "$dir" || { echo "  nothing removed" >&2; exit 1; }
done

# every script link install.sh makes, and only while it still points into this checkout
for script in vault-gate.sh vault-unlock.sh vault-unlock-inline.sh vault-login.sh vault-gate-match.py; do
    target="$CLAUDE_SCRIPTS/$script"
    if [ -L "$target" ] && [ "$(readlink "$target")" = "$REPO_ROOT/$script" ]; then
        rm -f "$target"
        echo "  rm $target"
    elif [ -e "$target" ] || [ -L "$target" ]; then
        echo "  skipped $target (not our link)"
    fi
done

# Remove the bw wrapper symlink only if it points at our installed copy (or, from an older install, at the checkout),
# then the copy and its recorded sha256
WRAPPER_TARGET="$LOCAL_BIN/bw"
WRAPPER_SRC="$REPO_ROOT/bw-wrapper.sh"
LINKED=""
[ ! -L "$WRAPPER_TARGET" ] || LINKED="$(readlink "$WRAPPER_TARGET")"
if [ "$LINKED" = "$INSTALL_DIR/bw" ] || [ "$LINKED" = "$WRAPPER_SRC" ]; then
    rm -f "$WRAPPER_TARGET"
    echo "  rm $WRAPPER_TARGET"
elif [ -e "$WRAPPER_TARGET" ]; then
    echo "  skipped $WRAPPER_TARGET (not our symlink)"
fi
# the copy goes only while it is what the record says was installed
COPY="$INSTALL_DIR/bw"; RECORD="$INSTALL_DIR/bw.sha256"; recorded=""
[ ! -f "$RECORD" ] || [ -L "$RECORD" ] || recorded="$(awk '$2 == "bw" { print $1 }' "$RECORD")"
if [ -n "$recorded" ] && [ ! -e "$COPY" ] && [ ! -L "$COPY" ]; then
    rm -f "$RECORD"
    echo "  rm $RECORD"
elif [ -n "$recorded" ] && [ -f "$COPY" ] && [ ! -L "$COPY" ] && [ "$(sha256sum < "$COPY" | cut -d' ' -f1)" = "$recorded" ]; then
    rm -f "$COPY" "$RECORD"
    echo "  rm $COPY $RECORD"
elif [ -e "$COPY" ] || [ -L "$COPY" ] || [ -e "$RECORD" ] || [ -L "$RECORD" ]; then
    echo "  skipped $COPY (it is not what the record says was installed)"
fi
rmdir "$INSTALL_DIR" 2>/dev/null || true

# Remove PATH snippet from rc files (marker-guarded)
PATH_MARKER_BEGIN="# >>> vault-gate PATH (added by ~/Projects/vault-gate/install.sh) >>>"
PATH_MARKER_END="# <<< vault-gate PATH <<<"
for rcfile in "$HOME/.bashrc" "$HOME/.profile"; do
    [ -f "$rcfile" ] || continue
    if grep -qF "$PATH_MARKER_BEGIN" "$rcfile"; then
        # Delete the marker block (including markers and inner lines)
        python3 - "$rcfile" "$PATH_MARKER_BEGIN" "$PATH_MARKER_END" <<'PYEOF'
import sys, re
path, begin, end = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path) as f:
    text = f.read()
pattern = re.compile(r'\n?' + re.escape(begin) + r'.*?' + re.escape(end) + r'\n?', re.DOTALL)
new_text, n = pattern.subn('\n', text)
if n:
    with open(path, 'w') as f:
        f.write(new_text)
PYEOF
        echo "  removed PATH snippet from $rcfile"
    fi
done

if [ -f "$SETTINGS" ]; then
    python3 - <<PYEOF
import json
p = "$SETTINGS"
with open(p) as f:
    s = json.load(f)
changed = False
for entry in s.get("hooks", {}).get("PreToolUse", []):
    if entry.get("matcher") == "Bash":
        new_hooks = [h for h in entry.get("hooks", []) if "vault-gate" not in h.get("command", "")]
        if len(new_hooks) != len(entry["hooks"]):
            entry["hooks"] = new_hooks
            changed = True
if changed:
    with open(p, "w") as f:
        json.dump(s, f, indent=4)
    print(f"  removed vault-gate hook from {p}")
PYEOF
fi

# Remove cached session token from wherever it's stored
CONFIG_FILE="$HOME/.config/vault-gate/config"
STORAGE="keyring"
# shellcheck source=/dev/null
[ -f "$CONFIG_FILE" ] && source "$CONFIG_FILE" 2>/dev/null || true

RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [ "$STORAGE" = "keyring" ] && command -v secret-tool >/dev/null 2>&1; then
    secret-tool clear service vault-gate account bw-session 2>/dev/null && \
        echo "  cleared vault-gate entry from GNOME Keyring" || true
fi
rm -f "$RUNTIME_DIR/bw-session-token" "$RUNTIME_DIR/bw-unlock-status" \
      "$RUNTIME_DIR/bw-unlock-output" "$RUNTIME_DIR/vault-gate.log"
echo "  cleared runtime files from $RUNTIME_DIR"

echo ""
echo ">>> Uninstalled. Config left at $CONFIG_FILE (remove manually if desired)."

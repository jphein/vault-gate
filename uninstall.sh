#!/bin/bash
# Uninstall vault-gate: remove symlinks and de-register the hook.
# Nothing is removed or written through a link or under a directory someone else can write, and no config is executed.
set -euo pipefail

CLAUDE_SCRIPTS="$HOME/.claude/scripts"
SETTINGS="$HOME/.claude/settings.json"
REPO_ROOT="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="$HOME/.local/lib/vault-gate"
LOCAL_BIN="$HOME/.local/bin"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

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

# owned PATH: root's or this user's (the path itself; a link is not followed)
owned() { local o; o="$(stat -c %u -- "$1" 2>/dev/null)" && { [ "$o" = 0 ] || [ "$o" = "$(id -u)" ]; }; }
echo ">>> Uninstalling vault-gate..."
# every directory something is removed from or written in, checked before the first change
for dir in "$HOME" "$CLAUDE_SCRIPTS" "$INSTALL_DIR" "$LOCAL_BIN" "$HOME/.local/share/vault-gate/bin" "$RUNTIME_DIR"; do
    chain_safe "$dir" || { echo "  nothing removed" >&2; exit 1; }
done

# every script link install.sh makes (to the copy; older installs: into this checkout), and only while it is one of those
HELPERS=(vault-gate.sh vault-gate-match.py vault-unlock.sh vault-unlock-inline.sh vault-login.sh)
for script in "${HELPERS[@]}"; do
    target="$CLAUDE_SCRIPTS/$script"
    linked=""
    [ ! -L "$target" ] || linked="$(readlink "$target")"
    if [ -n "$linked" ] && { [ "$linked" = "$INSTALL_DIR/$script" ] || [ "$linked" = "$REPO_ROOT/$script" ] || [ "$linked" = "$HOME/Projects/vault-gate/$script" ]; }; then
        rm -f "$target"
        echo "  rm $target"
    elif [ -e "$target" ] || [ -L "$target" ]; then
        echo "  skipped $target (not our link)"
    fi
done

# Remove the bw wrapper symlink only if it points at our installed copy (or, from an older install, at this checkout),
# then the copy and its recorded sha256
WRAPPER_TARGET="$LOCAL_BIN/bw"
WRAPPER_SRC="$REPO_ROOT/bw-wrapper.sh"
LINKED=""
[ ! -L "$WRAPPER_TARGET" ] || LINKED="$(readlink "$WRAPPER_TARGET")"
if [ -n "$LINKED" ] && { [ "$LINKED" = "$INSTALL_DIR/bw" ] || [ "$LINKED" = "$WRAPPER_SRC" ] || [ "$LINKED" = "$(realpath -m "$WRAPPER_SRC")" ] || [ "$LINKED" = "$HOME/Projects/vault-gate/bw-wrapper.sh" ]; }; then
    rm -f "$WRAPPER_TARGET"
    echo "  rm $WRAPPER_TARGET"
elif [ -e "$WRAPPER_TARGET" ] || [ -L "$WRAPPER_TARGET" ]; then
    echo "  skipped $WRAPPER_TARGET (not our symlink)"
fi
# the other names install.sh moves to the copy: removed only while they point at it
for l in "$HOME/.local/share/vault-gate/bin/bw" "$CLAUDE_SCRIPTS/bw"; do
    if [ -L "$l" ] && [ "$(readlink "$l")" = "$INSTALL_DIR/bw" ]; then
        rm -f "$l"
        echo "  rm $l"
    fi
done
# each copy goes only while it is what the record says was installed; the record goes when none is left
RECORD="$INSTALL_DIR/bw.sha256"; kept=0
# the health check's units, by the same rule; a link into a checkout is an older setup's and is ours too
UNIT_DIR="$HOME/.config/systemd/user"
if chain_safe "$UNIT_DIR/timers.target.wants"; then
    wants="$UNIT_DIR/timers.target.wants/vault-cli-state.timer"
    if [ -L "$wants" ]; then
        case "$(readlink "$wants")" in
            "$UNIT_DIR/vault-cli-state.timer"|"$REPO_ROOT/systemd/vault-cli-state.timer"|"$HOME/Projects/vault-gate/systemd/vault-cli-state.timer")
                rm -f "$wants"; echo "  rm $wants" ;;
        esac
    fi
    for u in vault-cli-state.service vault-cli-state.timer; do
        p="$UNIT_DIR/$u"
        [ -e "$p" ] || [ -L "$p" ] || continue
        recorded=""
        [ ! -f "$RECORD" ] || [ -L "$RECORD" ] || ! owned "$RECORD" || recorded="$(awk -v n="../../../.config/systemd/user/$u" '$2 == n { print $1 }' "$RECORD")"
        to=""; [ ! -L "$p" ] || to="$(readlink "$p")"
        if [ "$to" = "$REPO_ROOT/systemd/$u" ] || [ "$to" = "$HOME/Projects/vault-gate/systemd/$u" ] \
            || { [ -z "$to" ] && [ -f "$p" ] && owned "$p" && [ -n "$recorded" ] && [ "$(sha256sum < "$p" | cut -d' ' -f1)" = "$recorded" ]; }; then
            rm -f "$p"; echo "  rm $p"
        else
            kept=1; echo "  skipped $p (not what was installed)"
        fi
    done
else
    kept=1; echo "  skipped the units under $UNIT_DIR (see the error above)"
fi
if [ -f "$RECORD" ] && [ ! -L "$RECORD" ] && owned "$RECORD"; then
    for name in bw "${HELPERS[@]}" check-cli-state.sh cli-lock.sh; do
        copy="$INSTALL_DIR/$name"
        [ -e "$copy" ] || [ -L "$copy" ] || continue
        recorded="$(awk -v n="$name" '$2 == n { print $1 }' "$RECORD")"
        if [ -n "$recorded" ] && [ -f "$copy" ] && [ ! -L "$copy" ] && owned "$copy" && [ "$(sha256sum < "$copy" | cut -d' ' -f1)" = "$recorded" ]; then
            rm -f "$copy"
            echo "  rm $copy"
        else
            kept=1
            echo "  skipped $copy (it is not what the record says was installed)"
        fi
    done
    [ "$kept" = 1 ] || { rm -f "$RECORD"; echo "  rm $RECORD"; }
elif [ -e "$INSTALL_DIR/bw" ] || [ -L "$RECORD" ]; then
    echo "  skipped the copies in $INSTALL_DIR (no record of what was installed)"
fi
rmdir "$INSTALL_DIR" 2>/dev/null || true

# Remove PATH snippet from rc files (marker-guarded), by writing a new file beside it and renaming it over
PATH_MARKER_BEGIN="# >>> vault-gate PATH (added by ~/Projects/vault-gate/install.sh) >>>"
PATH_MARKER_END="# <<< vault-gate PATH <<<"
for rcfile in "$HOME/.bashrc" "$HOME/.profile" "$HOME/.bash_profile" "$HOME/.bash_login"; do
    if [ -e "$rcfile" ] && ! owned "$rcfile"; then echo "  skipped $rcfile (not yours)"; continue; fi
    if [ -L "$rcfile" ]; then
        echo "  skipped $rcfile (a symlink: remove the vault-gate PATH block by hand)"
        continue
    fi
    [ -f "$rcfile" ] || continue
    if grep -qF "$PATH_MARKER_BEGIN" "$rcfile"; then
        python3 -I - "$rcfile" "$PATH_MARKER_BEGIN" "$PATH_MARKER_END" <<'PYEOF'
import os, re, shutil, sys, tempfile
path, begin, end = sys.argv[1:4]
with open(path) as f:
    text = f.read()
new_text, n = re.subn(r'\n?' + re.escape(begin) + r'.*?' + re.escape(end) + r'\n?', '\n', text, flags=re.DOTALL)
if text.startswith(begin):   # install puts one block first: no blank lines left where it was
    new_text = new_text.lstrip("\n")
if n:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".vault-gate.")
    with os.fdopen(fd, "w") as f:
        f.write(new_text)
    shutil.copymode(path, tmp)
    os.replace(tmp, path)
PYEOF
        echo "  removed PATH snippet from $rcfile"
    fi
done

# The hook install.sh registered: in ~/.claude/settings.json only the exact command it writes (a shared settings.json
# carries its own form, through its own repo: left alone; VAULT_GATE_NO_HOOK=1 leaves the file alone entirely), and in
# ~/.claude/settings.local.json, where older installs put it, any vault-gate hook.
HOOK_INSTALLED="$(bash "$REPO_ROOT/install.sh" --print-hook)"
unhook() {   # unhook FILE exact|any
    local p="$1"
    if [ -e "$p" ] && ! owned "$p"; then echo "  skipped $p (not yours)"; return 0; fi
    if [ -L "$p" ]; then echo "  skipped $p (a symlink: remove the vault-gate hook by hand)"; return 0; fi
    [ -f "$p" ] || return 0
    python3 -I - "$p" "$2" "$HOOK_INSTALLED" <<'PYEOF'
import json, os, shutil, sys, tempfile
p, how, exact = sys.argv[1:4]
with open(p) as f:
    s = json.load(f)
def ours(h):
    c = h.get("command", "") if isinstance(h, dict) else ""
    return c == exact if how == "exact" else "vault-gate" in c
changed = False
for entry in s.get("hooks", {}).get("PreToolUse", []):
    if entry.get("matcher") == "Bash":
        new_hooks = [h for h in entry.get("hooks", []) if not ours(h)]
        if len(new_hooks) != len(entry["hooks"]):
            entry["hooks"] = new_hooks
            changed = True
if changed:
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(p), prefix=".vault-gate.")
    with os.fdopen(fd, "w") as f:
        json.dump(s, f, indent=4)
    shutil.copymode(p, tmp)
    os.replace(tmp, p)
    print(f"  removed vault-gate hook from {p}")
PYEOF
}
[ -n "${VAULT_GATE_NO_HOOK:-}" ] || unhook "$SETTINGS" exact
unhook "$HOME/.claude/settings.local.json" any

# Remove the cached session token. The config is not read: whichever store it named, both are cleared.
if command -v secret-tool >/dev/null 2>&1; then
    secret-tool clear service vault-gate account bw-session 2>/dev/null && \
        echo "  cleared vault-gate entry from GNOME Keyring" || true
fi
rm -f "$RUNTIME_DIR/bw-session-token" "$RUNTIME_DIR/bw-unlock-status" \
      "$RUNTIME_DIR/bw-unlock-output" "$RUNTIME_DIR/vault-gate.log"
echo "  cleared runtime files from $RUNTIME_DIR"

echo ""
echo ">>> Uninstalled. Config left at $HOME/.config/vault-gate/config (remove manually if desired)."

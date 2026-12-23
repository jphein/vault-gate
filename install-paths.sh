# shellcheck shell=bash
# Sourced by install.sh and uninstall.sh.

# chain_safe DIR [create]: every component from $HOME down to DIR is a real directory (no link), owned by this user
# and not group- or world-writable: whoever can write an ancestor can swap what is installed under it. A missing
# component ends the walk, or with "create" is made 0755 and then checked like the rest.
chain_safe() {
    local dir="$1" create="${2:-}" p="$HOME" rest="" owner mode
    case "$dir" in
        "$HOME"/*) rest="${dir#"$HOME"/}" ;;
        *) echo "  ERROR: $dir is not under $HOME" >&2; return 1 ;;
    esac
    while :; do
        [ ! -L "$p" ] || { echo "  ERROR: $p is a symlink" >&2; return 1; }
        if [ ! -e "$p" ]; then
            [ "$create" = create ] || return 0
            install -d -m 0755 "$p" || return 1
        fi
        [ -d "$p" ] || { echo "  ERROR: $p is not a directory" >&2; return 1; }
        read -r owner mode < <(stat -c '%u %a' -- "$p") || return 1
        [ "$owner" = "$(id -u)" ] || { echo "  ERROR: $p is not owned by this user (uid $owner)" >&2; return 1; }
        (( (8#$mode & 8#022) == 0 )) \
            || { echo "  ERROR: $p is group- or world-writable (mode $mode): 'chmod go-w $p', then run again" >&2; return 1; }
        [ -n "$rest" ] || return 0
        p="$p/${rest%%/*}"
        case "$rest" in */*) rest="${rest#*/}" ;; *) rest="" ;; esac
    done
}

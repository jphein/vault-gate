#!/bin/bash -p
# >>> clean_start (the same text in bw-wrapper.sh, vault-gate.sh, vault-unlock.sh, vault-unlock-inline.sh and
# vault-login.sh; tests/install.sh compares them)
# Started as bash -p (the #! line, or the hook), this bash read no BASH_ENV or ENV file and took no shell option or
# function from the environment. bash -p still hands those on to whatever it starts (an unlock window's bash, where the
# master password is typed), so when any is there this script starts over without them.
__vg_drop=()
if [ -r "/proc/$$/environ" ]; then
    while IFS= read -r -d '' __vg_e; do
        case "${__vg_e%%=*}" in BASH_ENV|ENV|SHELLOPTS|BASHOPTS|BASH_XTRACEFD|PS4|BASH_FUNC_*) __vg_drop+=(-u "${__vg_e%%=*}") ;; esac
    done < "/proc/$$/environ"
fi
if [ "${#__vg_drop[@]}" -gt 0 ]; then exec /usr/bin/env "${__vg_drop[@]}" /bin/bash -p "$0" "$@"; fi
unset __vg_drop __vg_e
# <<< clean_start
# vault-unlock-inline.sh: the fallback unlock for a headless host WITHOUT tmux, run inside a terminal that ssh'd in
# with a PTY (ssh -t <host> bash vault-unlock-inline.sh). JP types the master password here. Writes the session
# token where the wrapper reads it: $XDG_RUNTIME_DIR/bw-session-token (mode 600). From Sen's working script of
# 2026-11-06. The normal headless path runs vault-unlock.sh in tmux instead (retries, keyring, status file).
# Contract: success replaces the cached token. Any failure, or a catchable interruption (INT, TERM, HUP) before the
# rename, exits 1, writes nothing and leaves no temp file; an earlier cached token (from an earlier successful unlock)
# stays as it was, since a mistyped password must not lock out every agent (xreview PR-A #1, r2 #1). SIGKILL or power
# loss mid-write can leave a 0700 temp dir (with a 0600 file) in the private dir, and a process-group signal that
# kills mkdir just after it created the temp dir leaves that dir empty; nothing can promise more. The token is never
# echoed.
set -u
# Every ancestor of the runtime dir must be root's or ours, and writable by others only with the sticky bit: anyone
# else who could write a parent could swap the checked dir for theirs between the check and the write (PR-A #2).
safe_ancestry() {
  local p="$1" me u m
  me=$(id -u)
  while :; do
    read -r u m < <(stat -c '%u %a' -- "$p" 2>/dev/null) || return 1
    [ "$u" = 0 ] || [ "$u" = "$me" ] || return 1
    if (( (8#$m & 8#022) && !(8#$m & 8#1000) )); then return 1; fi
    [ "$p" = / ] && return 0
    p=$(dirname -- "$p")
  done
}
tmpd="" tmp="" owned=0 committed=0 pending=0
cleanup() {                                             # only a dir this run created (r3 #1), and the file in it
  [ "$owned" = 1 ] || return 0
  [ "$committed" = 0 ] && rm -f -- "$tmp"
  rmdir -- "$tmpd" 2>/dev/null; return 0
}
interrupted() {                                         # commit-aware: after the rename the truth is "cached" (r5 #1)
  trap - EXIT; unset out
  if [ "$committed" = 1 ]; then cleanup; echo "Interrupted, but the rename had already happened: the token IS cached."; exit 0; fi
  cleanup; echo "Interrupted; the new token was NOT cached."; exit 1
}
trap cleanup EXIT
trap interrupted INT TERM HUP
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
RUNTIME_DIR=$(realpath -e -- "$RUNTIME_DIR" 2>/dev/null) || RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
SESSION_FILE="$RUNTIME_DIR/bw-session-token"
BW="$HOME/.npm-global/bin/bw"
[ -x "$BW" ] || BW="$(command -v bw)"
echo "Unlocking the vault on $(hostname). Type your master password:"
out=$("$BW" unlock --raw < /dev/tty 2>/dev/tty)
rc=$?
if [ $rc -eq 0 ] && [ -n "$out" ]; then
  # A fresh mode-600 file in a private runtime dir, renamed into place: an existing permissive file is replaced, never
  # written into, and a symlink at the destination is replaced, never followed. Every step is checked (xreview 11-16).
  if [ ! -d "$RUNTIME_DIR" ] || [ ! -O "$RUNTIME_DIR" ] || [ "$(stat -c %a "$RUNTIME_DIR")" != 700 ] \
     || ! safe_ancestry "$RUNTIME_DIR"; then
    unset out; echo "Unlock worked, but $RUNTIME_DIR is not a private directory of yours with a safe path; the new token was NOT cached."; exit 1
  fi
  # Critical section: a signal here only sets pending, so "created" and "owned" change together and the handler
  # never sees a name this run did not create (r2 #1, r3 #1). The name is claimed with mkdir, which fails on ANY
  # existing object (file, FIFO, device, dir, live or dangling symlink) and opens nothing, so nothing can block it.
  # noclobber (set -C) did not do this: bash opens an existing non-regular file such as a FIFO (vault-gate 23 r1 #1).
  # The token file is then created inside that fresh 0700 dir, where no other name can exist. VUI_TMP_SUFFIX is a test
  # seam for a deterministic collision.
  umask 077
  trap 'pending=1' INT TERM HUP
  tmpd="$RUNTIME_DIR/.bw-session-token.${VUI_TMP_SUFFIX:-$$.$RANDOM$RANDOM}"; tmp="$tmpd/token"
  if mkdir -m 700 -- "$tmpd" 2>/dev/null; then owned=1; fi
  trap interrupted INT TERM HUP
  [ "$pending" = 1 ] && interrupted
  if [ "$owned" != 1 ]; then
    unset out; echo "Cannot create a temp file in $RUNTIME_DIR; the new token was NOT cached."; exit 1
  fi
  # The commit is a critical section too, and "committed" is read from the filesystem, not from mv's exit status: a
  # TERM that reaches only this shell while mv runs is deferred until mv returns, so a rename that happened is
  # reported as cached and one that did not is cleaned up (r4 #2). The rename is atomic: the temp is gone, or not.
  if printf '%s' "$out" > "$tmp" && chmod 600 "$tmp"; then
    trap 'pending=1' INT TERM HUP
    mv -fT "$tmp" "$SESSION_FILE" 2>/dev/null
    [ ! -e "$tmp" ] && [ -f "$SESSION_FILE" ] && committed=1
    trap interrupted INT TERM HUP
    [ "$pending" = 1 ] && interrupted
  fi
  if [ "$committed" = 1 ]; then
    unset out
    echo "Unlocked. Token cached on $(hostname). You can close this window."
    exit 0
  fi
  rm -f -- "$tmp"; unset out
  echo "Unlock worked, but the token could not be written to $SESSION_FILE; the new token was NOT cached."
  exit 1
fi
echo "Unlock failed (exit $rc). Try again. Nothing was cached; an earlier cached token is unchanged."
exit 1

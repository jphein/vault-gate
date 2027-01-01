#!/usr/bin/env bash
# caller guard of bw-wrapper.sh (Flow 20f65e3e): no vault, no real CLI, no real session read. Each case runs a COPY of
# the wrapper in which exactly three lines differ: the /proc directory it reads (a fixture with sessionid and cgroup),
# the loginctl it asks (a fixture printing canned Remote/RemoteHost/Class/State) and the systemctl it asks about a
# listed unit (a fixture printing canned ControlGroup/Transient/FragmentPath/ActiveState). The CLI is a stub that
# prints real-cli-ran.
#   tests/caller-guard.sh [wrapper]    (the argument is for tests/perturb-caller-guard.sh: a mutated copy)
set -uo pipefail
umask 022
R="$(cd "$(dirname "$0")/.." && pwd)"; SRC=${1:-$R/bw-wrapper.sh}; fails=0
bad() { echo "FAIL: $*"; fails=$((fails+1)); }; ok() { echo "ok:   $*"; }
T=$(mktemp -d "${XDG_RUNTIME_DIR:-$HOME}/vg-cg.XXXXXX"); trap 'rm -rf "${T:?}"' EXIT
mkdir -p "$T/home/.npm-global/bin" "$T/home/.config/vault-gate" "$T/run" "$T/proc" "$T/bin" "$T/pathbin"; chmod 700 "$T/run"
printf '#!/bin/sh\necho real-cli-ran\n' > "$T/home/.npm-global/bin/bw"; chmod +x "$T/home/.npm-global/bin/bw"
# fixture loginctl: prints $T/lc.out when it exists, else fails like an unknown session
printf '#!/bin/sh\n[ -f "%s/lc.out" ] || { echo "Failed to get session: No session" >&2; exit 1; }\ncat "%s/lc.out"\n' "$T" "$T" > "$T/bin/loginctl"; chmod +x "$T/bin/loginctl"
# a loginctl on the caller's PATH that always says local: the guard must never ask it
printf '#!/bin/sh\nprintf "Remote=no\\nRemoteHost=\\nClass=user\\nState=active\\n"\n' > "$T/pathbin/loginctl"; chmod +x "$T/pathbin/loginctl"
# fixture systemctl: records its arguments, prints $T/sc.out when it exists, else fails like an unknown unit
printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "%s/sc.args"\n[ -f "%s/sc.out" ] || exit 1\ncat "%s/sc.out"\n' "$T" "$T" "$T" > "$T/bin/systemctl"; chmod +x "$T/bin/systemctl"
# a systemctl on the caller's PATH that vouches for any unit: the guard must never ask it
printf '#!/bin/sh\nprintf "ControlGroup=%%s\\nTransient=no\\nFragmentPath=/etc/x.service\\nActiveState=active\\n" "$(cat %s/cg.want 2>/dev/null)"\n' "$T" > "$T/pathbin/systemctl"; chmod +x "$T/pathbin/systemctl"
W="$T/bw-wrapper.sh"
sed -e 's|^__vg_proc="/proc/\$\$"$|__vg_proc="'"$T"'/proc"|' -e 's|^__vg_loginctl=/usr/bin/loginctl$|__vg_loginctl='"$T"'/bin/loginctl|' \
  -e 's|^__vg_systemctl=/usr/bin/systemctl$|__vg_systemctl='"$T"'/bin/systemctl|' "$SRC" > "$W"
[ "$(diff "$SRC" "$W" | grep -c '^[<>]')" = 6 ] && ok "the copy differs from the wrapper in exactly the three fixture lines" || bad "fixture copy: $(diff "$SRC" "$W" | grep -c '^[<>]') changed lines (want 6)"

U=$(id -u)
sess()  { printf '%s' "$1" > "$T/proc/sessionid"; }                         # the audit session id (no newline, as in /proc)
cgrp()  { printf '0::%s\n' "$1" > "$T/proc/cgroup"; }
# lc remote [host] [class] [state]: class and state default to a live local user session (user, active)
lc()    { if [ "$1" = none ]; then rm -f "$T/lc.out"; else printf 'Remote=%s\nRemoteHost=%s\nClass=%s\nState=%s\n' "$1" "${2:-}" "${3:-user}" "${4:-active}" > "$T/lc.out"; fi; }
# sc controlgroup transient fragmentpath activestate: what systemctl says of the caller's unit ("sc none": it fails)
sc()    { rm -f "$T/sc.args"; if [ "$1" = none ]; then rm -f "$T/sc.out"; else printf 'ControlGroup=%s\nTransient=%s\nFragmentPath=%s\nActiveState=%s\n' "$1" "$2" "$3" "$4" > "$T/sc.out"; fi; }
UFRAG=/etc/systemd/user/needle-loader.service
conf()  { printf '%s\n' "$@" > "$T/home/.config/vault-gate/config"; }
# run [env assignments...]: no terminal on any descriptor; prints rc|stdout; stderr to $T/err; the log read after
run() { rm -f "$T/run/vault-refused.log"; local out rc
  out=$(env -i PATH="$T/pathbin:/usr/bin:/bin" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x "$@" /bin/bash "$W" status </dev/null 2>"$T/err"); rc=$?
  echo "$rc|$out"; }
lines() { [ -f "$T/run/vault-refused.log" ] && wc -l < "$T/run/vault-refused.log" || echo 0; }
logl()  { cat "$T/run/vault-refused.log" 2>/dev/null; }
LOCALCG="/user.slice/user-$U.slice/session-7.scope"
UNITCG="/user.slice/user-$U.slice/user@$U.service/app.slice/needle-loader.service"
printf '%s' "$UNITCG" > "$T/cg.want"   # the PATH systemctl would vouch for exactly this unit

# 1 a local login session, no terminal: runs, no line
conf; sess 7; cgrp "$LOCALCG"; lc no
r=$(run); [ "$r" = "0|real-cli-ran" ] && [ "$(lines)" = 0 ] && ok "local session (Remote=no), no terminal: the CLI runs, nothing logged" || bad "local: $r lines=$(lines)"
# 2 a remote session, no terminal: refused, exit 77, the CLI does not run, one line naming session and host
lc yes 10.9.9.9
r=$(run); [ "$r" = "77|" ] && [ "$(lines)" = 1 ] && [[ "$(logl)" == *"refused reason=remote-session session=7 remote=10.9.9.9 ssh=- unit=session-7.scope "* ]] \
  && grep -q "refused (remote-session)" "$T/err" && grep -q "vault-refused.log" "$T/err" \
  && ok "remote session, no terminal: exit 77, CLI not run, one line (session, host, unit), stderr says why and where" || bad "remote: $r lines=$(lines) log=$(logl) err=$(cat "$T/err")"
# 3 the same host named in the config: runs
conf 'REMOTE_CALLERS_OK="10.1.1.1 10.9.9.9"'
r=$(run); [ "$r" = "0|real-cli-ran" ] && [ "$(lines)" = 0 ] && ok "remote session whose RemoteHost is in REMOTE_CALLERS_OK: runs" || bad "remote listed: $r"
# 4 a prefix or a neighbour of a listed host is not the host
conf 'REMOTE_CALLERS_OK=10.9.9.99 10.9.9'
r=$(run); [ "$r" = "77|" ] && ok "a listed word that only shares a prefix with RemoteHost: refused" || bad "prefix: $r"
# 5 the list from the caller's environment, not the config: refused
conf
r=$(run REMOTE_CALLERS_OK=10.9.9.9); [ "$r" = "77|" ] && ok "REMOTE_CALLERS_OK from the environment only: refused (the config alone decides)" || bad "env list: $r"
# 6 CALLER_GUARD=log from the environment only: refused
r=$(run CALLER_GUARD=log); [ "$r" = "77|" ] && ok "CALLER_GUARD=log from the environment only: refused" || bad "env log mode: $r"
# 7 CALLER_GUARD=log in the config: runs, and the line says would-refuse
conf CALLER_GUARD=log
r=$(run); [ "$r" = "0|real-cli-ran" ] && [ "$(lines)" = 1 ] && [[ "$(logl)" == *"would-refuse reason=remote-session "* ]] && ok "CALLER_GUARD=log in the config: runs, one would-refuse line" || bad "log mode: $r log=$(logl)"
conf CALLER_GUARD=off
r=$(run); [ "$r" = "77|" ] && ok "any other CALLER_GUARD value enforces" || bad "guard off: $r"
# 8 remote session, but a terminal on stdin and stderr (script gives a pty): runs
conf; rm -f "$T/run/vault-refused.log"
if command -v script >/dev/null; then
  r=$(env -i PATH="$T/pathbin:/usr/bin:/bin" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x script -qec "/bin/bash $W status" /dev/null </dev/null 2>&1 | tr -d '\r')
  [ "$r" = real-cli-ran ] && [ "$(lines)" = 0 ] && ok "remote session with a terminal: runs, nothing logged" || bad "tty: $r"
else bad "no script(1) to give a terminal: the tty case was not run"; fi
# 9 a terminal on stderr only (stdin a pipe): runs; on stdout only: refused
r=$(env -i PATH="$T/pathbin:/usr/bin:/bin" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x script -qec "/bin/bash $W status </dev/null >$T/o9; cat $T/o9" /dev/null </dev/null 2>&1 | tr -d '\r')
[ "$r" = real-cli-ran ] && ok "a terminal on stderr alone (stdin a pipe, stdout a file): runs" || bad "stderr tty: $r"
r=$(env -i PATH="$T/pathbin:/usr/bin:/bin" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x script -qec "/bin/bash $W status </dev/null 2>$T/e9; echo rc=\$?" /dev/null </dev/null 2>&1 | tr -d '\r')
[ "$r" = "rc=77" ] && ok "a terminal on stdout alone (the output a person would see, piped back): refused" || bad "stdout tty: $r"
r=$(env -i PATH="$T/pathbin:/usr/bin:/bin" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x script -qec "/bin/bash $W status >$T/o9b 2>$T/e9b; cat $T/o9b" /dev/null </dev/null 2>&1 | tr -d '\r')
[ "$r" = real-cli-ran ] && ok "a terminal on stdin alone (stdout and stderr files): runs" || bad "stdin tty: $r"
# 10 the caller's PATH loginctl says local: not asked, still refused
r=$(run); [ "$r" = "77|" ] && ok "a loginctl on the caller's PATH that says Remote=no is not asked: refused" || bad "PATH loginctl: $r"
# 11 loginctl knows no such session: refused as unknown
lc none
r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=unknown-session session=7 "* ]] && ok "a session loginctl does not know: refused (unknown-session)" || bad "unknown: $r $(logl)"
printf 'Remote=maybe\n' > "$T/lc.out"
r=$(run); [ "$r" = "77|" ] && ok "a Remote value that is neither yes nor no (and no Class): refused" || bad "odd remote: $r"
lc maybe "" user active
r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=unknown-session "* ]] && ok "a user session whose Remote is neither yes nor no: refused (unknown-session)" || bad "odd remote, user class: $r $(logl)"
# 12 remote=yes with an empty RemoteHost, and an empty word in the list: refused
lc yes ""; conf 'REMOTE_CALLERS_OK=" "'
r=$(run); [ "$r" = "77|" ] && ok "remote session with no RemoteHost, even with a blank list: refused" || bad "empty host: $r"
# 13 no session (a service manager's child): refused with the unit named; listed unit runs; a listed name outside this
#    user's service manager does not count
conf; sess 4294967295; cgrp "$UNITCG"; lc no
r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=no-session session=- remote=- ssh=- unit=needle-loader.service "* ]] && ok "no login session, unit not listed: refused, the unit named in the line" || bad "no session: $r $(logl)"
conf 'CALLER_UNITS_OK="other.service needle-loader.service"'; sc "$UNITCG" no "$UFRAG" active
r=$(run); [ "$r" = "0|real-cli-ran" ] && [ "$(cat "$T/sc.args")" = "--user show -p ControlGroup -p Transient -p FragmentPath -p ActiveState -- needle-loader.service" ] \
  && ok "no login session, unit in CALLER_UNITS_OK, systemd runs it there from a unit file: runs (asked by unit name after --)" || bad "unit listed: $r args=$(cat "$T/sc.args" 2>/dev/null)"
cgrp "/system.slice/needle-loader.service"
r=$(run); [ "$r" = "77|" ] && ok "the listed unit name outside user@$U.service: refused" || bad "system unit: $r"
cgrp "/user.slice/user-$U.slice/user@$((U + 1)).service/app.slice/needle-loader.service"
r=$(run); [ "$r" = "77|" ] && ok "the listed unit name under another user's service manager: refused" || bad "other user unit: $r"
cgrp "$UNITCG"; conf 'CALLER_UNITS_OK=needle-loader'
r=$(run); [ "$r" = "77|" ] && ok "a listed word that is only part of the unit name: refused" || bad "unit prefix: $r"
# 14 a listed unit with a real session does not need the list, and a listed unit does not lift a remote session
conf 'CALLER_UNITS_OK=needle-loader.service'; sess 7; lc yes 10.9.9.9
r=$(run); [ "$r" = "77|" ] && ok "a remote session is not allowed by its unit being listed" || bad "unit lifts remote: $r"
# 15 unreadable or odd session ids: refused as no-session
conf; lc no; rm -f "$T/proc/sessionid"
r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=no-session "* ]] && ok "no sessionid file: refused (no-session), one line" || bad "no sid file: $r $(logl)"
sess "7x"; r=$(run); [ "$r" = "77|" ] && ok "a sessionid that is not a number: refused" || bad "odd sid: $r"
sess ""; r=$(run); [ "$r" = "77|" ] && ok "an empty sessionid: refused" || bad "empty sid: $r"
rm -f "$T/proc/cgroup"; sess 4294967295; r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"unit=- "* ]] && ok "no session and no cgroup file: refused, unit -" || bad "no cgroup: $r $(logl)"
# 16 SSH_CONNECTION can only refuse: a local session with an unlisted ssh source is refused; a listed source runs
sess 7; cgrp "$LOCALCG"; lc no
r=$(run SSH_CONNECTION="10.5.5.5 50000 10.0.0.2 22"); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=ssh-connection session=7 remote=- ssh=10.5.5.5 "* ]] && ok "SSH_CONNECTION from an unlisted source: refused even in a local session" || bad "ssh env: $r $(logl)"
conf 'REMOTE_CALLERS_OK=10.5.5.5'
r=$(run SSH_CONNECTION="10.5.5.5 50000 10.0.0.2 22"); [ "$r" = "0|real-cli-ran" ] && ok "SSH_CONNECTION from a listed source, local session: runs" || bad "ssh listed: $r"
lc yes 10.9.9.9
r=$(run SSH_CONNECTION="10.5.5.5 50000 10.0.0.2 22"); [ "$r" = "77|" ] && ok "a listed ssh source does not lift an unlisted remote session" || bad "ssh lifts remote: $r"
# 17 the log: a planted symlink is not followed; a file of someone else is skipped; 0600; the CLI still refused
conf; lc yes 10.9.9.9; rm -f "$T/run/vault-refused.log"; ln -s "$T/elsewhere" "$T/run/vault-refused.log"
out=$(env -i PATH=/usr/bin:/bin HOME="$T/home" XDG_RUNTIME_DIR="$T/run" BW_SESSION=x /bin/bash "$W" status </dev/null 2>/dev/null); rc=$?
[ $rc = 77 ] && [ -z "$out" ] && [ ! -e "$T/elsewhere" ] && ok "a symlink at the log path: not followed, still refused" || bad "log symlink: rc=$rc"
rm -f "$T/run/vault-refused.log"; r=$(run); [ "$(stat -c %a "$T/run/vault-refused.log")" = 600 ] && ok "the refusal log is 0600" || bad "log mode $(stat -c %a "$T/run/vault-refused.log")"
# 18 nothing the caller controls reaches the line raw: a RemoteHost with shell and newline bytes is cleaned
printf 'Remote=yes\nRemoteHost=10.9.9.9;rm$(x)`y`\n' > "$T/lc.out"
r=$(run); [ "$r" = "77|" ] && [ "$(lines)" = 1 ] && ! grep -q '[;$()`]' "$T/run/vault-refused.log" && ok "a RemoteHost with shell bytes: one line, the bytes replaced" || bad "clean: $(logl)"
# 19 the guard runs before the token is read: a refused call never asks the keyring
conf; lc yes 10.9.9.9; printf '#!/bin/sh\ntouch %s/asked\n' "$T" > "$T/pathbin/secret-tool"; chmod +x "$T/pathbin/secret-tool"
r=$(rm -f "$T/run/vault-refused.log"; env -i PATH="$T/pathbin:/usr/bin:/bin" HOME="$T/home" XDG_RUNTIME_DIR="$T/run" /bin/bash "$W" status </dev/null 2>/dev/null; echo "rc=$?")
[ "$r" = "rc=77" ] && [ ! -e "$T/asked" ] && ok "a refused call never reads the cached token" || bad "token read: $r asked=$([ -e "$T/asked" ] && echo yes)"
rm -f "$T/pathbin/secret-tool"
# 20 a listed unit counts only at its exact place, as the unit systemd runs there, not transient, from a unit file
conf 'CALLER_UNITS_OK=needle-loader.service'; sess 4294967295
u20() {   # label cgroup transient fragment active [proc-cgroup]
  cgrp "${6:-$2}"; sc "$2" "$3" "$4" "$5"; r=$(run)
  [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=no-session "* ]] && ok "listed unit, $1: refused" || bad "unit $1: $r $(logl)"; }
u20 "one level deeper than user@UID.service/<slice>/<unit>" "/user.slice/user-$U.slice/user@$U.service/app.slice/x.service/needle-loader.service" no "$UFRAG" active
u20 "directly under user@UID.service (no slice)" "/user.slice/user-$U.slice/user@$U.service/needle-loader.service" no "$UFRAG" active
u20 "under a scope, not a slice" "/user.slice/user-$U.slice/user@$U.service/app.scope/needle-loader.service" no "$UFRAG" active
u20 "transient (Transient=yes)" "$UNITCG" yes "$UFRAG" active
u20 "loaded from /run (a transient unit file)" "$UNITCG" no "/run/user/$U/systemd/transient/needle-loader.service" active
u20 "with no unit file" "$UNITCG" no "" active
u20 "with a relative unit file path" "$UNITCG" no "needle-loader.service" active
u20 "not active" "$UNITCG" no "$UFRAG" inactive
u20 "whose running cgroup is elsewhere (the name reused in another slice)" "/user.slice/user-$U.slice/user@$U.service/session.slice/needle-loader.service" no "$UFRAG" active "$UNITCG"
cgrp "$UNITCG"; sc none
r=$(run); [ "$r" = "77|" ] && ok "listed unit, systemctl fails (the caller's PATH systemctl would vouch for it): refused" || bad "unit sc fails: $r"
# 21 the session's class and state: Remote=no counts only for a live user session; a service manager's own session
#    (Class=manager, as newer systemd gives a unit of user@UID.service) goes to the unit list
sess 7; cgrp "$UNITCG"; sc "$UNITCG" no "$UFRAG" active; conf
lc no "" manager active
r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=service-session session=7 "* ]] && ok "Class=manager, Remote=no, unit not listed: refused (service-session)" || bad "manager unlisted: $r $(logl)"
conf 'CALLER_UNITS_OK=needle-loader.service'
r=$(run); [ "$r" = "0|real-cli-ran" ] && ok "Class=manager, unit listed and checked: runs" || bad "manager listed: $r $(logl)"
sc "$UNITCG" yes "$UFRAG" active
r=$(run); [ "$r" = "77|" ] && ok "Class=manager, listed unit but transient: refused" || bad "manager transient: $r"
sc "$UNITCG" no "$UFRAG" active; lc yes 10.9.9.9 manager active
r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=remote-session "* ]] && ok "Class=manager, Remote=yes, unit listed: refused (remote-session)" || bad "manager remote: $r $(logl)"
conf; lc no "" background active
r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=service-session "* ]] && ok "Class=background, Remote=no, unit not listed: refused (service-session)" || bad "background: $r $(logl)"
cgrp "$LOCALCG"
lc no "" user closing
r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=closing-session "* ]] && ok "Class=user, State=closing, Remote=no: refused (closing-session)" || bad "closing: $r $(logl)"
lc no "" user online
r=$(run); [ "$r" = "0|real-cli-ran" ] && ok "Class=user, State=online, Remote=no: runs" || bad "online: $r $(logl)"
lc no "" user-early active
r=$(run); [ "$r" = "0|real-cli-ran" ] && ok "Class=user-early, State=active, Remote=no: runs" || bad "user-early: $r $(logl)"
lc no "" greeter active
r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=unknown-session "* ]] && ok "Class=greeter, Remote=no: refused (unknown-session)" || bad "greeter: $r $(logl)"
printf 'Remote=no\nRemoteHost=\n' > "$T/lc.out"
r=$(run); [ "$r" = "77|" ] && [[ "$(logl)" == *"reason=unknown-session "* ]] && ok "Remote=no with no Class line: refused (unknown-session)" || bad "no class: $r $(logl)"
echo "$fails failure(s)"; [ "$fails" -eq 0 ]

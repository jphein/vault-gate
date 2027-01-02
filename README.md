# vault-gate

**[https://jphein.github.io/vault-gate/](https://jphein.github.io/vault-gate/)** · **[GitHub](https://github.com/jphein/vault-gate)**

Claude Code hook that auto-unlocks your Vaultwarden vault whenever a `bw` command is about to run. When the vault is locked, it pops a Ghostty window where you enter your master password; the `$BW_SESSION` token is captured and cached — by default in GNOME Keyring — so subsequent `bw` calls in the session just work.

## What's in here

- **`vault-gate.sh`** — PreToolUse hook entry. Checks if the vault is unlocked; if not, spawns `vault-unlock.sh` in a Ghostty window and polls for the session token. Returns exit 0 (allow) on success, exit 2 (block) on failure.
- **`vault-unlock.sh`** — Runs *inside* the Ghostty window. Handles the `bw unlock` prompt, retries on wrong password (up to 5 attempts), writes the session token via the configured storage backend on success.
- **`bw-wrapper.sh`** — Tiny shim installed as a sha256-checked copy at `~/.local/lib/vault-gate/bw` (outside synced trees), with `~/.local/bin/bw` pointing at it. Reads the cached session from the configured storage and exports `BW_SESSION` before exec'ing the real `~/.npm-global/bin/bw`. Without this, Claude Code's Bash tool never inherits `BW_SESSION`, so each new `bw` invocation appears locked even after a successful unlock.
- **`install.sh`** — Creates symlinks in `~/.claude/scripts/` and `~/.local/bin/`, copies the wrapper to `~/.local/lib/vault-gate/bw` (refused when the file differs from the checked-out commit, when a directory on the way is a link, group- or world-writable or someone else's, or when Syncthing shares it), ensures `~/.local/bin` precedes the real bw in `PATH` (via a marker-guarded snippet first and last in `.bashrc`/`.profile`, and `.bash_profile`/`.bash_login` when present), writes a default config to `~/.config/vault-gate/config`, and registers the hook in `~/.claude/settings.local.json` (idempotent). The hook is one exact command (`install.sh --print-hook`; `--print-hook shared` prints the form a synced `settings.json` uses): a matcher answer of PASS with exit 1 lets the command through; TRIP runs the gate; anything else (matcher missing or unreadable, no python3 or jq, a crash) runs the gate too, and a gate that is missing or fails blocks (exit 2). `install.sh --check` accepts only that exact command, in exactly the entry `{"type": "command", "command": …, "timeout": 300}` (seconds; no `async`, no prompt hook, no other timeout: an older entry with 130000, read as about 36 h, is drift), under the `Bash` matcher. The installed form also needs its two copies verified. The shared form needs both `~/.claude/scripts` links present and leading to verified copies; links that still name HEAD's files in the checkout are rollout-pending (exit 3). A `disableAllHooks` in `~/.claude/settings.json`, `settings.local.json` or `/etc/claude-code/managed-settings.json`, or an `allowManagedHooksOnly` in the managed file, is drift.
- **`uninstall.sh`** — Removes symlinks, the hook entry, the PATH snippet, keyring credentials, and runtime files.

## Token storage

Configured via `~/.config/vault-gate/config`:

```bash
# keyring — GNOME Keyring via secret-tool (recommended, default)
# file    — plaintext file in $XDG_RUNTIME_DIR (mode 700, RAM-backed)
STORAGE=keyring
```

| Backend | Where | On disk? | Cleared on logout? |
|---------|-------|----------|--------------------|
| `keyring` | GNOME Keyring (libsecret) | No | Yes (session-tied) |
| `file` | `$XDG_RUNTIME_DIR/bw-session-token` | No (tmpfs) | Yes |

Both backends avoid `/tmp`, which is world-readable by directory even when the file itself is mode 600. `keyring` is default; if `secret-tool` isn't installed, both scripts automatically fall back to `file` with a warning.

Install `secret-tool` on Ubuntu/Debian:

```bash
sudo apt install libsecret-tools
```

## Callers with no terminal (the wrapper's caller guard)

A call with no terminal on stdin or stderr is refused (exit 77) unless its login session is a local one. The wrapper
reads the audit session id from `/proc` and asks `loginctl` (by absolute path) for that session's `Class`, `State` and
`Remote`:

| Caller | Default |
|---|---|
| a terminal on stdin or stderr | runs |
| a live local user session (`Class=user`, `State` active or online, `Remote=no`), no terminal | runs |
| a user session that is closing | refused |
| a remote login session (`Remote=yes`), no terminal | refused, unless its `RemoteHost` is in `REMOTE_CALLERS_OK` |
| no login session, or a service manager's own session (`Class=manager` or `background`, as newer systemd gives a unit of `user@UID.service`), no terminal | refused, unless its unit is in `CALLER_UNITS_OK` and checks out (below) |
| a session `loginctl` does not know, or of any other class | refused |
| `SSH_CONNECTION` set, its source not in `REMOTE_CALLERS_OK` | refused (this variable can only add a refusal) |

```bash
# ~/.config/vault-gate/config — both lists empty by default (default-deny); words separated by spaces
REMOTE_CALLERS_OK="192.0.2.10 desk.example"
CALLER_UNITS_OK="nightly-report.service"
CALLER_GUARD=log    # rollout: write the line, let the call through; any other value (or none) enforces
```

A listed unit counts only when its `/proc` cgroup is exactly
`/user.slice/user-UID.slice/user@UID.service/<name>.slice/<unit>` (this user's service manager, one slice, the unit),
and `systemctl --user show` (by absolute path) says that unit runs in that same cgroup, is active, is not transient,
and was loaded from a unit file outside `/run`. A unit someone starts on the fly (a transient unit) never counts.

Each refusal writes one line to `$XDG_RUNTIME_DIR/vault-refused.log` (time, reason, session id, remote host, ssh
source, unit). The settings come from the config file only, never from the caller's environment.

**Limits.** This is a tripwire for scripted use, not a boundary: a caller that can run commands as this user can run the
vault CLI directly or read the cached token, so it only stops a script that goes through the wrapper. A terminal is
not proof that a person is there: a script can give itself one (a pseudo-terminal), and then the guard lets it
through. The unit check reads where the caller runs, and this user's own processes can change that. Keep the two
lists short. The wider fence for a remote caller is how its ssh key is allowed in on the vault
host. Tests: `tests/caller-guard.sh` (fixture `/proc`, `loginctl` and `systemctl`); mutants:
`tests/perturb-caller-guard.sh`.

## Headless hosts (familiar) and the strict matcher (2026-11-06)

- **Where the window appears.** A host that shows a desktop is one with a seat0 graphical session of this user (`loginctl`), not one with a `gnome-shell` process: familiar runs a *headless* gnome-shell for its lane browsers, and the old test sent the window there, where nobody looks, while every lane waited out the 120 s hook timeout. On a headless host the unlock runs in a tmux session `vault-unlock` (the same `vault-unlock.sh`: retries, keyring, status file), and a Ghostty window attaching to it over ssh is opened on JP's active desktop: the unlocked one with the most recent input among `REMOTE_DESKTOPS` (config, default `katana wakizashi`; `REMOTE_DESKTOP=<host>` pins one), via `ssh <desktop> systemd-run --user --collect /usr/bin/ghostty -e ssh -t <host> tmux attach -t vault-unlock`. Without tmux the window runs `vault-unlock-inline.sh` instead.
- **One window per 10 min.** `$XDG_RUNTIME_DIR/vault-gate.remote-open` (and `.card`, the JP-queue ask id filed with `ask add --key vault:unlock`, closed by `--close file:<token>` when the token appears) make every further caller fail at once with `BLOCKED: unlock pending, card <id>` instead of waiting. `LOCK_TTL` (seconds) is configurable.
- **The matcher.** `vault-gate-match.py` gates a command only when `bw` sits at a command position (first word after assignments and wrappers such as sudo/exec/env/timeout; after `; && || | (` or a newline; inside `$( )` or backticks; the `-c` of a shell). Quoted text, heredoc bodies and comments never trip it; a remote `ssh host 'bw …'` does not either; an untokenisable command falls back to the old loose match (fails toward gating). Fixtures: `tests/match-fixtures.txt`.
- **Tests:** `tests/run.sh` (fixtures + the headless path with stubbed loginctl/bw/ssh/tmux/ask, including the lock refusal and a stale lock). `vault-gate.sh --dry-run` prints which window it would open instead of opening one and leaves the cached token alone; it still writes its log and lock state. Only that argument turns it on (the environment and the config file do not); any other argument is refused.
- **Install on JP's fleet:** the hook line lives in the synced global `~/.claude/settings.json` (claude-config): put the entry `./install.sh --print-hook shared` prints there, through that repo (type `command`, timeout 300, matcher `Bash`; seconds, derived in install.sh next to HOOK_TIMEOUT), and run `VAULT_GATE_NO_HOOK=1 ./install.sh` on each host. Without `VAULT_GATE_NO_HOOK`, install refuses a `settings.json` in a synced folder rather than write it. Either way install takes any older vault-gate hook out of `~/.claude/settings.local.json`.

## Why a wrapper is needed

Claude Code's PreToolUse hooks can only allow or block a tool call (exit 0 / exit 2); they cannot mutate the environment of the subsequent process. So when `vault-gate.sh` writes the unlocked `BW_SESSION` into GNOME Keyring (or `$XDG_RUNTIME_DIR`), the next `bw` invocation still has no `BW_SESSION` in its env — it queries the daemon, gets back `locked`, and the cache is effectively useless. The shim at `~/.local/bin/bw` reads the cached token and exports `BW_SESSION` itself before exec'ing the real `bw`, closing the loop. A bash function in `.bashrc` would be cleaner but won't work — Claude Code's Bash tool runs `bash -c '…'` (non-interactive, non-login), which doesn't source `.bashrc` at all.

## How it integrates with Claude Code hooks

Claude Code passes hook input as **JSON on stdin**. `install.sh` registers one PreToolUse entry under the `Bash` matcher in **`~/.claude/settings.json`**, the user settings every session reads. (`~/.claude/settings.local.json` is not user-wide: Claude Code 2.1.357 reads `.claude/settings.local.json` only from the folder it was started in, so a hook there covers only sessions started in `$HOME`. Install moves an older hook out of it, and `--check` never counts it alone.) `./install.sh --print-hook` prints the exact command (`--print-hook shared` for the synced form that runs `~/.claude/scripts/`). It:

- reads its input with `/usr/bin/cat` and `/usr/bin/jq` and asks `vault-gate-match.py` under `/usr/bin/env -i /usr/bin/timeout -k 2 10 /usr/bin/python3 -I`, so a `cat`, `jq`, `python3`, `timeout` or `env` earlier on `PATH` is never asked and the matcher gets no environment. Every other command word in it is a shell keyword or a builtin of both `sh` and `bash` (`echo`, `printf`, `[`, `return`, `exit`); a test checks that no other bare word stands at a command position;
- starts the gate as `/usr/bin/env -u BASH_ENV -u ENV -u SHELLOPTS -u BASHOPTS /bin/bash -p vault-gate.sh`, so a `BASH_ENV` (or `ENV`, `SHELLOPTS`, `BASHOPTS`, an exported function) cannot run before the gate's first line;
- fails closed: a matcher that fails or cannot read the input runs the gate, and a gate that is missing or fails blocks (exit 2).

Each of the five scripts (`bw-wrapper.sh`, `vault-gate.sh`, `vault-unlock.sh`, `vault-unlock-inline.sh`, `vault-login.sh`) starts as `#!/bin/bash -p` with the same `clean_start` block, which re-executes it without those variables, so every bash they start is clean too; `vault-gate.sh` opens its unlock shells with `/bin/bash -p`. Not covered: the shell Claude Code itself runs the hook command in, and the environment it hands that shell. `--check` reports `BASH_ENV`, `ENV`, `SHELLOPTS`, `BASHOPTS` or an exported function in its own environment as drift, as a sign of what that shell may see.

## Install

```bash
git clone https://github.com/jphein/vault-gate.git ~/Projects/vault-gate
cd ~/Projects/vault-gate
./install.sh
# restart Claude Code
```

`install.sh` is idempotent — safe to re-run after updates.

## Gotchas

- **Display env.** Shells spawned by Claude Code's Bash tool (and hooks under it) don't inherit `DISPLAY`/`WAYLAND_DISPLAY`. `vault-gate.sh` imports these from the running Ghostty process before spawning the unlock window. Without this import Ghostty exits silently, the unlock window never appears, and the hook times out after 120s.
- **PTY for `bw unlock`.** `bw unlock` uses the TTY directly for the password prompt. `vault-unlock.sh` keeps bw's native output visible using `tee` rather than redirecting stdout — the classic `bw unlock --raw > file` pattern silently swallows the prompt.
- **Absolute paths.** Both scripts use `$HOME/.npm-global/bin/bw` explicitly, because Ghostty-spawned bash shells may not inherit the full PATH.
- **Hot reload.** `settings.json` changes take effect on the next Claude Code session. Running sessions keep the hook config from session start. Worse, modifying the file mid-session can detach the entire PreToolUse-Bash chain in that session, so even pre-existing hooks stop firing until you restart. `install.sh` detects `$CLAUDE_CODE_ENTRYPOINT` and prints a loud warning + interactive y/N prompt when run from inside Claude Code; set `VAULT_GATE_FROM_CLAUDE=1` to skip the prompt for automation.
- **PATH order.** The wrapper at `~/.local/bin/bw` only works if `~/.local/bin` comes before `~/.npm-global/bin` in `$PATH`. `install.sh` writes one marker-guarded block as the **first** lines of `.bashrc` and `.profile` (both created when missing), and of `.bash_profile`/`.bash_login` when they exist. The block reads the rest of its own file as a nested `.` (a per-file guard variable stops it reading itself twice, and is cleared after). Then, in bash, it takes bash's own state back, whatever the file did and however it was spelled. It enters posix mode by an assignment, `POSIXLY_CORRECT=y`: no function can stand in for an assignment, and in posix mode `trap`, `set`, `unset`, `export`, `return` and `exit` are found before any function. It clears the `RETURN`, `DEBUG` and `ERR` traps and functrace, unsets functions named like the builtins it uses, and turns `extdebug` off. The block keeps no state in variables of its own (a file could make one read-only first, and a failed assignment abandons the rest of the block): `POSIXLY_CORRECT`'s own value carries what it was. Every assignment after the nested read is tried in a subshell first. In posix mode it first removes functions named `echo` and `exit` (a read-only one ends the shell, exit 97), then the other builtin-named ones (`declare` among them), and checks with `declare -p` that `PATH`, `POSIXLY_CORRECT` and its guard carry no attribute but export: a nameref, integer, case or array attribute would make an assignment store something else, or elsewhere, and ends the shell (exit 97). The home folder is written into the block when it is installed, so a `HOME` changed by the file cannot move the repair. `PATH` is checked once more after posix mode is put back. Bash that cannot be taken back (a read-only `POSIXLY_CORRECT`, the block's guard variable, `PATH`, or a read-only function named like one of those builtins) ends the shell with exit 97 and a message: fail closed. Then it puts `~/.local/bin` first, exports `PATH`, removes a `bw` alias or function, runs `hash -r`, checks (still in posix mode) that `PATH`, the traps, functrace and `extdebug` are as it left them, puts `POSIXLY_CORRECT` and posix mode back as they were, and ends the file. dash reads `.profile` too; the bash part is skipped there. A `return` anywhere in the file's own lines, under any condition (`[ ]`, `test`, `[[ ]]`, `case`, a test on `SSH_AUTH_SOCK` or any other variable, an `eval` that builds it), only ends the nested read, so the block's last lines still run. An older first-and-last pair is rewritten as the one block, and a later PATH line runs inside it.
  - **Code that changes bash itself is refused as well, where it can be read.** That means a `RETURN`/`DEBUG`/`ERR` trap, `shopt -s extdebug`, `set -T`, `enable`, a function named like a builtin the block uses (`return`, `unalias`, `unset`, `hash`, `export`, `command`, `exit`, `builtin`, …), a read-only `PATH`, a read-only variable the block assigns (its guard, `POSIXLY_CORRECT`), or a nameref, integer, case or array attribute on `PATH`, `HOME`, `POSIXLY_CORRECT` or the guard (a nameref also when it points at one of them). Install reads the rc files, and every file of yours they `.`/`source` by a fixed path (up to four deep). It refuses on any of these and writes nothing, and `--check` prints `UNSUPPORTED`. Every line counts, conditions or not, and the keywords are also matched with quote characters and backslashes taken out (`tr''ap`, `ext\debug`). That reading is a first filter; the block's run-time take-back does not depend on spelling.
  - **Code the reading cannot see into is refused too, unless you say why it is trusted.** That is `eval`, a `.` of a path built at run time (`. "$NVM_DIR/nvm.sh"`) or of a device or `/proc` file (`. /dev/stdin`), a command word built from an expansion, a file of another user's, or nesting past four files. Set `VAULT_GATE_RC_UNSCANNED_OK=<reason>`; install and `--check` then print each such line as a `NOTE`. A root-owned file nobody else can write (`/etc/…`) is the system's and is not read.
  - **The verdict is also measured.** Real bash shells (`-ic`, `-lc`, `-lic`, and `-c` with `BASH_ENV` when it is set) start from the files in a bare environment and in the caller's own, each with stdin from `/dev/null` and again under a real pty as their controlling terminal (so `[ -t 0 ]` is true, as in a terminal window). Each time a decoy `bw` comes first on `PATH`. Each must resolve `command -v bw` to `~/.local/bin/bw`, with no `RETURN`/`DEBUG`/`ERR` trap, `extdebug` or `functrace` left set, and the builtins the block uses still builtins. Nothing they find is run. Install measures a throwaway copy of `HOME` holding the rc files as it would write them, before it writes anything, and measures the real files again at the end. `--check` measures the real files.
  - `--check` also reports a `SHELL` other than bash, and a `CLAUDE_CONFIG_DIR` other than `~/.claude`; install refuses on either. Open a new terminal (or `source ~/.bashrc`) after install. Verify with `which bw`: it should print `~/.local/bin/bw`, not `~/.npm-global/bin/bw`.

## What `--check` reads, and what it does not

`--check` exits 0 only when every line is `ok`, 3 when the only open item is a shared link still pending on the checkout's HEAD files, and 1 otherwise. **Install runs the same settings verdict before it writes anything**, counting the registration it is about to make. A `disableAllHooks`, a vault-gate entry that is not install's, an unreadable settings file, a `BASH_ENV`/`ENV`/`SHELLOPTS`/`BASHOPTS`/exported function in its environment, a `SHELL` other than bash, or a `CLAUDE_CONFIG_DIR` other than `~/.claude` (Claude Code would read another settings file than the one install registers in) is refused, with nothing installed. With `VAULT_GATE_NO_HOOK` and no hook yet, install says so in a `NOTE`, and `--check` reports it as drift until the shared settings carry the hook.

It reads these settings files:

- **User:** `~/.claude/settings.json`. The hook here protects every session.
- **Managed:** `/etc/claude-code/managed-settings.json` and `managed-settings.d/*.json`. Claude Code runs a managed hook even under a `disableAllHooks` set anywhere else. A managed `disableAllHooks` stops every hook, and is drift. A managed `allowManagedHooksOnly` with no good managed hook is drift.
- **Project:** `.claude/settings.json` and `.claude/settings.local.json` of the current folder and of every folder above it, to `/`. This includes `~/.claude/settings.local.json`, which sessions started in `$HOME` read. A hook here adds to the user or managed one and never satisfies `--check` alone. A `disableAllHooks` here is drift, unless a good hook in managed settings pins the gate.
- **Extra:** `VAULT_GATE_EXTRA_SETTINGS`, read like a project file.

Every `--check` run prints what it cannot see as `NOT COVERED` lines:

- the settings of folders other than the one `--check` runs in and those above it. Run `--check` from the folder you start Claude Code in. With the hook in managed settings, a project's `disableAllHooks` cannot turn it off.
- how Claude Code itself is started: `--settings`, `--safe-mode`, `--bare`, `CLAUDE_CONFIG_DIR`, the environment and the shell it runs hooks in, and a workspace not yet trusted.
- rc code inside `eval`, or in a file read through a path built at run time, accepted with `VAULT_GATE_RC_UNSCANNED_OK`. The measured shells look for what such code leaves behind, but code that only acts under conditions the measurement does not meet is not seen.
- code an rc file leaves to run later, after the block: `PROMPT_COMMAND`, a function or alias (named like an ordinary command) that changes `PATH` when it is called, a trap on another signal, a completion function. It can put another directory first after start-up; there the hook's matcher, not the `PATH` order, decides.
- a `DEBUG` trap with `extdebug`, set by rc code the read cannot see, can skip any command after it, the block's own included: no code in the same shell can stop that. The measured shells refuse one they meet (their probe is skipped or sees the trap), but not one set only under conditions they do not meet. The same holds for a read-only or nameref `POSIXLY_CORRECT` together with a function named `exit`: the block then cannot reach posix mode, and its `exit 97` can be stood in for. Outside posix mode no other way out is left: bash (5.3, measured) lets a function be named `return`, `exit` or even `/bin/kill`, and an expansion error, a division by zero or a failed read-only assignment in an rc file does not end an interactive shell.

## Troubleshooting

- **Hook doesn't fire:** tail `$XDG_RUNTIME_DIR/vault-gate.log` and run a `bw` command in Claude Code. If the log is empty, the hook isn't being invoked — run `./install.sh --check` from the folder Claude Code was started in (it reads that folder's settings and those above it) and restart Claude Code.
- **Ghostty window never opens:** hit the display-env issue. Confirm your desktop has a `ghostty` process running (`pgrep -x ghostty`) so the env import works.
- **Wrong password 5 times:** the script writes `failed` to the status file and gives up. Run another `bw` command to restart the flow, or unlock manually: `eval "$(bw unlock --raw)"`.
- **Keyring fallback message:** if you see `VAULT: secret-tool not found, falling back to file storage`, install `libsecret-tools` (see above) and it will start using keyring automatically.

## License

AGPL-3.0-or-later © 2026 Jeffrey Pine Hein. See [LICENSE](LICENSE).

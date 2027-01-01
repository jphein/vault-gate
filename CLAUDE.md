# CLAUDE.md — vault-gate

Project-specific instructions for Claude Code working in this repo.

## What this is

A Claude Code hook that auto-unlocks your Vaultwarden vault when a `bw` command is about to run. Popups a Ghostty window for the password, caches the session token.

## Key constraints

- **Claude Code hook format is stdin-JSON (not env vars).** Migrating from old `$CLAUDE_TOOL_INPUT` to `jq -r '.tool_input.command'` is a known pain point. Don't revert to env vars.
- **Display env is not inherited.** When spawning Ghostty from a hook, import `DISPLAY`/`WAYLAND_DISPLAY`/`XDG_RUNTIME_DIR`/`DBUS_SESSION_BUS_ADDRESS` from the running Ghostty PID. Without this, the unlock window silently fails.
- **Absolute paths everywhere.** Hook shells may not inherit `~/.npm-global/bin`. Use `$HOME/.npm-global/bin/bw` and `/usr/bin/ghostty` (native apt ghostty since 2026-08-26; the snap and the wsh/WaveTerm launcher branch are gone).
- **Don't redirect `bw unlock --raw > file`.** Swallows the password prompt. Use `bw unlock` with `tee` to capture output while keeping the PTY. Mechanism (Flow 8e17a741, 2026-12-19): `bw-wrapper.sh` refuses (exit 2, the rule and the tee form) an `unlock` whose fd 1 is a regular file, at run time; `vault-gate-match.py --refuse` is the parse-time answer (fixtures `refuse|`/`allow|` in `tests/match-fixtures.txt`, wrapper cases in `tests/run.sh`). Gaps: a call by the CLI's absolute path (`~/.npm-global/bin/bw unlock > f`) bypasses the wrapper, and `--refuse` is not wired into the PreToolUse hook line yet (a claude-config change, pending). Scope: this is a regular-file guard against the redirect that swallows the prompt, not a guard against every way to keep the key: a pipe to a process that saves it (`| tee f`, a FIFO reader) runs by design. The matcher applies a command's redirects in order and follows descriptor copies (`3>f 1>&3`, `2>f 1>&2`; an fd it never saw opened counts as a file), a group's own redirect (`( … ) >f`, `{ …; } >f`), and `exec >f` / `exec 5>f` for the rest of the command text; a `$( )` reaches a file only through the stage that holds it; a parse failure refuses whenever the word unlock and a `>` both appear (xreview r1 on PR 33). A subcommand the text does not hold counts as unlock, fail closed (guard read r1 on PR 33): a variable, a `$( )`, a glob or brace word, find's `{}`, or xargs supplying it from stdin (no subcommand, or `-I X`); a `find -exec` command writes to find's own stdout, so `find … -exec bw unlock \; > f` refuses; the parse-failure fallback also refuses a `>` with the CLI whose subcommand place holds an expansion, or with the CLI after xargs or `-exec` in the same stage (not merely the CLI and a `$` anywhere: that refused the PR-body samples). A work-budget blowup or a RecursionError refuses, as it trips in trip mode (guard read r2 on PR 33: an alias chain made the loose match judge a spelled subcommand); an inner string (`bash -c`, `eval`, an alias text) that does not parse refuses when its stage's stdout is a file and it holds unlock or a supplied subcommand; GNU `parallel` and `sem` count like xargs (the first CLI word after them runs, its subcommand may come from stdin, `:::` or `{}`, and a one-word command is a shell string). Not covered: `node …/bw.js` and `npx @bitwarden/cli` (the CLI is matched by its basename, in trip mode too).
- **Idempotency matters.** `install.sh` and `uninstall.sh` must be safe to re-run.
- **Hooks can't mutate the next process's env.** PreToolUse hooks gate (exit 0 / 2) but cannot inject `BW_SESSION` into the subsequent `bw` call. That's why `bw-wrapper.sh` exists: a `~/.local/bin/bw` PATH shim that reads the cached token and exports `BW_SESSION` before exec'ing the real bw. Don't try to "fix" this by writing exports into `.bashrc` — Claude Code's Bash tool runs non-interactive non-login shells and won't source it.
- **Don't clobber a non-symlink `~/.local/bin/bw`.** If a user has their own `bw` shim there, leave it; print a warning. The check is `[ -L "$target" ] && [ "$(readlink "$target")" = "$installed" ]`.
- **The wrapper is installed as a copy** (`~/.local/lib/vault-gate/bw`, row 9f3cb285), verified against the installing commit, never linked into the checkout: the checkout is in a synced tree. A change to `bw-wrapper.sh` takes effect only after `install.sh`. Test: `tests/install.sh`.

## Testing

Manual test flow:
```bash
./install.sh
# restart Claude Code
# in a new session, from Claude Code's Bash tool:
bw status  # locked response
bw get password 'some-item'  # Ghostty opens, unlock, token cached
tail "$XDG_RUNTIME_DIR/vault-gate.log"  # verify hook fired
```

Automated: `tests/run.sh` (stubs only, no vault, no desktop). Unlock with stdout to a file (Flow 8e17a741): the
`refuse|`/`allow|` fixtures in `tests/match-fixtures.txt` (every `trip|`/`pass|` line and sample must also ALLOW), the
wrapper cases in `tests/run.sh` (a stub CLI: `>`, `>>`, `&>` refused; `| tee`, `2>`, `> /dev/null` and other
subcommands run), and `tests/perturb-unlock-redirect.sh`, which mutates the check on a copy, one mutant at a time.
**Gap:** a call by the CLI's absolute path (`~/.npm-global/bin/bw unlock --raw > f`) never passes through
`bw-wrapper.sh`. The matcher's `--refuse` detects it, but nothing refuses it until the hook line calls `--refuse`
(a claude-config change).

## Known shapes (bw from a timer or a ProxyCommand)

- **2026-11-14 07:42, stale session + closed stdin → bw exits 0 with nothing.** After familiar's 04:57 reboot a timer
  (status-coverage → realm-cloud `aws-env.sh` → `bw get item`) ran with a stale session token and `stdin=/dev/null`.
  bw prompted for the master password, node's readline threw `ERR_USE_AFTER_CLOSE` after the prompt, and bw **exited 0**
  with empty stdout and exactly 733 chars of stderr (reproduced on familiar with `BW_SESSION=invalid … </dev/null`).
  A caller that judges by exit code reads an empty success; the next layer says "no usable login", and the vault-locked
  signal never appears. **Rule:** every non-interactive bw call carries `--nointeraction` (measured: the same state then
  exits 1 "Vault is locked.") and treats rc 0 with empty stdout on `get`/`list` as a failure, never a value. Reference
  implementation: realm-cloud `bootstrap/bw_retry.py` (#229). Not yet proven on a real locked vault: the next reboot is
  the proof (ubox0 HANDOFF 2026-11-14).

## One vault CLI process at a time (`cli-lock.sh`, CHECK vault-cli-state; row 89ba0555)

- **The race (read from CLI 2026.6.0's source map):** `lowdb-storage.service.ts` takes its file lock at :70 only around
  `new FileSync(path)`. It parses data.json at :76 (`lowdb(adapter)`) **outside** that lock. On a `SyntaxError` (:78–93)
  it writes `{}`, and the migrations leave `{"stateVersion":N}`: the CLI is logged out with no logout anywhere.
  lowdb 1.0.0's `FileSync` writes with a non-atomic `writeFileSync`, so a CLI starting while another one writes can read
  half a file. It happened on familiar 2026-11-07 13:14:59 and 2026-11-17 20:31:13 (load 32, six timers at once).
  Upstream: bitwarden/clients#2735 (open since 2021: "not logged in" and a corrupt cache during scripted bulk use).
  **Not verified:** the source was read for 2026.6.0 only (familiar). katana's 2026.10.0 and wakizashi's native
  2026.9.1 were not re-read; the lock and the stub guard do not depend on the CLI's internals, but the race's exact
  file:line may have moved.
- **`cli-lock.sh install`** wraps `~/.npm-global/bin/bw`, the one path every caller runs:
  1. a host-wide `flock` (`$XDG_RUNTIME_DIR/vault-cli.lock`, wait 120 s, then exit 75). Interactive `unlock` and
     `login` skip it: a person at a password prompt would stall every other caller. **Known limit:** they still read
     data.json when they start and write it when they finish, so a locked call at either moment can race them.
  2. a **stub guard** (Sen 2026-11-17): on a stateVersion-only data.json, every command except `login`, `config`,
     `status`, `--version` and `help` exits 76, and the lead is mailed once per wipe. A stub is never used silently.

  A second install never writes through an old backup (it may be a symlink to the CLI's own code). A symlink target
  must be a `.js` file; paths are POSIX single-quoted. An `npm` update replaces the entry, and the CHECK says so.
- **CHECK vault-cli-state** (`check-cli-state.sh`, `systemd/vault-cli-state.timer`, every 15 min) reads data.json
  under the same lock:
  - **fail** when it holds only `stateVersion` (wiped), has no active account, or is unreadable; re-login with
    `vault-login.sh`;
  - **warn** when the entry is not locked, or the lock was busy past 30 s.

  It reads key names and the presence of the active account id, never a value. A host without the CLI writes no line.
- Deploy order on a vault host: `cli-lock.sh install`, then `install.sh` (it installs the checked copies and the units; nothing runs from the checkout), then `systemctl --user enable --now vault-cli-state.timer`. Never during a re-login.

## Don't

- Don't reach into `~/.claude/settings.local.json` outside of `install.sh` / `uninstall.sh`. Manual JSON fiddling is how hooks drift.
- Don't write the master password to stdin or any file.
- Don't delete the session token (GNOME Keyring entry or `$XDG_RUNTIME_DIR/bw-session-token`) unless you also re-unlock; the hook's caching logic assumes the stored token is authoritative while present.
- **Storage config** lives at `~/.config/vault-gate/config`. `STORAGE=keyring` (default) uses GNOME Keyring via `secret-tool`; `STORAGE=file` uses `$XDG_RUNTIME_DIR` (mode 700 tmpfs).
- **Headless means "no seat0 graphical session" (loginctl), never "no gnome-shell"**: familiar's lane compositor is a headless gnome-shell. Test the headless path with `tests/run.sh` (stubs) and `vault-gate.sh --dry-run` (an argument only, never the environment or the config: the hook passes none; it still writes the log and lock state); never open a real window from a test.
- **The hook matcher is `vault-gate-match.py`**, not a grep; add a fixture for every new tripping/non-tripping shape before changing it.


## Borg census (`borg-census.sh`)

What the backup host's Borg archives hold, without opening one: `sudo ./borg-census.sh names` (archive, time, original
and deduplicated bytes) or `sudo ./borg-census.sh count` (per archive, the count and total bytes of copies of the palace
database: dumps under the backups dir, and the Postgres data dir it lived in on this host until 2026-05). The pattern is
a constant in the script; any other argument (a path, a pattern, an
archive name, a flag, `extract`) is refused with exit 22 before borg runs. Listings are read as JSON lines, and only two
numbers per archive are printed, only after every borg call and parser exited 0 (a failure, a warning or a partial
listing prints nothing on stdout); borg's own stderr is dropped. The repository and passphrase come from the backup
script's two `export` lines (`BORG_ENV_SCRIPT`, default `/usr/local/bin/borg-backup.sh`), read as text, never executed,
in a strict form (bare, 'single' or "double" quoted, with no dollar sign, backquote or backslash, and a bare value with
no tilde, brace or glob character), and only from the script's leading block: comments, blank lines, `set` with -e, -u
or -o pipefail, and assignments whose whole value is one literal in that form. The block ends at its first other line,
and any later non-comment line containing the literal text `BORG_` exits 3 (a textual grammar, not bash's). Stated
bound: the backup script is root-owned config under the operator's control, and census does not model what bash does
with it, so a script whose shell would set other values makes census use a stale or wrong one: borg fails, or lists
another repository it can open and census exits 0 with plausible names and counts (zero included), so a clean run
does not prove which repository was read. Census never prints the two values or an entry path on purpose, but it
prints repository-supplied archive names and times. They go into
each borg call's own environment only: not into argv, output, a trace, the parsers' environment or ionice and nice
(the script lowers its own priority, `ionice -c3` and `renice 15`, which borg inherits; allexport is turned off first).
Root, or the same user, can still read them from the running borg's /proc environ. Tests: the census test in `tests/` (a stub borg, a recording python3, a fake passphrase built
at run time).

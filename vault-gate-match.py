#!/usr/bin/env python3
"""vault-gate-match.py: does this Bash command RUN the Bitwarden CLI? Exit 0 = yes (gate it), 1 = no.
The verdict is also printed as the last stdout line: TRIP (exit 0) or PASS (exit 1); a caller should require both. The exit
code is always the decision. A run that decides, writes the whole word and exits normally prints exactly one; a stdout
that takes only part of it, or none, leaves part of the word or nothing, with the same exit code; so a caller that wants
the word requires it whole and treats anything else as no verdict.

The hook used to grep for "bw " anywhere in the command text, so a heredoc, a grep pattern or a commit message
that mentioned the CLI opened the unlock window too (2026-11-06: four lanes, 120 s each). Now `bw` must sit at a
COMMAND position: the first word of a simple command after assignments, redirections, reserved words (if, while,
!, {) and wrappers (sudo -u x / --user x, env, exec, timeout -k 1 10, nice, xargs, ...); after ; && || | ( & or a
newline; inside an unquoted or double-quoted $( ) or backtick substitution (also in the body of an unquoted
heredoc, which expands); or in the -c string of a shell (bash -lc '...', bash --norc -c '...', bash -o x -c '...');
as the command of find -exec; in a function body (f() { bw …; }, function f { bw …; }); or behind an alias defined
in the same text (alias b=bw; b status; an alias only adds a trip, its texts are never forgotten, and a second pass
sees uses a loop runs after the definition). Single-quoted text (across lines
too), comments and heredoc bodies never count; a `<<EOF` inside quotes is text, not a heredoc; `for bw in …` names
a variable; `command -v bw` only looks bw up. A remote `ssh host 'bw …'` is not local and does not count. Any
parser failure (an unbalanced quote, a bug) falls back to the old loose match, so it fails toward gating.

    printf '%s' "$CMD" | python3 -I vault-gate-match.py        # stdin
    python3 -I vault-gate-match.py --test tests/match-fixtures.txt   # fixtures: lines "trip|cmd" / "pass|cmd"
"""
import os, re, shlex, sys

# wrappers: short options that take an operand, and long options that take an operand (without "=")
WRAPPERS = {
    "sudo": ("ugCDhprtTUR", {"--user", "--group", "--host", "--prompt", "--role", "--type", "--close-from", "--chdir", "--other-user",
                             "--chroot", "--command-timeout"}),
    "doas": ("u", set()), "exec": ("a", set()), "env": ("uCSa", {"--unset", "--chdir", "--argv0"}),   # its -S: env_string()
    "nohup": ("", set()), "nice": ("n", {"--adjustment"}), "ionice": ("cnp", {"--class", "--classdata", "--pid"}),
    "timeout": ("ks", {"--kill-after", "--signal"}), "stdbuf": ("ioe", {"--input", "--output", "--error"}),
    "xargs": ("InPdLsaE", {"--max-args", "--max-procs", "--delimiter", "--max-chars", "--arg-file"}),   # the others take =value only
    "builtin": ("", set()), "time": ("fo", {"--format", "--output"}), "caffeinate": ("tw", set()), "command": ("", set()),
}
SHELLS = {"sh", "bash", "dash", "zsh", "ksh"}
PARALLELS = ("parallel", "sem")   # GNU parallel: the subcommand may come from stdin or ::: (guard read r2 on PR 33)
RESERVED = {"if", "then", "else", "elif", "fi", "while", "until", "do", "done", "{", "}", "!", "esac", "coproc"}
NEVER_A_COMMAND = {"for", "select", "case", "function", "in"}   # the words after these name variables/patterns
LOOSE = re.compile(r"(?<![/\w.-])bw(?=[\s;)|&]|$)|[\"']bw(?=[\s;)|&]|$)")   # the fail-closed fallback: bw as a word anywhere
HEREDOC = re.compile(r"<<-?\s*(?:'([^']+)'|\"([^\"]+)\"|(\w+))")
REDIR = re.compile(r"^[0-9]*(>>|>|<|<>|&>|>&|<&)[0-9]*$")
REDIR_WORD = re.compile(r"^[0-9]*(>>|>|<|&>|>&)\S+$")
ASSIGN = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=.*")
PH = re.compile(r"\x00(\d+)\x00")            # a single-quoted literal, kept out of the lexer's way (NUL never occurs in a command)
SEPMAP = {";": "\x01", "&": "\x02", "|": "\x03", "(": "\x04", ")": "\x05"}   # separators inside double quotes are text
UNSEP = {v: k for k, v in SEPMAP.items()}


def scan(line: str, state: str, lits: list):
    """Scan one raw line from quote state state ('n' plain, 's' in single quotes, 'd' in double quotes).
    Returns (code, code_nq, state, subs): code keeps double-quoted text (a quoted path can be the command) with
    its separators hidden and single-quoted literals as placeholders; code_nq blanks double-quoted text (for the
    heredoc scan); subs are the $( ) and backtick bodies, which execute and are judged on their own."""
    out, nq, subs, heredocs, i, n = [], [], [], [], 0, len(line)

    open_depth = [0]   # >0 after the loop: a $( that did not close on this line (its body goes on next line)
    open_quote = [""]  # the quote state inside that open $( at the end of the line

    def take_subst(i):
        if line.startswith("$(", i):
            j, depth, q = paren_walk(line, i + 2, 1)
            if depth == 0:
                subs.append(line[i + 2:j - 1])
            else:
                subs.append(line[i + 2:]); open_depth[0] = depth; open_quote[0] = q
            return j
        j = line.find("`", i + 1)
        subs.append(line[i + 1:j] if j >= 0 else line[i + 1:])
        return (j + 1) if j >= 0 else n

    while i < n:
        c = line[i]
        if state == "s":
            if c == "'":
                state = "n"; i += 1
            else:
                lits[-1] += c; i += 1
            continue
        if state == "n":
            if c == "\\" and i + 1 < n:
                out.append(line[i:i + 2]); nq.append(line[i:i + 2]); i += 2; continue
            if line.startswith("<<<", i):                      # a here-string, not a heredoc
                out.append("<<<"); nq.append("<<<"); i += 3; continue
            if line.startswith("<<", i):                       # a heredoc delimiter, read here so quoted "<<EOF" text never counts
                m = re.match(r"<<(-?)\s*(?:'([^']+)'|\"([^\"]+)\"|(\w+))", line[i:])
                if m:
                    dash, a, b, c2 = m.groups(); heredocs.append((a or b or c2, not (a or b), bool(dash)))
                    out.append(" "); nq.append(" "); i += m.end(); continue
            if c == "'" or line.startswith("$'", i):
                lits.append(""); ph = f"'\x00{len(lits) - 1}\x00'"; out.append(ph); nq.append(ph); state = "s"; i += 2 if c == "$" else 1; continue
            if c == "#" and (i == 0 or line[i - 1] in " \t;&|("):
                break
            if c == '"':
                out.append(c); nq.append(c); state = "d"; i += 1; continue
            if line.startswith("$(", i) or c == "`":
                i = take_subst(i); out.append("_SUB_"); nq.append("_SUB_"); continue
            out.append(c); nq.append(c); i += 1; continue
        # state d
        if c == "\\" and i + 1 < n:
            out.append(line[i:i + 2]); i += 2; continue
        if c == '"':
            out.append(c); nq.append(c); state = "n"; i += 1; continue
        if line.startswith("$(", i) or c == "`":
            i = take_subst(i); out.append("_SUB_"); continue
        out.append(SEPMAP.get(c, c)); i += 1
    if open_depth[0]:
        state = "p%d%s%s" % (open_depth[0], state, open_quote[0])   # e.g. p1d": one open paren, begun inside double quotes, body currently inside a double quote
    return "".join(out), "".join(nq), state, subs, heredocs


def paren_walk(line: str, j: int, depth: int, q: str = ""):
    """Walk line from j counting $( ) depth the way bash does: parens inside quotes or after a backslash do not
    count. Returns (index after the closing paren or len(line), depth, quote state at the end: '' , "'" or '"')."""
    n = len(line)
    while j < n and depth:
        c = line[j]
        if q == "'":
            if c == "'":
                q = ""
            j += 1; continue
        if c == "\\" and j + 1 < n:
            j += 2; continue
        if q == '"':
            if c == '"':
                q = ""
            elif line.startswith("$(", j):
                depth += 1; j += 2; continue
            elif c == ")":
                pass                                              # a ) inside double quotes is text
            j += 1; continue
        if c in ("'", '"'):
            q = c; j += 1; continue
        if line.startswith("$(", j):
            depth += 1; j += 2; continue
        depth += (c == "(") - (c == ")")
        j += 1
    return j, depth, q


def continue_paren(line: str, depth: int, q: str = ""):
    """Feed one more raw line into an open $( … ): returns (body_part, new_depth, rest_after_close, quote state)."""
    j, depth, q = paren_walk(line, 0, depth, q)
    if depth == 0:
        return line[:j - 1], 0, line[j:], ""
    return line, depth, "", q


RAW_SUBST = re.compile(r"\$\(([^()]*)\)|`([^`]*)`")   # inside an unquoted heredoc body quotes do not suppress expansion


def unquote(tok: str, lits: list) -> str:
    tok = PH.sub(lambda m: lits[int(m.group(1))], tok)
    return "".join(UNSEP.get(ch, ch) for ch in tok)


def is_bw(word: str) -> bool:
    return os.path.basename(word) == "bw"


BW_VARS: set = set()   # variables assigned a path whose basename is bw, within the command text being judged
VARREF = re.compile(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?")
ALIASES: dict = {}     # alias name -> every text it was ever given in the text being judged (judged where it is used).
                       # Only ever grows: a definition or unalias in a function body or child shell may never run, so
                       # none of them can replace or delete a text that may still be live (over-trips, never misses).
class Budget(Exception):
    """The matcher did more work than any real command needs (aliases that expand into each other): gate it."""


WORK = [0]
WORK_MAX = 20000       # head_scan calls per verdict; real commands use well under a hundred
EXPANDING: set = set() # aliases being expanded right now, across nested -c / eval text too (a cycle stops here)
FIND_EXEC = {"-exec", "-execdir", "-ok", "-okdir"}


def nested(text: str) -> bool:
    """Judge text that a command will run (a -c string, eval, env -S): the variables and aliases seen so far stay
    known, and a parser failure falls back to the loose match, as at the top."""
    try:
        return _trips(text)
    except (Budget, RecursionError):
        raise                                                     # too deep or too much work: the top level gates it
    except Exception:
        return bool(LOOSE.search(text))


def env_reads(val: str) -> str:
    """The part of env's string that env reads: outside quotes, \\c ends it, and so does a # that starts a word."""
    q, start, i = "", True, 0
    while i < len(val):
        c, two = val[i], val[i:i + 2]
        if c == "\\":
            if two == "\\c" and not q:
                return val[:i]
            start = two == "\\_" and not q
            i += 2; continue
        if q:
            q = "" if c == q else q
        elif c in "'\"":
            q, start = c, False
        elif c == "#" and start:
            return val[:i]
        else:
            start = c.isspace()
        i += 1
    return val


def env_string(words: list, short_ops: str):
    """words: env's words from one option on. When that option is the string option (-S, in a cluster or with its value
    attached, --split-string or a shorter spelling of it), the env command it stands for: env splits the string, puts it
    in front of the words that follow, and reads its own options from it again; and, when the string holds syntax a shell
    does not have (a backslash or #), its text and those words again for the loose match. None for any other option."""
    o = words[0]
    if o.startswith("--"):
        name, eq, val = o.partition("=")
        if len(name) < 3 or not "--split-string".startswith(name):
            return None
        attached = bool(eq)
    else:
        k = next((j for j, c in enumerate(o) if j and c in short_ops), None)
        if o[:1] != "-" or k is None or o[k] != "S":
            return None
        val, attached = o[k + 1:], k + 1 < len(o)
    rest = words[1:] if attached else words[2:]
    if not attached:
        val = words[1] if len(words) > 1 else ""
    after = shlex.join(rest)
    loose = re.sub(r"\\.", " ", val) + " " + after if re.search(r"[\\#]", val) else ""
    return " ".join(["env", re.sub(r"\\[_tnrfv]", " ", env_reads(val)), after]), loose   # \_ and its like part words in the string


def shell_strings(args: list) -> list:
    """args: the words after a shell's name. Its options come first; -c makes the first word after them the command
    string. A long option (--norc) is never the -c flag, whatever letters it holds; -o and -O (and --rcfile,
    --init-file) take the next word. Anything else first is a script file (or stdin): not a bw run. Returns every
    word that may be the command string; none without -c."""
    for j, a in enumerate(args):
        if len(a) > 1 and a[0] == "-" and a[1] != "-" and "c" in a[1:]:
            # every later word that is not an option may be the command string: options are not parsed further,
            # since -o and -O may or may not take a word (bash -o -c) and zsh takes --emulate sh; over-trips only
            return args[j + 1:]                                   # every later word, options too: -c -- '-; bw'
    return []


def alias_runs_bw(name: str, rest: list, lits: list, seen: frozenset) -> bool:
    """The alias's text stands where the name was, in front of the words that followed it (the text may hold ; or &&:
    every command in it but the last runs on its own)."""
    if name in EXPANDING:
        return False                                              # a cycle: the word is still judged as itself
    EXPANDING.add(name)
    try:
        for text in list(ALIASES[name]):
            if LOOSE.search(text):
                return True                                       # bw anywhere in the text: `bw`, $(bw), "bw" all run here
            if nested(text + (" " + shlex.join(rest) if rest else "")):
                return True                                       # the whole scanner: $( ), backticks, paths (/x/bw)
        return False
    finally:
        EXPANDING.discard(name)


def head_scan(words: list, lits: list, seen: frozenset = frozenset()):
    """Where a simple command puts the CLI, in the order the shell reaches it. Yields ("bw", i, words) when words[i]
    runs it (the walk ends there); ("inner", texts, words) when the command runs one of the strings in texts, each
    judged on its own (a shell's -c, eval, env -S); ("alias", name, rest) where an alias defined in the text is used,
    its texts standing in front of rest, and the word is then still judged as itself. find -exec yields what each of
    its commands yields. Nothing is judged here: the caller judges in its own mode (head_is_bw trips, stage_refuses
    refuses). words come back unquoted."""
    WORK[0] += 1
    if WORK[0] > WORK_MAX:
        raise Budget()
    words = [unquote(w, lits) for w in words]
    if words and words[0] == "function" and len(words) > 2:
        words = words[2:]                                         # function f { bw status; }: the body runs when f does
    if words and words[0] in NEVER_A_COMMAND:
        return
    if words and words[0] in FIND_EXEC:                           # after find's escaped semicolon the split starts a new command here
        words = words[1:]
    i = 0
    while i < len(words):
        w = words[i]
        if w == "function" and i + 2 < len(words):
            i += 2; continue                                      # if function f { bw; }; then f; fi: after a reserved word too
        if w in ALIASES and w not in seen:
            yield ("alias", w, words[i + 1:])                     # an alias only ever adds a hit: the word is also judged
                                                                  # as itself below (alias bw=echo; command bw status runs bw,
                                                                  # and an alias set in a function body that never ran is no
                                                                  # alias). Expanding where the shell would not (behind a
                                                                  # wrapper, find -exec) can only over-trip, never miss.
        if ASSIGN.fullmatch(w):
            name, val = w.split("=", 1)
            if is_bw(val.strip("\"'")):
                BW_VARS.add(name)                                 # BW="$HOME/.npm-global/bin/bw"; "$BW" status
            i += 1; continue
        if w == "--" or w in RESERVED or REDIR_WORD.match(w):
            i += 1; continue
        m = VARREF.fullmatch(w)
        if m and m.group(1) in BW_VARS:
            yield ("bw", i, words); return
        if REDIR.match(w):
            i += 2; continue
        base = os.path.basename(w)
        if base in WRAPPERS:
            short_ops, long_ops = WRAPPERS[base]
            i += 1
            while i < len(words):
                o = words[i]
                if o == "--":
                    i += 1; break
                if base == "command" and (o in ("-v", "-V") or (o.startswith("-") and not o.startswith("--") and ("v" in o or "V" in o))):
                    return                                        # a lookup, not a run
                split = env_string(words[i:], short_ops) if base == "env" else None
                if split is not None:                             # env -S 'bw status' runs the string
                    yield ("inner", [split[0]], words)
                    if split[1]:
                        yield ("loose", split[1], words)          # syntax a shell does not have: the loose match too
                    return
                if base == "env" and o == "-":
                    i += 1; continue                              # env - (the old spelling of -i) clears the environment
                if o.startswith("--"):
                    # getopt takes a long option by any unambiguous beginning
                    i += 1 + (1 if any(l.startswith(o) for l in long_ops) else 0); continue
                if o.startswith("-") and len(o) > 1:
                    # a cluster (-rn, -Eu): the first operand letter takes the rest of the cluster as its value, or the
                    # next word when it is the last letter (xargs -rn 1, sudo -Eu x); -n1 keeps its value inside
                    k = next((j for j, c in enumerate(o[1:], 1) if c in short_ops), None)
                    i += 1 + (1 if k == len(o) - 1 else 0); continue
                if base == "env" and "=" in o:
                    i += 1; continue
                break
            if base == "timeout" and i < len(words) and re.fullmatch(r"[0-9.]+[smhd]?", words[i]):
                i += 1
            continue
        if base in PARALLELS:                                     # GNU parallel and sem run their arguments, as xargs does;
            texts = [a for a in words[i + 1:] if " " in a]        # a one-word command with blanks is a shell string.
            if texts:                                             # No option grammar: the first CLI word after it is the run
                yield ("inner", texts, words)
            for k in range(i + 1, len(words)):
                if is_bw(words[k]):
                    yield ("bw", k, words); return
            return
        if base in SHELLS:
            texts = shell_strings(words[i + 1:])
            if texts:
                yield ("inner", texts, words)
            return
        if base == "eval":
            yield ("inner", [" ".join(words[i + 1:])], words); return
        if base == "find":                                        # find -exec bw {} \; runs it once per match
            for k in range(i + 1, len(words)):
                if words[k] in FIND_EXEC:
                    yield from head_scan(words[k + 1:], lits, seen)
            return
        if base == "alias":
            for a in words[i + 1:]:
                if "=" in a and not a.startswith("-"):
                    name, text = a.split("=", 1)
                    if text not in ALIASES.setdefault(name, []):
                        ALIASES[name].append(text)                # judged where it is used, not where it is defined
            return
        if base == "unalias":
            return                                                # never forgets a text: this unalias may not run
        if is_bw(w):
            yield ("bw", i, words)
        return


def head_is_bw(words: list, lits: list, seen: frozenset = frozenset()) -> bool:
    for h in head_scan(words, lits, seen):
        if h[0] == "bw":
            return True
        if h[0] == "inner" and any(nested(t) for t in h[1]):
            return True
        if h[0] == "loose" and LOOSE.search(h[1]):
            return True
        if h[0] == "alias" and alias_runs_bw(h[1], h[2], lits, seen):
            return True
    return False


# --- refuse mode: an unlock whose STDOUT goes to a file (Flow 8e17a741) ---
# `bw unlock --raw > file` swallows the password prompt. refuses() walks the same scan and stages as trips(), and a
# stage refuses when it runs the CLI with the subcommand `unlock` while its stdout is a file: a redirect of its own,
# or (OUT_FILE) one of the command that runs it (a -c string, eval, env -S; a $( ) on a line that sends stdout to a
# file). Enforcement at run time is bw-wrapper.sh; this is the parse-time answer (`--refuse`), for the hook.
MODE = ["trip"]          # "refuse" while refuses() runs
OUT_FILE = [False]       # the enclosing command already sends stdout to a file
EXEC_FDS: dict = {}      # descriptors an earlier `exec >f` / `exec 5>f` in the same command text set (fd -> state)
DUP = "\x10"             # >& (a descriptor copy) after norm_redirs, so the lexer does not split on its &
FD_OP = re.compile(r"^([0-9]*)(>>|<>|>)(.*)$", re.S)   # <> opens read-write: an output too (fd 0 when unnumbered)
HAS_UNLOCK = [False]     # some stage runs the CLI with the subcommand unlock (any stdout)
SCOPED = [False]         # the text uses syntax whose redirect scope this matcher does not model
ANY_OUT = [False]        # some redirect in the text may put stdout (or a descriptor copied to it) on a file
SCOPE_WORDS = {"(", ")", "{", "}", "exec", "if", "then", "else", "elif", "fi", "while", "until", "do", "done",
               "for", "case", "esac", "select", "function", "coproc"}
NOT_A_FILE = {"/dev/null", "/dev/tty", "/dev/stdout", "/dev/stderr", "/dev/fd/1", "/dev/fd/2"}
UNLOCK_WORD = re.compile(r"\bunlock\b")


CLI_ANY_PATH = re.compile(r"(?<![\w.-])bw(?=[\s;)|&\"']|$)")   # the CLI as a word, by any path (LOOSE skips /x/bw)
LOOSE_SUPPLIED = re.compile(                                   # the CLI (by any path) with a subcommand the text
    r"(?<![\w.-])bw(?:\s+-\S+)*\s+[\"']?[$`]"                   # does not hold: an expansion where the subcommand
    r"|\bxargs\b[^;|&\n]*(?<![\w.-])bw(?=[\s;)|&\"']|$)"         # goes, or the CLI after xargs or find -exec in
    r"|\s-(?:exec|ok)(?:dir)?\s[^;|&\n]*(?<![\w.-])bw(?=[\s;)|&\"']|$)")   # the same stage
NOT_LITERAL = re.compile(r"[$`*?\[{]|_SUB_")                    # a word the shell expands (a variable, a $( ), a glob,
                                                                # braces, find's {}): its value is not in the text
FIND_END = "\x11"        # find's escaped ; after norm_redirs: it ends a -exec command, not find (find's > still holds)


def unlock_loose(text: str) -> bool:
    """The fail-closed fallback after a parser failure: a > anywhere, and the word unlock or the CLI with a
    subcommand the text does not hold (an expansion in its place, xargs or find -exec in front), before or after it."""
    if ">" not in text:
        return False
    return bool(UNLOCK_WORD.search(text)) or bool(LOOSE_SUPPLIED.search(text))


def norm_redirs(code: str) -> str:
    """Refuse mode only. The lexer splits on & and |, so &>, &>>, >| and >& would cut a stage apart, and a > glued to
    a word (--raw>f) would hide in it. Only unquoted text reaches here with & and | (scan() hides them in double
    quotes). &> and &>> send stdout too, so they become > and >>; >| is >; >& is kept as > + DUP."""
    code = code.replace("&>>", " >>").replace("&>", " >").replace(">|", ">").replace(">&", ">" + DUP)
    code = re.sub(r"(?<!\\)((?:\\\\)*)\\;", lambda m: m.group(1) + " " + FIND_END + " ", code)   # \; is a word (the
                                                    # end of find's -exec), not a separator: find's own redirect after
                                                    # it stays in find's stage. \\; is an escaped backslash, then a ;
    return re.sub(r"(?<=[^\s\d<>&\x10])>", " >", code)


def inherited(fd: int) -> str:
    """A descriptor's state before this stage's own redirects: what an earlier exec set, else stdout and stderr are
    the caller's (safe) and any other descriptor is unknown (it may be a file opened before this command)."""
    return EXEC_FDS.get(fd, "safe" if fd in (1, 2) else "unknown")


def fd_table(raw: list, lits: list) -> tuple:
    """Apply this stage's output redirects IN ORDER, as bash does, and return (table, other) where table maps each
    descriptor a redirect set to "file", "safe" or "unknown", and other counts the words that are not redirects.
    raw are the lexer's words (single-quoted text still a placeholder, so a quoted '>f' is never an operator)."""
    fds, other, i = {}, 0, 0
    while i < len(raw):
        w = raw[i]
        m = FD_OP.match(w)
        if not m:
            if REDIR.match(w):                                    # an input redirect and its operand
                i += 2; continue
            if REDIR_WORD.match(w) or w.startswith("<"):
                i += 1; continue
            other += 1; i += 1; continue
        fd = int(m.group(1)) if m.group(1) else (0 if m.group(2) == "<>" else 1)
        target = m.group(3)
        if not target:
            target = raw[i + 1] if i + 1 < len(raw) else ""       # no operand at all: fail closed (a file)
            i += 1
        if target.startswith(DUP):
            t = target[1:]
            move = t != "-" and t.endswith("-")
            t = t[:-1] if move else t
            if t == "-":
                fds[fd] = "safe"                                  # N>&- closes it: nothing is written through it
            elif re.fullmatch(r"[0-9]+", t):
                src = int(t)
                fds[fd] = fds.get(src, inherited(src))            # N>&M copies M's state as it is NOW
                if move:
                    fds[src] = "safe"                             # N>&M- moves it: M is closed after
            else:                                                 # >&word: stdout and stderr to the word
                v = "safe" if unquote(t, lits) in NOT_A_FILE else "file"
                fds[fd] = v
                if fd == 1:
                    fds[2] = v
        else:
            fds[fd] = "safe" if unquote(target, lits) in NOT_A_FILE else "file"
        i += 1
    return fds, other


def stdout_to_file(raw: list, lits: list) -> bool:
    """Does this stage's stdout (fd 1), after all its redirects in order, reach a file or a descriptor of unknown
    target?"""
    fds, _ = fd_table(raw, lits)
    return fds.get(1, inherited(1)) in ("file", "unknown")


def exec_redirs(raw: list, lits: list) -> bool:
    """`exec` with redirects only: its descriptors hold for the rest of the command text. True when it was one."""
    if not raw or raw[0] != "exec":
        return False
    fds, other = fd_table(raw[1:], lits)
    if other:
        return False                                              # exec runs a command: judged as a stage
    EXEC_FDS.update(fds)
    return True


def group_out(logical: str, lits: list) -> bool:
    """A group's own redirect, `( … ) >f` or `{ …; } >f`, is the stdout of every command inside it: True when a
    group closer is followed only by redirects that send stdout to a file."""
    lex = shlex.shlex(logical, posix=True, punctuation_chars=";&|()")
    lex.whitespace_split = True
    toks, groups = list(lex), []
    i = 0
    while i < len(toks):
        if toks[i] == "}" or (toks[i] and set(toks[i]) <= SEP_CHARS and toks[i].endswith(")")):
            j, words = i + 1, []
            while j < len(toks) and not (toks[j] and set(toks[j]) <= SEP_CHARS):
                words.append(toks[j]); j += 1
            if words:
                fds, other = fd_table(words, lits)
                if not other and fds.get(1, "safe") in ("file", "unknown"):
                    return True
        i += 1
    return False


def subcommand(words: list, i: int) -> str:
    """The CLI's first positional word after words[i] (global options, --session's value and redirects skipped)."""
    j = i + 1
    while j < len(words):
        w = words[j]
        if w == "--session":
            j += 2; continue
        if REDIR.match(w):
            j += 2; continue
        if REDIR_WORD.match(w) or w.startswith("-"):
            j += 1; continue
        return w
    return ""


def maybe_unlock(words: list, i: int) -> bool:
    """words[i] runs the CLI: may its subcommand be unlock? Yes when it is the literal word, and also (fail closed)
    when the text does not hold it: a word the shell expands, or xargs supplying words from its stdin (no subcommand
    after the CLI, or a replace string such as -I X standing in for one); GNU parallel and sem the same, and ::: too."""
    sub = subcommand(words, i)
    if sub == "unlock":
        return True
    if NOT_LITERAL.search(sub):
        return True
    xargs = [k for k in range(i) if os.path.basename(words[k]) in ("xargs",) + PARALLELS]
    if xargs:
        if not sub:
            return True                                   # xargs appends its stdin words: the subcommand comes from there
        if sub.startswith(":::") and os.path.basename(words[xargs[-1]]) in PARALLELS:
            return True                                   # parallel bw ::: unlock: the words after ::: are appended
        if any(o.startswith("--replace") or (o.startswith("-") and not o.startswith("--") and re.search(r"[IiJ]", o[1:]))
               for o in words[xargs[-1] + 1:i]):
            return True                                   # -I X: each X in the command becomes a stdin word
    return False


def alias_refuses(name: str, rest: list) -> bool:
    """Refuse mode's alias: each of its texts runs in front of rest, with this stage's stdout (OUT_FILE)."""
    if name in EXPANDING:
        return False                                      # a cycle: the word is still judged as itself
    EXPANDING.add(name)
    try:
        return any(refuses(text + (" " + shlex.join(rest) if rest else "")) for text in list(ALIASES[name]))
    finally:
        EXPANDING.discard(name)


def stage_refuses(raw: list, lits: list) -> bool:
    if exec_redirs(raw, lits):
        return False
    out = OUT_FILE[0] or stdout_to_file(raw, lits)
    for h in head_scan(raw, lits):
        if h[0] == "bw":
            if maybe_unlock(h[2], h[1]):
                HAS_UNLOCK[0] = True
                if out:
                    return True
            continue
        if h[0] == "loose":                               # env -S text a shell cannot read: the fallback's test, on it
            if CLI_ANY_PATH.search(h[1]) and (UNLOCK_WORD.search(h[1]) or LOOSE_SUPPLIED.search(h[1])):
                HAS_UNLOCK[0] = True
                if out:
                    return True
            continue
        saved = OUT_FILE[0]; OUT_FILE[0] = out            # the string runs with this command's stdout
        try:
            if any(refuses(t) for t in h[1]) if h[0] == "inner" else alias_refuses(h[1], h[2]):
                return True
        finally:
            OUT_FILE[0] = saved
    return False


def line_out_to_file(code: str, lits: list) -> bool:
    """A $( ) on this line: its output reaches a file when the stage that HOLDS the substitution sends stdout to a
    file (`X=$(…) > f`, `echo "$(…)" > f`), not when some other command on the line does. A line whose stages
    cannot be matched to the placeholder falls back to any stage (fail closed)."""
    stages_ = list(split_commands(norm_redirs(code)))
    holders = [w for w in stages_ if any("_SUB_" in t for t in w)]
    return any(stdout_to_file(words, lits) for words in (holders or stages_)) or group_out(norm_redirs(code), lits)


def note_scope(logical: str, lits: list) -> None:
    """The conservative half of refuse mode. bash scopes redirects by subshells, groups across lines, compound
    commands, functions and exec, which a stage-at-a-time reading cannot follow. So a text that uses any of that syntax
    is judged as a whole: it refuses when it runs unlock anywhere and any redirect anywhere may put stdout (fd 1, or a
    descriptor other than 0 and 2 that could be copied to it) on a file. Over-refusing here is the intended trade:
    the caller rewrites with a pipe to tee."""
    code = norm_redirs(logical)
    lex = shlex.shlex(code, posix=True, punctuation_chars=";&|()")
    lex.whitespace_split = True
    toks = list(lex)
    if any(t in SCOPE_WORDS for t in toks) or re.search(r"\w\s*\(\s*\)", code):
        SCOPED[0] = True
    for words in split_commands(code):
        fds, _ = fd_table(words, lits)
        if any(v in ("file", "unknown") for k, v in fds.items() if k not in (0, 2)):
            ANY_OUT[0] = True


def judge_logical(logical: str, lits: list) -> bool:
    """Judge each stage of one logical line; in refuse mode a group's own stdout redirect covers the whole line."""
    if MODE[0] != "refuse":
        return any(stage_hit(words, lits) for words in stages(logical))
    note_scope(logical, lits)
    saved = OUT_FILE[0]; OUT_FILE[0] = saved or group_out(norm_redirs(logical), lits)
    try:
        return any(stage_hit(words, lits) for words in stages(logical))
    finally:
        OUT_FILE[0] = saved


def stage_hit(words: list, lits: list) -> bool:
    return stage_refuses(words, lits) if MODE[0] == "refuse" else head_is_bw(words, lits)


def stages(logical: str):
    return split_commands(norm_redirs(logical) if MODE[0] == "refuse" else logical)


SEP_CHARS = set(";&|()")


def split_commands(code: str):
    lex = shlex.shlex(code, posix=True, punctuation_chars=";&|()")
    lex.whitespace_split = True
    lex.commenters = ""                                       # scan() has taken the comments out already
    cur = []
    for tok in lex:
        if tok and set(tok) <= SEP_CHARS:                 # shlex joins neighbours: `);`, `()` in f() { ...; }, `((`, `)|`
            if cur:
                yield cur
            cur = []
        else:
            cur.append(tok)
    if cur:
        yield cur


def _trips(text: str) -> bool:
    state, lits, tags, buf, pending, pbody, ptags = "n", [], [], [], [], [], []
    for line in text.replace("\\\n", "").split("\n"):   # bash joins a backslash-newline before anything else
        if tags and state == "n" and not buf:            # inside a heredoc body
            tag, expands, dash = tags[0]
            if (line.lstrip("\t") if dash else line) == tag:   # bash: the delimiter alone on its line; <<- strips leading tabs only
                tags.pop(0); continue
            if expands:                                   # an unquoted heredoc runs $( ) in its body, quotes or not
                for m in RAW_SUBST.finditer(line):
                    if _trips(m.group(1) or m.group(2) or ""):
                        return True
            continue
        if not line.strip() and state == "n" and not buf:
            continue
        if state.startswith("p"):                         # inside a $( … ) that began on an earlier line
            m = re.fullmatch(r"p(\d+)([nd])(['\"]?)", state)
            if ptags:                                     # the $( line opened a heredoc: its body is text until the tag
                tag, dash = ptags[0]
                if (line.lstrip("\t") if dash else line) == tag:
                    ptags.pop(0)
                pbody.append(line)
                continue
            part, depth, rest, q = continue_paren(line, int(m.group(1)), m.group(3))
            pbody.append(part)
            if depth:
                state = "p%d%s%s" % (depth, m.group(2), q)
                continue
            if _trips("\n".join(pbody)):                  # the whole body, heredocs inside it included
                return True
            pbody, state = [], m.group(2)                  # back to the quote state the $( began in
            buf.append("_SUB_")
            line = rest
            if not line.strip() and state == "n":
                logical, buf = "\n".join(buf), []
                if judge_logical(logical, lits):
                    return True
                tags.extend(pending); pending = []
                continue
        code, nq, state, subs, heredocs = scan(line, state, lits)
        buf.append(code); pending.extend(heredocs)
        if state.startswith("p"):
            pbody = [subs.pop()]                           # the partial body; judged once the parens close
            ptags = [(a or b or c2, bool(d)) for d, a, b, c2 in re.findall(r"<<(-?)\s*(?:'([^']+)'|\"([^\"]+)\"|(\w+))", pbody[0])]
        if subs and MODE[0] == "refuse":                  # a $( ) on a line that sends stdout to a file
            saved = OUT_FILE[0]; OUT_FILE[0] = saved or line_out_to_file(code, lits)
            try:
                if any(_trips(body) for body in subs):
                    return True
            finally:
                OUT_FILE[0] = saved
        for body in subs:
            if _trips(body):
                return True
        if state.startswith("p"):
            continue
        if state == "s":
            lits[-1] += "\n"; continue                    # the literal goes on next line
        if state == "d":
            continue                                      # the quoted word goes on next line
        logical, buf = "\n".join(buf), []
        if judge_logical(logical, lits):
            return True
        tags.extend(pending); pending = []
    if state != "n":
        raise ValueError("unbalanced quote")
    return False


def trips(text: str) -> bool:
    BW_VARS.clear(); ALIASES.clear(); EXPANDING.clear(); WORK[0] = 0
    try:
        # a second pass with what the first learned: a loop can use an alias or variable before the line that sets
        # it (for i in 1 2; do eval b; alias b=bw; done); in straight code this over-trips, never misses
        return _trips(text) or (bool(ALIASES or BW_VARS) and _trips(text))
    except (Budget, RecursionError):                       # an alias chain deeper than the stack is no reason to pass
        return True
    except Exception:                                      # a parser failure never skips the gate
        return bool(LOOSE.search(text))


def refuses(text: str) -> bool:
    """Refuse mode: True when the command runs an unlock whose stdout is a file. A parser failure fails closed:
    the word unlock and a > anywhere in the text refuse."""
    saved = MODE[0]; MODE[0] = "refuse"
    top = saved != "refuse"
    fds = dict(EXEC_FDS)                                   # an inner string (bash -c, eval) inherits the descriptors;
    if top:                                                # its own exec does not reach the outer command
        fds = {}
        EXEC_FDS.clear()
        HAS_UNLOCK[0] = SCOPED[0] = ANY_OUT[0] = False
        ALIASES.clear(); EXPANDING.clear(); WORK[0] = 0       # as trips() starts: nothing learned from an earlier verdict
    BW_VARS.clear()
    try:
        hit = _trips(text)
        return hit or (top and HAS_UNLOCK[0] and SCOPED[0] and ANY_OUT[0])
    except (Budget, RecursionError):                       # too much work or too deep: refuse, as trips() trips; never
        if not top:                                        # the loose match, which misses a spelled subcommand
            raise                                          # (guard read r2 on PR 33); an inner string: the top decides
        return True
    except Exception:
        if not top and OUT_FILE[0] and (UNLOCK_WORD.search(text) or LOOSE_SUPPLIED.search(text)):
            return True                                    # an inner string that does not parse runs with its stage's stdout
        return unlock_loose(text)
    finally:
        MODE[0] = saved
        EXEC_FDS.clear(); EXEC_FDS.update(fds)


def run_fixtures(path: str) -> int:
    bad = 0
    import glob
    for f in sorted(glob.glob(os.path.join(os.path.dirname(path), "samples", "*.pass")) + glob.glob(os.path.join(os.path.dirname(path), "samples", "*.trip"))):
        want = f.rsplit(".", 1)[1]; text = open(f, encoding="utf-8").read(); got = trips(text)
        ok = got == (want == "trip") and not refuses(text)
        print(f"{'ok  ' if ok else 'FAIL'} {want:4} sample {os.path.basename(f)}"); bad += 0 if ok else 1
    for raw in open(path, encoding="utf-8"):
        raw = raw.rstrip("\n")
        if not raw or raw.startswith("#"):
            continue
        want, cmd = raw.split("|", 1)
        cmd = cmd.replace("<NL>", "\n")
        if want in ("refuse", "allow"):
            ok = refuses(cmd) == (want == "refuse")
        else:
            ok = trips(cmd) == (want == "trip") and not refuses(cmd)   # nothing that only trips may refuse
        print(f"{'ok  ' if ok else 'FAIL'} {want:4} {cmd[:70]!r}")
        bad += 0 if ok else 1
    print(f"{bad} failure(s)")
    return 1 if bad else 0


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "--test":
        sys.exit(run_fixtures(sys.argv[2]))
    if len(sys.argv) >= 2 and sys.argv[1] == "--refuse":   # REFUSE (exit 0) or ALLOW (exit 1), written the same way
        hit = refuses(sys.argv[2] if len(sys.argv) > 2 else sys.stdin.read())
        try:
            os.write(1, b"REFUSE\n" if hit else b"ALLOW\n")
        except OSError:
            pass
        sys.exit(0 if hit else 1)
    cmd = sys.argv[1] if len(sys.argv) > 1 else sys.stdin.read()
    hit = trips(cmd)
    # The verdict word is the LAST thing printed, after the decision, so a caller can require it with the exit code.
    # If stdout cannot take it (full, closed, or absent), the word is dropped and the exit code alone answers, as
    # before. One unbuffered write straight to fd 1: nothing is left in a buffer for the interpreter's exit flush, and
    # no descriptor is opened, so even a process with none to spare adds no stderr and no other exit code.
    # A short write (a size limit, say) leaves part of the word; the exit code stays the decision either way.
    try:
        os.write(1, b"TRIP\n" if hit else b"PASS\n")
    except OSError:
        pass
    sys.exit(0 if hit else 1)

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
WORK_MAX = 20000       # head_is_bw calls per verdict; real commands use well under a hundred
PASS_MAX = 64          # discovery passes per verdict (trips): a pass past this gates, as the work budget does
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


def shell_runs_bw(args: list) -> bool:
    """args: the words after a shell's name. Its options come first; -c makes the first word after them the command
    string. A long option (--norc) is never the -c flag, whatever letters it holds; -o and -O (and --rcfile,
    --init-file) take the next word. Anything else first is a script file (or stdin): not a bw run."""
    for j, a in enumerate(args):
        if len(a) > 1 and a[0] == "-" and a[1] != "-" and "c" in a[1:]:
            # every later word that is not an option may be the command string: options are not parsed further,
            # since -o and -O may or may not take a word (bash -o -c) and zsh takes --emulate sh; over-trips only
            return any(nested(x) for x in args[j + 1:])           # every later word, options too: -c -- '-; bw'
    return False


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


def head_is_bw(words: list, lits: list, seen: frozenset = frozenset()) -> bool:
    WORK[0] += 1
    if WORK[0] > WORK_MAX:
        raise Budget()
    words = [unquote(w, lits) for w in words]
    if words and words[0] == "function" and len(words) > 2:
        words = words[2:]                                         # function f { bw status; }: the body runs when f does
    if words and words[0] in NEVER_A_COMMAND:
        return False
    if words and words[0] in FIND_EXEC:                           # after find's escaped semicolon the split starts a new command here
        words = words[1:]
    i = 0
    while i < len(words):
        w = words[i]
        if w == "function" and i + 2 < len(words):
            i += 2; continue                                      # if function f { bw; }; then f; fi: after a reserved word too
        if w in ALIASES and w not in seen and alias_runs_bw(w, words[i + 1:], lits, seen):
            return True                                           # an alias only ever adds a trip: the word is also judged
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
            return True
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
                    return False                                  # a lookup, not a run
                split = env_string(words[i:], short_ops) if base == "env" else None
                if split is not None:
                    return nested(split[0]) or bool(LOOSE.search(split[1]))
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
        if base in SHELLS:
            return shell_runs_bw(words[i + 1:])
        if base == "eval":
            return nested(" ".join(words[i + 1:]))
        if base == "find":                                        # find -exec bw {} \; runs it once per match
            return any(o in FIND_EXEC and head_is_bw(words[k + 1:], lits, seen) for k, o in enumerate(words) if k > i)
        if base == "alias":
            for a in words[i + 1:]:
                if "=" in a and not a.startswith("-"):
                    name, text = a.split("=", 1)
                    if text not in ALIASES.setdefault(name, []):
                        ALIASES[name].append(text)                # judged where it is used, not where it is defined
            return False
        if base == "unalias":
            return False                                          # never forgets a text: this unalias may not run
        return is_bw(w)
    return False


def split_commands(code: str):
    lex = shlex.shlex(code, posix=True, punctuation_chars=";&|()")
    lex.whitespace_split = True
    lex.commenters = ""                                       # scan() has taken the comments out already
    cur = []
    for tok in lex:
        if all(ch in ";&|()" for ch in tok):                  # shlex joins neighbours: "()" in f() { ...; }, "((", ");"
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
                for words in split_commands(logical):
                    if head_is_bw(words, lits):
                        return True
                tags.extend(pending); pending = []
                continue
        code, nq, state, subs, heredocs = scan(line, state, lits)
        buf.append(code); pending.extend(heredocs)
        if state.startswith("p"):
            pbody = [subs.pop()]                           # the partial body; judged once the parens close
            ptags = [(a or b or c2, bool(d)) for d, a, b, c2 in re.findall(r"<<(-?)\s*(?:'([^']+)'|\"([^\"]+)\"|(\w+))", pbody[0])]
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
        for words in split_commands(logical):
            if head_is_bw(words, lits):
                return True
        tags.extend(pending); pending = []
    if state != "n":
        raise ValueError("unbalanced quote")
    return False


def trips(text: str) -> bool:
    BW_VARS.clear(); ALIASES.clear(); EXPANDING.clear(); WORK[0] = 0
    try:
        # passes with what the earlier ones learned, until a pass learns nothing new: a loop can use an alias or
        # variable before the line that sets it (for i in 1 2; do eval b; alias b=bw; done), and what one pass learns
        # can define what the next one uses (eval a defines b, eval b defines c=bw). In straight code this over-trips,
        # never misses. What is learned only grows and comes from the text, so it ends; the work budget (WORK_MAX,
        # counted across every pass) and PASS_MAX bound it, and running past either gates.
        known = None
        for _ in range(PASS_MAX):
            if _trips(text):
                return True
            now = (frozenset(BW_VARS), frozenset((k, tuple(v)) for k, v in ALIASES.items()))
            if now == known or not (ALIASES or BW_VARS):
                return False
            known = now
        raise Budget()
    except (Budget, RecursionError):                       # an alias chain deeper than the stack is no reason to pass
        return True
    except Exception:                                      # a parser failure never skips the gate
        return bool(LOOSE.search(text))


def run_fixtures(path: str) -> int:
    bad = 0
    import glob
    for f in sorted(glob.glob(os.path.join(os.path.dirname(path), "samples", "*.pass")) + glob.glob(os.path.join(os.path.dirname(path), "samples", "*.trip"))):
        want = f.rsplit(".", 1)[1]; got = trips(open(f, encoding="utf-8").read()); ok = got == (want == "trip")
        print(f"{'ok  ' if ok else 'FAIL'} {want:4} sample {os.path.basename(f)}"); bad += 0 if ok else 1
    for raw in open(path, encoding="utf-8"):
        raw = raw.rstrip("\n")
        if not raw or raw.startswith("#"):
            continue
        want, cmd = raw.split("|", 1)
        cmd = cmd.replace("<NL>", "\n")
        got = trips(cmd)
        ok = got == (want == "trip")
        print(f"{'ok  ' if ok else 'FAIL'} {want:4} {cmd[:70]!r}")
        bad += 0 if ok else 1
    print(f"{bad} failure(s)")
    return 1 if bad else 0


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "--test":
        sys.exit(run_fixtures(sys.argv[2]))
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

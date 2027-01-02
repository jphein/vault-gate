#!/usr/bin/env bash
# perturb-unlock-redirect.sh: the unlock-to-a-file checks (Flow 8e17a741) must be able to go red. Each mutant edits a
# COPY of vault-gate-match.py or bw-wrapper.sh (one at a time, never the tree in place); the copy's matcher fixtures
# and tests/unlock-redirect.sh then run against it. A mutant whose text is not found exactly once FAILS this runner.
# problems= on the last line is the number of FAIL rows above it; the exit is 1 when it is not 0.
#   tests/perturb-unlock-redirect.sh
set -uo pipefail
R="$(cd "$(dirname "$0")/.." && pwd)"
W=$(mktemp -d "${TMPDIR:-/tmp}/perturb-vur.XXXXXX"); trap 'rm -rf -- "${W:?}"' EXIT
bad=0; n=0
copy() { rm -rf "$W/c"; mkdir -p "$W/c"; cp "$R/vault-gate-match.py" "$R/bw-wrapper.sh" "$W/c/"; cp -r "$R/tests" "$W/c/tests"; }
checks() {   # rc 0 when both pass on the copy
  python3 -I "$W/c/vault-gate-match.py" --test "$W/c/tests/match-fixtures.txt" > "$W/fx.out" 2>&1 || return 1
  UNLOCK_REDIRECT_ROOT="$W/c" bash "$W/c/tests/unlock-redirect.sh" > "$W/wr.out" 2>&1
}
copy; if checks; then echo "  ok: the unchanged copy passes"
else echo "  FAIL: the unchanged copy fails: $(cat "$W/fx.out" "$W/wr.out" 2>/dev/null | grep -m3 'FAIL' | tr '\n' ' ' | cut -c1-300)"; bad=$((bad + 1)); fi
mut() {   # mut NAME FILE OLD NEW
  n=$((n + 1)); copy
  OLD=$3 NEW=$4 python3 -I -c 'import os, sys
p = sys.argv[1]; s = open(p).read(); o = os.environ["OLD"]
if s.count(o) != 1: sys.exit(3)
open(p, "w").write(s.replace(o, os.environ["NEW"]))' "$W/c/$2"
  case $? in
    0) if checks; then echo "  FAIL: $1 survives"; bad=$((bad + 1))
       else echo "  ok: $1 is caught ($(cat "$W/fx.out" "$W/wr.out" 2>/dev/null | grep -m1 '^FAIL' | cut -c1-80))"; fi ;;
    *) echo "  FAIL: $1 NOT APPLIED (text not found exactly once)"; bad=$((bad + 1)) ;;
  esac
}
M=vault-gate-match.py; B=bw-wrapper.sh
# the matcher's parse-time answer
mut "&> and &>> not rewritten"           $M '.replace("&>>", " >>").replace("&>", " >")' ''
mut ">| not rewritten"                    $M '.replace(">|", ">")' ''
mut ">& not kept as a copy"               $M '.replace(">&", ">" + DUP)' ''
mut "a glued > not split off"             $M '    return re.sub(r"(?<=[^\s\d<>&\x10])>", " >", code)' '    return code'
mut "/dev/null taken as a file"           $M 'NOT_A_FILE = {"/dev/null", "/dev/tty", "/dev/stdout", "/dev/stderr", "/dev/fd/1", "/dev/fd/2"}' 'NOT_A_FILE = set()'
mut "stderr counted as stdout"            $M '        fd = int(m.group(1)) if m.group(1) else (0 if m.group(2) == "<>" else 1)' '        fd = 0 if (m.group(2) == "<>" and not m.group(1)) else 1'
mut ">&word not a file"                   $M '                v = "safe" if unquote(t, lits) in NOT_A_FILE else "file"' '                v = "safe"'
mut "the subcommand not checked"          $M '            if maybe_unlock(h[2], h[1]):' '            if True:'
mut "the redirect not checked"            $M '    out = OUT_FILE[0] or stdout_to_file(raw, lits)' '    out = True'
mut "a -c string does not inherit stdout" $M '    saved = OUT_FILE[0]; OUT_FILE[0] = out ' '    saved = OUT_FILE[0]; OUT_FILE[0] = OUT_FILE[0] '
mut "a \$( ) does not see its line's >"   $M 'OUT_FILE[0] = saved or line_out_to_file(code, lits)' 'OUT_FILE[0] = saved'
mut "a parse failure fails open"          $M '        return unlock_loose(text)' '        return False'
mut "the fallback needs > after unlock"   $M '    if ">" not in text:
        return False
    return bool(UNLOCK_WORD.search(text)) or' '    return bool(re.search(r"\bunlock\b[\s\S]*>", text)) or'
# round 2 (guard read r1): a subcommand the text does not hold fails closed; find -exec writes to find's stdout
mut "a \$ subcommand read as a literal"   $M 'NOT_LITERAL = re.compile(r"[$`*?\[{]|_SUB_")' 'NOT_LITERAL = re.compile(r"[`*?\[{]|_SUB_")'
mut "a \$( ) subcommand read as a literal" $M 'NOT_LITERAL = re.compile(r"[$`*?\[{]|_SUB_")' 'NOT_LITERAL = re.compile(r"[$`*?\[{]")'
mut "find's {} read as a literal"         $M 'NOT_LITERAL = re.compile(r"[$`*?\[{]|_SUB_")' 'NOT_LITERAL = re.compile(r"[$`*?\[]|_SUB_")'
mut "xargs with no subcommand allowed"    $M '        if not sub:
            return True' '        if not sub:
            return False'
mut "xargs -I X read as a literal"        $M '            return True                                   # -I X' '            return False                                  # -I X'
mut "find's \\; still splits its stage"   $M '    code = re.sub(r"(?<!\\)((?:\\\\)*)\\;", lambda m: m.group(1) + " " + FIND_END + " ", code)' '    code = code'
mut "an escaped backslash then ; read as \\;" $M 're.sub(r"(?<!\\)((?:\\\\)*)\\;", lambda m: m.group(1)' 're.sub(r"()\\;", lambda m: m.group(1)'
mut "the fallback: an expansion as subcommand" $M '[\"'"'"']?[$`]"' '[\"'"'"']?(?!x)x"'
mut "the fallback: xargs in front"        $M 'r"|\bxargs\b[^;|&\n]*' 'r"|(?!x)x\bxargs\b[^;|&\n]*'
mut "the fallback: find -exec in front"   $M 'r"|\s-(?:exec|ok)' 'r"|(?!x)x\s-(?:exec|ok)'
mut "the fallback ignores an expansion"   $M '    return bool(UNLOCK_WORD.search(text)) or bool(LOOSE_SUPPLIED.search(text))' '    return bool(UNLOCK_WORD.search(text))'
mut "fd copies not followed"              $M '                fds[fd] = fds.get(src, inherited(src))' '                fds[fd] = "safe"'
mut "a copy reads the fd before this stage" $M '                fds[fd] = fds.get(src, inherited(src))' '                fds[fd] = inherited(src)'
mut "an unknown fd counted safe"          $M '    return EXEC_FDS.get(fd, "safe" if fd in (1, 2) else "unknown")' '    return EXEC_FDS.get(fd, "safe")'
mut "exec redirects not kept"             $M '    EXEC_FDS.update(fds)
    return True' '    return True'
mut "a group's redirect ignored"          $M '    saved = OUT_FILE[0]; OUT_FILE[0] = saved or group_out(norm_redirs(logical), lits)' '    saved = OUT_FILE[0]; OUT_FILE[0] = saved'
mut "a \$( ) judged by every stage's >"   $M '(holders or stages_)' 'stages_'
mut "options before unlock not skipped"   $M '        if REDIR_WORD.match(w) or w.startswith("-"):' '        if REDIR_WORD.match(w):'
mut "--session's value read as the verb"  $M '        if w == "--session":
            j += 2; continue' '        if w == "--session":
            j += 1; continue'
mut "a redirect before the verb not skipped" $M '        if REDIR.match(w):
            j += 2; continue
        if REDIR_WORD' '        if REDIR_WORD'
mut "the scoped whole-text rule off"      $M '        return hit or (top and HAS_UNLOCK[0] and SCOPED[0] and ANY_OUT[0])' '        return hit'
mut "<> not an output"                    $M 'FD_OP = re.compile(r"^([0-9]*)(>>|<>|>)(.*)$", re.S)' 'FD_OP = re.compile(r"^([0-9]*)(>>|>)(.*)$", re.S)'
mut "a fd move does not close its source" $M '                    fds[src] = "safe"                             # N>&M- moves it' '                    pass                                          # N>&M- moves it'
mut "a budget blowup falls to the loose match" $M '    except (Budget, RecursionError):                       # too much work or too deep: refuse,' '    except ZeroDivisionError:                              # too much work or too deep: refuse,'
mut "an inner budget blowup not passed to the top" $M '            raise                                          # (guard read r2 on PR 33)' '            return False                                   # (guard read r2 on PR 33)'
mut "an inner parse failure ignores its stdout" $M '        if not top and OUT_FILE[0] and (UNLOCK_WORD.search(text) or LOOSE_SUPPLIED.search(text)):' '        if False:'
mut "parallel not read as running the CLI" $M '        if base in PARALLELS:' '        if False:'
mut "parallel's one-word command not a string" $M '            texts = [a for a in words[i + 1:] if " " in a]' '            texts = []'
mut "parallel not in the xargs class"     $M 'in ("xargs",) + PARALLELS]' 'in ("xargs",)]'
mut "parallel's ::: not a supplied subcommand" $M '        if sub.startswith(":::") and' '        if False and'
mut "the merge: env -S loose text ignored in refuse mode" $M '            if CLI_ANY_PATH.search(h[1]) and (UNLOCK_WORD.search(h[1]) or LOOSE_SUPPLIED.search(h[1])):' '            if False:'
mut "a ); run not a separator"            $M '        if tok and set(tok) <= SEP_CHARS:' '        if tok in (";", "&&", "||", "|", "&", "(", ")", ";;", "|&"):'
# the wrapper's run-time refusal
mut "wrapper: every unlock refused (fd 1 not checked)" $B '[ "$__sub" = unlock ] && [ -f "/proc/$$/fd/1" ]' '[ "$__sub" = unlock ]'
mut "wrapper: any subcommand refused"     $B '[ "$__sub" = unlock ] && [ -f "/proc/$$/fd/1" ]' '[ -f "/proc/$$/fd/1" ]'
mut "wrapper: options read as the verb"   $B '    case "$__w" in --session) __skip=1; continue ;; -*) continue ;; esac' '    case "$__w" in --session) __skip=1; continue ;; esac'
mut "wrapper: refusal exits 0"            $B 'the gate'"'"'s own unlock window do it." >&2
    exit 2' 'the gate'"'"'s own unlock window do it." >&2
    exit 0'
mut "wrapper: the message drops the tee form" $B 'Keep the terminal and copy the output with tee (unlock --raw | tee <file>), or' 'Keep the terminal, or'
# the merge with #46: the caller guard runs first, then the unlock refusal (the guard's own mutants: perturb-caller-guard.sh)
UB=$(sed -n '/^# An unlock whose stdout is a regular file/,/^fi$/p' "$R/$B")
mut "the merge: the unlock refusal runs before the caller guard" $B "vg_caller_guard

$UB" "$UB

vg_caller_guard"
mut "the merge: the caller guard not run"  $B '# <<< caller_guard
vg_caller_guard
' '# <<< caller_guard
'
echo "perturb-unlock-redirect: $n mutants, problems=$bad"
exit $(( bad > 0 ))   # problems counts the FAIL rows; any FAIL exits 1 (a count past 255 would wrap)

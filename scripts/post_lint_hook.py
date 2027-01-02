#!/usr/bin/env python3
"""Optional Claude Code PreToolUse hook: run `make post-lint` on gh posts.

Claude Code runs this script before each Bash tool call and passes the call as
JSON on stdin (tool_name, tool_input.command, cwd). Exit status 0 lets the call
run; exit status 2 blocks it, and Claude Code shows this script's stderr to the
agent as the reason. Installing it is described in "Post-Lint Hook" in
docs/local-development.md, and the workflow it enforces in "Posting From the
Command Line" in docs/issue-comments.md.

It acts on these commands and lets every other command through:

- gh issue create|new|edit and gh pr create|new|edit: a body passed inline
  (--body, -b) is blocked, a body file (--body-file, -F) is checked with
  `make post-lint` (KIND=issue or KIND=pr), and a title (--title, -t) is
  checked with KIND=title;
- gh issue comment and gh pr comment: as above, with KIND=comment;
- gh pr review: as above, with KIND=comment NO_STATUS=1, since a review is not
  a progress comment;
- gh issue|pr close|reopen: a comment passed with --comment or -c is blocked,
  since these commands take no comment file;
- gh api with a body or title field to an issues, pulls, comments or reviews
  endpoint: -F body=@<file> is checked (KIND from the endpoint), any other body
  field is blocked as inline, and a title field is checked.

CLOSES=1 is added to a post that closes an issue: a gh api edit that sets
state=closed, or a comment on, or edit of, an issue that the same command
closes with gh issue close or a gh api state=closed edit.

Commands chained with &&, ||, ;, | or newlines, subshells, $(...), backtick,
<(...) and >(...) substitutions, bash -c scripts and eval are each checked, with
the files that earlier parts of the outer command write. Heredoc bodies and
quoted text are not commands, except that the $(...) and backtick substitutions
in a heredoc body whose delimiter is not quoted run (also inside $(( )) and as
nested backticks) and are checked like any other, and except text that a shell
runs as code (below). Such substitutions, each whole $(( )), and the rest of the
body from a $(...) that holds case, or from a $(...) or $(( )) with a ) inside
${...} or $'...' (the hook and bash 3.2 can end it there, zsh reads on) or with a
quote or a bare { inside ${...}, stay in the fail-closed count. A << is read as a
heredoc only when its delimiter starts with a letter, _ or a quote and it is
outside (( )), $(( )) and the arguments of let; otherwise the text after it is
read as commands. In a body whose delimiter is not quoted, a line that ends in
an odd number of backslashes is joined with the next before it is compared with
the delimiter, as bash does.

- a heredoc or here-string on the standard input of a shell that reads its
  script from there (no -c and no script argument once options are skipped up
  to the first other word or --, where -o, +o, -O and +O take a value; or -s;
  or a script argument of - or /dev/stdin), or of source or . /dev/stdin, given
  directly or written by an earlier command of the same pipeline (| or |&, also
  when a newline or a comment follows the pipe), as in bash -o pipefail <<'EOF'
  or cat <<'EOF' | tee log | bash. A subshell,
  { ...; } group, if, loop or case counts as one command of the pipeline, on
  either side of the pipe: a shell inside one that a pipe feeds reads the pipe,
  as in cat <<'EOF' | { bash; };
- a substitution whose output a shell runs: in the script of bash -c, the words
  of eval, the script argument of a shell, source or ., a < redirect into a
  shell reading its standard input, or an earlier command of a pipeline into
  such a shell, as in eval "$(cat <<'EOF' ... EOF)" or source <(cat <<'EOF').

Such a call is blocked when that text holds a gh post. A body the hook cannot
check is blocked: a body file that does not exist yet or that an earlier part of
the same command writes (the hook runs before the command), a body read from
stdin or named through a variable, a title named through a variable, gh run
through xargs, find -exec or parallel, and a command it cannot parse that has gh
issue, gh pr or gh api in command position. As a last check, the hook fails
closed: when the command, with the heredoc bodies that the parser skips removed
(also inside $(...), backticks and ${...}, and inside a single-quoted script
that is a whole word after only plain words other than let, as in
bash -c '...', eval '...' or ssh host '...', except a body that a shell in it
reads and the bodies inside its substitutions; but not the substitutions of a
body whose delimiter is not quoted; and nothing at all when the command has a <<
that bash reads as a heredoc and the hook does not, as in cat <<2) and then backslash line
continuations joined, has gh followed by a posting
subcommand and a body, comment or title flag more often than the parser found
such gh commands, as with gh behind a wrapper it does not know or inside quoted
text, the call is blocked. When the hook itself fails, it blocks a command that
may post and lets any other through.

Usage (as Claude Code runs it):
    python3 scripts/post_lint_hook.py < hook-input.json
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

REPO_ROOT = Path(__file__).resolve().parents[1]
ALLOW, BLOCK = 0, 2
LINT_TIMEOUT = 60  # seconds
MAX_DEPTH = 8      # nested $(...), bash -c and eval levels followed

GH = r"(?<![\w.-])(?i:gh)(?![\w.-])"
GH_WORD_RE = re.compile(GH)
# Used only when a command cannot be parsed: gh issue, gh pr or gh api at the
# start, after an operator or an opening bracket or quote, or behind a prefix
# word. The words elsewhere, such as inside a commit message, do not count.
MAYBE_POST_RE = re.compile(
    r"(?:^|&&|\|\||[;|&\n({`]|\$\()"
    r"(?:\s*(?:[A-Za-z_]\w*=\S*|env|command|exec|time|nohup|sudo|eval|xargs|caffeinate|timeout\s+\S+|!)(?=\s))*"
    r"\s*(?:(?:ba|z|da|k|mk)?sh\s+-\w*c\s+)?['\"]?\s*(?:\S*/)?gh\s+(?:issue|pr|api)\b"
)
# The fail-closed count: gh (also $GH or a path) followed by a posting subcommand and a body, comment or
# title flag, or gh api with a body or title field, up to the end of that command.
RAW_POST_RE = re.compile(
    r"(?:\$\{?)?" + GH + r"['\"}]?\s+(?:(?:-R|--repo)[\s=]\S+\s+)?"
    r"(?:(?:issue|pr)\s+(?:(?:-R|--repo)[\s=]\S+\s+)?(?:create|new|comment|edit|close|reopen|review)\b"
    r"(?:\d*[<>]&(?:\d+|-)?|&>>?|[^\n;&|])*?\s(?:--body-file|--body|--comment|--title|-[bcFt])\b"
    r"|api\b(?=[^\n;&|]*(?:issues|pulls|comments|reviews))(?:\d*[<>]&(?:\d+|-)?|&>>?|[^\n;&|])*?"
    r"\s(?:-[fF]|--field|--raw-field)[\s=]+['\"]?"
    r"(?:body|title)=)"
)


def _join(text: str) -> str:
    """The text with backslash-newline line continuations removed, as the shell reads it."""
    return text.replace("\\\n", "")


HINT = ("write the body to a file, run `make post-lint FILE=<file> KIND={kind}` on it, and post it in a "
        "separate command with `--body-file <file>` (gh api: `-F body=@<file>`)")


class ParseError(Exception):
    pass


# ---------------------------------------------------------------- shell tokenizer

OPS = ("<<-", "<<<", "&&", "||", "|&", ";;", ">>", "<<", ">&", "<&", "&>", ">|",
       ";", "&", "|", "(", ")", "<", ">", "\n")
SEPARATORS = {"&&", "||", ";", ";;", "&", "|", "|&", "\n", "(", ")"}
PIPES = {"|", "|&"}
WRITE_REDIRECTS = {">", ">>", "&>", ">|"}
# A heredoc delimiter the hook accepts: a word that starts with a letter, _ or a quote.
HEREDOC_WORD_RE = re.compile(r"[ \t]*(?:['\"]|\\?[A-Za-z_])")
# The text before a << inside the arguments of let, as in let x=1<<2.
LET_RE = re.compile(r"(?:^|[;&|(`\n])[ \t]*let[ \t][^;&|()`\n]*$")


# Added to the heredoc spans when a << outside (( )) is not read as a heredoc, as in cat <<2 or
# let x=1<<2. Bash reads a heredoc there, so the hook reads the lines after it differently from
# bash and may take a later heredoc for one that bash does not see; nothing is then removed from
# the fail-closed count.
DESYNC = (-1, -1)


def _heredoc_at(src: str, op_at: int, op_end: int) -> bool:
    """Whether the << or <<- at src[op_at:op_end] starts a heredoc the hook skips: its delimiter
    is a word that starts with a letter, _ or a quote, and it is not in the arguments of let.
    Otherwise the text after it is read as commands, and DESYNC is added to the spans."""
    return bool(HEREDOC_WORD_RE.match(src, op_end)) and not LET_RE.search(src, 0, op_at)


def _delim_quoted(src: str, op_end: int) -> bool:
    """Whether the heredoc delimiter after src[:op_end] is quoted, in part or with a backslash, so
    that the body is plain text. In a body whose delimiter is not quoted, $(...) and backticks run."""
    _, end = _read_delim(src, op_end)
    return any(ch in src[op_end:end] for ch in "'\"\\")


def _backtick_end(text: str, k: int) -> int:
    """Index of the unescaped backtick that closes the one at text[k]; a backslash escapes the
    next character, as in `echo \\`date\\``."""
    j = k + 1
    while j < len(text):
        if text[j] == "\\":
            j += 2
        elif text[j] == "`":
            return j
        else:
            j += 1
    raise ParseError("an unbalanced `")


def _unescape_backticks(text: str) -> str:
    """The command inside backticks as the shell reads it: \\\\, \\` and \\$ lose their backslash,
    so an escaped backtick inside starts a nested substitution."""
    return re.sub(r"\\([\\`$])", r"\1", text)


def _arithmetic(text: str, k: int, e: int) -> bool:
    """Whether the $( at text[k], closed at text[e], is $(( ... )) arithmetic: the inner ( closes
    right before e. Otherwise, as in $((cmd) ), bash reads a command substitution that starts
    with a subshell."""
    if not text.startswith("$((", k):
        return False
    try:
        return _match_paren(text, k + 2) == e - 1
    except ParseError:
        return False


CASE_RE = re.compile(r"(?<![\w.-])case(?![\w.-])")


def _paren_in_param(text: str) -> bool:
    """Whether text, a $(...) up to and including its closing ')', has a ')' inside ${...} or
    $'...', or a quote or a bare { inside ${...}.

    The paren matcher can end the substitution at a ')' inside them, as bash 3.2 does in a heredoc
    body, while zsh reads on to a later ')'. A quote or a bare { inside ${...} counts too, since
    the scan does not follow them and zsh can read a '}' after them as part of the expansion, as
    in ${x:-'}')} or ${x:-{})}. ${ and } nest, a backslash escapes the next character, and $'...'
    ends at a ' that no backslash escapes. Quotes outside ${...} are not followed, so a ${ or $'
    inside them can count."""
    depth, ansi, k = 0, False, 0
    while k < len(text):
        c = text[k]
        if c == "\\":
            k += 2
            continue
        if ansi:
            ansi = c != "'"
        elif text.startswith("${", k):
            depth += 1
            k += 1
        elif text.startswith("$'", k):
            ansi = True
            k += 1
        elif c == "}" and depth:
            depth -= 1
        elif c in "'\"{" and depth:
            return True
        if c == ")" and (depth or ansi):
            return True
        k += 1
    return False


def _body_subs(text: str) -> Tuple[List[str], List[Tuple[int, int]]]:
    """The substitutions in the body of a heredoc whose delimiter is not quoted, which run in the
    shell that reads the heredoc: the command text of each $(...) and backtick substitution, also
    inside $(( )) arithmetic, and the (start, end) ranges of the body that stay in the fail-closed
    count. Each substitution's range is kept, and so is each whole $(( )), whatever the hook reads
    inside it, so that how it tells arithmetic from a command does not matter to the count. A
    backslash escapes the next character. From a substitution that does not close, a $(...)
    whose text holds case (whose patterns end in a ')' that can end it too early), or a $(...) or
    $(( )) that _paren_in_param flags (a ')' inside ${...} or $'...', or a quote or a bare {
    inside ${...}), the rest of the
    body is one command text and one kept range."""
    subs: List[str] = []
    keep: List[Tuple[int, int]] = []
    k = 0
    while k < len(text):
        c = text[k]
        if c == "\\":
            k += 2
        elif text.startswith("$(", k):
            try:
                e = _match_paren(text, k + 1)
            except ParseError:
                return subs + [text[k + 2:]], keep + [(k, len(text))]
            arithmetic = _arithmetic(text, k, e)
            if _paren_in_param(text[k + 2:e + 1]) or (not arithmetic and CASE_RE.search(text, k + 2, e)):
                return subs + [text[k + 2:]], keep + [(k, len(text))]
            if arithmetic:
                subs += _body_subs(text[k + 3:e - 1])[0]
            else:
                subs.append(text[k + 2:e])
            keep.append((k, e + 1))
            k = e + 1
        elif c == "`":
            try:
                e = _backtick_end(text, k)
            except ParseError:
                return subs + [_unescape_backticks(text[k + 1:])], keep + [(k, len(text))]
            subs.append(_unescape_backticks(text[k + 1:e]))
            keep.append((k, e + 1))
            k = e + 1
        else:
            k += 1
    return subs, keep


def _read_delim(src: str, j: int) -> Tuple[str, int]:
    """The heredoc delimiter word that starts at src[j] (after spaces), with its quotes and
    backslashes removed as tokenize removes them, and the index after it."""
    n = len(src)
    while j < n and src[j] in " \t":
        j += 1
    out: List[str] = []
    while j < n and src[j] not in " \t\r\n;&|()<>":
        c = src[j]
        if c == "\\":
            out.append("" if src.startswith("\\\n", j) else src[j + 1:j + 2])
            j += 2
        elif c == "'":
            e = _close(src, j, "'")
            out.append(src[j + 1:e])
            j = e + 1
        elif c == '"':
            j += 1
            while True:
                if j >= n:
                    raise ParseError('an unbalanced "')
                if src[j] == '"':
                    j += 1
                    break
                if src[j] == "\\" and j + 1 < n and src[j + 1] in '$`"\\\n':
                    out.append("" if src[j + 1] == "\n" else src[j + 1])
                    j += 2
                else:
                    out.append(src[j])
                    j += 1
        else:
            out.append(c)
            j += 1
    return "".join(out), j


# A word before a quoted script that cannot change how the script is read when a command joins
# them with spaces, as eval and ssh do; let is left out, since it turns << into arithmetic.
PLAIN_WORD_RE = re.compile(r"^[A-Za-z0-9_@%+=:,./-]+$")


def _inner_spans(src: str, start: int, end: int, spans: Optional[List[Tuple[int, int]]]) -> None:
    """Add to ``spans`` the heredoc bodies in src[start:end], the text of a backtick substitution
    or of ${...}. When that text cannot be parsed, nothing is added."""
    if spans is None:
        return
    inner: List[Tuple[int, int]] = []
    try:
        tokenize(src[start:end], [], None, inner)
    except ParseError:
        return
    spans.extend(DESYNC if (a, b) == DESYNC else (a + start, b + start) for a, b in inner)


def _script_spans(src: str, start: int, end: int, spans: List[Tuple[int, int]]) -> None:
    """Add to ``spans`` the heredoc bodies of the single-quoted script src[start:end], except a body
    that a shell in the script reads as its script, and the bodies inside its substitutions. When
    the script cannot be parsed, or a << in it is not read as a heredoc, nothing is added."""
    inner: List[Tuple[int, int]] = []
    bodies: Dict[int, str] = {}
    body_spans: Dict[int, List[Tuple[int, int]]] = {}
    try:
        segs = segments(tokenize(src[start:end], [], bodies, inner, body_spans), None, bodies)
    except ParseError:
        return
    if DESYNC in inner:
        return
    fed = _fed_heredocs(segs)
    spans.extend((a + start, b + start) for tok, ranges in sorted(body_spans.items()) if tok not in fed
                 for a, b in ranges)


def _backtick(src: str, j: int, spans: Optional[List[Tuple[int, int]]]) -> int:
    """Index of the unescaped backtick that closes the one at src[j], adding its heredoc bodies to
    ``spans``."""
    e = _backtick_end(src, j)
    _inner_spans(src, j + 1, e, spans)
    return e


def _skip_heredocs(src: str, j: int, pending: List[Tuple[str, bool, Optional[int], bool]],
                   bodies: Optional[Dict[int, str]] = None, spans: Optional[List[Tuple[int, int]]] = None,
                   body_spans: Optional[Dict[int, List[Tuple[int, int]]]] = None,
                   body_subs: Optional[List[Tuple[str, int]]] = None) -> int:
    """Index after the heredoc bodies that start at src[j], just after a newline.

    ``pending`` holds (delimiter, strip tabs, token index or None, delimiter quoted). In a body
    whose delimiter is not quoted, a line that ends in an odd number of backslashes is joined with
    the next line before it is compared with the delimiter, as bash does. With ``bodies``, each
    body is stored under its delimiter's token index. The (start, end) range of each body and its
    delimiter line is added to ``spans``, and to ``body_spans`` under the token index. In a body
    whose delimiter is not quoted, $(...) and backtick substitutions run: they are added to
    ``body_subs``, and the ranges _body_subs keeps are left out of the ranges, so they stay in the
    fail-closed count; when a line of a body with such a range was joined with the next, the
    whole body stays.
    """
    for delim, strip_tabs, tok, quoted in pending:
        start = j
        lines: List[str] = []
        joined = False
        while j < len(src):
            e = src.find("\n", j)
            line, j = (src[j:], len(src)) if e < 0 else (src[j:e], e + 1)
            while not quoted and j < len(src) and (len(line) - len(line.rstrip("\\"))) % 2 == 1:
                e = src.find("\n", j)
                more, j = (src[j:], len(src)) if e < 0 else (src[j:e], e + 1)
                line, joined = line[:-1] + more, True
            if (line.lstrip("\t") if strip_tabs else line) == delim:
                break
            lines.append(line)
        text = "\n".join(lines)
        if bodies is not None and tok is not None:
            bodies[tok] = text
        runs, keep = ([], []) if quoted else _body_subs(text)
        if body_subs is not None and tok is not None:
            body_subs.extend((t, tok) for t in runs)
        if keep and joined:
            continue
        ranges: List[Tuple[int, int]] = []
        at = start
        for a, b in keep:  # the text between the kept ranges, which is plain text
            ranges.append((at, start + a))
            at = start + b
        ranges.append((at, j))
        ranges = [(a, b) for a, b in ranges if b > a]
        if spans is not None:
            spans.extend(ranges)
        if body_spans is not None and tok is not None:
            body_spans[tok] = ranges
    pending.clear()
    return j


def _close(src: str, j: int, ch: str) -> int:
    e = src.find(ch, j + 1)
    if e < 0:
        raise ParseError(f"an unbalanced {ch}")
    return e


def _skip_dquote(src: str, j: int, spans: Optional[List[Tuple[int, int]]] = None) -> int:
    """Index after the double-quoted string that opens at src[j]."""
    j += 1
    while j < len(src):
        c = src[j]
        if c == "\\":
            j += 2
        elif c == '"':
            return j + 1
        elif src.startswith("$(", j):
            j = _match_paren(src, j + 1, spans) + 1
        elif c == "`":
            j = _backtick(src, j, spans) + 1
        else:
            j += 1
    raise ParseError('an unbalanced "')


def _match_paren(src: str, k: int, spans: Optional[List[Tuple[int, int]]] = None) -> int:
    """Index of the ')' that closes the '(' at src[k], skipping quotes, comments and heredoc bodies.

    From src[k] = "((", the text is arithmetic, as in $(( )) or (( )), and has no heredocs."""
    arithmetic = src.startswith("((", k)
    depth, j = 0, k
    pending: List[Tuple[str, bool, Optional[int], bool]] = []
    while j < len(src):
        c = src[j]
        if c == "\\":
            j += 2
            continue
        if c == "'":
            j = _close(src, j, "'") + 1
            continue
        if c == '"':
            j = _skip_dquote(src, j, spans)
            continue
        if c == "`":
            j = _backtick(src, j, spans) + 1
            continue
        if not arithmetic and j > k and src.startswith("((", j):
            j = _match_paren(src, j, spans) + 1  # arithmetic, as in (( x = 1 << 2 ))
            continue
        if c == "#" and src[j - 1] in " \t\n;&|(":
            e = src.find("\n", j)
            j = len(src) if e < 0 else e
            continue
        if not arithmetic and src.startswith("<<", j) and not src.startswith("<<<", j):
            strip_tabs = src.startswith("<<-", j)
            op_end = j + 2 + strip_tabs
            if _heredoc_at(src, j, op_end):
                quoted = _delim_quoted(src, op_end)
                delim, j = _read_delim(src, op_end)
                pending.append((delim, strip_tabs, None, quoted))
                continue
            if spans is not None:
                spans.append(DESYNC)
        if c == "\n" and pending:
            j = _skip_heredocs(src, j + 1, pending, spans=spans)
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return j
        j += 1
    raise ParseError("an unclosed $(...)")


def tokenize(src: str, subs: List[Tuple[str, int]], bodies: Optional[Dict[int, str]] = None,
             spans: Optional[List[Tuple[int, int]]] = None,
             body_spans: Optional[Dict[int, List[Tuple[int, int]]]] = None) -> List[Tuple[str, str]]:
    """Split a command into ("word", text) and ("op", operator) tokens.

    Quotes are removed from words, comments dropped and heredoc bodies skipped,
    also inside $(...), backticks and ${...}. A << is a heredoc only when
    _heredoc_at says so and it is outside (( )). The text of each $(...), backtick, <(...) or >(...)
    substitution is added to ``subs``, with the index of the token it is part of,
    so the caller checks it as a command too; so is each substitution in a heredoc
    body whose delimiter is not quoted, under the delimiter's token index. With
    ``bodies``, each heredoc body is stored under the token index of its
    delimiter; with ``spans``, the range of each heredoc body that is removed from
    the fail-closed count is added to it (see _skip_heredocs and DESYNC), and
    with ``body_spans``, that range of each body of ``src`` itself, by token index.
    """
    toks: List[Tuple[str, str]] = []
    word: List[str] = []
    in_word = False
    want_delim: List[Tuple[bool, bool]] = []  # (strip tabs, delimiter quoted) of each << waiting for it
    heredocs: List[Tuple[str, bool, Optional[int], bool]] = []
    arith_end = -1  # the end of an arithmetic (( )) command, which has no heredocs
    i, n = 0, len(src)

    def end_word() -> None:
        nonlocal word, in_word
        if in_word:
            value = "".join(word)
            toks.append(("word", value))
            if want_delim:
                strip_tabs, quoted = want_delim.pop()
                heredocs.append((value, strip_tabs, len(toks) - 1, quoted))
        word, in_word = [], False

    def script_word(start: int, end: int) -> None:
        """Add the heredoc bodies of a single-quoted script to ``spans`` (see _script_spans): the
        text src[start:end] is a whole word after only plain words of its command, as in
        bash -c '...', eval '...' or ssh host '...'. A double-quoted word is left out, since the
        outer shell expands it first."""
        if spans is None or "<<" not in src[start:end] or (end + 1 < n and src[end + 1] not in " \t\r\n;&|()<>"):
            return
        k = len(toks)
        while k > 0 and toks[k - 1][0] == "word":
            k -= 1
        if all(PLAIN_WORD_RE.match(v) and v != "let" for _, v in toks[k:]):
            _script_spans(src, start, end, spans)

    def substitution(i: int) -> int:
        if src[i] in "$<>":
            e = _match_paren(src, i + 1, spans)
            if src[i] == "$" and _arithmetic(src, i, e):
                subs.extend((t, len(toks)) for t in _body_subs(src[i + 3:e - 1])[0])
            else:
                subs.append((src[i + 2:e], len(toks)))
        else:
            e = _backtick(src, i, spans)
            subs.append((_unescape_backticks(src[i + 1:e]), len(toks)))
        word.append(src[i:e + 1])
        return e + 1

    while i < n:
        c = src[i]
        if c == "\\":
            if src.startswith("\\\n", i):
                i += 2
                continue
            word.append(src[i + 1:i + 2])
            in_word = True
            i += 2
        elif c == "'":
            e = _close(src, i, "'")
            if not in_word:
                script_word(i + 1, e)
            word.append(src[i + 1:e])
            in_word = True
            i = e + 1
        elif c == '"':
            in_word = True
            i += 1
            while True:
                if i >= n:
                    raise ParseError('an unbalanced "')
                d = src[i]
                if d == '"':
                    i += 1
                    break
                if d == "\\" and i + 1 < n and src[i + 1] in '$`"\\\n':
                    word.append("" if src[i + 1] == "\n" else src[i + 1])
                    i += 2
                elif src.startswith("$(", i) or d == "`":
                    i = substitution(i)
                else:
                    word.append(d)
                    i += 1
        elif src.startswith("$(", i) or c == "`" or (src.startswith(("<(", ">("), i) and not in_word):
            i = substitution(i)
            in_word = True
        elif src.startswith("${", i):
            e = _close(src, i, "}")
            _inner_spans(src, i + 2, e, spans)
            word.append(src[i:e + 1])
            in_word = True
            i = e + 1
        elif c in " \t\r":
            end_word()
            i += 1
        elif c == "#" and not in_word:
            e = src.find("\n", i)
            i = n if e < 0 else e
        else:
            op = next((o for o in OPS if src.startswith(o, i)), None)
            if op is None:
                word.append(c)
                in_word = True
                i += 1
                continue
            if op[0] in "<>" and in_word and "".join(word).isdigit():
                word, in_word = [], False  # a file descriptor, as in 2>&1
            end_word()
            if op == "(" and i > arith_end and src.startswith("((", i):
                arith_end = _match_paren(src, i, spans)
            toks.append(("op", op))
            i += len(op)
            if op in ("<<", "<<-") and i > arith_end:
                if _heredoc_at(src, i - len(op), i):
                    want_delim.append((op == "<<-", _delim_quoted(src, i)))
                elif spans is not None:
                    spans.append(DESYNC)
            elif op == "\n" and heredocs:
                i = _skip_heredocs(src, i, heredocs, bodies, spans, body_spans, subs)
    end_word()
    return toks


class Segment:
    """One simple command: its words, the files it writes by redirect, its directory when known,
    the range of token indexes it spans, and the heredoc and here-string texts on its standard input.

    ``idx`` holds the token index of each word, ``stdin_at`` the token indexes of its ``<``
    redirect targets and ``heredoc_at`` those of its heredoc delimiters. ``feed`` is the index of the first segment of the pipeline whose output may
    reach its standard input, or None: the pipeline before a pipe into it, or into the subshell,
    { ...; } group, if, loop or case it is in, each of which counts as one command of a pipeline."""

    def __init__(self, words: List[str], writes: List[str], cwd: Optional[str], first: int, last: int,
                 stdin: Optional[List[str]] = None, idx: Optional[List[int]] = None,
                 stdin_at: Optional[List[int]] = None, feed: Optional[int] = None,
                 heredoc_at: Optional[List[int]] = None) -> None:
        self.words, self.writes, self.cwd, self.first, self.last = words, writes, cwd, first, last
        self.stdin, self.idx, self.stdin_at, self.feed = stdin or [], idx or [], stdin_at or [], feed
        self.heredoc_at = heredoc_at or []


# Words that open a compound command when they start a command, and the openers each closing word
# closes; a closing word that does not match the innermost open group is ignored.
GROUP_OPEN = {"{", "if", "while", "until", "for", "select", "case"}
CLOSES = {"}": {"{"}, "fi": {"if"}, "done": {"while", "until", "for", "select"}, "esac": {"case"}}


def segments(toks: List[Tuple[str, str]], cwd: Optional[str], bodies: Optional[Dict[int, str]] = None) -> List[Segment]:
    out: List[Segment] = []
    stack: List[Optional[str]] = []
    # Each open group: the pipeline start and feed outside it, and its opener. pipe_start is the
    # first segment of the current pipeline, feed the standard input source of the innermost open
    # group (see Segment), and seg_feed that of the segment being read.
    groups: List[Tuple[int, Optional[int], str]] = []
    words: List[str] = []
    idx: List[int] = []
    writes: List[str] = []
    stdin: List[str] = []
    stdin_at: List[int] = []
    heredoc_at: List[int] = []
    first = 0
    pipe_start = 0
    feed: Optional[int] = None
    seg_feed: Optional[int] = None
    i = 0

    def flush(last: int) -> None:
        nonlocal words, idx, writes, stdin, stdin_at, heredoc_at, cwd
        if words or writes or stdin or stdin_at:
            out.append(Segment(words, writes, cwd, first, last, stdin, idx, stdin_at, seg_feed, heredoc_at))
            cwd = _after_cd(words, cwd)
        words, idx, writes, stdin, stdin_at, heredoc_at = [], [], [], [], [], []

    def open_group(opener: str) -> None:
        nonlocal pipe_start, feed
        groups.append((pipe_start, feed, opener))
        feed, pipe_start = seg_feed, len(out)  # the group reads what its own standard input reads

    while i < len(toks):
        kind, value = toks[i]
        if (kind, value) == ("op", "\n") and _after_pipe(toks, i):
            first = i + 1  # the pipeline goes on after a newline (or a comment) that follows |
        elif kind == "op" and value in SEPARATORS:
            flush(i - 1)
            first = i + 1
            if value in PIPES:
                seg_feed = pipe_start
            elif value == "(":
                stack.append(cwd)
                open_group("(")
            elif value == ")":
                if groups and groups[-1][2] == "(":  # otherwise the end of a case pattern
                    cwd = stack.pop() if stack else cwd
                    pipe_start, feed, _ = groups.pop()
                seg_feed = feed
            else:
                pipe_start, seg_feed = len(out), feed
        elif kind == "op":  # a redirect and its target
            target = toks[i + 1][1] if i + 1 < len(toks) and toks[i + 1][0] == "word" else ""
            if value in WRITE_REDIRECTS and target:
                writes.append(target)
            elif value == "<<<" and target:
                stdin.append(target)
            elif value in ("<<", "<<-") and target:
                stdin.append((bodies or {}).get(i + 1, ""))
                heredoc_at.append(i + 1)
            elif value == "<" and target:
                stdin_at.append(i + 1)
            i += 1 if target else 0
        else:
            if all(w in PREFIX_WORDS or w in GROUP_OPEN for w in words):
                if value in GROUP_OPEN:
                    open_group(value)
                elif value in CLOSES and groups and groups[-1][2] in CLOSES[value]:
                    pipe_start, feed, _ = groups.pop()
            words.append(value)
            idx.append(i)
        i += 1
    flush(len(toks) - 1)
    return out


def _after_pipe(toks: List[Tuple[str, str]], i: int) -> bool:
    """Whether the newline token at toks[i] follows a pipe, with only newlines between them."""
    k = i - 1
    while k >= 0 and toks[k] == ("op", "\n"):
        k -= 1
    return k >= 0 and toks[k][0] == "op" and toks[k][1] in PIPES


def _after_cd(words: List[str], cwd: Optional[str]) -> Optional[str]:
    if not words or words[0] not in ("cd", "pushd", "popd"):
        return cwd
    args = [w for w in words[1:] if w != "--"]
    if words[0] == "popd" or not args or args[0] == "-" or "$" in args[0] or "`" in args[0]:
        return None
    target = os.path.expanduser(args[0])
    if os.path.isabs(target):
        return os.path.normpath(target)
    return os.path.normpath(os.path.join(cwd, target)) if cwd else None


def _resolve(path: str, cwd: Optional[str]) -> Optional[str]:
    p = os.path.expanduser(path)
    if not os.path.isabs(p):
        if not cwd:
            return None
        p = os.path.join(cwd, p)
    return os.path.normpath(p)


def strip_heredoc_bodies(src: str, spans: Optional[List[Tuple[int, int]]]) -> str:
    """The command without its heredoc bodies, for the fail-closed count.

    ``spans`` are the bodies that the tokenizer skipped when analyze read the command, also
    inside $(...), backticks and ${...}, so the count and the parser agree on where each body
    ends. Line continuations are joined only afterwards: a body line that ends in a backslash does
    not continue into the delimiter line. When the command could not be parsed (None), or a <<
    was not read as a heredoc (DESYNC), nothing is removed.
    """
    if spans is None or DESYNC in spans:
        return src
    out: List[str] = []
    j = 0
    for start, end in sorted(spans):
        if start >= j:
            out.append(src[j:start])
            j = end
    out.append(src[j:])
    return "".join(out)


# ---------------------------------------------------------------- gh commands

PREFIX_WORDS = {"command", "builtin", "exec", "nohup", "!", "{", "}", "then", "do", "else", "if", "elif",
                "while", "until"}
# Prefix commands whose options are skipped; the options listed take a value.
PREFIX_COMMANDS = {"env": {"-u", "-C", "-S"}, "sudo": {"-u", "-g", "-C"}, "nice": {"-n"}, "time": {"-f", "-o"},
                   "caffeinate": {"-t", "-w"}, "timeout": {"-s", "-k"}}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "mksh", "fish"}
EXEC_WRAPPERS = {"xargs", "find", "parallel"}
ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
# (group, subcommand) -> (KIND, the post is a progress comment, takes --title)
GH_TEXT = {
    ("issue", "create"): ("issue", True, True), ("issue", "new"): ("issue", True, True),
    ("issue", "edit"): ("issue", True, True),
    ("issue", "comment"): ("comment", True, False),
    ("pr", "create"): ("pr", True, True), ("pr", "new"): ("pr", True, True), ("pr", "edit"): ("pr", True, True),
    ("pr", "comment"): ("comment", True, False),
    ("pr", "review"): ("comment", False, False),
}
GH_CLOSE = {("issue", "close"), ("issue", "reopen"), ("pr", "close"), ("pr", "reopen")}
API_VALUE_FLAGS = (("--method", "-X"), ("--raw-field", "-f"), ("--field", "-F"), ("--input", None),
                   ("--header", "-H"), ("--jq", "-q"), ("--template", "-t"), ("--cache", None),
                   ("--preview", "-p"), ("--hostname", None))
TEXT_ENDPOINT_RE = re.compile(r"(?:^|/)(?:issues|pulls|comments|reviews)(?:/|$)")
ISSUE_ENDPOINT_RE = re.compile(r"(?:^|/)issues(?:/(\d+))?$")
ISSUE_THREAD_RE = re.compile(r"(?:^|/)issues/(\d+)(?:/comments)?$")
PR_ENDPOINT_RE = re.compile(r"(?:^|/)pulls(?:/\d+)?$")
TARGET_RE = re.compile(r"^#?(\d+)$|/issues/(\d+)(?:[/#?].*)?$")


class Job:
    """One text to lint: a body file (path) or a title (text)."""

    def __init__(self, kind: str, label: str, path: Optional[Path] = None, text: Optional[str] = None,
                 no_status: bool = False, closes: bool = False, target: Optional[str] = None,
                 issue_post: bool = False) -> None:
        self.kind, self.label, self.path, self.text = kind, label, path, text
        self.no_status, self.closes, self.target, self.issue_post = no_status, closes, target, issue_post


class Result:
    def __init__(self) -> None:
        self.problems: List[str] = []
        self.jobs: List[Job] = []
        self.closed: List[Optional[str]] = []  # issues the command closes; None when the number is unknown
        self.found = 0  # gh commands with a body, comment or title that the parser found
        self.spans: Optional[List[Tuple[int, int]]] = None  # heredoc bodies in the whole command
        self.held: Dict[str, bool] = {}  # _holds_post by text, within one run


def strip_prefixes(words: List[str]) -> List[str]:
    """Drop assignments, keywords and prefix commands such as env, time or timeout before the command."""
    words = list(words)
    while words:
        w = words[0]
        if ASSIGN_RE.match(w) or w in PREFIX_WORDS:
            words.pop(0)
        elif w in PREFIX_COMMANDS:
            takes_value = PREFIX_COMMANDS[words.pop(0)]
            while words and (words[0].startswith("-") or (w == "env" and ASSIGN_RE.match(words[0]))):
                flag = words.pop(0)
                if flag in takes_value and words:
                    words.pop(0)
            if w == "timeout" and words:
                words.pop(0)  # the duration
        else:
            break
    return words


def _flag(words: List[str], i: int, long: str, short: Optional[str]) -> Tuple[bool, Optional[str], int]:
    """Whether words[i] is the flag, its value (None when missing), and the index after it."""
    w = words[i]
    if w == long or (short and w == short):
        return True, (words[i + 1] if i + 1 < len(words) else None), i + 2
    if w.startswith(long + "="):
        return True, w[len(long) + 1:], i + 1
    if short and w.startswith(short) and len(w) > 2 and not w.startswith("--"):
        v = w[2:]
        return True, v[1:] if v.startswith("=") else v, i + 1
    return False, None, i + 1


def _writes(seg: Segment) -> List[str]:
    """Files a segment may write: redirect targets, and the arguments of tee, cp, mv and sed -i."""
    out = list(seg.writes)
    words = strip_prefixes(seg.words)
    if words and os.path.basename(words[0]) in ("tee", "cp", "mv", "install", "ln", "rsync", "dd", "sed", "perl"):
        if os.path.basename(words[0]) not in ("sed", "perl") or any(re.match(r"^-[A-Za-z]*i", w) for w in words[1:]):
            out += [w[3:] if w.startswith("of=") else w for w in words[1:]]
    return out


def _body_file(label: str, path: Optional[str], job: Job, seg: Segment, earlier: List[Segment], res: Result) -> None:
    if not path:
        res.problems.append(f"`{label}` names no file after its flag")
    elif path in ("-", "/dev/stdin"):
        res.problems.append(f"`{label}` reads the body from stdin, which the hook cannot check; pass a file path")
    elif "$" in path or "`" in path:
        res.problems.append(f"`{label}` names the body file through a variable (`{path}`); write the path out")
    else:
        full = _resolve(path, seg.cwd)
        if full is None:
            res.problems.append(f"`{label}` names the body file `{path}` relative to a directory the hook cannot "
                                "tell; use an absolute path")
        elif any(full == _resolve(w, s.cwd) for s in earlier for w in _writes(s)):
            res.problems.append(f"`{label}` posts `{path}`, which the same command writes first. The hook checks "
                                "the file before the command runs: " + HINT.format(kind=job.kind))
        elif not os.path.isfile(full):
            res.problems.append(f"`{label}` names the body file `{path}`, which does not exist yet. The hook checks "
                                "the file before the command runs: " + HINT.format(kind=job.kind))
        else:
            job.path = Path(full)
            res.jobs.append(job)


def _title(label: str, text: Optional[str], res: Result) -> None:
    if text is None:
        res.problems.append(f"`{label}` names no title after its flag")
    elif "$" in text or "`" in text:
        res.problems.append(f"`{label}` names the title through a variable or substitution, which the hook "
                            "cannot check; write the title out")
    else:
        res.jobs.append(Job("title", label, text=text))


def _target(rest: List[str]) -> Optional[str]:
    """The issue number a gh issue command acts on: a number, #N, or an issue URL."""
    for w in rest:
        m = TARGET_RE.search(w)
        if m:
            return m.group(1) or m.group(2)
    return None


def check_gh_text(group: str, sub: str, rest: List[str], seg: Segment, earlier: List[Segment],
                  label: str, res: Result) -> None:
    kind, progress, takes_title = GH_TEXT[(group, sub)]
    target = _target(rest) if group == "issue" else None
    issue_post = group == "issue" and sub in ("comment", "edit")
    seen = False
    i = 0
    while i < len(rest) and rest[i] != "--":
        hit, val, nxt = _flag(rest, i, "--body-file", "-F")
        if hit:
            seen = True
            _body_file(label, val, Job(kind, label, no_status=not progress, target=target, issue_post=issue_post),
                       seg, earlier, res)
            i = nxt
            continue
        hit, _, nxt = _flag(rest, i, "--body", "-b")
        if hit:
            seen = True
            res.problems.append(f"`{label}` passes the body inline; " + HINT.format(kind=kind))
            i = nxt
            continue
        if takes_title:
            hit, val, nxt = _flag(rest, i, "--title", "-t")
            if hit:
                seen = True
                _title(label, val, res)
                i = nxt
                continue
        i += 1
    res.found += seen


def check_gh_close(group: str, sub: str, rest: List[str], label: str, res: Result) -> None:
    if (group, sub) == ("issue", "close"):
        res.closed.append(_target(rest))
    i = 0
    while i < len(rest) and rest[i] != "--":
        hit, _, nxt = _flag(rest, i, "--comment", "-c")
        if hit:
            res.found += 1
            res.problems.append(
                f"`{label}` passes a comment inline, which the hook cannot check. Post the comment first with "
                f"`gh {group} comment <N> --body-file <file>`, after `make post-lint FILE=<file> KIND=comment"
                f"{' CLOSES=1' if sub == 'close' and group == 'issue' else ''}`, then run `gh {group} {sub}` without it")
            return
        i = nxt


def check_gh_api(rest: List[str], seg: Segment, earlier: List[Segment], label: str, res: Result) -> None:
    method, endpoint, input_file = None, None, None
    fields: List[Tuple[str, str]] = []
    i = 0
    while i < len(rest):
        for long, short in API_VALUE_FLAGS:
            hit, val, nxt = _flag(rest, i, long, short)
            if hit:
                if long == "--method" and val:
                    method = val.upper()
                elif long in ("--raw-field", "--field") and val is not None:
                    fields.append((long, val))
                elif long == "--input":
                    input_file = val
                i = nxt
                break
        else:
            if not rest[i].startswith("-") and endpoint is None:
                endpoint = rest[i]
            i += 1
    if method is None:
        method = "POST" if fields or input_file else "GET"
    if method not in ("POST", "PATCH", "PUT") or not endpoint:
        return
    path = endpoint.split("?", 1)[0].strip("/")
    if not TEXT_ENDPOINT_RE.search(path):
        return
    issue = ISSUE_ENDPOINT_RE.search(path)
    kind = "issue" if issue else "pr" if PR_ENDPOINT_RE.search(path) else "comment"
    thread = ISSUE_THREAD_RE.search(path)
    target = thread.group(1) if thread else None
    closes = kind == "issue" and any(kv == "state=closed" for _, kv in fields)
    if closes:
        res.closed.append(target)
    seen = False
    for flag, kv in fields:
        key, _, value = kv.partition("=")
        if key == "title":
            seen = True
            if flag == "--field" and value.startswith("@"):
                _body_file(label, value[1:], Job("title", label), seg, earlier, res)
            else:
                _title(label, value, res)
        elif key == "body":
            seen = True
            if flag == "--field" and value.startswith("@"):
                _body_file(label, value[1:], Job(kind, label, closes=closes, target=target, issue_post=bool(thread)),
                           seg, earlier, res)
            else:
                res.problems.append(f"`{label}` passes the body inline; " + HINT.format(kind=kind))
    res.found += seen
    if input_file:
        full = _resolve(input_file, seg.cwd) if input_file not in ("-", "/dev/stdin") else None
        try:
            data = json.loads(Path(full).read_text(encoding="utf-8")) if full else None
        except (OSError, ValueError):
            data = None
        if not isinstance(data, dict) or "body" in data or "title" in data:
            res.problems.append(f"`{label}` may send a body or title in its --input, which the hook cannot check; "
                                + HINT.format(kind=kind))


def _label(words: List[str]) -> str:
    shown = " ".join(w if len(w) <= 40 else w[:37] + "..." for w in words[:4])
    return shown + (" ..." if len(words) > 4 else "")


def _gh_group(words: List[str]) -> Tuple[Optional[str], Optional[str], List[str]]:
    """gh's command group, its subcommand, and the words after them (``api`` has no subcommand)."""
    names: List[str] = []
    i = 1
    while i < len(words) and len(names) < 2:
        w = words[i]
        if w in ("-R", "--repo"):
            i += 2
            continue
        i += 1
        if not w.startswith("-"):
            names.append(w)
            if w == "api" and len(names) == 1:
                return "api", None, words[i:]
    return (names[0] if names else None, names[1] if len(names) > 1 else None, words[i:])


STDIN_PATHS = {"-", "/dev/stdin", "/dev/fd/0", "/proc/self/fd/0"}
# Shell options that take a value, as in bash -o pipefail or bash -O extglob.
SHELL_VALUE_LONG = {"--rcfile", "--init-file", "--init-command"}


def _shell_script(words: List[str]) -> Tuple[Optional[int], bool, Optional[int]]:
    """For a shell call: the index of its -c script, or None; whether it reads its script from
    standard input; and the index of its script argument, or None. Options are skipped up to the
    first other word or --; -o, +o, -O and +O take a value. With -c, the script is the first word
    after the options, as in bash -e -c 'cmd'."""
    i, c_flag, s_flag = 1, False, False
    while i < len(words):
        w = words[i]
        if w == "--":
            i += 1
            break
        if w.startswith("--"):
            i += 2 if w in SHELL_VALUE_LONG else 1
        elif len(w) > 1 and w[0] in "-+":
            c_flag = c_flag or (w[0] == "-" and "c" in w[1:])
            s_flag = s_flag or (w[0] == "-" and "s" in w[1:])
            i += 1 + sum(w[1:].count(ch) for ch in "oO")
        else:
            break
    if c_flag:
        return (i if i < len(words) else None), False, None
    if s_flag or i >= len(words):
        return None, True, None
    return None, words[i] in STDIN_PATHS, i


def _shell_call(words: List[str]) -> Optional[Tuple[Optional[int], bool, Optional[int]]]:
    """For a shell, source or . call, what _shell_script returns; None for any other command."""
    cmd = os.path.basename(words[0])
    if cmd in SHELLS:
        return _shell_script(words)
    if cmd in ("source", "."):
        script = 1 if len(words) > 1 else None
        return None, script is None or words[1] in STDIN_PATHS, script
    return None


def _fed_heredocs(segs: List[Segment]) -> set:
    """The token indexes of the heredocs that a shell reads as its script: on a shell, source or .
    that reads its standard input, or on an earlier command of a pipeline into one."""
    fed: set = set()
    for k, seg in enumerate(segs):
        words = strip_prefixes(seg.words)
        call = _shell_call(words) if words else None
        if call and call[0] is None and call[1]:
            fed.update(seg.heredoc_at)
            for s in segs[seg.feed:k] if seg.feed is not None else []:
                fed.update(s.heredoc_at)
    return fed


def _holds_post(text: str, cwd: Optional[str], depth: int, earlier: List[Segment], res: Result) -> bool:
    """Whether text that a shell runs holds a gh post. The answer depends only on the text (a post
    the parser finds is a job or a problem either way), so it is cached in ``res.held``."""
    if text not in res.held:
        inner = Result()
        inner.held = res.held
        analyze(text, cwd, inner, depth + 1, earlier)
        res.held[text] = bool(inner.found or inner.jobs or inner.problems or RAW_POST_RE.search(_join(text)))
    return res.held[text]


def _texts_at(subs: List[Tuple[str, int]], at: set) -> frozenset:
    """The texts of the substitutions in the tokens at the indexes ``at``."""
    return frozenset(text for text, pos in subs if pos in at)


def _runs_post(words: List[str], texts: List[str], at: set, subs: List[Tuple[str, int]], cwd: Optional[str],
               depth: int, earlier: List[Segment], res: Result) -> None:
    """Block when a shell runs text that holds a gh post: the heredoc and here-string ``texts``,
    or the output of a substitution in the tokens at the indexes ``at``, which the shell runs as
    code, as in eval "$(cat <<'EOF' ... EOF)". The output of a substitution may be its heredoc."""
    texts = texts + sorted(_texts_at(subs, at))
    if any(_holds_post(text, cwd, depth, earlier, res) for text in texts):
        res.found += 1
        res.problems.append(f"`{_label(words)}` runs a heredoc or here-string, or the output of a substitution, "
                            "whose text holds a gh post, which the hook does not check; run the gh command directly")


def analyze(command: str, cwd: Optional[str], res: Result, depth: int = 0,
            earlier: Optional[List[Segment]] = None, skip: frozenset = frozenset()) -> None:
    """Add the problems and lint jobs of the gh posts in ``command`` to ``res``.

    ``earlier`` holds the segments of outer commands that run before this one, so a file they
    write still counts as written by the same command. ``skip`` holds substitution texts that the
    caller analyzes itself, as for the script of bash -c or the words of eval, so they are not
    analyzed, and their posts not counted, twice. At depth 0, the heredoc bodies that the
    tokenizer skipped are stored in ``res.spans``.
    """
    earlier = earlier or []
    if not GH_WORD_RE.search(command):
        return
    if depth > MAX_DEPTH:
        if MAYBE_POST_RE.search(_join(command)):
            res.problems.append("the command nests too deeply for the hook to check and may post; run gh on its own")
        return
    subs: List[Tuple[str, int]] = []
    bodies: Dict[int, str] = {}
    spans: List[Tuple[int, int]] = []
    try:
        segs = segments(tokenize(command, subs, bodies, spans if depth == 0 else None), cwd, bodies)
    except ParseError as e:
        if MAYBE_POST_RE.search(_join(command)):
            res.problems.append(f"the hook could not parse the command ({e}), and it may post to GitHub; "
                                "write the gh call and its body file as plain words")
        return
    if depth == 0:
        res.spans = spans
    # Text that a shell runs, checked after the substitutions below: (words, heredoc and
    # here-string texts, token indexes whose substitution output it runs, cwd, earlier segments).
    runs: List[Tuple[List[str], List[str], set, Optional[str], List[Segment]]] = []
    for k, seg in enumerate(segs):
        prior = earlier + segs[:k]
        words = strip_prefixes(seg.words)
        if not words:
            continue
        idx = seg.idx[len(seg.words) - len(words):]  # the token index of each word in words
        cmd = os.path.basename(words[0])
        call = _shell_call(words)
        if call:
            c_at, reads_stdin, script = call
            if c_at is not None:
                runs.append((words, [], {idx[c_at]}, seg.cwd, prior))
                analyze(words[c_at], seg.cwd, res, depth + 1, prior, _texts_at(subs, {idx[c_at]}))
                continue
            # The shell runs its script argument, whose text a <(...) substitution makes, or its
            # standard input: a heredoc, a here-string or a < <(...) redirect on it, or what the
            # earlier commands of its pipeline write.
            texts: List[str] = []
            at = {idx[script]} if script is not None else set()
            if reads_stdin:
                texts += seg.stdin
                at.update(seg.stdin_at)
                if seg.feed is not None:
                    for s in segs[seg.feed:k]:
                        texts += s.stdin
                        at.update(range(s.first, s.last + 1))
            runs.append((words, texts, at, seg.cwd, prior))
            continue
        if cmd == "eval":
            runs.append((words, [], set(idx[1:]), seg.cwd, prior))
            analyze(" ".join(words[1:]), seg.cwd, res, depth + 1, prior, _texts_at(subs, set(idx[1:])))
            continue
        if cmd in EXEC_WRAPPERS:
            gh_at = next((j for j, w in enumerate(words) if os.path.basename(w) == "gh"), None)
            if gh_at is not None and gh_at + 1 < len(words) and words[gh_at + 1] in ("issue", "pr", "api"):
                res.found += 1
                res.problems.append(f"`{_label(words)}` runs gh through {cmd}, which adds arguments the hook "
                                    "cannot see; run gh directly")
            continue
        if cmd != "gh":
            continue
        group, sub, rest = _gh_group(words)
        label = _label(words)
        if (group, sub) in GH_CLOSE:
            check_gh_close(group, sub, rest, label, res)
        elif (group, sub) in GH_TEXT:
            check_gh_text(group, sub, rest, seg, prior, label, res)
        elif group == "api":
            check_gh_api(rest, seg, prior, label, res)
    for text, pos in subs:
        if text in skip:
            continue
        # A substitution runs inside its segment: the earlier segments, and that segment's own
        # redirects, count as writing first.
        k = max([j for j, s in enumerate(segs) if s.first <= pos] or [0])
        owner = segs[k] if segs else None
        before = (res.found, len(res.jobs), len(res.problems))
        analyze(text, owner.cwd if owner else cwd, res, depth + 1, earlier + segs[:k + 1])
        # What this analysis found also answers _holds_post for the text, so it is not analyzed again.
        res.held.setdefault(text, before != (res.found, len(res.jobs), len(res.problems))
                            or bool(RAW_POST_RE.search(_join(text))))
    for words, texts, at, run_cwd, prior in runs:
        _runs_post(words, texts, at, subs, run_cwd, depth, prior, res)


# ---------------------------------------------------------------- linting and entry point

def make_lint(job: Job) -> Optional[str]:
    """None when `make post-lint` passes the job's text; otherwise what to tell the agent."""
    tmp = None
    if job.path is None:
        fd, tmp = tempfile.mkstemp(prefix="post-lint-title-", suffix=".txt")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write((job.text or "") + "\n")
    path = job.path or Path(tmp or "")
    args = ["make", "-s", "--no-print-directory", "-C", str(REPO_ROOT), "post-lint", f"FILE={path}", f"KIND={job.kind}"]
    args += (["CLOSES=1"] if job.closes else []) + (["NO_STATUS=1"] if job.no_status else [])
    shown = " ".join(["make post-lint"] + args[6:]) if job.path else f"the title of `{job.label}`"
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=LINT_TIMEOUT)
    except subprocess.TimeoutExpired:
        return f"post-lint could not run: {shown} did not finish in {LINT_TIMEOUT} seconds"
    except OSError as e:
        return f"post-lint could not run: {e}"
    finally:
        if tmp:
            os.unlink(tmp)
    if r.returncode == 0:
        return None
    lines = [ln for ln in (r.stdout + r.stderr).splitlines()
             if ln.strip() and not re.match(r"^g?make(\[\d+\])?: \*\*\*", ln)]
    return f"{shown} failed:\n" + ("\n".join(lines) or f"(exit status {r.returncode}, no output)")


def run_hook(raw: str, lint: Optional[Callable[[Job], Optional[str]]] = None) -> Tuple[int, str]:
    """Exit status and stderr text for one hook input."""
    lint = lint or make_lint
    try:
        data = json.loads(raw)
    except ValueError:
        return (BLOCK, "post-lint hook: the hook input is not JSON and may hold a gh post; blocked.\n") \
            if MAYBE_POST_RE.search(raw) else (ALLOW, "")
    if not isinstance(data, dict) or data.get("tool_name") != "Bash":
        return ALLOW, ""
    command = (data.get("tool_input") or {}).get("command") or ""
    if not isinstance(command, str) or not GH_WORD_RE.search(command):
        return ALLOW, ""
    res = Result()
    analyze(command, data.get("cwd") or None, res)
    if not res.problems and len(RAW_POST_RE.findall(_join(strip_heredoc_bodies(command, res.spans)))) > res.found:
        res.problems.append(
            "the command has `gh` with a posting subcommand and a body, comment or title that the hook could not "
            "match to a gh command it checked, as with gh behind a wrapper the hook does not know, in a variable, "
            "or inside quoted text. Run gh directly; to write text that mentions such a command, put it in a file "
            "or a heredoc")
    messages = list(res.problems)
    if not messages:
        for job in res.jobs:
            if job.issue_post and res.closed and (job.target is None or None in res.closed or job.target in res.closed):
                job.closes = True
        messages = [m for m in (lint(job) for job in res.jobs) if m]
    if not messages:
        return ALLOW, ""
    head = 'post-lint hook blocked this command ("Posting From the Command Line" in docs/issue-comments.md):\n'
    return BLOCK, head + "\n".join(f"- {m}" for m in messages) + "\n"


def decide_safely(raw: str) -> Tuple[int, str]:
    """run_hook, except that a crash blocks a command that may post instead of letting it through."""
    try:
        return run_hook(raw)
    except Exception as e:  # Claude Code lets a call through when its hook crashes
        try:
            command = json.loads(raw)["tool_input"]["command"]
        except Exception:
            command = raw
        if isinstance(command, str) and (MAYBE_POST_RE.search(_join(command)) or RAW_POST_RE.search(_join(command))):
            return BLOCK, f"post-lint hook failed ({type(e).__name__}: {e}); the command may post, so it was blocked.\n"
        return ALLOW, ""


def main() -> int:
    code, err = decide_safely(sys.stdin.read())
    if err:
        sys.stderr.write(err)
    return code


if __name__ == "__main__":
    sys.exit(main())

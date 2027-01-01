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

Commands chained with &&, ||, ;, | or newlines, subshells, $(...) and backtick
substitutions, bash -c scripts and eval are each checked, with the files that
earlier parts of the outer command write. Heredoc bodies and quoted text are
not commands, except a heredoc or here-string that a shell runs as its script
(no -c and no script argument, or -s; directly or through a pipe, as in
bash <<'EOF' or cat <<'EOF' | bash): such a call is blocked when that text
holds a gh post. A body the hook cannot check is blocked: a body file that does
not exist yet or that an earlier part of the same command writes (the hook runs
before the command), a body read from stdin or named through a variable, a
title named through a variable, gh run through xargs, find -exec or parallel,
and a command it cannot parse that has gh issue, gh pr or gh api in command
position. As a last check, the hook fails closed: when the command, outside
heredoc bodies and with backslash line continuations joined, has gh followed by a posting subcommand and a body, comment or
title flag more often than the parser found such gh commands, as with gh behind
a wrapper it does not know or inside quoted text, the call is blocked. When the
hook itself fails, it blocks a command that may post and lets any other through.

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
HEREDOC_LINE_RE = re.compile(r"(?<!<)<<(-?)[ \t]*(['\"]?)\\?([A-Za-z_][\w.-]*)\2")


def _join(text: str) -> str:
    """The text with backslash-newline line continuations removed, as the shell reads it."""
    return text.replace("\\\n", "")


HINT = ("write the body to a file, run `make post-lint FILE=<file> KIND={kind}` on it, and post it in a "
        "separate command with `--body-file <file>` (gh api: `-F body=@<file>`)")


class ParseError(Exception):
    pass


# ---------------------------------------------------------------- shell tokenizer

OPS = ("<<-", "<<<", "&&", "||", ";;", ">>", "<<", ">&", "<&", "&>", ">|",
       ";", "&", "|", "(", ")", "<", ">", "\n")
SEPARATORS = {"&&", "||", ";", ";;", "&", "|", "\n", "(", ")"}
WRITE_REDIRECTS = {">", ">>", "&>", ">|"}
HEREDOC_RE = re.compile(r"<<(-?)[ \t]*(?:'([^'\n]*)'|\"([^\"\n]*)\"|\\?([^\s;&|<>()'\"]+))")


def _skip_heredocs(src: str, j: int, pending: List[Tuple], bodies: Optional[Dict[int, str]] = None) -> int:
    """Index after the heredoc bodies that start at src[j], just after a newline.

    ``pending`` holds (delimiter, strip tabs) or (delimiter, strip tabs, token index); with
    ``bodies``, each body is stored under its delimiter's token index.
    """
    for entry in pending:
        delim, strip_tabs = entry[0], entry[1]
        lines: List[str] = []
        while j < len(src):
            e = src.find("\n", j)
            line, j = (src[j:], len(src)) if e < 0 else (src[j:e], e + 1)
            if (line.lstrip("\t") if strip_tabs else line) == delim:
                break
            lines.append(line)
        if bodies is not None and len(entry) > 2:
            bodies[entry[2]] = "\n".join(lines)
    pending.clear()
    return j


def _close(src: str, j: int, ch: str) -> int:
    e = src.find(ch, j + 1)
    if e < 0:
        raise ParseError(f"an unbalanced {ch}")
    return e


def _skip_dquote(src: str, j: int) -> int:
    """Index after the double-quoted string that opens at src[j]."""
    j += 1
    while j < len(src):
        c = src[j]
        if c == "\\":
            j += 2
        elif c == '"':
            return j + 1
        elif src.startswith("$(", j):
            j = _match_paren(src, j + 1) + 1
        elif c == "`":
            j = _close(src, j, "`") + 1
        else:
            j += 1
    raise ParseError('an unbalanced "')


def _match_paren(src: str, k: int) -> int:
    """Index of the ')' that closes the '(' at src[k], skipping quotes, comments and heredoc bodies."""
    arithmetic = src.startswith("((", k)
    depth, j = 0, k
    pending: List[Tuple[str, bool]] = []
    while j < len(src):
        c = src[j]
        if c == "\\":
            j += 2
            continue
        if c == "'":
            j = _close(src, j, "'") + 1
            continue
        if c == '"':
            j = _skip_dquote(src, j)
            continue
        if c == "`":
            j = _close(src, j, "`") + 1
            continue
        if c == "#" and src[j - 1] in " \t\n;&|(":
            e = src.find("\n", j)
            j = len(src) if e < 0 else e
            continue
        if not arithmetic and src.startswith("<<", j) and not src.startswith("<<<", j):
            m = HEREDOC_RE.match(src, j)
            if m:
                pending.append((m.group(2) or m.group(3) or m.group(4) or "", m.group(1) == "-"))
                j = m.end()
                continue
        if c == "\n" and pending:
            j = _skip_heredocs(src, j + 1, pending)
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return j
        j += 1
    raise ParseError("an unclosed $(...)")


def tokenize(src: str, subs: List[Tuple[str, int]], bodies: Optional[Dict[int, str]] = None) -> List[Tuple[str, str]]:
    """Split a command into ("word", text) and ("op", operator) tokens.

    Quotes are removed from words, comments dropped and heredoc bodies skipped.
    The text of each $(...) or backtick substitution is added to ``subs``, with
    the index of the token it is part of, so the caller checks it as a command too.
    With ``bodies``, each heredoc body is stored under the token index of its delimiter.
    """
    toks: List[Tuple[str, str]] = []
    word: List[str] = []
    in_word = False
    want_delim: List[bool] = []
    heredocs: List[Tuple[str, bool, int]] = []
    i, n = 0, len(src)

    def end_word() -> None:
        nonlocal word, in_word
        if in_word:
            value = "".join(word)
            toks.append(("word", value))
            if want_delim:
                heredocs.append((value, want_delim.pop(), len(toks) - 1))
        word, in_word = [], False

    def substitution(i: int) -> int:
        if src.startswith("$(", i):
            e = _match_paren(src, i + 1)
            if not src.startswith("$((", i):
                subs.append((src[i + 2:e], len(toks)))
        else:
            e = _close(src, i, "`")
            subs.append((src[i + 1:e], len(toks)))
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
        elif src.startswith("$(", i) or c == "`":
            i = substitution(i)
            in_word = True
        elif src.startswith("${", i):
            e = _close(src, i, "}")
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
            toks.append(("op", op))
            i += len(op)
            if op in ("<<", "<<-"):
                want_delim.append(op == "<<-")
            elif op == "\n" and heredocs:
                i = _skip_heredocs(src, i, heredocs, bodies)
    end_word()
    return toks


class Segment:
    """One simple command: its words, the files it writes by redirect, its directory when known,
    the range of token indexes it spans, the heredoc and here-string texts on its standard input,
    and whether a pipe feeds it the previous segment's output."""

    def __init__(self, words: List[str], writes: List[str], cwd: Optional[str], first: int, last: int,
                 stdin: Optional[List[str]] = None, piped: bool = False) -> None:
        self.words, self.writes, self.cwd, self.first, self.last = words, writes, cwd, first, last
        self.stdin, self.piped = stdin or [], piped


def segments(toks: List[Tuple[str, str]], cwd: Optional[str], bodies: Optional[Dict[int, str]] = None) -> List[Segment]:
    out: List[Segment] = []
    stack: List[Optional[str]] = []
    words: List[str] = []
    writes: List[str] = []
    stdin: List[str] = []
    first = 0
    piped = False
    i = 0

    def flush(last: int) -> None:
        nonlocal words, writes, stdin, cwd
        if words or writes or stdin:
            out.append(Segment(words, writes, cwd, first, last, stdin, piped))
            cwd = _after_cd(words, cwd)
        words, writes, stdin = [], [], []

    while i < len(toks):
        kind, value = toks[i]
        if kind == "op" and value in SEPARATORS:
            flush(i - 1)
            first = i + 1
            piped = value == "|"
            if value == "(":
                stack.append(cwd)
            elif value == ")" and stack:
                cwd = stack.pop()
        elif kind == "op":  # a redirect and its target
            target = toks[i + 1][1] if i + 1 < len(toks) and toks[i + 1][0] == "word" else ""
            if value in WRITE_REDIRECTS and target:
                writes.append(target)
            elif value == "<<<" and target:
                stdin.append(target)
            elif value in ("<<", "<<-") and target:
                stdin.append((bodies or {}).get(i + 1, ""))
            i += 1 if target else 0
        else:
            words.append(value)
        i += 1
    flush(len(toks) - 1)
    return out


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


def strip_heredoc_bodies(src: str) -> str:
    """The command without its heredoc bodies, for the fail-closed count."""
    out: List[str] = []
    pending: List[Tuple[str, bool]] = []
    for line in src.split("\n"):
        if pending:
            delim, strip_tabs = pending[0]
            if (line.lstrip("\t") if strip_tabs else line) == delim:
                pending.pop(0)
            continue
        out.append(line)
        pending = [(m.group(3), m.group(1) == "-") for m in HEREDOC_LINE_RE.finditer(line)]
    return "\n".join(out)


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


def _holds_post(text: str, cwd: Optional[str], depth: int, earlier: List[Segment]) -> bool:
    """Whether a script a shell reads from its standard input holds a gh post."""
    inner = Result()
    analyze(text, cwd, inner, depth + 1, earlier)
    return bool(inner.found or inner.jobs or inner.problems or RAW_POST_RE.search(_join(text)))


def analyze(command: str, cwd: Optional[str], res: Result, depth: int = 0,
            earlier: Optional[List[Segment]] = None) -> None:
    """Add the problems and lint jobs of the gh posts in ``command`` to ``res``.

    ``earlier`` holds the segments of outer commands that run before this one, so a file they
    write still counts as written by the same command.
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
    try:
        segs = segments(tokenize(command, subs, bodies), cwd, bodies)
    except ParseError as e:
        if MAYBE_POST_RE.search(_join(command)):
            res.problems.append(f"the hook could not parse the command ({e}), and it may post to GitHub; "
                                "write the gh call and its body file as plain words")
        return
    for k, seg in enumerate(segs):
        prior = earlier + segs[:k]
        words = strip_prefixes(seg.words)
        if not words:
            continue
        cmd = os.path.basename(words[0])
        if cmd in SHELLS:
            c_at = next((j for j, w in enumerate(words[1:-1], 1) if re.match(r"^-[A-Za-z]*c[A-Za-z]*$", w)), None)
            if c_at is not None:
                analyze(words[c_at + 1], seg.cwd, res, depth + 1, prior)
                continue
            # With no -c and no script argument (or with -s), the shell runs its standard input:
            # a heredoc or here-string on it, or on the segment that pipes into it.
            opts = words[1:]
            if any(re.match(r"^-[A-Za-z]*s[A-Za-z]*$", w) for w in opts) or all(w.startswith("-") for w in opts):
                texts = seg.stdin + (segs[k - 1].stdin if seg.piped and k > 0 else [])
                if any(_holds_post(text, seg.cwd, depth, prior) for text in texts):
                    res.found += 1
                    res.problems.append(f"`{_label(words)}` runs a heredoc or here-string that holds a gh post, "
                                        "which the hook does not check; run the gh command directly")
            continue
        if cmd == "eval":
            analyze(" ".join(words[1:]), seg.cwd, res, depth + 1, prior)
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
        # A substitution runs inside its segment: the earlier segments, and that segment's own
        # redirects, count as writing first.
        k = max([j for j, s in enumerate(segs) if s.first <= pos] or [0])
        owner = segs[k] if segs else None
        analyze(text, owner.cwd if owner else cwd, res, depth + 1, earlier + segs[:k + 1])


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
    if not res.problems and len(RAW_POST_RE.findall(strip_heredoc_bodies(_join(command)))) > res.found:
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

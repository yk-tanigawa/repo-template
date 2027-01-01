#!/usr/bin/env python3
"""Optional Claude Code PreToolUse hook: run `make post-lint` on gh posts.

Claude Code runs this script before each Bash tool call and passes the call as
JSON on stdin (tool_name, tool_input.command, cwd). Exit status 0 lets the call
run; exit status 2 blocks it, and Claude Code shows this script's stderr to the
agent as the reason. Installing it is described in "Post-Lint Hook" in
docs/local-development.md, and the workflow it enforces in "Posting From the
Command Line" in docs/issue-comments.md.

It acts on these commands and lets every other command through:

- gh issue create|new|comment|edit and gh pr create|new|comment|edit: a body
  passed inline (--body, -b) is blocked, and a body file (--body-file, -F) is
  checked with `make post-lint`, KIND=pr for gh pr create/edit, KIND=issue for
  gh issue create/edit and KIND=comment for comments, adding CLOSES=1 when the
  same command also runs gh issue close or gh pr close;
- gh api with a body field to an issues, pulls, comments or reviews endpoint:
  -F body=@<file> is checked (KIND from the endpoint), and any other body
  field is blocked as inline.

Commands chained with &&, ||, ;, | or newlines, subshells, $(...) and backtick
substitutions, bash -c scripts and eval are each checked; heredoc bodies and
quoted text are not commands. A body the hook cannot check is blocked: a body
file that does not exist yet or that an earlier part of the same command
writes (the hook runs before the command), a body read from stdin or named
through a variable, gh run through xargs, and a command it cannot parse that
has gh issue, gh pr or gh api in command position. When the hook itself fails,
it blocks a command that may post and lets any other through.

Usage (as Claude Code runs it):
    python3 scripts/post_lint_hook.py < hook-input.json
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Callable, List, Optional, Tuple

REPO_ROOT = Path(__file__).resolve().parents[1]
ALLOW, BLOCK = 0, 2
LINT_TIMEOUT = 60  # seconds
MAX_DEPTH = 8      # nested $(...), bash -c and eval levels followed

GH_WORD_RE = re.compile(r"(?<![\w.-])gh(?![\w.-])")
# Used only when a command cannot be parsed: gh issue, gh pr or gh api at the
# start, after an operator or an opening bracket or quote, or behind a prefix
# word. The words elsewhere, such as inside a commit message, do not count.
MAYBE_POST_RE = re.compile(
    r"(?:^|&&|\|\||[;|&\n({`]|\$\()"
    r"(?:\s*(?:[A-Za-z_]\w*=\S*|env|command|exec|time|nohup|sudo|eval|xargs|timeout\s+\S+|!)(?=\s))*"
    r"\s*(?:(?:ba|z|da)?sh\s+-\w*c\s+)?['\"]?\s*(?:\S*/)?gh\s+(?:issue|pr|api)\b"
)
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


def _skip_heredocs(src: str, j: int, pending: List[Tuple[str, bool]]) -> int:
    """Index after the heredoc bodies that start at src[j], just after a newline."""
    for delim, strip_tabs in pending:
        while j < len(src):
            e = src.find("\n", j)
            line, j = (src[j:], len(src)) if e < 0 else (src[j:e], e + 1)
            if (line.lstrip("\t") if strip_tabs else line) == delim:
                break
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


def tokenize(src: str, subs: List[str]) -> List[Tuple[str, str]]:
    """Split a command into ("word", text) and ("op", operator) tokens.

    Quotes are removed from words, comments dropped and heredoc bodies skipped.
    The text of each $(...) or backtick substitution is added to ``subs`` so
    the caller checks it as a command too.
    """
    toks: List[Tuple[str, str]] = []
    word: List[str] = []
    in_word = False
    want_delim: List[bool] = []
    heredocs: List[Tuple[str, bool]] = []
    i, n = 0, len(src)

    def end_word() -> None:
        nonlocal word, in_word
        if in_word:
            value = "".join(word)
            toks.append(("word", value))
            if want_delim:
                heredocs.append((value, want_delim.pop()))
        word, in_word = [], False

    def substitution(i: int) -> int:
        if src.startswith("$(", i):
            e = _match_paren(src, i + 1)
            if not src.startswith("$((", i):
                subs.append(src[i + 2:e])
        else:
            e = _close(src, i, "`")
            subs.append(src[i + 1:e])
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
                i = _skip_heredocs(src, i, heredocs)
    end_word()
    return toks


class Segment:
    """One simple command: its words, the files it writes by redirect, and its directory when known."""

    def __init__(self, words: List[str], writes: List[str], cwd: Optional[str]) -> None:
        self.words, self.writes, self.cwd = words, writes, cwd


def segments(toks: List[Tuple[str, str]], cwd: Optional[str]) -> List[Segment]:
    out: List[Segment] = []
    stack: List[Optional[str]] = []
    words: List[str] = []
    writes: List[str] = []
    i = 0

    def flush() -> None:
        nonlocal words, writes, cwd
        if words or writes:
            out.append(Segment(words, writes, cwd))
            cwd = _after_cd(words, cwd)
        words, writes = [], []

    while i < len(toks):
        kind, value = toks[i]
        if kind == "op" and value in SEPARATORS:
            flush()
            if value == "(":
                stack.append(cwd)
            elif value == ")" and stack:
                cwd = stack.pop()
        elif kind == "op":  # a redirect and its target
            target = toks[i + 1][1] if i + 1 < len(toks) and toks[i + 1][0] == "word" else ""
            if value in WRITE_REDIRECTS and target:
                writes.append(target)
            i += 1 if target else 0
        else:
            words.append(value)
        i += 1
    flush()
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


# ---------------------------------------------------------------- gh commands

PREFIX_WORDS = {"command", "builtin", "exec", "time", "nohup", "!", "{", "}", "then", "do", "else", "if", "while"}
SHELLS = {"bash", "sh", "zsh", "dash"}
ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
# (group, subcommand) -> KIND
GH_TEXT = {
    ("issue", "create"): "issue", ("issue", "new"): "issue", ("issue", "edit"): "issue",
    ("issue", "comment"): "comment",
    ("pr", "create"): "pr", ("pr", "new"): "pr", ("pr", "edit"): "pr",
    ("pr", "comment"): "comment",
}
API_VALUE_FLAGS = (("--method", "-X"), ("--raw-field", "-f"), ("--field", "-F"), ("--input", None),
                   ("--header", "-H"), ("--jq", "-q"), ("--template", "-t"), ("--cache", None),
                   ("--preview", "-p"), ("--hostname", None))
TEXT_ENDPOINT_RE = re.compile(r"(?:^|/)(?:issues|pulls|comments|reviews)(?:/|$)")
ISSUE_ENDPOINT_RE = re.compile(r"(?:^|/)issues(?:/\d+)?$")
PR_ENDPOINT_RE = re.compile(r"(?:^|/)pulls(?:/\d+)?$")


class Result:
    def __init__(self) -> None:
        self.problems: List[str] = []
        self.jobs: List[Tuple[Path, str, str]] = []  # (body file, KIND, label)
        self.closes = False


def strip_prefixes(words: List[str]) -> List[str]:
    """Drop assignments, env, timeout and keywords before the command name."""
    words = list(words)
    while words:
        w = words[0]
        if ASSIGN_RE.match(w) or w in PREFIX_WORDS:
            words.pop(0)
        elif w in ("env", "sudo", "nice"):
            words.pop(0)
            while words and (words[0].startswith("-") or ASSIGN_RE.match(words[0])):
                flag = words.pop(0)
                if flag in ("-u", "-n", "-C", "-S") and words:
                    words.pop(0)
        elif w == "timeout":
            words.pop(0)
            while words and words[0].startswith("-"):
                words.pop(0)
            if words:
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


def _body_file(label: str, path: Optional[str], kind: str, seg: Segment, earlier: List[Segment], res: Result) -> None:
    if not path:
        res.problems.append(f"`{label}` names no body file after its flag")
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
                                "the file before the command runs: " + HINT.format(kind=kind))
        elif not os.path.isfile(full):
            res.problems.append(f"`{label}` names the body file `{path}`, which does not exist yet. The hook checks "
                                "the file before the command runs: " + HINT.format(kind=kind))
        else:
            res.jobs.append((Path(full), kind, label))


def _writes(seg: Segment) -> List[str]:
    """Files a segment may write: redirect targets, and the arguments of tee, cp, mv and sed -i."""
    out = list(seg.writes)
    words = strip_prefixes(seg.words)
    if words and os.path.basename(words[0]) in ("tee", "cp", "mv", "install", "ln", "rsync", "dd", "sed", "perl"):
        if os.path.basename(words[0]) not in ("sed", "perl") or any(w.startswith("-i") for w in words[1:]):
            out += [w[3:] if w.startswith("of=") else w for w in words[1:]]
    return out


def check_gh_text(kind: str, rest: List[str], seg: Segment, earlier: List[Segment], label: str, res: Result) -> None:
    i = 0
    while i < len(rest) and rest[i] != "--":
        hit, val, nxt = _flag(rest, i, "--body-file", "-F")
        if hit:
            _body_file(label, val, kind, seg, earlier, res)
            i = nxt
            continue
        hit, _, nxt = _flag(rest, i, "--body", "-b")
        if hit:
            res.problems.append(f"`{label}` passes the body inline; " + HINT.format(kind=kind))
            i = nxt
            continue
        i += 1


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
    kind = "issue" if ISSUE_ENDPOINT_RE.search(path) else "pr" if PR_ENDPOINT_RE.search(path) else "comment"
    for flag, kv in fields:
        key, _, value = kv.partition("=")
        if key == "state" and value == "closed" and kind == "issue":
            res.closes = True
        if key != "body":
            continue
        if flag == "--field" and value.startswith("@"):
            _body_file(label, value[1:], kind, seg, earlier, res)
        else:
            res.problems.append(f"`{label}` passes the body inline; " + HINT.format(kind=kind))
    if input_file:
        full = _resolve(input_file, seg.cwd) if input_file not in ("-", "/dev/stdin") else None
        try:
            data = json.loads(Path(full).read_text(encoding="utf-8")) if full else None
        except (OSError, ValueError):
            data = None
        if not isinstance(data, dict) or "body" in data:
            res.problems.append(f"`{label}` may send a body in its --input, which the hook cannot check; "
                                + HINT.format(kind=kind))


def _label(words: List[str]) -> str:
    shown = " ".join(w if len(w) <= 40 else w[:37] + "..." for w in words[:4])
    return shown + (" ..." if len(words) > 4 else "")


def analyze(command: str, cwd: Optional[str], res: Result, depth: int = 0) -> None:
    """Add the problems and lint jobs of the gh posts in ``command`` to ``res``."""
    if not GH_WORD_RE.search(command):
        return
    if depth > MAX_DEPTH:
        if MAYBE_POST_RE.search(command):
            res.problems.append("the command nests too deeply for the hook to check and may post; run gh on its own")
        return
    subs: List[str] = []
    try:
        segs = segments(tokenize(command, subs), cwd)
    except ParseError as e:
        if MAYBE_POST_RE.search(command):
            res.problems.append(f"the hook could not parse the command ({e}), and it may post to GitHub; "
                                "write the gh call and its body file as plain words")
        return
    for k, seg in enumerate(segs):
        words = strip_prefixes(seg.words)
        if not words:
            continue
        cmd = os.path.basename(words[0])
        if cmd in SHELLS:
            for j, w in enumerate(words[1:-1], 1):
                if re.match(r"^-[A-Za-z]*c[A-Za-z]*$", w):
                    analyze(words[j + 1], seg.cwd, res, depth + 1)
                    break
            continue
        if cmd == "eval":
            analyze(" ".join(words[1:]), seg.cwd, res, depth + 1)
            continue
        if cmd == "xargs":
            gh_at = next((j for j, w in enumerate(words) if os.path.basename(w) == "gh"), None)
            if gh_at is not None and _gh_group(words[gh_at:])[:2] in set(GH_TEXT) | {("api", None)}:
                res.problems.append(f"`{_label(words)}` runs gh through xargs, which adds arguments the hook "
                                    "cannot see; run gh directly")
            continue
        if cmd != "gh":
            continue
        group, sub, rest = _gh_group(words)
        label = _label(words)
        if (group, sub) in (("issue", "close"), ("pr", "close")):
            res.closes = True
        elif (group, sub) in GH_TEXT:
            check_gh_text(GH_TEXT[(group, sub)], rest, seg, segs[:k], label, res)
        elif group == "api":
            check_gh_api(words[words.index("api") + 1:], seg, segs[:k], label, res)
    for sub_cmd in subs:
        analyze(sub_cmd, cwd, res, depth + 1)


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


# ---------------------------------------------------------------- linting and entry point

def make_lint(path: Path, kind: str, closes: bool) -> Optional[str]:
    """None when `make post-lint` passes the body file; otherwise what to tell the agent."""
    args = ["make", "-s", "--no-print-directory", "-C", str(REPO_ROOT), "post-lint", f"FILE={path}", f"KIND={kind}"]
    if closes:
        args.append("CLOSES=1")
    shown = f"make post-lint FILE={path} KIND={kind}" + (" CLOSES=1" if closes else "")
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=LINT_TIMEOUT)
    except subprocess.TimeoutExpired:
        return f"post-lint could not run: `{shown}` did not finish in {LINT_TIMEOUT} seconds"
    except OSError as e:
        return f"post-lint could not run: {e}"
    if r.returncode == 0:
        return None
    lines = [ln for ln in (r.stdout + r.stderr).splitlines()
             if ln.strip() and not re.match(r"^g?make(\[\d+\])?: \*\*\*", ln)]
    return f"`{shown}` failed:\n" + ("\n".join(lines) or f"(exit status {r.returncode}, no output)")


def run_hook(raw: str, lint: Optional[Callable[[Path, str, bool], Optional[str]]] = None) -> Tuple[int, str]:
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
    messages = list(res.problems)
    if not messages:
        messages = [m for m in (lint(p, kind, res.closes) for p, kind, _ in res.jobs) if m]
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
        if isinstance(command, str) and MAYBE_POST_RE.search(command):
            return BLOCK, f"post-lint hook failed ({type(e).__name__}: {e}); the command may post, so it was blocked.\n"
        return ALLOW, ""


def main() -> int:
    code, err = decide_safely(sys.stdin.read())
    if err:
        sys.stderr.write(err)
    return code


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Check an issue, pull request, or comment draft before posting it.

Usage:
    scripts/check_post_body.py FILE --kind comment|pr|issue|title [--closes] [--no-status]
    scripts/check_post_body.py --self-test

`make post-lint FILE=<path> KIND=comment|pr|issue [CLOSES=1] [NO_STATUS=1]` runs
it, and `make check-post-lint` runs the self-test. The workflow is in "Posting
From the Command Line" in docs/issue-comments.md. Each finding prints as

    <file>:<line>: [<check>] <message> (see "<section>" in <doc>)

and names the doc sections that state the rule. The checks:

  [agent-line]   KIND=comment: the first line says an agent wrote the comment,
                 such as "Written with Claude Code".
  [status-word]  KIND=comment: the line right after the agent line starts
                 with a status word from the table under "Status Words" in
                 docs/issue-comments.md, read from the doc at run time.
                 --no-status, or a line <!-- post-lint: no-status --> outside
                 a code fence, skips it for a comment that is not a progress
                 comment. The other checks ignore that line.
  [follow-up]    when the post closes an issue (--closes, or for KIND=pr a
                 GitHub closing keyword such as "Fixes #4"), or in a comment
                 whose status word is `done`: a line outside code that names
                 follow-up work without a link to an issue (#N, owner/repo#N,
                 or an issue or pull request URL). A word heuristic
                 ("follow-up", "open a new issue", "left for", "deferred",
                 "later PR", a "Remaining:" bullet); it skips lines that say
                 there is none and misses other wording.
  [private-name] a name listed in POST_LINT_PRIVATE_NAMES (space- or
                 comma-separated owner/repo or repo; make exports it from
                 .env.local). With none set, the check is skipped and a note
                 line says so.
  [local-path]   an absolute path into a home folder (/Users/<name>,
                 /home/<name>, C:\\Users\\<name>, also as a file:// URL) or a
                 macOS temporary folder (/private/tmp, /private/var,
                 /var/folders). Placeholder names such as /Users/you are
                 skipped.

KIND=title checks a title, for private names and local paths only.

Exit status: 0 clean, 1 findings, 2 usage error. Standard library only.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
KINDS = ("comment", "pr", "issue", "title")
IC = "docs/issue-comments.md"
WG = "docs/writing-guide.md"
NAMES_VAR = "POST_LINT_PRIVATE_NAMES"
MARKER = "<!-- post-lint: no-status -->"

# check -> the (doc, section) pairs that state the rule
SECTIONS = {
    "agent-line": [(IC, "Comments Written With an Agent")],
    "status-word": [(IC, "Status Words")],
    "follow-up": [(IC, "Status Words")],
    "private-name": [(WG, "References Involving a Private Repository")],
    "local-path": [(IC, "Content Rules"), (WG, "Links and Paths")],
}

AGENT_RE = re.compile(r"^[*_]*(?:Written|Drafted|Posted|Generated)\s+(?:with|by)\s+\S")
MARKER_RE = re.compile(r"^\s*<!--\s*post-lint:\s*no-status\s*-->\s*$")
FENCE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
CODE_SPAN_RE = re.compile(r"(`+)(?!`).+?(?<!`)\1(?!`)")
HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
STATUS_CELL_RE = re.compile(r"^\|\s*`([a-z_]+)`\s*\|")
# A link to an issue: #N, owner/repo#N, or an issue or pull request URL.
ISSUE_REF_RE = re.compile(r"(?<![\w&/.:-])(?:[\w.-]+/[\w.-]+)?#\d+\b|https?://\S+/(?:issues|pull)/\d+")
# GitHub's closing keywords in a pull request description, such as "Fixes #4" or "Closes: octo/repo#4".
CLOSING_RE = re.compile(r"(?<![\w-])(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)(?::\s*|\s+)(?:[\w.-]+/[\w.-]+)?#\d+\b",
                        re.IGNORECASE)
FOLLOW_UP_RE = re.compile(
    r"^\s*(?:[-*+]\s+)?[*_]*Remaining\b[*_]*\s*:"
    r"|\bfollow[- ]?ups?\b"
    r"|\b(?:open|opens|opened|file|files|filed)\s+(?:a\s+)?(?:new|separate|another)\s+issue\b"
    r"|\bleft for\b|\bdeferred\b|\blater (?:PR|pull request)\b",
    re.IGNORECASE,
)
NO_FOLLOW_UP_RE = re.compile(
    r"\b(?:no|zero|without)\s+(?:other |further |more |remaining |additional )*follow[- ]?ups?\b"
    r"|\bnothing\s+(?:else\s+)?(?:is\s+)?(?:left|remains|to follow[- ]?up)\b"
    r"|\bfollow[- ]?ups?\s+(?:is |are )?(?:none|not (?:needed|required))\b"
    r"|\bneeds no follow[- ]?up\b"
    r"|\bRemaining[*_]*\s*:[*_]*\s*(?:none|nothing|n/?a)\b",
    re.IGNORECASE,
)
PLACEHOLDER_USERS = {"you", "me", "user", "username", "name", "example", "yourname", "your-name", "someone"}
HOME_RE = re.compile(r"(?<![\w.:/~-])(?:file://)?(?:/Users/|/home/)([A-Za-z0-9._-]+)")
WIN_HOME_RE = re.compile(r"(?<![\w/])(?:file:///)?[A-Za-z]:[\\/]Users[\\/]([A-Za-z0-9._-]+)")
TMP_RE = re.compile(r"(?<![\w.:/~-])(?:file://)?(?:/private/(?:tmp|var)/|/var/folders/)")
NAME_ENTRY_RE = re.compile(r"^(?:[A-Za-z0-9-]+/)?([A-Za-z0-9._-]+)$")


class UsageError(Exception):
    pass


class Finding:
    def __init__(self, line: int, check: str, message: str) -> None:
        self.line, self.check, self.message = line, check, message

    def render(self, name: str) -> str:
        cited = " and ".join(f'"{section}" in {doc}' for doc, section in SECTIONS[self.check])
        return f"{name}:{self.line}: [{self.check}] {self.message} (see {cited})"

    def __repr__(self) -> str:
        return f"Finding({self.line}, {self.check!r})"


# ---------------------------------------------------------------- inputs

def status_words(root: Path = REPO_ROOT) -> list[str]:
    """The words in the table under "Status Words" in docs/issue-comments.md."""
    words: list[str] = []
    section = ""
    try:
        text = (root / IC).read_text(encoding="utf-8")
    except OSError as e:
        raise UsageError(f"cannot read the status words from {IC}: {e}")
    for line in text.splitlines():
        m = HEADING_RE.match(line)
        if m:
            section = m.group(2).strip()
        elif section == "Status Words":
            c = STATUS_CELL_RE.match(line)
            if c:
                words.append(c.group(1))
    if not words:
        raise UsageError(f'found no status words in the table under "Status Words" in {IC}')
    return words


def private_names(value: str | None) -> list[str]:
    """Repository names from POST_LINT_PRIVATE_NAMES: owner/repo or repo, space- or comma-separated."""
    names: list[str] = []
    for entry in re.split(r"[\s,]+", (value or "").strip()):
        if not entry:
            continue
        m = NAME_ENTRY_RE.match(entry)
        if not m:
            raise UsageError(f"{NAMES_VAR} holds an entry that is not owner/repo or repo: {entry!r}")
        if m.group(1) not in names:
            names.append(m.group(1))
    return names


def name_re(name: str) -> re.Pattern[str]:
    # A name ends where a repository name cannot go on: "foo" matches "foo", "owner/foo", "foo#1" and
    # "foo." at the end of a sentence, but not "foo-bar", "foo_bar" or "foo.github.io".
    return re.compile(rf"(?<![\w.-]){re.escape(name)}(?![\w-]|\.\w)", re.IGNORECASE)


# ---------------------------------------------------------------- the checks

def fenced_lines(lines: list[str]) -> list[bool]:
    """For each line, whether it is a code fence line or inside a fenced block."""
    out, in_fence, fence = [], False, ""
    for line in lines:
        m = FENCE_RE.match(line)
        if m:
            mark = m.group(1)
            if not in_fence:
                in_fence, fence = True, mark[0] * len(mark)
            elif mark[0] == fence[0] and len(mark) >= len(fence) and not line.strip()[len(mark):].strip():
                in_fence = False
            out.append(True)
        else:
            out.append(in_fence)
    return out


def has_marker(lines: list[str], fenced: list[bool]) -> bool:
    return any(MARKER_RE.match(ln) and not f for ln, f in zip(lines, fenced))


def check(text: str, kind: str, *, closes: bool = False, no_status: bool = False,
          statuses: list[str] | None = None, names: list[str] | None = None) -> list[Finding]:
    """The findings for one draft. ``statuses`` is needed for KIND=comment without no_status."""
    if kind not in KINDS:
        raise UsageError(f"unknown kind {kind!r}; use one of {', '.join(KINDS)}")
    lines = text.splitlines()
    fenced = fenced_lines(lines)
    out: list[Finding] = []
    no_status = no_status or has_marker(lines, fenced)
    idx = [i for i, ln in enumerate(lines) if ln.strip() and not (MARKER_RE.match(ln) and not fenced[i])]

    status = None
    if kind == "comment":
        has_agent = bool(idx) and AGENT_RE.match(lines[idx[0]].strip()) is not None
        if not has_agent:
            out.append(Finding(idx[0] + 1 if idx else 1, "agent-line",
                               'start the comment with a line saying an agent wrote it, such as "Written with Claude Code"'))
        start = 1 if has_agent else 0
        m = None
        if len(idx) > start:
            first = lines[idx[start]].strip().lstrip("*_`")
            m = re.match(r"([a-z_]+)[`*_]*(?::|\s|$)", first)
        if m and statuses and m.group(1) in statuses:
            status = m.group(1)
        elif not no_status:
            if statuses is None:
                raise UsageError("the status word check needs the status words")
            where = idx[start] + 1 if len(idx) > start else max(len(lines), 1)
            out.append(Finding(where, "status-word",
                               f"start the line after the agent line with a status word ({', '.join(statuses)}); "
                               f"for a comment that is not a progress comment, pass NO_STATUS=1 or add the line {MARKER}"))

    if kind == "pr" and not closes:
        closes = any(CLOSING_RE.search(CODE_SPAN_RE.sub(" ", ln)) for ln, f in zip(lines, fenced) if not f)
    follow_ups = kind != "title" and (closes or status == "done")
    patterns = [(n, name_re(n)) for n in (names or [])]
    for n, line in enumerate(lines, 1):
        if MARKER_RE.match(line) and not fenced[n - 1]:
            continue
        if follow_ups and not fenced[n - 1]:
            prose = CODE_SPAN_RE.sub(" ", line)
            if FOLLOW_UP_RE.search(prose) and not ISSUE_REF_RE.search(prose) and not NO_FOLLOW_UP_RE.search(prose):
                why = "the post closes an issue" if closes else "the status is done"
                out.append(Finding(n, "follow-up",
                                   f"{why}, but this line names follow-up work without an issue number; "
                                   "open an issue for it and link it as #N, or keep the issue open"))
        for name, pat in patterns:
            if pat.search(line):
                out.append(Finding(n, "private-name",
                                   f"names the private repository {name!r}, listed in {NAMES_VAR}"))
        for m in list(HOME_RE.finditer(line)) + list(WIN_HOME_RE.finditer(line)):
            if m.group(1).lower() not in PLACEHOLDER_USERS:
                out.append(Finding(n, "local-path",
                                   f"absolute local path {m.group(0)!r}; use a repository-relative path"))
        for m in TMP_RE.finditer(line):
            out.append(Finding(n, "local-path",
                               f"local temporary path {m.group(0)!r}; use a repository-relative path"))
    return sorted(out, key=lambda f: f.line)


# ---------------------------------------------------------------- command line

def run(argv: list[str], env: dict[str, str] | None = None, root: Path = REPO_ROOT) -> int:
    env = os.environ if env is None else env
    ap = argparse.ArgumentParser(prog="check_post_body.py",
                                 description="Check an issue, pull request, or comment draft before posting it.")
    ap.add_argument("file", nargs="?")
    ap.add_argument("--kind", choices=KINDS)
    ap.add_argument("--closes", action="store_true", help="the post closes an issue (automatic for a PR body with a closing keyword)")
    ap.add_argument("--no-status", action="store_true", help="the comment is not a progress comment")
    ap.add_argument("--self-test", action="store_true", help="run the self-test on fixtures")
    try:
        args = ap.parse_args(argv)
    except SystemExit as e:
        return 0 if e.code == 0 else 2
    if args.self_test:
        return self_test()
    if not args.file or not args.kind:
        print("Usage: make post-lint FILE=<path> KIND=comment|pr|issue|title [CLOSES=1] [NO_STATUS=1]", file=sys.stderr)
        return 2
    path = Path(args.file)
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as e:
        print(f"post-lint: ERROR: cannot read {args.file}: {e}", file=sys.stderr)
        return 2
    try:
        names = private_names(env.get(NAMES_VAR))
        statuses = status_words(root) if args.kind == "comment" else None
        findings = check(text, args.kind, closes=args.closes, no_status=args.no_status,
                         statuses=statuses, names=names)
    except UsageError as e:
        print(f"post-lint: ERROR: {e}", file=sys.stderr)
        return 2
    if not names:
        print(f"post-lint: note: {NAMES_VAR} is not set, so private repository names were not checked")
    for f in findings:
        print(f.render(args.file))
    if findings:
        print(f"post-lint: {len(findings)} finding(s) in {args.file}")
        return 1
    print(f"post-lint: OK ({args.file}, KIND={args.kind})")
    return 0


# ---------------------------------------------------------------- self-test

GOOD_COMMENT = """Written with Claude Code

in_review: waiting on @owner to approve the new build step.

- Done: added a `make lint` target (#123).
- Next: @owner reviews #123.
"""


def self_test() -> int:
    failures: list[str] = []
    passed = 0

    def expect(label: str, cond: bool, detail: object = "") -> None:
        nonlocal passed
        if cond:
            passed += 1
        else:
            failures.append(f"{label}: {detail}")

    def rules(findings: list[Finding]) -> list[tuple[int, str]]:
        return [(f.line, f.check) for f in findings]

    statuses = status_words()
    expect("status words read from the doc", statuses[:2] == ["todo", "in_progress"] and "done" in statuses, statuses)

    # Each cited section exists in its doc, so a renamed heading fails here.
    for check_name, cited in SECTIONS.items():
        for doc, section in cited:
            heads = [m.group(2).strip() for m in map(HEADING_RE.match, (REPO_ROOT / doc).read_text(encoding="utf-8").splitlines()) if m]
            expect(f"section of {check_name} exists", section in heads, f'"{section}" in {doc}')

    def c(text: str, kind: str = "comment", **kw: object) -> list[tuple[int, str]]:
        kw.setdefault("statuses", statuses)
        return rules(check(text, kind, **kw))  # type: ignore[arg-type]

    # agent-line and status-word: the agent line first, the status line right after it
    expect("clean progress comment", c(GOOD_COMMENT) == [], c(GOOD_COMMENT))
    expect("bold agent line and code-span status", c("**Written with Claude Code**\n\n`done`: merged.\n") == [])
    expect("other agent wording", c("Drafted by Codex\n\ntodo: agreed.\n") == [])
    expect("missing agent line", c("in_review: waiting on @owner.\n") == [(1, "agent-line")])
    expect("status line before the agent line", c("todo: x\nWritten with Claude Code\n") == [(1, "agent-line")])
    expect("agent line after blank lines", c("\n\nWritten with Claude Code\ntodo: x\n") == [])
    expect("missing status word", c("Written with Claude Code\n\nI made some changes.\n") == [(3, "status-word")])
    expect("status word not directly after the agent line",
           c("Written with Claude Code\nSome notes.\ntodo: x\n") == [(2, "status-word")])
    expect("unknown status word", c("Written with Claude Code\nwip: working\n") == [(2, "status-word")])
    expect("status word glued to more letters", c("Written with Claude Code\ndoneish: x\n") == [(2, "status-word")])
    expect("agent line only", c("Written with Claude Code\n") == [(1, "status-word")])
    expect("empty comment", c("") == [(1, "agent-line"), (1, "status-word")])
    expect("--no-status", c("Written with Claude Code\n\nOn it: checking the paper.\n", no_status=True) == [])
    marker_body = f"Written with Claude Code\n{MARKER}\n\n![plot](https://example.org/p.png)\n"
    expect("marker line", c(marker_body) == [], c(marker_body))
    marker_first = f"{MARKER}\nWritten with Claude Code\n\nDecision: keep the name.\n"
    expect("marker line before the agent line", c(marker_first) == [], c(marker_first))
    fenced_marker = f"Written with Claude Code\nSee below.\n```\n{MARKER}\n```\n"
    expect("marker inside a fence does not count", c(fenced_marker) == [(2, "status-word")], c(fenced_marker))
    expect("status word is for comments only", c("Some issue text.\n", "issue") == [])
    expect("agent line is for comments only", c("Fixes a bug.\n", "pr") == [])
    expect("no status words for a comment", _raises(lambda: check("x\n", "comment")))

    # follow-up
    closing = "Written with Claude Code\ndone: #12 merged.\n\n- Follow-up: rename the target.\n"
    expect("done comment with an unlinked follow-up", c(closing) == [(4, "follow-up")], c(closing))
    expect("done comment with a linked follow-up", c(closing.replace("target.", "target (#13).")) == [])
    expect("linked as owner/repo#N", c(closing.replace("target.", "target (octo/other#13).")) == [])
    expect("linked as an issue URL", c(closing.replace("target.", "target, https://github.com/o/r/issues/13")) == [])
    expect("linked as a pull request URL", c(closing.replace("target.", "target, https://github.com/o/r/pull/14")) == [])
    expect("negated follow-up", c("Written with Claude Code\ndone: merged. No other follow-up remains.\n") == [])
    expect("follow-up in a code span", c("Written with Claude Code\ndone: added `follow-up` label.\n") == [])
    expect("follow-up inside a fence", c("Written with Claude Code\ndone: x\n```\nleft for later\n```\n") == [])
    expect("follow-up without closing", c("Written with Claude Code\nin_progress: @a works. Deferred: docs.\n") == [])
    remaining = "Written with Claude Code\ndone: merged.\n\n- Remaining: run the target in CI.\n"
    expect("Remaining bullet in a done comment", c(remaining) == [(4, "follow-up")], c(remaining))
    expect("bold Remaining bullet", c(remaining.replace("- Remaining:", "- **Remaining:**")) == [(4, "follow-up")])
    expect("Remaining bullet with an issue link", c(remaining.replace("CI.", "CI (#7).")) == [])
    expect("Remaining: none", c("Written with Claude Code\ndone: merged.\n- Remaining: none.\n") == [])
    expect("Remaining bullet while in progress", c(remaining.replace("done:", "in_progress: @a works;")) == [])
    expect("--closes on a PR body", c("Part of #4.\n\nThe docs are deferred to a later PR.\n", "pr", closes=True) == [(3, "follow-up")])
    expect("--closes with an issue link", c("Fixes #4.\n\nDocs deferred to #5.\n", "pr", closes=True) == [])
    expect("a URL anchor is not an issue link", c("Fixes #4.\nDeferred: see https://x.org/a#5\n", "pr", closes=True) == [(2, "follow-up")])
    for text in ("Fixes #4.", "Closes: #4", "RESOLVED #4", "fixed octo/repo#4", "Resolves #3, resolves #4"):
        got = c(f"{text}\n\nThe docs are deferred.\n", "pr")
        expect(f"closing keyword {text!r} in a PR body", got == [(3, "follow-up")], got)
    for text in ("Part of #4.", "Fixes the parser in #4.", "Closes nothing.", "prefixes #4"):
        got = c(f"{text}\n\nThe docs are deferred.\n", "pr")
        expect(f"no closing keyword in {text!r}", got == [], got)
    expect("closing keyword inside a code span", c("Use `Fixes #4` to close.\nDocs deferred.\n", "pr") == [])
    expect("closing keyword in an issue body does not close", c("Fixes #4.\nDocs deferred.\n", "issue") == [])

    # private-name
    names = private_names("octo/secret-lab, other-private")
    expect("names parsed", names == ["secret-lab", "other-private"], names)
    expect("bad names entry", _raises(lambda: private_names("a b/c/d")))
    for text, hit in (("see octo/secret-lab#3", True), ("https://github.com/octo/secret-lab/pull/1", True),
                      ("Secret-Lab notes.", True), ("secret-lab-tools", False), ("my_secret-lab", False),
                      ("secret-lab.github.io", False), ("other-private", True), ("```\nsecret-lab\n```", True)):
        got = c(text, "issue", names=names)
        expect(f"private name in {text!r}", bool(got) == hit and all(r == "private-name" for _, r in got), got)
    expect("no names configured", c("octo/secret-lab", "issue", names=[]) == [])

    # local-path
    for text, hit in (("/Users/alice/repo/x.md", True), ("see `/home/bob/data`", True), ("C:\\Users\\carol\\x", True),
                      ("C:/Users/carol/x", True), ("file:///Users/alice/x.html", True),
                      ("<file:///home/bob/x>", True), ("file:///C:/Users/carol/x", True),
                      ("/private/tmp/claude-1/x.md", True), ("/var/folders/ab/T/x", True), ("file:///private/tmp/x", True),
                      ("/Users/you/project", False), ("/home/user/.claude", False), ("/home/<user>/x", False),
                      ("https://example.org/home/alice", False), ("docs/local-development.md", False),
                      ("~/repo and $HOME/x", False), ("/tmp/x", False)):
        got = c(text, "pr")
        expect(f"local path in {text!r}", len(got) == (1 if hit else 0) and all(r == "local-path" for _, r in got), got)

    # KIND=title: only private names and local paths
    expect("clean title", c("Add make post-lint", "title", names=names) == [])
    expect("title with a local path", c("Fix /Users/alice/x", "title") == [(1, "local-path")])
    expect("title with a private name", c("Port from secret-lab", "title", names=names) == [(1, "private-name")])
    expect("title needs no agent line or status word", c("todo", "title") == [])
    expect("title with a follow-up word", c("Deferred: docs", "title", closes=True) == [])

    # line numbers and rendering
    f = check("a\n\nb /Users/alice/x\n", "issue")[0]
    expect("render names the line and sections", f.render("d.md") == "d.md:3: [local-path] absolute local path "
           "'/Users/alice'; use a repository-relative path (see \"Content Rules\" in docs/issue-comments.md and "
           "\"Links and Paths\" in docs/writing-guide.md)", f.render("d.md"))

    # command line: exit status and the note line
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        good, bad, pr = t / "good.md", t / "bad.md", t / "pr.md"
        good.write_text(GOOD_COMMENT, encoding="utf-8")
        bad.write_text("in_review: see octo/secret-lab\n", encoding="utf-8")
        pr.write_text("Fixes #4.\n\nThe docs are deferred.\n", encoding="utf-8")
        for label, argv, env, code, needle in (
                ("clean file", [str(good), "--kind", "comment"], {}, 0, "post-lint: OK"),
                ("note when no names are set", [str(good), "--kind", "comment"], {}, 0, f"{NAMES_VAR} is not set"),
                ("findings", [str(bad), "--kind", "comment"], {NAMES_VAR: "octo/secret-lab"}, 1, "[private-name]"),
                ("no note when names are set", [str(good), "--kind", "comment"], {NAMES_VAR: "x"}, 0, "!is not set"),
                ("closing keyword without --closes", [str(pr), "--kind", "pr"], {}, 1, "[follow-up]"),
                ("title kind", [str(good), "--kind", "title"], {}, 0, "post-lint: OK"),
                ("missing file", [str(t / "none.md"), "--kind", "pr"], {}, 2, ""),
                ("missing kind", [str(good)], {}, 2, ""),
                ("bad kind", [str(good), "--kind", "tweet"], {}, 2, ""),
                ("bad names value", [str(good), "--kind", "pr"], {NAMES_VAR: "a/b/c"}, 2, "")):
            r = subprocess.run([sys.executable, str(Path(__file__).resolve())] + argv, capture_output=True, text=True,
                               env={**os.environ, NAMES_VAR: "", **env})
            out = r.stdout + r.stderr
            ok = r.returncode == code and (needle[1:] not in out if needle.startswith("!") else needle in out)
            expect(f"command line: {label}", ok, f"exit {r.returncode}\n{out}")

    hook_failures, hook_passed = hook_self_test()
    failures += hook_failures
    passed += hook_passed

    for f in failures:
        print(f"FAIL: {f}")
    if failures:
        print(f"check_post_body self-test: {len(failures)} FAILED, {passed} passed")
        return 1
    print(f"check_post_body self-test: all {passed} passed")
    return 0


def _raises(fn) -> bool:
    try:
        fn()
    except UsageError:
        return True
    return False


def hook_self_test() -> tuple[list[str], int]:
    """Allow and block decisions of scripts/post_lint_hook.py on stub hook input."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import post_lint_hook as hook  # noqa: E402

    failures: list[str] = []
    passed = 0

    def expect(label: str, cond: bool, detail: object = "") -> None:
        nonlocal passed
        if cond:
            passed += 1
        else:
            failures.append(f"hook: {label}: {detail}")

    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        good, bad = t / "good.md", t / "bad.md"
        good.write_text(GOOD_COMMENT, encoding="utf-8")
        bad.write_text("in_review: no agent line\n", encoding="utf-8")
        calls: list[tuple[str, str, bool, bool]] = []

        def stub(job: "hook.Job") -> str | None:
            name = job.path.name if job.path else f"title:{job.text}"
            calls.append((name, job.kind, job.closes, job.no_status))
            return "stub finding" if name == "bad.md" or "/Users/alice" in name else None

        def J(name: str, kind: str, closes: bool = False, no_status: bool = False) -> tuple[str, str, bool, bool]:
            return (name, kind, closes, no_status)

        def T(text: str) -> tuple[str, str, bool, bool]:
            return (f"title:{text}", "title", False, False)

        def decide(command: str, tool: str = "Bash", cwd: str | None = tmp) -> tuple[int, str]:
            calls.clear()
            payload = {"tool_name": tool, "tool_input": {"command": command}, "cwd": cwd,
                       "hook_event_name": "PreToolUse"}
            return hook.run_hook(json.dumps(payload), lint=stub)

        g = str(good)
        allow = (
            ("not a gh command", "ls -la", []),
            ("another tool", None, []),
            ("gh pr view", "gh pr view 3 --json body", []),
            ("gh issue view -c", "gh issue view 3 -c", []),
            ("gh issue edit without a body", "gh issue edit 3 --add-label bug", []),
            ("gh api read", "gh api repos/o/r/issues/3/comments", []),
            ("gh api label", "gh api repos/o/r/labels -f name=x -f color=fff", []),
            ("gh api body outside issues and pull requests", "gh api repos/o/r/releases -f body=notes", []),
            ("close without a comment", "gh issue close 3", []),
            ("heredoc commit message naming gh", "git commit -F - <<'EOF'\ngh pr comment 1 --body 'x'\nEOF", []),
            ("commit message in $(cat <<EOF)", "git commit -m \"$(cat <<'EOF'\nDon't block this.\ngh pr comment 1 --body x\nEOF\n)\"", []),
            ("heredoc body file naming gh", f"cat > {t / 'x.md'} <<'EOF'\nRun gh pr comment 1 --body x to post.\nEOF", []),
            ("clean body file", f"gh issue comment 3 --body-file {g}", [J("good.md", "comment")]),
            ("relative body file", "gh pr create --body-file good.md", [J("good.md", "pr")]),
            ("short -F and = forms", f"gh issue create -F {g} && gh pr edit 2 --body-file={g}",
             [J("good.md", "issue"), J("good.md", "pr")]),
            ("cd before a relative file", f"cd {tmp} && gh issue comment 3 -R o/r --body-file good.md", [J("good.md", "comment")]),
            ("comment then close", f"gh issue comment 3 --body-file {g} && gh issue close 3", [J("good.md", "comment", True)]),
            ("comment by URL then close", f"gh issue comment https://github.com/o/r/issues/3 -F {g} && gh issue close 3",
             [J("good.md", "comment", True)]),
            ("comment on another issue than the one closed", f"gh issue comment 4 -F {g} && gh issue close 3",
             [J("good.md", "comment")]),
            ("only the closed issue's comment closes", f"gh issue comment 3 -F {g}; gh issue comment 4 -F {g}; gh issue close 3",
             [J("good.md", "comment", True), J("good.md", "comment")]),
            ("pr comment and issue close", f"gh pr comment 3 -F {g} && gh issue close 3", [J("good.md", "comment")]),
            ("gh pr review with a body file", f"gh pr review 3 --approve -F {g}", [J("good.md", "comment", no_status=True)]),
            ("title and body", f"gh pr create --title 'Add lint' -F {g}", [T("Add lint"), J("good.md", "pr")]),
            ("title with -t", "gh issue edit 3 -t 'New name'", [T("New name")]),
            ("gh api title", "gh api -X PATCH repos/o/r/issues/5 -f title='New name'", [T("New name")]),
            ("gh api comment edit", f"gh api -X PATCH repos/o/r/issues/comments/9 -F body=@{g}", [J("good.md", "comment")]),
            ("gh api issue edit", f"gh api --method PATCH repos/o/r/issues/5 -F body=@{g}", [J("good.md", "issue")]),
            ("gh api closing edit", f"gh api -X PATCH repos/o/r/issues/5 -f state=closed -F body=@{g}",
             [J("good.md", "issue", True)]),
            ("gh api comment then close", f"gh api repos/o/r/issues/5/comments -F body=@{g} && "
             "gh api -X PATCH repos/o/r/issues/5 -f state=closed", [J("good.md", "comment", True)]),
            ("env and timeout prefixes", f"GH_PAGER= env -u X timeout 30 gh pr comment 1 --body-file {g}", [J("good.md", "comment")]),
            ("caffeinate, time -p and timeout -s", f"caffeinate -i time -p timeout -s KILL 10 gh issue comment 3 -F {g}",
             [J("good.md", "comment")]),
            ("elif and until", f"if false; then :; elif gh issue comment 3 -F {g}; then :; fi; "
             f"until gh pr comment 1 -F {g}; do :; done", [J("good.md", "comment"), J("good.md", "comment")]),
            ("ksh -c", f"ksh -c 'gh issue comment 3 -F {g}'", [J("good.md", "comment")]),
            ("line continuation on a post the parser reads", f"gh issue comment 3 \\\n  --body-file {g}",
             [J("good.md", "comment")]),
            ("heredoc to bash without a gh post", "bash <<'EOF'\necho hi\ngh pr view 3\nEOF", []),
            ("heredoc to a bash script", "bash script.sh <<'EOF'\ngh pr comment 1 --body hi\nEOF", []),
            ("heredoc with a gh post to cat", f"cat > {t / 'y.md'} <<'EOF'\ngh pr comment 1 --body hi\nEOF", []),
            ("heredoc with a gh post piped to grep", "cat <<'EOF' | grep gh\ngh pr comment 1 --body hi\nEOF", []),
            ("a } the tracker did not open does not close a subshell",
             "( function f { :; }; cd sub ); gh issue comment 3 -F good.md", [J("good.md", "comment")]),
            ("heredoc with a gh post inside backticks, written to a file",
             "note=`cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n`; echo \"$note\" > notes.md", []),
            ("heredoc with a gh post inside ${...}, written to a file",
             "echo ${NOTE:-$(cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n)} > notes.md", []),
            ("review case: heredoc in backticks inside double quotes, written to a file",
             "echo \"`cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n`\" > x.md", []),
            ("review case: heredoc in ${...}, written to a file",
             "echo ${x:-$(cat <<'EOF'\nNotes.\ngh pr comment 1 --body hi\nEOF\n)} > a.md", []),
            ("heredoc written to a file inside a bash -c script",
             "bash -c 'cat > notes.md <<EOF\ngh issue comment 3 --body hi\nEOF'", []),
            ("heredoc written to a file inside an eval script",
             "eval 'cat > notes.md <<EOF\ngh issue comment 3 --body hi\nEOF'", []),
            ("heredoc written to a file inside an ssh script",
             "ssh host 'cat > notes.md <<EOF\ngh issue comment 3 --body hi\nEOF'", []),
            ("heredoc piped across a newline to grep", "cat <<'EOF' |\ngh pr comment 1 --body hi\nEOF\ngrep x", []),
            ("checked post in $(...) in an unquoted heredoc body",
             "cat <<EOF\n$(gh issue comment 3 -F good.md)\nEOF", [J("good.md", "comment")]),
            ("$(...) in a quoted heredoc body is text", "cat <<'EOF'\n$(gh issue comment 3 --body hi)\nEOF", []),
            ("unquoted heredoc commit message with gh text and $(date)",
             "git commit -F - <<EOF\nUpdate docs for gh pr comment 1 --body x ($(date))\nEOF", []),
            ("unquoted heredoc body with arithmetic and gh text",
             "cat > n.md <<EOF\nTotal: $(( 1 + 2 )) for gh pr comment 1 --body x\nEOF", []),
            ("$(case ...) without a post in an unquoted heredoc body",
             "cat > n.md <<EOF\n$(case x in x) echo hi;; esac) notes\nEOF", []),
            ("unquoted heredoc commit message with $(cat ${VERSION_FILE}) and later gh text",
             "git commit -F - <<EOF\nBump to $(cat ${VERSION_FILE})\nSee gh pr comment 1 --body x for notes.\nEOF", []),
            ("unquoted heredoc body with $(( ${a:-1} + 2 )) and later gh text",
             "cat > n.md <<EOF\nTotal: $(( ${a:-1} + 2 )) for gh pr comment 1 --body x\nEOF", []),
            ("unquoted heredoc commit message with ${USER} and $'...' in substitutions and no post",
             "git commit -F - <<EOF\nBuilt by ${USER} with $'tab' for gh pr view 3\n"
             "$(echo ${USER:-me}) and $(printf $'%s\\n' ok)\nEOF", []),
            ("commit message in $(cat <<'EOF') with ${x:-)} and $'a\\')' in the text",
             "git commit -m \"$(cat <<'EOF'\nHandle ${x:-)} and $'a\\')' before gh pr comment 1 --body x.\nEOF\n)\"", []),
            ("unquoted heredoc body with a variable and gh text",
             "cat > n.md <<EOF\nRun gh pr comment 1 --body x as $USER\nEOF", []),
            ("unquoted heredoc body with an escaped \\$(",
             "cat > n.md <<EOF\nRun \\$(gh pr comment 1 --body x)\nEOF", []),
            ("heredoc after (( 1 << 3 )) is still removed from the count",
             "(( n = 1 << 3 )); cat > n.md <<'EOF'\ngh pr comment 1 --body x\nEOF", []),
            ("post after an unquoted body line EO\\ joined with F into the delimiter",
             "cat > n.md <<EOF\nEO\\\nF\ngh issue comment 3 -F good.md", [J("good.md", "comment")]),
            ("unquoted <<- body line ending in a backslash joins the delimiter line, so the rest is body",
             "cat > x.txt <<-EOF\n\tends with backslash \\\n\tEOF\n$GH pr comment 1 --body hi", []),
            ("heredoc to cat, then a pipe to bash after a newline",
             "cat > n.md <<'EOF'\ngh pr comment 1 --body hi\nEOF\necho hi | bash", []),
            ("heredoc through a pipeline that ends in grep", "cat <<'EOF' | tee log | grep gh\ngh pr comment 1 --body hi\nEOF", []),
            ("python3 - printing gh text", "python3 - <<'EOF'\nprint('gh pr comment 1 --body hi')\nEOF", []),
            ("gh pr create over continuation lines", f"gh pr create \\\n  --title 'Add lint' \\\n  --body-file {g}",
             [T("Add lint"), J("good.md", "pr")]),
            ("gh api --paginate", "gh api --paginate repos/o/r/issues/3/comments", []),
            ("heredoc body line ending in a backslash, then a post the parser reads",
             f"cat > {t / 'z.md'} <<'EOF'\nends with backslash \\\nEOF\ngh issue comment 3 --body-file {g}",
             [J("good.md", "comment")]),
            ("heredoc to a shell with options and a script", "bash -o pipefail script.sh <<'EOF'\ngh pr comment 1 --body hi\nEOF", []),
            ("eval of a heredoc without a gh post", "eval \"$(cat <<'EOF'\necho hi\ngh pr view 3\nEOF\n)\"", []),
            ("bash -c of a heredoc without a gh post", "bash -c \"$(cat <<'EOF'\necho hi\ngh pr view 3\nEOF\n)\"", []),
            ("source of a heredoc without a gh post", "source <(cat <<'EOF'\necho hi\ngh pr view 3\nEOF\n)", []),
            ("heredoc with a gh post in a substitution that is not run",
             "diff <(cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n) old.txt", []),
        )
        for label, command, want in allow:
            code, err = decide(command or "anything", tool="Read" if command is None else "Bash")
            expect(f"allows {label}", code == hook.ALLOW and calls == want, f"exit {code}, lint {calls}, {err}")

        block = (
            ("inline --body", "gh issue comment 3 --body 'in_review: x'", "inline"),
            ("inline -b", "gh pr create -t T -b text", "inline"),
            ("inline --body=", "gh pr edit 2 --body=text", "inline"),
            ("inline close comment", "gh issue close 3 --comment 'done: x'", "inline"),
            ("inline pr close comment", "gh pr close 2 -c 'closing'", "inline"),
            ("inline reopen comment", "gh issue reopen 3 -c 'again'", "inline"),
            ("inline review body", "gh pr review 3 --approve -b 'looks good'", "inline"),
            ("gh api inline body", "gh api repos/o/r/issues/3/comments -f body='hi'", "inline"),
            ("gh api -F body without @", "gh api repos/o/r/issues/3/comments -F body=hi", "inline"),
            ("body file with findings", f"gh pr comment 4 --body-file {bad}", "stub finding"),
            ("finding after a clean post", f"gh issue comment 1 -F {g}; gh issue comment 2 -F {bad}", "stub finding"),
            ("title with findings", f"gh issue create -t 'Logs in /Users/alice' -F {g}", "stub finding"),
            ("title through a variable", f"gh issue create -t \"$T\" -F {g}", "variable"),
            ("body from stdin", "gh issue comment 3 --body-file - < x.md", "stdin"),
            ("missing body file", f"gh issue comment 3 --body-file {t / 'none.md'}", "does not exist"),
            ("body file in a variable", "gh issue comment 3 --body-file \"$F\"", "variable"),
            ("relative file, unknown directory", "cd \"$D\" && gh issue comment 3 --body-file x.md", "absolute path"),
            ("file written by the same command", f"cat x > {g} && gh issue comment 3 --body-file {g}", "same command"),
            ("file written through tee", f"echo hi | tee {g} && gh issue comment 3 --body-file {g}", "same command"),
            ("file written before bash -c", f"cat x > {g} && bash -c 'gh issue comment 3 -F {g}'", "same command"),
            ("file written before $(...)", f"cat x > {g}; echo $(gh issue comment 3 -F {g})", "same command"),
            ("file written before eval", f"cp x {g} && eval gh issue comment 3 -F {g}", "same command"),
            ("inside bash -c", "bash -c \"gh pr comment 1 --body hi\"", "inline"),
            ("inside $(...)", "echo $(gh issue comment 1 --body hi)", "inline"),
            ("inside a subshell", "(cd /x && gh issue create --title T --body hi)", "inline"),
            ("through xargs", f"echo 3 | xargs gh issue comment --body-file {g}", "xargs"),
            ("through find -exec", "find . -name x -exec gh issue comment 3 --body-file {} \\;", "find"),
            ("gh in a variable", "$GH issue comment 3 --body hi", "could not match"),
            ("gh behind an unknown wrapper", "watch -n 5 gh pr comment 1 --body hi", "could not match"),
            ("gh post text in a quoted argument (fails closed)", "echo 'gh pr comment 1 --body x'", "could not match"),
            ("line continuation after $GH", "$GH pr comment 1 \\\n  --body hi", "could not match"),
            ("line continuation behind an unknown wrapper", "op run -- gh pr comment 1 \\\n  --body hi", "could not match"),
            ("2>&1 before the flag", "$GH issue comment 3 2>&1 --body hi", "could not match"),
            (">&2 before the flag", "$GH issue comment 3 >&2 --body hi", "could not match"),
            ("heredoc with a gh post to bash", "bash <<'EOF'\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post to sh -s", f"sh -s <<EOF\ngh issue comment 3 -F {g}\nEOF", "runs a heredoc or here-string"),
            ("here-string with a gh post to bash", "bash <<< \"gh pr comment 1 --body hi\"", "runs a heredoc or here-string"),
            ("heredoc with a gh post piped to bash", "cat <<'EOF' | bash\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post through a pipeline to bash",
             "cat <<'EOF' | tee log | bash\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post in a subshell piped to bash",
             "(cat <<'EOF'; echo) | bash\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post in a group piped to bash",
             "{ cat <<'EOF'; } | bash\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post in an if piped to bash",
             "if true; then cat <<'EOF'; fi | bash\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post in a case piped to bash",
             "case x in x) cat <<'EOF';; esac | bash\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post piped to { bash; }",
             "cat <<'EOF' | { bash; }\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post piped to { bash -s; }",
             "cat <<'EOF' | { bash -s; }\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post piped to (bash)",
             "cat <<'EOF' | (bash)\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post piped to an if that runs bash",
             "cat <<'EOF' | if true; then bash; fi\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post to bash -s -- -c x",
             "bash -s -- -c x <<'EOF'\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("$GH in $(...) after a heredoc delimited by EO\\F",
             "x=$(cat <<EO\\F\nEOF\n$GH issue comment 3 --body hi\nEO\\F\n)", "could not match"),
            ("$GH in $(...) after a heredoc delimited by E\"O\"F",
             "x=$(cat <<E\"O\"F\nEOF\n$GH issue comment 3 --body hi\nE\n)", "could not match"),
            ("$GH in $(...) after a heredoc delimited by 'EOF'",
             "x=$(cat <<'EOF'\nEOF\n$GH issue comment 3 --body hi\n'EOF'\n)", "could not match"),
            ("$GH in $(...) after a heredoc delimited by \"EOF\"",
             "x=$(cat <<\"EOF\"\nEOF\n$GH issue comment 3 --body hi\n\"EOF\"\n)", "could not match"),
            ("$GH in $(...) after a heredoc delimited by \\EOF",
             "x=$(cat <<\\EOF\nEOF\n$GH issue comment 3 --body hi\n\\EOF\n)", "could not match"),
            ("heredoc with a gh post piped to bash across a newline",
             "cat <<'EOF' |\ngh pr comment 1 --body hi\nEOF\nbash", "runs a heredoc or here-string"),
            ("heredoc with a gh post piped to bash across a comment",
             "cat <<'EOF' | # feed it\ngh pr comment 1 --body hi\nEOF\nbash", "runs a heredoc or here-string"),
            ("heredoc with a gh post piped to bash with |&",
             "cat <<'EOF' |& bash\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("$GH after a heredoc in an eval word that follows a quoted word",
             "eval 'echo \"x' '<<EOF\n\"; $GH pr comment 1 --body hi\nEOF'", "could not match"),
            ("$GH after a heredoc in an eval word after let",
             "eval let 'x<<EOF\n$GH pr comment 1 --body hi\nEOF'", "could not match"),
            ("$GH after a heredoc in a quoted piece of a word",
             "bash -c 'echo \"x'\"y\"'<<EOF\n\"; $GH pr comment 1 --body hi\nEOF'", "could not match"),
            ("heredoc with $X in a double-quoted eval script",
             "X=EOF; eval \"cat <<EOF\n$X\ngh issue comment 3 --body hi\nEOF\"", "could not match"),
            ("heredoc with $X in a double-quoted bash -c script",
             "X=EOF; bash -c \"cat <<EOF\n$X\ngh issue comment 3 --body hi\nEOF\"", "could not match"),
            ("heredoc with $X in a double-quoted ssh script",
             "X=EOF; ssh host \"cat <<EOF\n$X\ngh issue comment 3 --body hi\nEOF\"", "could not match"),
            ("heredoc in a double-quoted bash -c script that writes a file",
             "bash -c \"cat > notes.md <<EOF\ngh issue comment 3 --body hi\nEOF\"", "could not match"),
            ("$(gh ...) in an unquoted heredoc body", "cat <<EOF\n$(gh issue comment 3 --body hi)\nEOF", "inline"),
            ("$($GH ...) in an unquoted heredoc body", "cat <<EOF\n$($GH issue comment 3 --body hi)\nEOF",
             "could not match"),
            ("$(gh ...) in an unquoted heredoc body in a bash -c script",
             "bash -c 'cat <<EOF\n$(gh issue comment 3 --body hi)\nEOF'", "inline"),
            ("backticks in an unquoted heredoc body in an eval script",
             "eval 'cat <<EOF\n`gh issue comment 3 --body hi`\nEOF'", "inline"),
            ("$(gh ...) inside $(( )) in an unquoted heredoc body",
             "cat <<EOF\n$(( $(gh issue comment 3 --body hi) ))\nEOF", "inline"),
            ("$($GH ...) inside $(( )) in an unquoted heredoc body",
             "cat <<EOF\n$(( $($GH issue comment 3 --body hi) ))\nEOF", "could not match"),
            ("$(gh ...) inside $(( )) in an unquoted heredoc body in a bash -c script",
             "bash -c 'cat <<EOF\n$(( $(gh issue comment 3 --body hi) ))\nEOF'", "inline"),
            ("$((gh ...) ) in an unquoted heredoc body, a command substitution that starts with a subshell",
             "cat <<EOF\n$((gh issue comment 3 --body hi) )\nEOF", "inline"),
            ("nested escaped backticks in an unquoted heredoc body",
             "cat <<EOF\n`echo \\`gh issue comment 3 --body hi\\``\nEOF", "inline"),
            ("nested escaped backticks with $GH in an unquoted heredoc body",
             "cat <<EOF\n`echo \\`$GH issue comment 3 --body hi\\``\nEOF", "could not match"),
            ("$((gh ... # ) )) in an unquoted heredoc body",
             "cat <<EOF\n$((gh issue comment 3 --body hi # )\n))\nEOF", "could not match"),
            ("$((gh ... #) )) in an unquoted heredoc body",
             "cat <<EOF\n$((gh issue comment 3 --body hi #)\n))\nEOF", "could not match"),
            ("$((:; gh ... # ) )) in an unquoted heredoc body",
             "cat <<EOF\n$((:; gh issue comment 3 --body hi # )\n))\nEOF", "could not match"),
            ("$((gh ... # ) )) in an unquoted heredoc body inside $(...)",
             "echo \"$(cat <<EOF\n$((gh issue comment 3 --body hi # )\n))\nEOF\n)\"", "could not match"),
            ("$((gh ... # ) )) in an unquoted heredoc body in a bash -c script",
             "bash -c 'cat <<EOF\n$((gh issue comment 3 --body hi # )\n))\nEOF'", "could not match"),
            ("$((gh ... ')' )) in an unquoted heredoc body",
             "cat <<EOF\n$((gh issue comment 3 --body hi ')' ))\nEOF", "could not match"),
            ("$((gh ... \")\" )) in an unquoted heredoc body",
             "cat <<EOF\n$((gh issue comment 3 --body hi \")\" ))\nEOF", "could not match"),
            ("$(case ...) with a post in an unquoted heredoc body",
             "cat <<EOF\n$(case x in x) gh issue comment 3 --body hi;; esac)\nEOF", "inline"),
            ("$(case ...) with a $GH post in an unquoted heredoc body",
             "cat <<EOF\n$(case x in x) $GH issue comment 3 --body hi;; esac)\nEOF", "could not match"),
            ("a ) in ${x/)/y} inside $(...) in an unquoted heredoc body",
             "cat <<EOF\n$(echo ${x/)/y}; gh issue comment 3 --body hi)\nEOF", "inline"),
            ("a ) in ${x:-)} inside $(...) in an unquoted heredoc body",
             "cat <<EOF\n$(echo ${x:-)}; gh issue comment 3 --body hi)\nEOF", "inline"),
            ("a ) in $'...' inside $(...) in an unquoted heredoc body",
             "cat <<EOF\n$(echo $'a\\')' ; gh issue comment 3 --body hi)\nEOF", "could not parse"),
            ("a ) in ${x/)/y} inside $(...) in an unquoted heredoc body in a bash -c script",
             "bash -c 'cat <<EOF\n$(echo ${x/)/y}; gh issue comment 3 --body hi)\nEOF'", "inline"),
            ("a ) in ${x:-)} inside $(...) in an unquoted heredoc body in a bash -c script",
             "bash -c 'cat <<EOF\n$(echo ${x:-)}; gh issue comment 3 --body hi)\nEOF'", "inline"),
            ("a ) in $'...' inside $(...) in an unquoted heredoc body in a bash -c script",
             "bash -c 'cat <<EOF\n$(echo $'\\''a\\'\\'')'\\'' ; gh issue comment 3 --body hi)\nEOF'", "could not parse"),
            ("a \")\" in a double-quoted ${...} inside $(...) in an unquoted heredoc body",
             "cat <<EOF\n$(echo \"${y:-\")\"}\"; gh issue comment 3 --body hi)\nEOF", "inline"),
            ("a ) in a nested ${...} inside $(...) in an unquoted heredoc body",
             "cat <<EOF\n$(echo ${x:-${y:-)}}; gh issue comment 3 --body hi)\nEOF", "inline"),
            ("a ) in ${...} inside a $(...) after $(( ${x} )) in an unquoted heredoc body",
             "cat <<EOF\n$(( ${x:-1} + 1 )) $(echo ${y:-)}; gh issue comment 3 --body hi)\nEOF", "inline"),
            ("a ) after '}' in ${...} inside $(...) in an unquoted heredoc body",
             "cat <<EOF\n$(echo ${x:-'}')}; gh issue comment 3 --body hi)\nEOF", "could not parse"),
            ("a ) after \"}\" in ${...} inside $(...) in an unquoted heredoc body",
             "cat <<EOF\n$(echo ${x:-\"}\")}; gh issue comment 3 --body hi)\nEOF", "could not parse"),
            ("a ) after a bare {} in ${...} inside $(...) in an unquoted heredoc body",
             "cat <<EOF\n$(echo ${x:-{})}; gh issue comment 3 --body hi)\nEOF", "inline"),
            ("$${x:-<<EOF }, a bare << after $$, then a gh post",
             "echo $${x:-<<EOF }\ngh issue comment 3 --body hi\nEOF", "inline"),
            ("a ) in ${...} inside double-quoted $(...) before a heredoc, then a gh post",
             "echo \"$(echo ${x:-)}; cat <<'EOF'\n\"\ngh issue comment 3 --body hi\nEOF\n)\"", "could not parse"),
            ("heredoc to bash in an ssh script", "ssh host 'bash <<EOF\n$GH issue comment 3 --body hi\nEOF'",
             "could not match"),
            ("heredoc piped to bash in an ssh script",
             "ssh host 'cat <<EOF | bash\n$GH issue comment 3 --body hi\nEOF'", "could not match"),
            ("heredoc to bash in $(...) in an ssh script",
             "ssh host 'x=$(bash <<EOF\n$GH issue comment 3 --body hi\nEOF\n)'", "could not match"),
            ("$GH hidden by a heredoc after an unquoted body line that ends in a backslash",
             "cat <<EOF\na \\\nEOF\ncat <<X\nEOF\n$GH pr comment 1 --body hi\nX", "could not match"),
            ("gh hidden by a heredoc after an unquoted body line that ends in a backslash",
             "cat <<EOF\na \\\nEOF\ncat <<X\nEOF\ngh pr comment 1 --body hi\nX", "inline"),
            ("$GH hidden by a heredoc after <<2", "cat <<2\ncat <<X\n2\n$GH pr comment 1 --body hi\nX",
             "could not match"),
            ("$GH hidden by a heredoc after let x=1<<2", "let x=1<<2\ncat <<X\n2\n$GH pr comment 1 --body hi\nX",
             "could not match"),
            ("gh post after (( 1 << 2 ))", "(( x = 1 << 2 ))\ngh pr comment 1 --body hi", "inline"),
            ("$GH post after (( 1 << 2 ))", "(( x = 1 << 2 ))\n$GH pr comment 1 --body hi", "could not match"),
            ("gh post after let x=1<<2", "let x=1<<2\ngh pr comment 1 --body hi", "inline"),
            ("$GH post after let x=1<<2", "let x=1<<2\n$GH pr comment 1 --body hi", "could not match"),
            ("$GH post after << with a digit delimiter", "cat <<2\n$GH pr comment 1 --body hi\n2", "could not match"),
            ("heredoc with a gh post to bash -o pipefail",
             "bash -o pipefail <<'EOF'\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post to bash -e -u", "bash -e -u <<EOF\ngh pr comment 1 --body hi\nEOF",
             "runs a heredoc or here-string"),
            ("heredoc with a gh post to bash -euo pipefail",
             "bash -euo pipefail <<'EOF'\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post to bash --norc -O extglob",
             "bash --norc -O extglob <<'EOF'\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post to bash /dev/stdin",
             "bash /dev/stdin <<'EOF'\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post to source /dev/stdin",
             "source /dev/stdin <<'EOF'\ngh pr comment 1 --body hi\nEOF", "runs a heredoc or here-string"),
            ("heredoc with a gh post in eval \"$(...)\"",
             "eval \"$(cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n)\"", "runs a heredoc or here-string"),
            ("a checked post in a substitution that eval runs", f"eval \"$(gh issue comment 3 -F {g})\"",
             "runs a heredoc or here-string"),
            ("heredoc with a gh post in bash -c \"$(...)\"",
             "bash -c \"$(cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n)\"", "runs a heredoc or here-string"),
            ("heredoc with a gh post in source <(...)",
             "source <(cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n)", "runs a heredoc or here-string"),
            ("heredoc with a gh post in . <(...)",
             ". <(cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n)", "runs a heredoc or here-string"),
            ("heredoc with a gh post in bash <(...)",
             "bash <(cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n)", "runs a heredoc or here-string"),
            ("heredoc with a gh post in bash < <(...)",
             "bash < <(cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n)", "runs a heredoc or here-string"),
            ("heredoc with a gh post in $(...) piped to bash",
             "echo \"$(cat <<'EOF'\ngh pr comment 1 --body hi\nEOF\n)\" | bash", "runs a heredoc or here-string"),
            ("$GH after a heredoc body line that ends in a backslash",
             "cat > x.txt <<'EOF'\nends with backslash \\\nEOF\n$GH pr comment 1 --body hi", "could not match"),
            ("$GH after a heredoc with a backslash line inside $(...)",
             "echo \"$(cat <<'EOF'\nends with backslash \\\nEOF\n)\"\n$GH pr comment 1 --body hi", "could not match"),
            ("$GH after a <<- heredoc body line that ends in a backslash",
             "cat > x.txt <<-'EOF'\n\tends with backslash \\\n\tEOF\n$GH pr comment 1 --body hi", "could not match"),
            ("file written by perl -pi", f"perl -pi -e 's/a/b/' {g} && gh issue comment 3 -F {g}", "same command"),
            ("file written by perl -i.bak", f"perl -i.bak -pe 's/a/b/' {g} && gh issue comment 3 -F {g}", "same command"),
            ("unparsable posting command", "gh issue comment 3 --body-file 'unclosed", "could not parse"),
        )
        for label, command, needle in block:
            code, err = decide(command)
            expect(f"blocks {label}", code == hook.BLOCK and needle in err, f"exit {code}: {err}")
        code, err = decide("echo 'gh pr view 3 unclosed")
        expect("allows an unparsable command that does not post", code == hook.ALLOW, err)

        # Deeply nested array assignments and substitutions finish well within the hook timeout.
        for label, command in (("nested array assignments", "x=(" * 40 + "<<EOF" + ")" * 40 + "; gh pr view 3"),
                               ("nested $(...) in a heredoc body",
                                "cat <<EOF\n" + "$(echo ${x:-" * 30 + ")}" * 30 + "\ngh pr view 3\nEOF")):
            started = time.monotonic()
            decide(command)
            elapsed = time.monotonic() - started
            expect(f"runs fast on {label}", elapsed < 2, f"{elapsed:.2f} s")

        # A substitution text is analyzed once per run: not again for the script of bash -c or the
        # words of eval, nor again to ask whether the text a shell runs holds a post.
        orig = hook.analyze
        seen: dict[str, int] = {}

        def counting(command: str, *a: object, **k: object) -> None:
            seen[command] = seen.get(command, 0) + 1
            return orig(command, *a, **k)  # type: ignore[arg-type]

        hook.analyze = counting
        try:
            body = "cat <<'EOF'\necho hi\ngh pr comment 1 --body hi\nEOF\n"
            for label, command in (("eval", f'eval "$({body})"'), ("bash -c", f'bash -c "$({body})"'),
                                   ("nested", f'eval "$(echo "$({body})")"')):
                seen.clear()
                code, err = decide(command)
                expect(f"analyzes each substitution once: {label}", code == hook.BLOCK and max(seen.values()) == 1,
                       f"exit {code}, {seen}")
        finally:
            hook.analyze = orig

        # The crash fallback blocks a possible post and lets anything else through.
        orig = hook.analyze
        hook.analyze = lambda *a, **k: 1 / 0
        try:
            for command, code_want in (("gh pr comment 1 --body-file x", hook.BLOCK), ("git status", hook.ALLOW)):
                raw = json.dumps({"tool_name": "Bash", "tool_input": {"command": command}})
                code, err = hook.decide_safely(raw)
                expect(f"crash fallback on {command!r}", code == code_want, f"exit {code}: {err}")
        finally:
            hook.analyze = orig

        # End to end: the hook runs `make post-lint` on the real file and title.
        if shutil.which("make"):
            for label, command, code_want, needle in (
                    ("passes a clean file", f"gh issue comment 3 --body-file {g}", hook.ALLOW, ""),
                    ("blocks a bad file", f"gh issue comment 3 --body-file {bad}", hook.BLOCK, "[agent-line]"),
                    ("blocks a bad title", "gh issue edit 3 --title 'see /Users/alice/x'", hook.BLOCK, "[local-path]")):
                code, err = hook.run_hook(json.dumps({"tool_name": "Bash", "tool_input": {"command": command}}))
                expect(f"make post-lint {label}", code == code_want and needle in err, err)
        else:
            print("SKIP: make is not on PATH, so the hook's make post-lint run was not tested")

        # The hook command in .claude/settings.json.example: it blocks an inline body, and a checkout
        # without the script lets every call through. A project that removed the hook skips this.
        example = REPO_ROOT / ".claude" / "settings.json.example"
        settings = json.loads(example.read_text(encoding="utf-8")) if example.is_file() else {}
        entries = settings.get("hooks", {}).get("PreToolUse", [])
        commands = [h.get("command", "") for e in entries if e.get("matcher") == "Bash"
                    for h in e.get("hooks", []) if "post_lint_hook.py" in h.get("command", "")]
        if not commands:
            print("SKIP: .claude/settings.json.example has no post-lint hook, so its command was not tested")
        inline = json.dumps({"tool_name": "Bash", "tool_input": {"command": "gh pr comment 1 --body x"}})
        for command in commands:
            for label, project_dir, code_want in (("without the script", tmp, 0), ("with the script", str(REPO_ROOT), 2)):
                r = subprocess.run(["sh", "-c", command], input=inline, capture_output=True, text=True,
                                   env=dict(os.environ, CLAUDE_PROJECT_DIR=project_dir))
                expect(f"settings example command {label}", r.returncode == code_want, f"exit {r.returncode}: {r.stderr}")
    return failures, passed


if __name__ == "__main__":
    sys.exit(run(sys.argv[1:]))

#!/usr/bin/env python3
"""Check an issue, pull request, or comment draft before posting it.

Usage:
    scripts/check_post_body.py FILE --kind comment|pr|issue [--closes] [--no-status]
    scripts/check_post_body.py --self-test

`make post-lint FILE=<path> KIND=comment|pr|issue [CLOSES=1] [NO_STATUS=1]` runs
it, and `make check-post-lint` runs the self-test. The workflow is in "Posting
From the Command Line" in docs/issue-comments.md. Each finding prints as

    <file>:<line>: [<check>] <message> (see "<section>" in <doc>)

and names the doc section that states the rule. The checks:

  [agent-line]   KIND=comment: the first line says an agent wrote the comment,
                 such as "Written with Claude Code".
  [status-word]  KIND=comment: the line after the agent line starts with a
                 status word from the table under "Status Words" in
                 docs/issue-comments.md, read from the doc at run time.
                 --no-status, or a line <!-- post-lint: no-status --> outside
                 a code fence, skips it for a comment that is not a progress
                 comment. The other checks ignore that line.
  [follow-up]    with --closes, or in a comment whose status word is `done`:
                 a line outside code that names follow-up work without an
                 issue number (#N). A word heuristic ("follow-up", "open a new
                 issue", "left for", "deferred", "later PR"); it skips lines
                 that say there is no follow-up and misses other wording.
  [private-name] a name listed in POST_LINT_PRIVATE_NAMES (space- or
                 comma-separated owner/repo or repo; make exports it from
                 .env.local). With none set, the check is skipped and a note
                 line says so.
  [local-path]   an absolute path into a home folder (/Users/<name>,
                 /home/<name>, C:\\Users\\<name>) or a macOS temporary folder
                 (/private/tmp, /private/var, /var/folders). Placeholder names
                 such as /Users/you are skipped.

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
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
KINDS = ("comment", "pr", "issue")
IC = "docs/issue-comments.md"
WG = "docs/writing-guide.md"
NAMES_VAR = "POST_LINT_PRIVATE_NAMES"
MARKER = "<!-- post-lint: no-status -->"

# check -> (doc, section) that states the rule
SECTIONS = {
    "agent-line": (IC, "Comments Written With an Agent"),
    "status-word": (IC, "Status Words"),
    "follow-up": (IC, "Status Words"),
    "private-name": (WG, "References Involving a Private Repository"),
    "local-path": (IC, "Content Rules"),
}

AGENT_RE = re.compile(r"^[*_]*(?:Written|Drafted|Posted|Generated)\s+(?:with|by)\s+\S")
MARKER_RE = re.compile(r"^\s*<!--\s*post-lint:\s*no-status\s*-->\s*$")
FENCE_RE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
CODE_SPAN_RE = re.compile(r"(`+)(?!`).+?(?<!`)\1(?!`)")
HEADING_RE = re.compile(r"^(#{1,6})\s+(.*?)\s*#*\s*$")
STATUS_CELL_RE = re.compile(r"^\|\s*`([a-z_]+)`\s*\|")
ISSUE_REF_RE = re.compile(r"(?<![\w&/])#\d+\b")
FOLLOW_UP_RE = re.compile(
    r"\bfollow[- ]?ups?\b"
    r"|\b(?:open|opens|opened|file|files|filed)\s+(?:a\s+)?(?:new|separate|another)\s+issue\b"
    r"|\bleft for\b|\bdeferred\b|\blater (?:PR|pull request)\b",
    re.IGNORECASE,
)
NO_FOLLOW_UP_RE = re.compile(
    r"\b(?:no|zero|without)\s+(?:other |further |more |remaining |additional )*follow[- ]?ups?\b"
    r"|\bnothing\s+(?:else\s+)?(?:is\s+)?(?:left|remains|to follow[- ]?up)\b"
    r"|\bfollow[- ]?ups?\s+(?:is |are )?(?:none|not (?:needed|required))\b"
    r"|\bneeds no follow[- ]?up\b",
    re.IGNORECASE,
)
PLACEHOLDER_USERS = {"you", "me", "user", "username", "name", "example", "yourname", "your-name", "someone"}
HOME_RE = re.compile(r"(?<![\w.:/~-])(?:/Users/|/home/)([A-Za-z0-9._-]+)")
WIN_HOME_RE = re.compile(r"\b[A-Za-z]:\\Users\\([A-Za-z0-9._-]+)")
TMP_RE = re.compile(r"(?<![\w.:/~-])(?:/private/(?:tmp|var)/|/var/folders/)")
NAME_ENTRY_RE = re.compile(r"^(?:[A-Za-z0-9-]+/)?([A-Za-z0-9._-]+)$")


class UsageError(Exception):
    pass


class Finding:
    def __init__(self, line: int, check: str, message: str) -> None:
        self.line, self.check, self.message = line, check, message

    def render(self, name: str) -> str:
        doc, section = SECTIONS[self.check]
        return f'{name}:{self.line}: [{self.check}] {self.message} (see "{section}" in {doc})'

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

    follow_ups = closes or status == "done"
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
    ap.add_argument("--closes", action="store_true", help="the post closes an issue")
    ap.add_argument("--no-status", action="store_true", help="the comment is not a progress comment")
    ap.add_argument("--self-test", action="store_true", help="run the self-test on fixtures")
    try:
        args = ap.parse_args(argv)
    except SystemExit as e:
        return 0 if e.code == 0 else 2
    if args.self_test:
        return self_test()
    if not args.file or not args.kind:
        print("Usage: make post-lint FILE=<path> KIND=comment|pr|issue [CLOSES=1] [NO_STATUS=1]", file=sys.stderr)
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
    for check_name, (doc, section) in SECTIONS.items():
        heads = [m.group(2).strip() for m in map(HEADING_RE.match, (REPO_ROOT / doc).read_text(encoding="utf-8").splitlines()) if m]
        expect(f"section of {check_name} exists", section in heads, f'"{section}" in {doc}')

    def c(text: str, kind: str = "comment", **kw: object) -> list[tuple[int, str]]:
        kw.setdefault("statuses", statuses)
        return rules(check(text, kind, **kw))  # type: ignore[arg-type]

    # agent-line and status-word
    expect("clean progress comment", c(GOOD_COMMENT) == [], c(GOOD_COMMENT))
    expect("bold agent line and code-span status", c("**Written with Claude Code**\n\n`done`: merged.\n") == [])
    expect("other agent wording", c("Drafted by Codex\n\ntodo: agreed.\n") == [])
    expect("missing agent line", c("in_review: waiting on @owner.\n") == [(1, "agent-line")])
    expect("agent line after blank lines", c("\n\nWritten with Claude Code\ntodo: x\n") == [])
    expect("missing status word", c("Written with Claude Code\n\nI made some changes.\n") == [(3, "status-word")])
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
    expect("agent line is for comments only", c("Fixes #1.\n", "pr") == [])
    expect("no status words for a comment", _raises(lambda: check("x\n", "comment")))

    # follow-up
    closing = "Written with Claude Code\ndone: #12 merged.\n\n- Follow-up: rename the target.\n"
    expect("done comment with an unlinked follow-up", c(closing) == [(4, "follow-up")], c(closing))
    expect("done comment with a linked follow-up", c(closing.replace("target.", "target (#13).")) == [])
    expect("negated follow-up", c("Written with Claude Code\ndone: merged. No other follow-up remains.\n") == [])
    expect("follow-up in a code span", c("Written with Claude Code\ndone: added `follow-up` label.\n") == [])
    expect("follow-up inside a fence", c("Written with Claude Code\ndone: x\n```\nleft for later\n```\n") == [])
    expect("follow-up without closing", c("Written with Claude Code\nin_progress: @a works. Deferred: docs.\n") == [])
    expect("--closes on a PR body", c("Fixes #4.\n\nThe docs are deferred to a later PR.\n", "pr", closes=True) == [(3, "follow-up")])
    expect("--closes with an issue link", c("Fixes #4.\n\nDocs deferred to #5.\n", "pr", closes=True) == [])
    expect("a URL anchor is not an issue link", c("Fixes #4.\nDeferred: see https://x.org/a#5\n", "pr", closes=True) == [(2, "follow-up")])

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
                      ("/private/tmp/claude-1/x.md", True), ("/var/folders/ab/T/x", True),
                      ("/Users/you/project", False), ("/home/user/.claude", False), ("/home/<user>/x", False),
                      ("https://example.org/home/alice", False), ("docs/local-development.md", False),
                      ("~/repo and $HOME/x", False), ("/tmp/x", False)):
        got = c(text, "pr")
        expect(f"local path in {text!r}", bool(got) == hit and all(r == "local-path" for _, r in got), got)

    # line numbers and rendering
    f = check("a\n\nb /Users/alice/x\n", "issue")[0]
    expect("render names the line and section", f.render("d.md") == "d.md:3: [local-path] absolute local path "
           "'/Users/alice'; use a repository-relative path (see \"Content Rules\" in docs/issue-comments.md)", f.render("d.md"))

    # command line: exit status and the note line
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        good, bad = t / "good.md", t / "bad.md"
        good.write_text(GOOD_COMMENT, encoding="utf-8")
        bad.write_text("in_review: see octo/secret-lab\n", encoding="utf-8")
        for label, argv, env, code, needle in (
                ("clean file", [str(good), "--kind", "comment"], {}, 0, "post-lint: OK"),
                ("note when no names are set", [str(good), "--kind", "comment"], {}, 0, f"{NAMES_VAR} is not set"),
                ("findings", [str(bad), "--kind", "comment"], {NAMES_VAR: "octo/secret-lab"}, 1, "[private-name]"),
                ("no note when names are set", [str(good), "--kind", "comment"], {NAMES_VAR: "x"}, 0, "!is not set"),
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
        calls: list[tuple[str, str, bool]] = []

        def stub(path: Path, kind: str, closes: bool) -> str | None:
            calls.append((path.name, kind, closes))
            return "stub finding" if path.name == "bad.md" else None

        def decide(command: str, tool: str = "Bash", cwd: str | None = tmp) -> tuple[int, str]:
            calls.clear()
            payload = {"tool_name": tool, "tool_input": {"command": command}, "cwd": cwd,
                       "hook_event_name": "PreToolUse"}
            return hook.run_hook(json.dumps(payload), lint=stub)

        allow = (
            ("not a gh command", "ls -la", []),
            ("another tool", None, []),
            ("gh pr view", "gh pr view 3 --json body", []),
            ("gh issue edit without a body", "gh issue edit 3 --add-label bug", []),
            ("gh api read", "gh api repos/o/r/issues/3/comments", []),
            ("heredoc commit message naming gh", "git commit -F - <<'EOF'\ngh pr comment 1 --body 'x'\nEOF", []),
            ("commit message in $(cat <<EOF)", "git commit -m \"$(cat <<'EOF'\nDon't block this.\ngh pr comment 1 --body x\nEOF\n)\"", []),
            ("gh in a quoted argument", "echo 'gh pr comment 1 --body x'", []),
            ("clean body file", f"gh issue comment 3 --body-file {good}", [("good.md", "comment", False)]),
            ("relative body file", "gh pr create --title T --body-file good.md", [("good.md", "pr", False)]),
            ("short -F and = forms", f"gh issue create -F {good} && gh pr edit 2 --body-file={good}",
             [("good.md", "issue", False), ("good.md", "pr", False)]),
            ("cd before a relative file", f"cd {tmp} && gh issue comment 3 -R o/r --body-file good.md", [("good.md", "comment", False)]),
            ("comment then close", f"gh issue comment 3 --body-file {good} && gh issue close 3", [("good.md", "comment", True)]),
            ("gh api comment edit", f"gh api -X PATCH repos/o/r/issues/comments/9 -F body=@{good}", [("good.md", "comment", False)]),
            ("gh api issue edit", f"gh api --method PATCH repos/o/r/issues/5 -F body=@{good}", [("good.md", "issue", False)]),
            ("env and timeout prefixes", f"GH_PAGER= env -u X timeout 30 gh pr comment 1 --body-file {good}", [("good.md", "comment", False)]),
        )
        for label, command, want in allow:
            code, err = decide(command or "anything", tool="Read" if command is None else "Bash")
            expect(f"allows {label}", code == hook.ALLOW and calls == want, f"exit {code}, lint {calls}, {err}")

        block = (
            ("inline --body", "gh issue comment 3 --body 'in_review: x'", "inline"),
            ("inline -b", "gh pr create -t T -b text", "inline"),
            ("inline --body=", "gh pr edit 2 --body=text", "inline"),
            ("gh api inline body", "gh api repos/o/r/issues/3/comments -f body='hi'", "inline"),
            ("gh api -F body without @", "gh api repos/o/r/issues/3/comments -F body=hi", "inline"),
            ("body file with findings", f"gh pr comment 4 --body-file {bad}", "stub finding"),
            ("finding after a clean post", f"gh issue comment 1 -F {good}; gh issue comment 2 -F {bad}", "stub finding"),
            ("body from stdin", "gh issue comment 3 --body-file - < x.md", "stdin"),
            ("missing body file", f"gh issue comment 3 --body-file {t / 'none.md'}", "does not exist"),
            ("body file in a variable", "gh issue comment 3 --body-file \"$F\"", "variable"),
            ("relative file, unknown directory", "cd \"$D\" && gh issue comment 3 --body-file x.md", "absolute path"),
            ("file written by the same command", f"cat x > {good} && gh issue comment 3 --body-file {good}", "same command"),
            ("file written through tee", f"echo hi | tee {good} && gh issue comment 3 --body-file {good}", "same command"),
            ("inside bash -c", "bash -c \"gh pr comment 1 --body hi\"", "inline"),
            ("inside $(...)", "echo $(gh issue comment 1 --body hi)", "inline"),
            ("inside a subshell", "(cd /x && gh issue create --title T --body hi)", "inline"),
            ("through xargs", f"echo 3 | xargs gh issue comment --body-file {good}", "xargs"),
            ("unparsable posting command", "gh issue comment 3 --body-file 'unclosed", "could not parse"),
        )
        for label, command, needle in block:
            code, err = decide(command)
            expect(f"blocks {label}", code == hook.BLOCK and needle in err, f"exit {code}: {err}")
        code, err = decide("echo 'gh pr comment 1 --body unclosed")
        expect("allows an unparsable command that does not post", code == hook.ALLOW, err)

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

        # End to end: the hook runs `make post-lint` on the real file.
        if shutil.which("make"):
            real_good = json.dumps({"tool_name": "Bash", "tool_input": {"command": f"gh issue comment 3 --body-file {good}"}})
            real_bad = json.dumps({"tool_name": "Bash", "tool_input": {"command": f"gh issue comment 3 --body-file {bad}"}})
            code, err = hook.run_hook(real_good)
            expect("make post-lint passes a clean file", code == hook.ALLOW, err)
            code, err = hook.run_hook(real_bad)
            expect("make post-lint blocks a bad file", code == hook.BLOCK and "[agent-line]" in err, err)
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

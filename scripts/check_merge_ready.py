#!/usr/bin/env python3
"""check_merge_ready.py -- check that a pull request is ready to merge.

Usage: scripts/check_merge_ready.py --pr N [--allow-behind]
       scripts/check_merge_ready.py --self-test

`make merge-check PR=<n> [ALLOW_BEHIND=1]` runs it. "Merging Pull Requests"
in docs/manager-agent.md gives the rules it checks; this script only reads.

It reads the pull request and the repository's default branch with
  gh pr view N --json headRefOid,baseRefName,body,comments,reviews
  gh repo view --json defaultBranchRef
and asks the GitHub compare API whether the branch contains its base branch:
  gh api repos/{owner}/{repo}/compare/<baseRefName>...<headRefOid>
The base is whatever branch the pull request targets, so a stacked pull
request, whose base is another pull request's branch, is compared with that
branch. No local fetch is needed. The calls use the repository of the
current directory.

It reports the pull request not ready unless:

- behind-base: the branch contains the current head of its base branch
  (the compare API's behind_by is 0). --allow-behind (ALLOW_BEHIND=1)
  accepts a branch behind its base and prints both shas.
- stacked-base: when the base is not the default branch, no pull request of
  this repository has the base branch as its head (gh pr list --head
  <base> --state all). An open one means the stack merges from the bottom
  up, so that one merges first; a merged or closed one means this pull
  request needs retargeting. A base with no pull request gets a note.
- review-record: the latest review record is at the head commit and says
  verdict merge. A review record is a line that starts with
  "Independent review:", in the form
    Independent review: <who>, verdict merge|fix first, at <sha>; <summary>
  with one verdict, followed by "," or the end of the field. The line may
  start with one heading marker (# to ######), bullet (-, *, +), or
  numbered marker (1. or 1)), and emphasis markers. The verdict and the
  sha come before the first ";". The sha may be bare, in a code span, or a
  Markdown link, and a sha of 7 or more characters matches the head by
  prefix. Records count only in comments and submitted reviews whose
  author GitHub marks OWNER, MEMBER, or COLLABORATOR, and not in hidden
  (minimized) comments, pending or dismissed reviews, or the body; a note
  says when such a record line was skipped. They are read in the order
  they were posted, so a later record replaces an earlier one. A record
  line that does not follow the form counts as the latest record and is
  reported. Quoted ("> ") lines, fenced and indented code, and HTML
  comments are skipped. HTML comments follow CommonMark 0.31: a line that
  starts with "<!--" opens a block that runs to the line with "-->" (or
  the end of the post), and the text after that "-->" shows; elsewhere "<!-->" and "<!--->" are whole comments,
  and "<!--" hides text only when a "-->" follows before the next blank
  line. Lines that end a paragraph in CommonMark (a heading, fence, quote,
  list item, thematic break) do not end an inline comment here, so it can
  hide a record GitHub shows or show one it hides; matching GitHub's
  paragraph rules by hand is not attempted. A "<!--" inside a code span on the same line opens nothing. The
  check confirms that a record exists and names the head; it cannot tell
  who reviewed.
- test-line: the latest record, when it is at the head, has a test line
  that says passed at the head. A test line is a line after the record
  line, in the same comment or review and before any later record line
  there, in the form
    make <target>[, make <target>...]: passed at <sha>; <result>
  with the status and the sha before the first ";", the same leading
  markers and sha forms as a record, and the same skipped lines. Its
  targets start with "make ", so "Range-diff: passed at <sha>" is not a
  test line. Under a record in a list item, while the item lasts, it may
  be indented by up to three spaces more than the item's marker and the
  spaces after it. The item ends at a line indented less than that which
  follows a blank line, or is a fence, an HTML block, a list item, a
  quote, an ATX heading ("#" to "######" then a space or the end; "#5" is
  not one), or a thematic break (three or more "*", "-" or "_", with
  spaces between allowed). A break or a "---" setext underline indented to
  the item's content is inside the item, and the item lasts. Any
  other status, such as "failed", does not count ("passed" in any case
  does). One test line that says passed at the head is enough when there
  are several. The targets and the text after the sha, such as known
  failures, are not judged, and the check cannot prove the tests ran.
  The "Allowed departures:" line is not read.

When it is ready, it prints the merge command with the head it checked,
  gh pr merge N --merge --match-head-commit <sha>
so the merge makes a merge commit, and a push after the check makes the
merge fail.

Exit status: 0 ready, 1 not ready (the reasons are printed), 2 on a usage
error or a failed or unreadable gh call. Through make, any failure makes
make exit 2; its "Error 1" or "Error 2" line gives the script's status.

  --self-test  run the checks against a stub gh on PATH; no network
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
from urllib.parse import quote

DOC = 'docs/manager-agent.md "Merging Pull Requests"'
PR_FIELDS = "headRefOid,baseRefName,body,comments,reviews"
# The compare fields the check reads. per_page=1 keeps the response small;
# ahead_by and behind_by still count every commit.
COMPARE_JQ = "{status, ahead_by, behind_by, base_commit: {sha: .base_commit.sha}}"
# Authors with write access, as GitHub marks them on a comment or review.
TRUSTED = {"OWNER", "MEMBER", "COLLABORATOR"}

# What may come before a record or a test line: up to three spaces, then one
# heading marker (# to ######), bullet (-, *, +), or numbered marker (1. or
# 1)), each followed by a space. Four spaces or a tab make the line code, and
# a ">" makes it a quote, so neither matches.
LEAD = r"^ {0,3}(?:#{1,6} +|[-*+] +|[0-9]{1,9}[.)] +)?"
# A record line starts with "Independent review:", after LEAD and emphasis markers.
RECORD_START = re.compile(LEAD + r"[*_]*Independent review[*_]*:", re.IGNORECASE)
# A sha, bare, in a code span, or as a Markdown link: [`1a2b3c4`](https://...)
SHA = r"\[?`?([0-9a-fA-F]{7,40})`?\]?(?:\([^)\s]*\))?"
AT_SHA = re.compile(r"\bat\s+" + SHA + r"(?![0-9A-Za-z])")
# One verdict, then "," or the end of the field: "verdict merge|fix first" is malformed.
VERDICT = re.compile(r"\bverdict:?\s+[*_`]*(merge|fix first)[*_`]*\s*(?:,|$)", re.IGNORECASE)
# A test line: "make <targets>: <status> at <sha>", all before the first ";".
# The targets are make targets, so they start with "make " (after emphasis or
# code markers) and hold no ":" or ";"; the status is whatever stands between
# the ":" and "at <sha>", and only "passed" counts.
TEST_LINE = re.compile(LEAD + r"(?P<targets>[*_`]*make [^:;]*?):\s*(?P<status>[^:;]*?)\s*\bat\s+"
                       + SHA + r"(?![0-9A-Za-z])")
# The list marker of a record line and the spaces after it: a test line may be
# indented by this much more than LEAD allows, as a continuation of the item.
LIST_ITEM = re.compile(r"^ {0,3}(?:[-*+]|[0-9]{1,9}[.)]) +")
# A thematic break: three or more of one of "*", "-" or "_", with spaces or tabs between
# and after, after up to three spaces. Mixed characters make no break.
THEMATIC_BREAK = re.compile(r"^ {0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*$")
# An ATX heading: one to six "#", then a space, a tab or the end of the line.
ATX_HEADING = re.compile(r"^ {0,3}#{1,6}(?:[ \t]|$)")
FENCE_OPEN = re.compile(r"^ {0,3}(`{3,}|~{3,})")
# An HTML block of CommonMark's type 2: a line that starts with "<!--", after up
# to three spaces. It runs to the first line that contains "-->".
HTML_BLOCK = re.compile(r"^ {0,3}<!--")
# Markdown's backslash escapes: a backslash before one of these is not a code span's start.
ESCAPABLE = set("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")


class GhError(Exception):
    """A failed or unreadable gh call."""


def find_close(lines, i, k):
    """Where the inline comment opened at lines[i][k] ends: (line index, offset after its
    "-->"), or None. It must end in the same paragraph, which is taken to run to the next
    blank line; past it, the "<!--" is plain text."""
    rest = lines[i][k:]
    if rest.startswith("<!-->"):
        return i, k + 5
    if rest.startswith("<!--->"):
        return i, k + 6
    end = lines[i].find("-->", k + 4)
    if end >= 0:
        return i, end + 3
    for j in range(i + 1, len(lines)):
        if not lines[j].strip():
            return None
        end = lines[j].find("-->")
        if end >= 0:
            return j, end + 3
    return None


def visible_lines(text):
    """The lines of Markdown text outside fenced code and HTML comments, following
    CommonMark 0.31. A line that starts with "<!--" opens an HTML block that runs to the
    line with "-->", or the end of the text. Elsewhere "<!-->" and "<!--->" are whole
    comments, and "<!--" opens an inline comment only when a "-->" follows in the same
    paragraph. A "<!--" in a code span on the same line opens nothing; a backtick with no
    closing run of the same length on the line, or one after a backslash, is plain text.
    Quoted and indented lines are kept here; RECORD_START and TEST_LINE do not match them.
    Returns (text, block) pairs: block is True for the first line of a fenced code block
    or an HTML block, whose text is not read, so that a list item can be seen to end."""
    lines = text.splitlines()
    out = []
    fence = None  # the opening fence while inside a fenced code block
    i = 0
    while i < len(lines):
        line = lines[i]
        if fence:
            if re.match(r"^ {0,3}(" + re.escape(fence[0]) + "{" + str(len(fence)) + r",})\s*$",
                        line):
                fence = None
            i += 1
            continue
        opened = FENCE_OPEN.match(line)
        if opened and not (opened.group(1)[0] == "`" and "`" in line[opened.end():]):
            fence = opened.group(1)
            out.append((line, True))
            i += 1
            continue
        if HTML_BLOCK.match(line):
            out.append((line, True))
            while i < len(lines) and "-->" not in lines[i]:
                i += 1
            if i == len(lines):
                break
            # GitHub shows the text after "-->" on the block's last line, so it is read as a
            # line of its own, through the inline comment rules below.
            lines[i] = lines[i][lines[i].find("-->") + 3:].lstrip(" ")
            line = lines[i]
            if not line.strip():
                i += 1
                continue
        kept, k = [], 0
        while k < len(line):
            if line[k] == "\\" and line[k + 1:k + 2] in ESCAPABLE:
                kept.append(line[k:k + 2])
                k += 2
            elif line[k] == "`":
                run = re.match(r"`+", line[k:]).group(0)
                close = re.compile(r"(?<!`)" + run + r"(?!`)").search(line, k + len(run))
                end = close.end() if close else k + len(run)
                kept.append(line[k:end])
                k = end
            elif line.startswith("<!--", k) and find_close(lines, i, k):
                j, after = find_close(lines, i, k)
                if j > i:  # the lines the comment spans are hidden; the text after it stays
                    out.append(("".join(kept), False))
                    kept, i, line = [], j, lines[j]
                k = after
            else:
                kept.append(line[k])
                k += 1
        out.append(("".join(kept), False))
        i += 1
    return out


def test_line(line):
    """(sha, status) when line is a test line, else None. status is lower case, without
    emphasis or code markers."""
    m = TEST_LINE.match(line)
    if not m:
        return None
    return m.group(3).lower(), m.group("status").strip("*_` ").lower()


def review_records(pr):
    """(records, skipped). records are (line, sha or None, verdict or None, tests), oldest
    first, where tests are the (sha, status) of the test lines after the record line and
    before the next one in the same post; skipped names the record lines that do not
    count, and why."""
    posts = []
    for c in pr.get("comments") or []:
        c = c or {}
        why = ("in a hidden comment" if c.get("isMinimized") else
               "from an author without write access"
               if c.get("authorAssociation") not in TRUSTED else None)
        posts.append((c.get("createdAt") or "", c.get("body") or "", why))
    for r in pr.get("reviews") or []:
        r = r or {}
        why = (f"in a {r.get('state', '').lower()} review"
               if r.get("state") in ("PENDING", "DISMISSED") else
               "from an author without write access"
               if r.get("authorAssociation") not in TRUSTED else None)
        posts.append((r.get("submittedAt") or "", r.get("body") or "", why))
    posts.sort(key=lambda p: p[0])  # stable: posts without a time keep their order
    posts.insert(0, ("", pr.get("body") or "", "in the body"))
    records, skipped = [], []
    for _, text, why in posts:
        tests = None  # the test lines of the post's latest counted record
        indent = 0  # while in that record's list item, the width of its marker
        blank = False  # whether a blank line came just before
        for line, block in visible_lines(text):
            lead = len(line) - len(line.lstrip(" "))
            if not block and not line.strip():
                blank = True
                continue
            # The list item ends at a line indented less than its content that is not a
            # lazy continuation: one after a blank line, a fence or HTML block, a new list
            # item, a quote, or a heading.
            # A thematic break less indented than the content ends it, with no blank line
            # needed: it cannot continue a paragraph. Indented to the content, it is inside the
            # item, as a break or a setext underline, and the item lasts.
            if indent and lead < indent and (block or blank or LIST_ITEM.match(line)
                                             or line.lstrip().startswith(">")
                                             or ATX_HEADING.match(line)
                                             or THEMATIC_BREAK.match(line)):
                indent = 0
            blank = False
            if block:
                continue
            if RECORD_START.match(line):
                tests = None
                item = LIST_ITEM.match(line)
                indent = len(item.group(0)) if item else 0
                if why:
                    skipped.append(why)
                    continue
                field = line.split(";", 1)[0]
                sha = AT_SHA.search(field)
                verdict = VERDICT.search(field)
                tests = []
                records.append((line.strip(),
                                sha.group(1).lower() if sha else None,
                                verdict.group(1).lower() if verdict else None,
                                tests))
            elif tests is not None:
                found = test_line(line[min(lead, indent):])
                if found:
                    tests.append(found)
    return records, skipped


def at_head(sha, head):
    return len(sha) >= 7 and head.lower().startswith(sha)


def check(pr, compare, default_branch, base_prs=(), allow_behind=False):
    """Return (findings, notes). findings are (rule, message) pairs. base_prs are the
    pull requests whose head is the base branch (gh pr list --head <base>)."""
    head = (pr.get("headRefOid") or "").lower()
    base = pr.get("baseRefName") or ""
    findings, notes = [], []

    behind = compare.get("behind_by")
    base_sha = ((compare.get("base_commit") or {}).get("sha") or "unknown")[:12]
    if behind:
        lacks = f"{behind} commit{'' if behind == 1 else 's'} behind {base}"
        if allow_behind:
            notes.append(f"[behind-base] ALLOW_BEHIND=1: the branch is {lacks} ({base} is at "
                         f"{base_sha}, the head is {head[:12]}); the tests have not run on the "
                         f"combined code, so say in the pull request why {base}'s new commits "
                         f"cannot affect it")
        else:
            findings.append(("behind-base",
                             f"the branch is {lacks} ({base} is at {base_sha}, the head is "
                             f"{head[:12]}); rebase onto {base}, run the tests at the new head, "
                             f"and post a review record at the new head sha"))

    if base != default_branch:
        own = [p for p in base_prs if p.get("headRefName") == base
               and not p.get("isCrossRepository")]
        open_prs = [p for p in own if p.get("state") == "OPEN"]
        if open_prs:
            lower = open_prs[0].get("number")
            findings.append(("stacked-base",
                             f"the base {base} is the branch of #{lower}, which is still open; "
                             f"a stack merges from the bottom up, so merge #{lower} first, then "
                             f"retarget this pull request"))
        elif own:
            done = own[-1]
            findings.append(("stacked-base",
                             f"the base {base} is the branch of #{done.get('number')}, which is "
                             f"{(done.get('state') or '').lower()}; retarget this pull request "
                             f"(gh pr edit <n> --base <branch>), rebase it, and post a review "
                             f"record at the new head"))
        else:
            notes.append(f"[stacked-base] the base {base} is not the default branch "
                         f"{default_branch}, and no pull request of this repository has it as "
                         f"its head")

    records, skipped = review_records(pr)
    for why in sorted(set(skipped)):
        n = skipped.count(why)
        notes.append(f"[review-record] {n} record line{'' if n == 1 else 's'} {why} "
                     f"{'is' if n == 1 else 'are'} not counted")
    if not records:
        findings.append(("review-record", "no review record in a comment or review"))
    else:
        line, sha, verdict, tests = records[-1]  # the latest record wins
        if sha is None or verdict is None:
            findings.append(("review-record",
                             "the latest review record does not follow the form "
                             "'Independent review: <who>, verdict merge, at <sha>; <summary>' "
                             f"(or verdict fix first): {line[:160]}"))
        else:
            if verdict != "merge":
                findings.append(("review-record",
                                 f"the latest review record (at {sha}) says verdict {verdict}, "
                                 f"not verdict merge"))
            if not at_head(sha, head):
                findings.append(("review-record",
                                 f"the latest review record is at {sha}, not at the head "
                                 f"{head[:12]}; have the reviewer check the head, or follow the "
                                 f"rebase rule, and record the head sha"))
            # A record not at the head already has a finding that says to rerun, so its
            # test line is read only at the head.
            if at_head(sha, head) and not tests:
                findings.append(("test-line",
                                 "the latest review record has no test line after it in the "
                                 "same comment or review, in the form 'make <targets>: passed "
                                 f"at {head[:7]}; <result>'"))
            elif at_head(sha, head) and not any(status == "passed" and at_head(t_sha, head)
                                                for t_sha, status in tests):
                said = ", ".join(f"'{status} at {t_sha}'" for t_sha, status in tests)
                findings.append(("test-line",
                                 f"the test line{'' if len(tests) == 1 else 's'} of the latest "
                                 f"review record say{'s' if len(tests) == 1 else ''} {said}, "
                                 f"not 'passed at {head[:7]}'; run the test targets at the "
                                 f"head and record them"))
    return findings, notes


def gh_json(args):
    try:
        out = subprocess.run(["gh"] + args, capture_output=True, text=True)
    except OSError as exc:
        raise GhError(f"could not run gh: {exc}")
    what = f"gh {args[0]} {args[1]}"
    if out.returncode != 0:
        raise GhError(f"{what} failed: "
                      f"{out.stderr.strip() or 'exit status ' + str(out.returncode)}")
    try:
        return json.loads(out.stdout)
    except ValueError as exc:
        raise GhError(f"{what} printed unreadable JSON: {exc}")


def gh_object(args):
    data = gh_json(args)
    if not isinstance(data, dict):
        raise GhError(f"gh {args[0]} {args[1]} printed JSON that is not an object")
    return data


def fetch(pr_number):
    """The pull request, the compare result, the default branch, and the base's pull requests."""
    pr = gh_object(["pr", "view", pr_number, "--json", PR_FIELDS])
    head, base = pr.get("headRefOid") or "", pr.get("baseRefName") or ""
    if not re.fullmatch(r"[0-9a-fA-F]{40}", head) or not base:
        raise GhError("gh pr view gave no head commit or base branch")
    path = f"repos/{{owner}}/{{repo}}/compare/{quote(base, safe='/')}...{head}?per_page=1"
    compare = gh_object(["api", path, "--jq", COMPARE_JQ])
    behind = compare.get("behind_by")
    if type(behind) is not int or behind < 0:
        raise GhError(f"the compare result has no usable behind_by: {compare}")
    repo = gh_object(["repo", "view", "--json", "defaultBranchRef"])
    default_branch = (repo.get("defaultBranchRef") or {}).get("name")
    if not default_branch:
        raise GhError("gh repo view gave no default branch")
    base_prs = []
    if base != default_branch:
        base_prs = gh_json(["pr", "list", "--head", base, "--state", "all",
                            "--json", "number,state,headRefName,isCrossRepository"])
        if not isinstance(base_prs, list):
            raise GhError("gh pr list printed JSON that is not a list")
    return pr, compare, default_branch, base_prs


def main(argv=None):
    ap = argparse.ArgumentParser(description="Check that a pull request is ready to merge.")
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--pr", help="pull request number")
    src.add_argument("--self-test", action="store_true", help="run the self-test with a stub gh")
    ap.add_argument("--allow-behind", action="store_true",
                    help="accept a branch behind its base, and print both shas")
    try:
        args = ap.parse_args(argv)
    except SystemExit as exc:
        return 0 if exc.code == 0 else 2
    if args.self_test:
        return self_test()
    if not re.fullmatch(r"[1-9][0-9]*", args.pr):
        print(f"ERROR: --pr takes a pull request number, not {args.pr!r}", file=sys.stderr)
        return 2
    try:
        pr, compare, default_branch, base_prs = fetch(args.pr)
    except GhError as exc:
        print(f"ERROR: PR #{args.pr}: {exc}", file=sys.stderr)
        return 2
    findings, notes = check(pr, compare, default_branch, base_prs,
                            allow_behind=args.allow_behind)
    label = f"PR #{args.pr}"
    for note in notes:
        print(f"{label}: {note}")
    for rule, message in findings:
        print(f"{label}: [{rule}] {message}")
    head, base = pr["headRefOid"].lower(), pr["baseRefName"]
    if findings:
        print(f"{label}: not ready to merge into {base} (see {DOC})")
        return 1
    base_sha = ((compare.get("base_commit") or {}).get("sha") or "")[:12]
    contains = f", which contains {base} at {base_sha}" if compare.get("behind_by") == 0 else ""
    print(f"{label}: ready to merge into {base} at {head[:12]}{contains}")
    print(f"{label}: merge with: gh pr merge {args.pr} --merge --match-head-commit {head}")
    return 0


# ---------------------------------------------------------------- self-test

STUB_GH = r'''
import json, os, sys
d = os.environ["MERGE_CHECK_STUB_DIR"]
with open(os.path.join(d, "calls"), "a") as fh:
    fh.write(json.dumps(sys.argv[1:]) + "\n")
kinds = {("pr", "view"): "pr", ("pr", "list"): "prlist", ("repo", "view"): "repo"}
kind = "compare" if sys.argv[1:2] == ["api"] else kinds.get(tuple(sys.argv[1:3]))
if kind is None:
    sys.exit("stub gh: unexpected call " + " ".join(sys.argv[1:]))
fail = os.path.join(d, kind + ".fail")
if os.path.exists(fail):
    sys.stderr.write(open(fail).read())
    sys.exit(1)
sys.stdout.write(open(os.path.join(d, kind + ".json")).read())
'''

HEAD = "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678"
OLD = "0f1e2d3c4b5a69788796a5b4c3d2e1f001234567"
BASE_SHA = "9988776655443322110099887766554433221100"
REPO = {"defaultBranchRef": {"name": "main"}}


def _c(body, association="OWNER", minimized=False):
    """A comment with the fields the check reads."""
    return {"body": body, "authorAssociation": association, "isMinimized": minimized}


def _pr(*comments, body="Fixes #1.", reviews=(), base="main"):
    """comments are bodies (from the owner) or dicts from _c, posted in order."""
    posted = []
    for i, c in enumerate(comments):
        c = dict(c) if isinstance(c, dict) else _c(c)
        c["createdAt"] = f"2026-01-01T00:00:{i:02d}Z"
        posted.append(c)
    return {"headRefOid": HEAD, "baseRefName": base, "body": body,
            "comments": posted, "reviews": list(reviews)}


def _review(body, when="2026-01-02T00:00:00Z", state="APPROVED", association="OWNER"):
    return {"body": body, "submittedAt": when, "state": state, "authorAssociation": association}


def _cmp(behind=0):
    return {"status": "behind" if behind else "ahead", "ahead_by": 2, "behind_by": behind,
            "base_commit": {"sha": BASE_SHA}}


def _record(verdict="merge", sha=HEAD[:7], summary="findings: none"):
    return (f"Written with Claude Code\n\nIndependent review: a separate agent, verdict {verdict}, "
            f"at {sha}; {summary}\nmake test, make pytest-all: passed at {sha}; all passed")


def self_test():
    script = os.path.abspath(__file__)
    tmp = tempfile.mkdtemp(prefix="merge-check-test.")
    failures = []
    try:
        bindir = os.path.join(tmp, "bin")
        stub_dir = os.path.join(tmp, "stub")
        os.mkdir(bindir)
        os.mkdir(stub_dir)
        stub_py = os.path.join(tmp, "stub_gh.py")
        with open(stub_py, "w") as fh:
            fh.write(STUB_GH)
        gh = os.path.join(bindir, "gh")
        with open(gh, "w") as fh:
            fh.write('#!/bin/sh\nexec "$MERGE_CHECK_STUB_PYTHON" "$MERGE_CHECK_STUB_PY" "$@"\n')
        os.chmod(gh, 0o755)
        env = dict(os.environ, PATH=bindir + os.pathsep + os.environ.get("PATH", ""),
                   MERGE_CHECK_STUB_DIR=stub_dir, MERGE_CHECK_STUB_PYTHON=sys.executable,
                   MERGE_CHECK_STUB_PY=stub_py)

        def run(name, pr, compare, args=("--pr", "7"), want_status=0, want=(), not_want=(),
                repo=REPO, prlist=(), fail=None, want_calls=(), not_want_calls=()):
            for f in os.listdir(stub_dir):
                os.remove(os.path.join(stub_dir, f))
            for kind, data in (("pr", pr), ("compare", compare), ("repo", repo),
                               ("prlist", list(prlist))):
                if data is not None:
                    with open(os.path.join(stub_dir, kind + ".json"), "w") as fh:
                        fh.write(data if isinstance(data, str) else json.dumps(data))
            for kind, msg in (fail or {}).items():
                with open(os.path.join(stub_dir, kind + ".fail"), "w") as fh:
                    fh.write(msg)
            out = subprocess.run([sys.executable, script] + list(args), env=env,
                                 capture_output=True, text=True)
            text = out.stdout + out.stderr
            calls_file = os.path.join(stub_dir, "calls")
            calls = open(calls_file).read() if os.path.exists(calls_file) else ""
            problems = []
            if out.returncode != want_status:
                problems.append(f"exit status {out.returncode}, expected {want_status}")
            problems += [f"output lacks {w!r}" for w in want if w not in text]
            problems += [f"output has {w!r}" for w in not_want if w in text]
            problems += [f"gh calls lack {w!r}" for w in want_calls if w not in calls]
            problems += [f"gh calls have {w!r}" for w in not_want_calls if w in calls]
            if problems:
                failures.append(name)
                print(f"FAIL: {name}: " + "; ".join(problems))
                print("      output: " + text.strip().replace("\n", "\n              "))
            else:
                print(f"ok: {name}")

        ready = "ready to merge into main at " + HEAD[:12]
        merge_cmd = f"gh pr merge 7 --merge --match-head-commit {HEAD}"
        malformed = "does not follow the form"
        rec = f"Independent review: x, verdict merge, at {HEAD[:7]}; ok"
        tested = f"make test: passed at {HEAD[:7]}; all passed"
        no_test = "has no test line"

        # The four checks: review-record and behind-base here; test-line and stacked-base
        # in their own sections below.
        run("a merge record at the head is ready, with the merge command", _pr(_record()),
            _cmp(), want=[ready, f"which contains main at {BASE_SHA[:12]}", merge_cmd],
            want_calls=['"pr", "view", "7", "--json", "' + PR_FIELDS + '"',
                        f"compare/main...{HEAD}?per_page=1", '"repo", "view"'],
            not_want_calls=['"pr", "list"'])
        run("a record at an old sha is not ready", _pr(_record(sha=OLD[:9])), _cmp(),
            want_status=1, want=[f"is at {OLD[:9]}, not at the head {HEAD[:12]}", "not ready"],
            not_want=[merge_cmd])
        run("a record that says fix first is not ready", _pr(_record("fix first")), _cmp(),
            want_status=1, want=["says verdict fix first"], not_want=["not at the head"])
        run("a later fix first record replaces a merge record",
            _pr(_record(), _record("fix first")), _cmp(), want_status=1, want=["fix first"])
        run("a later merge record at the head replaces fix first",
            _pr(_record("fix first", sha=OLD[:7]), _record()), _cmp(), want=[ready])
        run("no record is not ready", _pr("Written with Claude Code\n\nLooks fine to me."),
            _cmp(), want_status=1, want=["no review record"])
        run("a branch behind its base is not ready", _pr(_record()), _cmp(3), want_status=1,
            want=["3 commits behind main", f"main is at {BASE_SHA[:12]}", "rebase onto main"])
        run("one commit behind is singular", _pr(_record()), _cmp(1), want_status=1,
            want=["1 commit behind main"])
        run("ALLOW_BEHIND accepts a branch behind its base, and says so", _pr(_record()),
            _cmp(3), args=("--pr", "7", "--allow-behind"),
            want=["ALLOW_BEHIND=1", "3 commits behind main", ready, merge_cmd],
            not_want=["which contains"])
        run("ALLOW_BEHIND does not excuse a missing record", _pr(), _cmp(3),
            args=("--pr", "7", "--allow-behind"), want_status=1, want=["no review record"])

        # Where a record may be, and who may post it.
        run("a record in the body does not count, and a note says so", _pr(body=_record()),
            _cmp(), want_status=1, want=["no review record", "the body is not counted"])
        run("a record in the body does not replace a later comment",
            _pr(_record("fix first"), body=_record()), _cmp(), want_status=1,
            want=["fix first"])
        for assoc in ("MEMBER", "COLLABORATOR"):
            run(f"a record from a {assoc} counts", _pr(_c(_record(), assoc)), _cmp(),
                want=[ready])
        for assoc in ("CONTRIBUTOR", "FIRST_TIME_CONTRIBUTOR", "NONE"):
            run(f"a record from a {assoc} does not count, and a note says so",
                _pr(_c(_record(), assoc)), _cmp(), want_status=1,
                want=["no review record", "without write access"])
        run("a later record from a CONTRIBUTOR does not replace an owner's record",
            _pr(_record(), _c(_record("fix first"), "CONTRIBUTOR")), _cmp(), want=[ready])
        run("a record in a hidden comment does not count",
            _pr(_record("fix first"), _c(_record(), minimized=True)), _cmp(), want_status=1,
            want=["fix first", "hidden"])
        run("a record in a review counts in time order",
            _pr(_record("fix first"), reviews=[_review(_record())]), _cmp(), want=[ready])
        run("a record in a review from a CONTRIBUTOR does not count",
            _pr(reviews=[_review(_record(), association="CONTRIBUTOR")]), _cmp(),
            want_status=1, want=["no review record"])
        run("a record in a pending or dismissed review does not count",
            _pr(_record("fix first"), reviews=[_review(_record(), state="PENDING"),
                                               _review(_record(), state="DISMISSED")]),
            _cmp(), want_status=1, want=["fix first"])

        # The form of a record.
        run("a full sha, a code span, and a link all match the head",
            _pr("Independent review: x, verdict merge, at " + HEAD + "; ok\n" + tested,
                "Independent review: x, verdict merge, at `" + HEAD[:10] + "`; ok\n" + tested,
                f"- **Independent review:** x, verdict **merge**, at [`{HEAD[:7]}`]"
                f"(https://example.com/commit/{HEAD}); ok\n{tested}"),
            _cmp(), want=[ready])
        run("a six-character sha does not follow the form",
            _pr("Independent review: x, verdict merge, at " + HEAD[:6] + "; ok"), _cmp(),
            want_status=1, want=[malformed])
        run("a malformed latest record is reported, not skipped",
            _pr(_record(), "Independent review: x, verdict merge; at the head"), _cmp(),
            want_status=1, want=[malformed])
        run("a sha after the first semicolon is not the record's sha",
            _pr(f"Independent review: x, verdict merge; fixed at {HEAD[:7]}"), _cmp(),
            want_status=1, want=[malformed])
        run("the verdict left as 'merge|fix first' does not follow the form",
            _pr(f"Independent review: x, verdict merge|fix first, at {HEAD[:7]}; ok"), _cmp(),
            want_status=1, want=[malformed])
        run("a verdict followed by more words does not follow the form",
            _pr(f"Independent review: x, verdict merge after fixes, at {HEAD[:7]}; ok"),
            _cmp(), want_status=1, want=[malformed])
        run("a verdict at the end of the field follows the form",
            _pr(f"Independent review: x, at {HEAD[:7]}, verdict merge; ok\n{tested}"), _cmp(),
            want=[ready])
        run("quoted lines, code, HTML comments, and mid-line mentions are not records",
            _pr(_record(sha=OLD[:7]),
                f"> Independent review: x, verdict merge, at {HEAD[:7]}; quoted",
                f"```\nIndependent review: x, verdict merge, at {HEAD[:7]}; example\n```",
                f"~~~~\n```\nIndependent review: x, verdict merge, at {HEAD[:7]}; a ``` line "
                f"does not close a ~~~~ fence\n~~~~",
                f"````\n```\nIndependent review: x, verdict merge, at {HEAD[:7]}; a shorter "
                f"fence does not close\n````",
                f"    Independent review: x, verdict merge, at {HEAD[:7]}; indented code",
                f"\tIndependent review: x, verdict merge, at {HEAD[:7]}; tab-indented code",
                f"<!-- Independent review: x, verdict merge, at {HEAD[:7]}; hidden -->",
                f"<!--\nIndependent review: x, verdict merge, at {HEAD[:7]}; hidden\n-->",
                f"The form is `Independent review: x, verdict merge, at {HEAD[:7]}`."),
            _cmp(), want_status=1, want=[f"is at {OLD[:7]}"])
        run("a record after a closed fence and a closed HTML comment counts",
            _pr(_record("fix first"),
                f"<!-- note -->\n```\ncode\n```\n~~~\n```\n~~~\n{_record()}"),
            _cmp(), want=[ready])

        # Headings, list items, and code spans around a record.
        for marker in ("# ", "## ", "###### ", "- ", "* ", "+ ", "1. ", "12) "):
            run(f"a record after a {marker.strip()!r} marker counts",
                _pr(_record("fix first"), f"{marker}{rec}\n{tested}"), _cmp(), want=[ready])
        run("a heading or list record in a quote, a fence, or a comment is still skipped",
            _pr(_record(sha=OLD[:7]),
                f"> ## {rec}\n> {tested}",
                f"> 1. {rec}\n> {tested}",
                f"```\n## {rec}\n{tested}\n```",
                f"<!--\n- {rec}\n{tested}\n-->"),
            _cmp(), want_status=1, want=[f"is at {OLD[:7]}"])
        run("seven # marks are not a heading, so the line is not a record",
            _pr(_record(sha=OLD[:7]), f"####### {rec}\n{tested}"), _cmp(), want_status=1,
            want=[f"is at {OLD[:7]}"])
        run("a <!-- in a code span does not open a comment",
            _pr(_record("fix first"),
                f"Never leave a `<!--` open; ``a `<!--` b`` is code too.\n{rec}\n{tested}"),
            _cmp(), want=[ready])
        run("a <!-- after an unclosed backtick or an escaped one still opens a comment",
            _pr(_record(sha=OLD[:7]),
                f"An open ` then <!-- hides\n{rec}\n{tested}\n-->",
                f"An escaped \\`<!-- ` hides\n{rec}\n{tested}\n-->"),
            _cmp(), want_status=1, want=[f"is at {OLD[:7]}"])

        # HTML comments, as CommonMark 0.31 reads them.
        # A later --> would close the comment, so the first four show <!--> and <!---> are
        # complete comments.
        for text in ("Avoid writing <!--> in bodies.", "Avoid writing <!---> in bodies.",
                     "<!-->", "<!--->"):
            run(f"a record after {text!r} counts",
                _pr(_record("fix first"), f"{text}\n{rec}\n{tested}\n-->"), _cmp(),
                want=[ready])
        for text in ("Avoid writing <!-- in bodies.",
                     "Avoid writing <!-- here.\n\nThe --> below is plain text."):
            run(f"a record after {text!r}, with no --> in its paragraph, counts",
                _pr(_record("fix first"), f"{text}\n{rec}\n{tested}"), _cmp(), want=[ready])
        run("a comment that starts a line runs to the line with -->, past blank lines",
            _pr(_record(sha=OLD[:7]),
                f"<!-- starts a block\n\n{rec}\n{tested}\n\n-->",
                f"   <!--\n{rec}\n{tested}\n-->",
                f"<!-- never closed\n{rec}\n{tested}"),
            _cmp(), want_status=1, want=[f"is at {OLD[:7]}"])
        run("a record after --> on the last line of a comment block counts",
            _pr(_record(), f"<!-- x --> {rec.replace('merge', 'fix first')}\n{tested}"),
            _cmp(), want_status=1, want=["says verdict fix first"])
        run("a record after --> on the last line of a multi-line comment block counts",
            _pr(_record(), f"<!-- a note\nmore -->  {rec.replace('merge', 'fix first')}\n{tested}"),
            _cmp(), want_status=1, want=["says verdict fix first"])
        run("text after --> on a block's last line goes through the inline comment rules",
            _pr(_record("fix first"), f"<!-- x --> <!-- y --> {rec}\n{tested}"), _cmp(),
            want=[ready])
        run("an inline comment hides the lines up to its --> in the same paragraph",
            _pr(_record(sha=OLD[:7]), f"Some text <!-- a note\n{rec}\n{tested}\nends --> here"),
            _cmp(), want_status=1, want=[f"is at {OLD[:7]}"])

        # The test line.
        run("a test line that says passed at the head is ready",
            _pr(f"{rec}\nmake test, make pytest-all: passed at {HEAD[:7]}; 46 passed"), _cmp(),
            want=[ready])
        run("a test line at an old sha is not ready",
            _pr(f"{rec}\nmake test: passed at {OLD[:7]}; all passed"), _cmp(), want_status=1,
            want=["test line", f"passed at {OLD[:7]}", "not ready"], not_want=[merge_cmd])
        run("a record with no test line is not ready", _pr(rec), _cmp(), want_status=1,
            want=["[test-line]", no_test, "not ready"], not_want=[merge_cmd])
        run("a test line that says failed is not ready",
            _pr(f"{rec}\nmake test: failed at {HEAD[:7]}; 2 failed"), _cmp(), want_status=1,
            want=["[test-line]", f"failed at {HEAD[:7]}", "not ready"])
        run("a test line in a different comment than the record is not ready",
            _pr(rec, tested), _cmp(), want_status=1, want=[no_test])
        run("a test line before the record line is not the record's",
            _pr(f"{tested}\n{rec}"), _cmp(), want_status=1, want=[no_test])
        run("an earlier record's test line does not carry over to a later record",
            _pr(f"{rec}\n{tested}", rec), _cmp(), want_status=1, want=[no_test])
        run("a test line in a quote, a fence, or a comment does not count",
            _pr(f"{rec}\n> {tested}\n```\n{tested}\n```\n<!-- {tested} -->\n    {tested}"),
            _cmp(), want_status=1, want=[no_test])
        run("one test line at the head among several is enough",
            _pr(f"{rec}\nmake pytest-all: failed at {OLD[:7]}; 1 failed\n"
                f"make test, make pytest-all: passed at {HEAD[:7]}; 1 known failure"),
            _cmp(), want=[ready])
        run("a test line may say PASSED, list its targets in code, and link its sha",
            _pr(f"{rec}\n- `make test`: **PASSED** at [`{HEAD[:9]}`]"
                f"(https://example.com/commit/{HEAD}); ok"), _cmp(), want=[ready])
        run("a test line with a six-character sha is not at the head",
            _pr(f"{rec}\nmake test: passed at {HEAD[:6]}; ok"), _cmp(), want_status=1,
            not_want=[merge_cmd])
        run("a passed after the first semicolon does not make a test line",
            _pr(f"{rec}\nmake test: ran; passed at {HEAD[:7]}"), _cmp(), want_status=1,
            not_want=[merge_cmd])
        for label in ("Range-diff", "Findings"):
            run(f"a {label}: line is not a test line, as its targets are not make targets",
                _pr(f"{rec}\n{label}: passed at {HEAD[:7]}; ok"), _cmp(), want_status=1,
                want=[no_test])
        for marker, indent in (("- ", "  "), ("- ", "     "), ("1. ", "   "), ("12) ", "      ")):
            run(f"a test line indented {len(indent)} spaces under a {marker.strip()!r} record "
                f"counts", _pr(f"{marker}{rec}\n{indent}{tested}"), _cmp(), want=[ready])
        for gap in ("\n\n  ", "\n\n    "):
            run(f"a test line after a blank line, indented {len(gap) - 2} spaces, is still in the "
                f"list item", _pr(f"- {rec}{gap}{tested}"), _cmp(), want=[ready])
        for ender in ("\n\nAfter the list.\n", "\n```\nx\n```", "\n<!-- x -->",
                      "\n- another item\n"):
            run(f"once {ender.strip()!r} ends the list item, a test line indented four spaces "
                f"does not count", _pr(f"- {rec}{ender}\n    {tested}"), _cmp(), want_status=1,
                want=[no_test])
        for brk in ("***", "---", "___", "* * *", "- - -", "_ _ _", "- - - -", " ***", "***  "):
            run(f"a thematic break {brk!r} ends a list item, so a test line indented four "
                f"spaces after it does not count", _pr(f"- {rec}\n{brk}\n    {tested}"),
                _cmp(), want_status=1, want=[no_test])
            run(f"a thematic break {brk!r} after a blank line ends a list item too",
                _pr(f"- {rec}\n\n{brk}\n    {tested}"), _cmp(), want_status=1, want=[no_test])
        run("a test line at the left margin after a thematic break still counts",
            _pr(f"- {rec}\n***\n{tested}"), _cmp(), want=[ready])
        for near in ("**", "*-*", "_-_", "-- ", "--", "#5 done", "#hashtag"):
            run(f"{near!r} at the left margin is no thematic break or heading, so it does not "
                f"end a list item", _pr(f"- {rec}\n{near}\n    {tested}"), _cmp(), want=[ready])
        run("a --- under a record that is not a list item is a setext underline, and the test "
            "line after it counts", _pr(f"{rec}\n---\n{tested}"), _cmp(), want=[ready])
        run("a --- indented to a list item's content is a setext underline in the item, which "
            "lasts", _pr(f"- {rec}\n  more words\n  ---\n     {tested}"), _cmp(), want=[ready])
        run("a *** indented to a list item's content is a break inside the item, which lasts",
            _pr(f"- {rec}\n  ***\n     {tested}"), _cmp(), want=[ready])
        run("a list item that is not a break, such as '- text' or '*text*', is not ended by "
            "the break rule", _pr(f"- {rec}\n  - note\n  *note*\n     {tested}"), _cmp(),
            want=[ready])
        run("a test line indented more than three spaces past a list item's content is code",
            _pr(f"- {rec}\n      {tested}"), _cmp(), want_status=1, want=[no_test])
        run("a record at an old sha gets no test-line finding",
            _pr(f"Independent review: x, verdict merge, at {OLD[:7]}; ok"), _cmp(),
            want_status=1, want=[f"is at {OLD[:7]}"], not_want=["[test-line]"])

        # Stacked pull requests.
        lower = {"number": 6, "state": "OPEN", "headRefName": "feat/lower-step",
                 "isCrossRepository": False}
        run("a stacked pull request whose base's pull request is open is not ready",
            _pr(_record(), base="feat/lower-step"), _cmp(), prlist=[lower], want_status=1,
            want=["#6, which is still open", "merge #6 first", "not ready"],
            not_want=["gh pr merge", "merge with:", f"feat/lower-step at {HEAD[:12]}"],
            want_calls=[f"compare/feat/lower-step...{HEAD}?per_page=1",
                        '"pr", "list", "--head", "feat/lower-step"'])
        run("a stacked pull request behind its base branch is not ready",
            _pr(_record(), base="feat/lower-step"), _cmp(2), prlist=[lower], want_status=1,
            want=["2 commits behind feat/lower-step", "rebase onto feat/lower-step"])
        for state in ("MERGED", "CLOSED"):
            run(f"a stacked pull request whose base's pull request is {state} is not ready",
                _pr(_record(), base="feat/lower-step"), _cmp(),
                prlist=[dict(lower, state=state)], want_status=1,
                want=[f"#6, which is {state.lower()}", "retarget"])
        run("an open pull request for the base wins over an older closed one",
            _pr(_record(), base="feat/lower-step"), _cmp(),
            prlist=[dict(lower, number=5, state="CLOSED"), lower], want_status=1,
            want=["merge #6 first"], not_want=["#5"])
        run("a pull request from a fork with the base's name is not the base's",
            _pr(_record(), base="feat/lower-step"), _cmp(),
            prlist=[dict(lower, state="MERGED", isCrossRepository=True)],
            want=["ready to merge into feat/lower-step", merge_cmd], not_want=["retarget"])
        run("a base branch that is not the default and has no pull request is noted",
            _pr(_record(), base="release"), _cmp(), want=["ready to merge into release",
                                                          "not the default branch"])

        # Errors.
        run("a failed gh pr view is exit 2", None, None, want_status=2,
            fail={"pr": "no pull requests found"}, want=["no pull requests found"])
        run("a failed compare call is exit 2, never a pass", _pr(_record()), None,
            want_status=2, fail={"compare": "HTTP 404: Not Found"}, want=["HTTP 404"],
            not_want=["ready to merge"])
        run("a compare result without behind_by is exit 2", _pr(_record()),
            {"status": "ahead"}, want_status=2, want=["no usable behind_by"])
        run("a failed gh repo view is exit 2", _pr(_record()), _cmp(), want_status=2,
            fail={"repo": "HTTP 502"}, want=["HTTP 502"], not_want=["ready to merge"])
        run("a failed gh pr list for a stacked base is exit 2",
            _pr(_record(), base="feat/lower-step"), _cmp(), want_status=2,
            fail={"prlist": "HTTP 502"}, want=["HTTP 502"], not_want=["ready to merge"])
        run("unreadable gh output is exit 2", "not json", None, want_status=2,
            want=["unreadable JSON"])
        run("a pull request number that is not a number is exit 2", None, None,
            args=("--pr", "7; rm"), want_status=2, want=["takes a pull request number"])
        run("no arguments is exit 2", None, None, args=(), want_status=2)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    if failures:
        print(f"check_merge_ready self-test: {len(failures)} FAILED")
        return 1
    print("check_merge_ready self-test: all passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""check_merge_ready.py -- check that a pull request is ready to merge.

Usage: scripts/check_merge_ready.py --pr N [--allow-behind]
       scripts/check_merge_ready.py --self-test

`make merge-check PR=<n> [ALLOW_BEHIND=1]` runs it. "Merging Pull Requests"
in docs/manager-agent.md gives the rules it checks; this script only reads.

It reads the pull request with
  gh pr view N --json headRefOid,baseRefName,body,comments,reviews
and asks the GitHub compare API whether the branch contains its base branch:
  gh api repos/{owner}/{repo}/compare/<baseRefName>...<headRefOid>
The base is whatever branch the pull request targets, so a stacked pull
request, whose base is another pull request's branch, is compared with that
branch. No local fetch is needed. Both calls use the repository of the
current directory.

It reports the pull request not ready unless:

- behind-base: the branch contains the current head of its base branch
  (the compare API's behind_by is 0). --allow-behind (ALLOW_BEHIND=1)
  accepts a branch behind its base and prints both shas.
- review-record: the latest review record is at the head commit and says
  verdict merge. A review record is a line that starts with
  "Independent review:", in the form
    Independent review: <who>, verdict merge|fix first, at <sha>; <summary>
  The verdict and the sha come before the first ";". The sha may be bare,
  in a code span, or a Markdown link, and a sha of 7 or more characters
  matches the head by prefix. Records are read from the body first, then
  from comments and reviews in the order they were posted, so a later
  record replaces an earlier one. A record line that does not follow the
  form counts as the latest record and is reported. Quoted lines ("> ")
  and fenced code blocks are skipped.

Exit status: 0 ready, 1 not ready (the reasons are printed), 2 on a usage
error or a failed or unreadable gh call.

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

# A record line starts with "Independent review:", after optional spaces, a
# list marker, or emphasis markers.
RECORD_START = re.compile(r"^\s*(?:[-*+]\s+)?[*_]*Independent review[*_]*:", re.IGNORECASE)
# A sha, bare, in a code span, or as a Markdown link: [`1a2b3c4`](https://...)
SHA = r"\[?`?([0-9a-fA-F]{7,40})`?\]?(?:\([^)\s]*\))?"
AT_SHA = re.compile(r"\bat\s+" + SHA + r"(?![0-9A-Za-z])")
VERDICT = re.compile(r"\bverdict:?\s+[*_`]*(merge|fix first)[*_`]*(?![\w-])", re.IGNORECASE)
FENCE = re.compile(r"^\s*(```|~~~)")


class GhError(Exception):
    """A failed or unreadable gh call."""


def post_texts(pr):
    """The body first, then comments and reviews in the order they were posted."""
    posts = [((c or {}).get("createdAt") or "", (c or {}).get("body") or "")
             for c in pr.get("comments") or []]
    posts += [((r or {}).get("submittedAt") or "", (r or {}).get("body") or "")
              for r in pr.get("reviews") or []]
    posts.sort(key=lambda p: p[0])  # stable: posts without a time keep their order
    return [pr.get("body") or ""] + [body for _, body in posts]


def review_records(pr):
    """(line, sha or None, verdict or None) for each record line, oldest first."""
    records = []
    for text in post_texts(pr):
        in_fence = False
        for line in text.splitlines():
            if FENCE.match(line):
                in_fence = not in_fence
                continue
            if in_fence or not RECORD_START.match(line):
                continue
            head = line.split(";", 1)[0]
            sha = AT_SHA.search(head)
            verdict = VERDICT.search(head)
            records.append((line.strip(),
                            sha.group(1).lower() if sha else None,
                            verdict.group(1).lower() if verdict else None))
    return records


def at_head(sha, head):
    return len(sha) >= 7 and head.lower().startswith(sha)


def check(pr, compare, allow_behind=False):
    """Return (findings, notes). findings are (rule, message) pairs."""
    head = (pr.get("headRefOid") or "").lower()
    base = pr.get("baseRefName") or ""
    findings, notes = [], []

    behind = compare.get("behind_by")
    base_sha = ((compare.get("base_commit") or {}).get("sha") or "unknown")[:12]
    if behind:
        lacks = f"{behind} commit{'' if behind == 1 else 's'} behind {base}"
        if allow_behind:
            notes.append(f"[behind-base] ALLOW_BEHIND=1: the branch is {lacks} ({base} is at "
                         f"{base_sha}, the head is {head[:12]}); make test has not run on the "
                         f"combined code, so say in the pull request why {base}'s new commits "
                         f"cannot affect it")
        else:
            findings.append(("behind-base",
                             f"the branch is {lacks} ({base} is at {base_sha}, the head is "
                             f"{head[:12]}); rebase onto {base}, run make test at the new head, "
                             f"and post a review record at the new head sha"))

    records = review_records(pr)
    if not records:
        findings.append(("review-record", "no review record in the body, comments, or reviews"))
    else:
        line, sha, verdict = records[-1]  # the latest record wins
        if sha is None or verdict is None:
            findings.append(("review-record",
                             "the latest review record does not follow the form "
                             "'Independent review: <who>, verdict merge|fix first, at <sha>; "
                             f"<summary>': {line[:160]}"))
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
    return findings, notes


def gh_json(args):
    try:
        out = subprocess.run(["gh"] + args, capture_output=True, text=True)
    except OSError as exc:
        raise GhError(f"could not run gh: {exc}")
    if out.returncode != 0:
        raise GhError(f"gh {args[0]} {args[1]} failed: "
                      f"{out.stderr.strip() or 'exit status ' + str(out.returncode)}")
    try:
        data = json.loads(out.stdout)
    except ValueError as exc:
        raise GhError(f"gh {args[0]} {args[1]} printed unreadable JSON: {exc}")
    if not isinstance(data, dict):
        raise GhError(f"gh {args[0]} {args[1]} printed JSON that is not an object")
    return data


def fetch(pr_number):
    """The pull request and the compare result for its branch."""
    pr = gh_json(["pr", "view", pr_number, "--json", PR_FIELDS])
    head, base = pr.get("headRefOid") or "", pr.get("baseRefName") or ""
    if not re.fullmatch(r"[0-9a-fA-F]{40}", head) or not base:
        raise GhError("gh pr view gave no head commit or base branch")
    path = f"repos/{{owner}}/{{repo}}/compare/{quote(base, safe='/')}...{head}?per_page=1"
    compare = gh_json(["api", path, "--jq", COMPARE_JQ])
    behind = compare.get("behind_by")
    if type(behind) is not int or behind < 0:
        raise GhError(f"the compare result has no usable behind_by: {compare}")
    return pr, compare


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
        pr, compare = fetch(args.pr)
    except GhError as exc:
        print(f"ERROR: PR #{args.pr}: {exc}", file=sys.stderr)
        return 2
    findings, notes = check(pr, compare, allow_behind=args.allow_behind)
    label = f"PR #{args.pr}"
    for note in notes:
        print(f"{label}: {note}")
    for rule, message in findings:
        print(f"{label}: [{rule}] {message}")
    head, base = pr["headRefOid"][:12], pr["baseRefName"]
    if findings:
        print(f"{label}: not ready to merge into {base} (see {DOC})")
        return 1
    base_sha = ((compare.get("base_commit") or {}).get("sha") or "")[:12]
    contains = f", which contains {base} at {base_sha}" if compare.get("behind_by") == 0 else ""
    print(f"{label}: ready to merge into {base} at {head}{contains}")
    return 0


# ---------------------------------------------------------------- self-test

STUB_GH = r'''
import json, os, sys
d = os.environ["MERGE_CHECK_STUB_DIR"]
with open(os.path.join(d, "calls"), "a") as fh:
    fh.write(json.dumps(sys.argv[1:]) + "\n")
kind = "pr" if sys.argv[1:3] == ["pr", "view"] else "compare" if sys.argv[1] == "api" else None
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


def _pr(*comments, body="Fixes #1.", reviews=(), base="main"):
    return {
        "headRefOid": HEAD, "baseRefName": base, "body": body,
        "comments": [{"createdAt": f"2026-01-01T00:00:{i:02d}Z", "body": c}
                     for i, c in enumerate(comments)],
        "reviews": list(reviews),
    }


def _cmp(behind=0):
    return {"status": "behind" if behind else "ahead", "ahead_by": 2, "behind_by": behind,
            "base_commit": {"sha": BASE_SHA}}


def _record(verdict="merge", sha=HEAD[:7], summary="findings: none"):
    return (f"Written with Claude Code\n\nIndependent review: a separate agent, verdict {verdict}, "
            f"at {sha}; {summary}\nmake test: passed at {sha}; all checks passed")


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
                pr_fail=None, compare_fail=None, want_calls=None):
            for f in os.listdir(stub_dir):
                os.remove(os.path.join(stub_dir, f))
            for kind, data in (("pr", pr), ("compare", compare)):
                if data is not None:
                    with open(os.path.join(stub_dir, kind + ".json"), "w") as fh:
                        fh.write(data if isinstance(data, str) else json.dumps(data))
            for kind, msg in (("pr", pr_fail), ("compare", compare_fail)):
                if msg is not None:
                    with open(os.path.join(stub_dir, kind + ".fail"), "w") as fh:
                        fh.write(msg)
            out = subprocess.run([sys.executable, script] + list(args), env=env,
                                 capture_output=True, text=True)
            text = out.stdout + out.stderr
            problems = []
            if out.returncode != want_status:
                problems.append(f"exit status {out.returncode}, expected {want_status}")
            problems += [f"output lacks {w!r}" for w in want if w not in text]
            problems += [f"output has {w!r}" for w in not_want if w in text]
            if want_calls is not None:
                calls_file = os.path.join(stub_dir, "calls")
                calls = open(calls_file).read() if os.path.exists(calls_file) else ""
                problems += [f"gh calls lack {w!r}" for w in want_calls if w not in calls]
            if problems:
                failures.append(name)
                print(f"FAIL: {name}: " + "; ".join(problems))
                print("      output: " + text.strip().replace("\n", "\n              "))
            else:
                print(f"ok: {name}")

        ready = "ready to merge into main at " + HEAD[:12]
        run("a merge record at the head is ready", _pr(_record()), _cmp(),
            want=[ready, f"which contains main at {BASE_SHA[:12]}"],
            want_calls=['"pr", "view", "7", "--json", "' + PR_FIELDS + '"',
                        f"compare/main...{HEAD}?per_page=1"])
        run("a record at an old sha is not ready", _pr(_record(sha=OLD[:9])), _cmp(),
            want_status=1, want=[f"is at {OLD[:9]}, not at the head {HEAD[:12]}", "not ready"])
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
            want=["ALLOW_BEHIND=1", "3 commits behind main", ready],
            not_want=["which contains"])
        run("ALLOW_BEHIND does not excuse a missing record", _pr(), _cmp(3),
            args=("--pr", "7", "--allow-behind"), want_status=1, want=["no review record"])
        run("a stacked pull request is compared with its base branch",
            _pr(_record(), base="feat/lower-step"), _cmp(),
            want=["ready to merge into feat/lower-step", "which contains feat/lower-step"],
            want_calls=[f"compare/feat/lower-step...{HEAD}?per_page=1"])
        run("a stacked pull request behind its base branch is not ready",
            _pr(_record(), base="feat/lower-step"), _cmp(2), want_status=1,
            want=["2 commits behind feat/lower-step", "rebase onto feat/lower-step"])
        run("a full sha, a code span, and a link all match the head",
            _pr("Independent review: x, verdict merge, at " + HEAD + "; ok",
                "Independent review: x, verdict merge, at `" + HEAD[:10] + "`; ok",
                f"- **Independent review:** x, verdict **merge**, at [`{HEAD[:7]}`]"
                f"(https://example.com/commit/{HEAD}); ok"),
            _cmp(), want=[ready])
        run("a six-character sha does not follow the form",
            _pr("Independent review: x, verdict merge, at " + HEAD[:6] + "; ok"), _cmp(),
            want_status=1, want=["does not follow the form"])
        run("a malformed latest record is reported, not skipped",
            _pr(_record(), "Independent review: x, verdict merge; at the head"), _cmp(),
            want_status=1, want=["does not follow the form"])
        run("a sha after the first semicolon is not the record's sha",
            _pr(f"Independent review: x, verdict merge; fixed at {HEAD[:7]}"), _cmp(),
            want_status=1, want=["does not follow the form"])
        run("quoted lines, code blocks, and mid-line mentions are not records",
            _pr(_record(sha=OLD[:7]),
                f"> Independent review: x, verdict merge, at {HEAD[:7]}; quoted",
                f"```\nIndependent review: x, verdict merge, at {HEAD[:7]}; example\n```",
                f"The form is `Independent review: x, verdict merge, at {HEAD[:7]}`."),
            _cmp(), want_status=1, want=[f"is at {OLD[:7]}"])
        run("a record in a review counts in time order",
            _pr(_record("fix first"),
                reviews=[{"submittedAt": "2026-01-02T00:00:00Z", "body": _record()}]),
            _cmp(), want=[ready])
        run("a record in the body counts before every comment",
            _pr(_record("fix first"), body=_record()), _cmp(), want_status=1,
            want=["fix first"])
        run("a failed gh pr view is exit 2", None, None, want_status=2,
            pr_fail="no pull requests found", want=["no pull requests found"])
        run("a failed compare call is exit 2, never a pass", _pr(_record()), None,
            want_status=2, compare_fail="HTTP 404: Not Found", want=["HTTP 404"],
            not_want=["ready to merge"])
        run("a compare result without behind_by is exit 2", _pr(_record()),
            {"status": "ahead"}, want_status=2, want=["no usable behind_by"])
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

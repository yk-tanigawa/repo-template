---
name: process-check
description: Use when a reviewer checks process text before a post or a merge, such as a pull request description, an issue or pull request comment that reports work or findings, a tasks file, or a handoff under .claude/handoffs/, or when a subagent is asked to act as a process checker. Reads the doc sections listed here, looks for the evidence behind each claim of work, and reports one list of findings with each departure from a written rule marked; it edits nothing under review.
---

# Check Process Text

Canonical doc: `docs/manager-agent.md` ("Departures From a Written Rule"), which also says when to run this check. This skill gives the order of the check and holds no rules of its own.

## Inputs

- The text: a draft or posted pull request description or comment, or a tasks file or handoff.
- The pull request number and its diff, when the text belongs to a pull request.

## Steps

1. Read the `Allowed departures:` lines in only two places: the review records on the pull request, for its changes, and the text under check, for that text. The findings leave out what those lines allow ("Merging Pull Requests" and "Departures From a Written Rule" in `docs/manager-agent.md`).
2. Read these sections in full:
   - `docs/integrity.md` "Reporting What Was Done".
   - `docs/writing-guide.md` "Sentence and Paragraph Style", "Links and Paths", "References Involving a Private Repository", "Personal Information", and "Pull Request Descriptions".
   - `docs/issue-comments.md` "Status Words", "Comment Format", "Content Rules", "When a Pull Request Merges", "Review Findings", "Replying to Review Comments", "Reports to Other Repositories", and "Comments Written With an Agent".
   - `docs/manager-agent.md` "Departures From a Written Rule", "Where Tasks Files and Handoffs Live", "File Names", "The Tasks File", and "What a Handoff Contains".
3. For a draft in a file, run `make post-lint` on it first ("Posting From the Command Line" in `docs/issue-comments.md`). Then check the text against each section in turn.
4. For each claim of work, find the evidence it names, such as a commit, a URL, or a command's output.
5. When the text reports a `make` run for a pull request, run the same target at the pull request's head in a separate git worktree or a scratch clone, never in the main checkout ("Departures From a Written Rule" in `docs/manager-agent.md`; "Working in a Git Worktree" in `docs/local-development.md` for setup), and compare the result. For `make test`, add `SSOT_MEMORY_DIR=` ("Agent memory" in `docs/agent-instructions.md`). In the review before a merge, also run `make merge-check PR=<n>` ("Merging Pull Requests" in `docs/manager-agent.md`). For text with no pull request, skip this step and say so in the report.
6. Change nothing in the text or the checkout under review, and post nothing ("Departures From a Written Rule" in `docs/manager-agent.md`). The findings go to whoever asked for the check.

## Report

One findings list, most important first, with no finding listed twice:

| Where (file:line, or comment URL) | Doc section | Current text | Suggested fix | Departure or taste | Required or FYI |

Mark each finding as a departure or taste, and as required or FYI, as "Departures From a Written Rule" in `docs/manager-agent.md` describes. Write "no findings" when there are none.

End with the commands you ran, their exit status, and anything you skipped and why.

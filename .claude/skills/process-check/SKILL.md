---
name: process-check
description: Use when a reviewer checks process text before a merge or a post, such as a pull request description, an issue or pull request comment, a tasks file, or a handoff under .claude/handoffs/, or when a subagent is asked to act as a process checker. Reads the doc sections listed here, looks for the evidence behind each claim of work, and reports findings with departures from a written rule listed separately; it edits nothing.
---

# Check Process Text

Canonical doc: `docs/manager-agent.md` ("Departures From a Written Rule" and "Review in Proportion to the Risk"). This skill gives the order of the check and holds no rules of its own.

## Inputs

- The text: a draft or posted pull request description or comment, or a tasks file or handoff.
- The pull request number and its diff, when the text belongs to a pull request.

## Steps

1. Read these sections in full:
   - `docs/integrity.md` "Reporting What Was Done".
   - `docs/writing-guide.md` "Sentence and Paragraph Style", "References Involving a Private Repository", and "Pull Request Descriptions".
   - `docs/issue-comments.md` "Status Words", "Comment Format", "Content Rules", "When a Pull Request Merges", "Review Findings", and "Comments Written With an Agent".
   - `docs/manager-agent.md` "Departures From a Written Rule", "File Names", "The Tasks File", and "What a Handoff Contains".
2. Check the text against each section in turn.
3. For each claim of work, find the evidence it names, such as a commit, a URL, or a command's output. When the text reports a `make` run, run the same target at the pull request's head and compare the result. For `make test`, add `SSOT_MEMORY_DIR=` ("Agent memory" in `docs/agent-instructions.md`).
4. Change no file and post nothing. The findings go to whoever asked for the check.

## Report

A findings table, most important first:

| Where (file:line, or comment URL) | Doc section | Current text | Suggested fix | Required or FYI |

Then a section headed **Departures from a written rule**: one row per place where the text breaks a rule from the sections above, with the section named by heading, as "Departures From a Written Rule" in `docs/manager-agent.md` describes. Write "none" when there are none.

End with the commands you ran, their exit status, and anything you skipped and why.

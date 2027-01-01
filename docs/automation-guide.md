# Automation and Repeated Work

Use this document when a project has repeated manual steps, recurring checks, generated files, data-processing workflows, report builds, release steps, or other tasks that are easy to perform inconsistently by hand.

## Core Principle

Agents and maintainers should notice repeated manual labor and consider whether it should become an automated script, `make` target, documented checklist, or reproducible pipeline.

Automation reduces variance, improves consistency, makes review easier, and can improve computing efficiency by avoiding repeated ad hoc work. Good automation should also be testable, so pair scripts and workflows with tests, fixtures, or smoke checks when practical.

## When to Automate

Consider automation when:

- the same command sequence is run more than once
- manual steps affect generated outputs
- a task is easy to forget or perform in the wrong order
- a step touches many files or records
- consistency matters across users, machines, or runs
- a task is slow and could be cached, parallelized, or scoped
- a task handles sensitive data and should avoid manual inspection
- a check should run before pull requests or releases

Not every task needs a large framework. A short script plus a `make` target is often enough.

To find where checks are missing, scan the docs for checkable rules, those that a script or a reviewer could confirm from the changed text or the diff, and mark which ones have an enforcer: a `make` target, a test, or a reviewer skill that a doc says when to run. Rules with no enforcer often sit in text that no check reads, such as pull request descriptions, issue comments, and tasks files. Departures from a written rule that reach review ("Departures From a Written Rule" in `docs/manager-agent.md`) show which of these rules to check first.

## Preferred Forms

Use the lightest durable mechanism that fits the task:

- `Makefile` targets for common commands and workflows.
- Small scripts for deterministic transformations.
- Project-specific docs for procedures that need human judgment.
- Tests and fixtures for repeated behavior checks.
- CI jobs for checks that should run on every pull request.
- Data pipelines or workflow tools when dependency tracking, caching, or parallel execution matters.

Expose reusable automation through `make` whenever practical.

For documentation and writing projects, the equivalent of automation may be a reusable template, rubric, or checklist rather than a script. For example, manuscript drafts can be evaluated with the same manuscript evaluation template across revisions so writing quality is judged against consistent criteria.

## Testing and TDD

Automation and test-driven development reinforce each other. Before automating behavior, identify the expected result, at least one positive control, and relevant negative or edge cases.

When practical, write or update tests before implementing the automation. If full tests are too heavy, add a smoke check that verifies the command runs on a small fixture and produces the expected output.

Useful targets include:

- `make test` for automated behavior checks.
- `make build` for generated outputs or rendered artifacts.
- `make lint` for static checks.
- a project-specific `make` target for expensive full workflows.

Document what each automated workflow verifies, not just what command it runs. See `docs/testing-guide.md` for the broader testing approach.

## Designing Automation

Good automation should be:

- deterministic for the same inputs
- documented with expected inputs and outputs
- narrow enough to review
- safe to rerun
- explicit about generated files
- clear about which local configuration it needs
- efficient enough for regular use

If a task is computationally expensive, document how to run a small smoke test and how to run the full workflow.

Do not hard-code a software or data release, such as a tool release `v116`, in a script or in a file or target name. Default to the newest installed release, offer an option to override it, and record the release used in the log and, where the output format has one, in the output's header. Pin a release only where a test fixture records that release's output, and say why in a comment in the script.

## Agent Behavior

When agents see repeated manual steps, they should suggest automation before repeating the same work many times.

When a defect turns up in a pattern the repository repeats, such as a helper copied into a doc's recipe and into several scripts, fix every copy, the doc included, in one change. Fixing one defect everywhere it occurs is one coherent change, in line with the rule in `AGENTS.md` to prefer small, coherent edits: keep the change to that defect and leave unrelated cleanups for another change. In the handoff, say when the fix changes behavior that has already shipped, and offer to split that part into its own change.

For repeated writing or review work, agents should suggest templates, rubrics, or checklists before improvising a new evaluation each time.

Before adding a skill, `make` target, script, or doc section, check whether an existing one already owns that function: one tool owns each function, and a second tool for the same function drifts from the first and leaves agents unsure which to follow. Extend the owner or point to it instead of duplicating it. When two tools overlap, consolidate them under one owner and turn the other into a pointer or remove it. This holds across repositories too: a wrapper or pointer skill in one repository points to the tool's home and does not copy it. "One Source for Each Instruction" in `docs/agent-instructions.md` covers instructions, and "Single Source of Truth" in `docs/writing-guide.md` covers documentation.

Before adding automation, agents should clarify:

- which parts are deterministic
- which parts require human judgment
- which positive controls, negative controls, or edge cases should verify the workflow
- which command should appear in `Makefile`
- which inputs and outputs should be tracked
- which generated files should be ignored
- which tests or smoke checks should verify the automation

After adding automation, document it in `docs/local-development.md` or a focused project-specific doc.

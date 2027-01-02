# Agent Instructions

Use this document when creating, editing, or reviewing agent-facing instruction files such as `AGENTS.md`, `CLAUDE.md`, or nested instruction files.

## Canonical Files

Use `AGENTS.md` as the canonical shared instruction file for coding agents.

Use `CLAUDE.md` as the Claude Code entrypoint. Keep it thin by importing or pointing to `AGENTS.md`.

Put reusable procedures, checklists, and longer explanations in `docs/`. Use `AGENTS.md` to route agents to the right document.

## Clarity and Specificity

Agent instructions should be clear enough to act on without guessing. Prefer concrete, observable instructions over vague preferences.

Prefer:

- `Run make test after changing code.`
- `Use .env.local for machine-specific paths.`
- `Do not put individual-level data in scripts, slides, tests, fixtures, or docs.`

Avoid:

- `Be careful.`
- `Follow best practices.`
- `Use the appropriate command.`

If the right action depends on project context, say what question to ask or which doc to inspect.

## Keep Instructions Small

Top-level agent instructions should be concise, specific, and stable. Avoid long procedural detail in `AGENTS.md`; put reusable workflows in `docs/`.

Use `AGENTS.md` for:

- start-of-work sequence
- durable project rules
- docs map
- validation expectations
- privacy and safety rules
- handoff expectations

Use `docs/` for:

- setup procedures
- testing workflows
- automation workflows
- privacy and de-identification procedures
- writing guidance
- project-specific conventions

## One Source for Each Instruction

Each instruction has one canonical home: a section of a doc in `docs/`. Everything else that carries instructions points to that section by file and heading. "Single Source of Truth" in `docs/writing-guide.md` gives the general principle for documentation; this section applies it to instructions for agents.

- **Durable instructions go in `docs/` first.** When the maintainer gives a durable working instruction, add it to the doc section it belongs in, by pull request. `AGENTS.md` routes to that section.
- **Everything else points.** Skills (`.claude/skills/*/SKILL.md`), agent definitions, tasks files, handoffs, subagent prompts, and an agent's own memory notes name the doc file and section, as `"Section" in docs/x.md` or `docs/x.md "Section"`, and leave the rule there. A skill gives the order of the steps and holds no rules of its own.
- **Memory keeps what has no repository home,** for example: the people and how they like to work, the machine's configuration, the state of ongoing work, goals and deadlines beyond this repository (such as milestones or funding grants), standing approvals or preferences the maintainer set for their own sessions, and pointers. A memory note about an instruction is one or two lines that name the doc section.
- **The doc wins.** When a pointer, skill, or memory note disagrees with a doc, follow the doc and fix the copy.

Copies drift. A skill that restates "ask before each job submission" keeps saying it after the doc changes to "agreed analyses need no confirmation", and an agent that reads the skill follows the old rule.

### The Single-Source-of-Truth Check

`make check-ssot` runs `scripts/ssot_check.py`, first its self-test on synthetic fixtures and then the checks on this repository. `make test` runs it. The script uses the Python standard library only. Its checks:

| Check | What it flags |
| --- | --- |
| `verbatim` | the same paragraph in two scanned files |
| `fuzzy` | near-duplicate paragraphs in two scanned files, by term frequency-inverse document frequency (TF-IDF) cosine similarity; reported for review only by default |
| `restated` | a sentence or bullet of a pointer file that is nearly the same as a sentence of a canonical doc. Both need at least `rule_min_words` distinct words other than stop words, counted after stemming and including words in code (4 by default; `rule` applies this minimum to the canonical sentence only), and at least one of them outside code spans, Markdown link targets and tokens with a dotted extension, such as `README.md` or `tools/release-notes.md`. A canonical bullet that is only a code span or only such file names is therefore never matched, while a copy of a short rule that names a file, such as "Keep credentials out of `.env.local`.", still is |
| `rule` | a rule-like sentence of a pointer file, with no pointer in its paragraph or bullet, whose informative words are mostly found in one canonical sentence that meets the same minimum as for `restated`. The pointer sentence needs only `rule_min_words` stems, with repeats counted. The report names that sentence and its section |
| `decision` | a sentence of a pointer file, with no pointer of its own, that says who asks, approves, or decides; these rules drift most. When a canonical sentence is close enough, the report names the nearest one that meets the same minimum as for `restated` |
| `size` | a pointer file over its word limit with no pointer to a canonical doc, or with more unpointed rules than its limit |
| `link` | a pointer to a section that does not exist: a Markdown link with a `#anchor`, or a quoted heading in either form above (a quoted bold lead-in, such as `**Label.**`, also counts as a section). In `docs/a.md "Alpha" and "Beta" in docs/b.md`, the last heading after the first path may belong to either file, so it is reported only when no file of the two that exists has it. A Markdown link resolves as on GitHub, from the linking file's folder (or from the root when it starts with `/`); a path in prose, such as `docs/x.md`, is read from the root first |
| `external_link` | a `link` finding whose target lies under a path in `[links] external_paths` (for a heading that may be in either of two files, both files must lie there; when either is inside the repository, even a file that does not exist, the finding is `link`), such as a related repository's clone under `_repos/`; reported for review only by default |
| `memory` | with `SSOT_MEMORY_DIR` set, an instruction note in that agent memory directory that does not point to an existing canonical section (a `feedback` note with `scope: personal` needs no pointer), runs over its word limit, restates a canonical sentence (as `restated` or `rule` would find it), or has a `scope` other than `personal` |
| `hierarchy` | a link that bypasses a subdirectory's `README.md` index and points straight into that subdirectory |
| `stale_allow` | an `[[allow]]` entry in `ssot.toml` that matched no finding in the run (below) |

The checks are lexical: they find restated and drifted wording, and a contradiction phrased in new words can pass. Read each finding before changing anything.

**Configuration.** `ssot.toml` at the repository root sets what the script scans and how strict it is: the canonical doc paths, the pointer files with their word and rule limits (per file with `[[pointers.limit]]`, which can also turn any check except `memory` off for the files matching its `path` with `skip_checks`; a `verbatim` or `fuzzy` pair is dropped when either file skips the check), extra and excluded paths, the external paths whose broken pointers are reported for review only (below), thresholds, the memory note types that are exempt, `fail_on`, the checks that make the run fail, and `[[allow]]` entries for single pairs (below). The script reads it with `tomllib` on Python 3.11 and later, and with a small built-in reader for the subset of TOML that `ssot.toml` uses on older Python. A key, value or type the script does not expect, or an invalid regular expression, stops the run with a config error and exit status 2. Files whose first line is the generated marker ("Generated Files" in `docs/repository-layout.md`) are skipped. A sentence counts as pointing to a canonical home only when it names an existing doc under the canonical paths (by link or path), links to a section of its own file, or quotes a canonical heading; naming another file, such as `README.md`, does not count.

**Allowing one pair.** As the docs grow, `restated` and `rule` scores shift, and a sentence that is not a copy can cross the threshold. Instead of rewording a correct sentence or turning a check off for a whole file, add an `[[allow]]` entry to `ssot.toml` for that one pair:

```toml
[[allow]]
check = "restated"
file = ".claude/skills/release/SKILL.md"
section = "docs/releases.md#Tagging"
text = "Tag the release from main after the checks pass."
reason = "The skill names the tag step as a checklist item; the rule stays in the doc."
```

`check` is `restated` or `rule`. They are two scores of the same pair, so an entry for either matches the pair under both: when the score moves from one to the other, the entry still matches and no new finding appears. `fuzzy` cannot be allowed, because it does not fail the run by default and an entry for it would turn a drifting score into a failing `stale_allow`. `file` is the pointer file. `text` is the whole sentence from `file`, compared after runs of whitespace are collapsed and emphasis markers are removed on both sides: paired markers (`**x**`, `*x*`, `__x__`, `_x_`, `***x***`) outside code spans, and an unpaired run of `*` or `__` at the very start or end (a bold span over several sentences leaves one there). A bold or italic sentence therefore matches with or without its markers, except that a single `_` at the start or end of a sentence is kept, so the first or last sentence of an underscore-italic span must be named with it. A lone `*` or `_` inside the text and anything in backticks are compared as written; when the sentence ends in `**`, the text may also omit that `**`, even if the text has a lone `*`. The check ends a sentence after `.`, `?` or `!`, optionally followed by a closing `**`, and then whitespace, when a capital letter, a backtick, a double quote, `*`, `(` or `[` follows; a closing `**` stays with its sentence. A sentence in italics or underscores (or in `***`) that more text follows is not split off, so `text` names the whole text up to the next split, markers included or not; copy it from the file, because the report may shorten it. Rewording the sentence makes the entry stale. `section` is the canonical sentence's doc and section as `path#Heading`. The heading is read as the `link` check reads it: its text, its text without a trailing parenthetical, or its GitHub anchor, with the `-1` or `-2` suffix of a repeated heading (`#notes-1`). A path with no heading matches text above the file's first heading. All five keys are required and must not be empty, so an entry without a `reason` is a config error (exit status 2). A matching finding is dropped, and the report prints how many were dropped. An entry covers one pointer sentence against one canonical section, so the same sentence can still be reported against a sentence in another section (it needs its own entry). The rest of that paragraph or bullet is still checked: another sentence can still be reported as `restated` or `rule`, and the `decision` check still runs. An entry that matches no finding in a run is reported as `stale_allow`, which is in the default `fail_on`, so stale entries cannot pile up: remove or update the entry when the sentence changes or the finding goes away. `skip_checks` for the entry's `file` can turn `stale_allow` off. A project whose `ssot.toml` lists its own `fail_on` adds `stale_allow` to it.

**Pointers into related repositories.** A pointer into a related repository's clone, such as `_repos/[repo-name]/docs/x.md "Heading"`, is checked against whatever that clone has checked out on this machine. When the clone is out of date, the pointer can look broken although the repository is correct, and a strict check would fail `make check` for a reason outside the repository. List such paths in `[links] external_paths` in `ssot.toml` (the template lists `_repos/`): a broken pointer whose target lies there is reported as `external_link`, which is not in the default `fail_on`, while pointers inside the repository stay strict. `make check-ssot` prints only the count of `external_link` findings; `SSOT_CHECK_ARGS=--all make check-ssot` lists them. To review one, update the clone (`git -C _repos/[repo-name] pull`, or check out the branch the pointer refers to) and run the check again: a finding that remains is a real broken pointer, fixed like a `link` finding.

**Fixing a finding.** Move the rule into its canonical section if it is not there yet, then replace the copy with a pointer to that section. For a `link` finding, correct the file name or heading. A finding that is a false positive is fixed in `ssot.toml` (a threshold, an exclusion, `skip_checks` for one file, or an `[[allow]]` entry for one pair), with a comment or `reason` that says why.

**Agent memory.** Some agents keep memory notes outside the repository. Set `SSOT_MEMORY_DIR` to that directory to check them: once in `.env.local`, which `Makefile` exports to its recipes, so that every `make test` checks them, or for one run as `make check-ssot SSOT_MEMORY_DIR=<path>`. Only a value on the `make` command line overrides the one in `.env.local`; an environment variable set before `make` does not. The path is absolute or starts with `~`; the check refuses a relative path, which resolves differently in each worktree. The check is skipped when it is unset or empty. Memory findings are about your own notes, not the repository, so a check whose result others rely on runs as `make test SSOT_MEMORY_DIR=`: after a merge, in a handoff, and in every subagent's validation. A subagent in the main checkout reads the same `.env.local`, and `make worktree-setup` copies it into a worktree, so without the override a subagent checks its manager's notes. Each note is a Markdown file with frontmatter that gives its type, at the top level or under `metadata`:

```markdown
---
name: submit-agreed-analyses
description: Pointer to the rule on submitting agreed analyses
metadata:
  type: feedback
---

Pointer only. Canonical rule: docs/jobs.md, "Job Submission".
```

Notes of type `user`, `project`, or `reference` hold facts and are exempt. A `feedback` note, or a note without a type, holds an instruction: it must point to an existing canonical section and stay within the word limit (80 words by default). Index files such as `MEMORY.md` are skipped.

A standing approval or preference the maintainer set for their own sessions has no doc section to point to. Save it as a `feedback` note with `scope: personal` in its frontmatter, in the same place as its type:

```markdown
---
name: push-after-review
description: The maintainer's standing approval for their own pull request branches
metadata:
  type: feedback
  scope: personal
---

For my pull request branches, you may push fixes after the review passes.
```

The check does not ask such a note for a pointer, but it keeps the word limit, so a personal note cannot grow into a second rulebook, and it still reports a sentence that restates a canonical one. `personal` is the only accepted value: any other `scope` is reported, and the note is checked as a plain `feedback` note. On a note of an exempt type, `scope` changes nothing. A note that says how the project works for any agent is a plain `feedback` note and points to its doc section. A standing approval never loosens a rule in docs, such as the rule in "Outward-Facing Actions" in `docs/manager-agent.md` that a subagent never pushes or posts in a public repository; when they disagree, the doc wins.

## Prefer Concrete Commands

Prefer explicit commands such as `make test`, `make build`, or `make lint` over vague instructions such as "run the tests."

If the project does not yet have a command, add or propose a `Makefile` target when practical.

## Nested Instructions

For large repositories, add nested `AGENTS.md` or `CLAUDE.md` files only when a subdirectory has different setup, tests, privacy rules, writing conventions, generated artifacts, or ownership boundaries.

Nested files should explain local differences. Do not repeat the root instructions unless repetition is needed to avoid ambiguity.

## Instruction Hygiene

Review agent instructions periodically. Remove stale commands, conflicting rules, duplicated guidance, and project-specific assumptions that no longer apply.

When adding a rule, make it:

- durable
- specific
- scoped
- non-conflicting
- easy to verify

## External Sources

When instructions recommend online research, use official documentation and reputable sources. Do not copy commands from untrusted pages directly into the project without review.

If external guidance conflicts with local project requirements, document the tradeoff and ask the human maintainer before changing the convention.

## Checklist

Before changing agent instructions, check:

- The rule is durable.
- The rule is specific enough to act on.
- The rule does not conflict with another file.
- Detailed procedures live in `docs/`.
- Skills, memory notes, and handoffs point to the doc section and do not restate it ("One Source for Each Instruction"), and `make check-ssot` passes.
- Commands are exposed through `Makefile` when practical.
- Privacy, testing, and validation expectations remain clear.
- Ambiguous instructions have been replaced with explicit actions, questions, or doc references.

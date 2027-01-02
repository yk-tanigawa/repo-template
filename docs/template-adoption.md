# Template Adoption and Updates

Use this document when a new project adopts this repository template or when an existing project wants to catch up with newer template guidance.

## Why Track Template Version

Projects that start from this template should record the exact template version they used. A commit hash, tag, release, or archive checksum makes it possible to compare the adopted project against later template versions and selectively apply improvements.

The project should keep that record in `TEMPLATE_SOURCE.md`.

Adopted projects may also keep a local path to this template clone in `.env.local` as `PROJECT_TEMPLATE_REPO`. If template updates are a recurring workflow, add a project-specific `make setup` check or equivalent command that verifies `PROJECT_TEMPLATE_REPO` points to a local git worktree.

## Initial Adoption

When creating a new project from this template:

1. Create the repository with the GitHub "Use this template" button, or copy the template files into an existing project.
2. Fill in `TEMPLATE_SOURCE.md`.
3. Record the template repository and identifier.
4. Record the adoption date and copied or adapted files.
5. Confirm `.env.local.example` documents `PROJECT_TEMPLATE_REPO` when the project will compare against a local template clone.
6. Choose a license for the new project and add it as `LICENSE`.
7. Delete the "About This Template" section from `README.md`, which describes the template repository rather than the adopting project.
8. Commit the initial project setup.

The template is published under MIT No Attribution, which imposes no conditions on adopted projects. An adopted project picks its own license and does not need to carry the template's `LICENSE` file, reproduce its copyright notice, or credit the template. `TEMPLATE_SOURCE.md` records provenance for maintenance purposes, which is independent of any license obligation.

If the template source is a git repository, use the source commit hash:

```bash
git rev-parse HEAD
```

If the template source is not available as a git repository, record another stable identifier such as a release tag, archive checksum, or dated source URL.

## Catching Up With Upstream

Template updates should be reviewed deliberately. Do not blindly overwrite project-specific files.

Recommended update process:

1. Read `TEMPLATE_SOURCE.md` to identify the current template baseline.
2. Identify the latest template identifier to review.
3. Compare the old and new template versions, and check [Renamed and Removed Files](#renamed-and-removed-files) for entries newer than the baseline.
4. Decide which upstream changes apply to the project.
5. Adapt the selected changes into the project.
6. Run the relevant validation target, usually `make build`, `make test`, or a documentation review.
7. Append an entry to the `Template Update Log` in `TEMPLATE_SOURCE.md`.

If the template is available in a local git clone, keep its path in `PROJECT_TEMPLATE_REPO`. Downstream projects can expose these checks through `make setup`, `make template-status`, or another documented local command. Useful comparison commands include:

```bash
git -C "$PROJECT_TEMPLATE_REPO" rev-parse HEAD
git -C "$PROJECT_TEMPLATE_REPO" log --oneline [old-template-id]..[new-template-id]
git -C "$PROJECT_TEMPLATE_REPO" diff [old-template-id]..[new-template-id] -- README.md AGENTS.md docs agent-feedback/README.md Makefile scripts ruff.toml ssot.toml .env.local.example .gitignore TEMPLATE_SOURCE.md _repos/README.md
```

Apply relevant changes to the downstream project with normal review.

### Shared Scripts and Local Configuration

Some template scripts are meant to be byte-identical in every adopting project, such as `scripts/ssot_check.py`. Copy them unchanged and keep each project's behavior in its configuration file, such as `ssot.toml`: which paths to scan, limits, thresholds, and which checks fail the run. Catching up is then a plain copy of the script plus a review of any new configuration keys, and a local fix that belongs in the script goes back to the template first. Record the configuration choices under "Local Adaptations" in `TEMPLATE_SOURCE.md`.

`scripts/env_local.sh` is one of these scripts, and its configuration lives in `.env.local.example`. It works with the loader block in `Makefile`, so a project copies the block together with the script (see "Switching From include .env.local to the Loader" below). Its self-test runs `Makefile` with three variables: the external data root, the related-repository list, and one related-repository path. A project that renames them, such as `PROJECT_EXTERNAL_DATA_ROOT` to `MYPROJ_DATA_ROOT`, keeps the `selftest=` marker in the comment of each renamed line in `.env.local.example`, right after the `=` and with the description on a comment line above, such as `# MYPROJ_DATA_ROOT=# path; selftest=external-data-root`. Without a marker the self-test uses the template's `PROJECT_` name, and its make checks fail for a renamed variable. A project that drops the `git-cleanup`, `post-image-assets`, `lint` or `pytest` target from `Makefile` and the makefiles it includes, or drops `scripts/lint.sh`, gets a `SKIP` line for each check that needs it. The checks use `LINT_SKIP` and `PYTEST_WORKERS` as listed plain settings; when `.env.local.example` does not list one, the checks that need it are skipped with a `SKIP` line. See "Self-test roles" in "The .env.local Format" in `docs/local-development.md`.

### Switching From include .env.local to the Loader

The template's `Makefile` no longer includes `.env.local`. A loader block near its top runs `scripts/env_local.sh --make`, assigns each setting that `.env.local.example` lists as a make variable, and exports exactly those names ("The .env.local Format" in `docs/local-development.md`; the reasons are in `docs/env-local-loader.md`). The script's output format ties it to the block, so copy both in the same change, and copy `scripts/env_local.sh` byte for byte. Make-level uses of settings, such as `PYTHON ?= $(PROJECT_PYTHON)`, `make NAME=value` overrides and the precedence order keep working unchanged.

**A project that never adopted the guard**, whose `Makefile` has `include .env.local` (or `-include .env.local`) and a bare `export` (or `.EXPORT_ALL_VARIABLES`), moves straight to the loader:

1. Check `.env.local` with the check alone, `bash scripts/env_local.sh .env.local .env.local.example`, after copying the script. It prints the lines the loader would refuse and the names it would leave out, never a value. List every setting's name in `.env.local.example`, mark each path variable `# path`, and move any make syntax in `.env.local`, such as `:=` or `$(...)`, into `Makefile` as a derived name. A file that already holds only plain `NAME=value` lines with listed names needs no change.
2. Record which names recipes and sub-makes get from the environment before the switch. The bare `export` exported every make variable, including derived names. Add two temporary targets, which print names only, never values:

   ```make
   env-probe:
   	@env | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/recipe \1/p' | sort
   	@$(MAKE) --no-print-directory env-probe-child
   env-probe-child:
   	@env | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/sub-make \1/p' | sort
   ```

   Run `make env-probe > <scratch>/env-before.txt`, with the scratch file outside the repository. If the project's recursive makes run another makefile, such as a per-directory makefile or one started with `-C`, add the child target there too, or run the probe through one of those recipes.
3. Replace `include .env.local` with the loader block from the template's `Makefile`, from its first comment line through its last `endif`. Put the block before any `include`, because it finds the directory of `Makefile` from the last word of `MAKEFILE_LIST`, and before any assignment to a name that `.env.local.example` lists, because it refuses a name that is already defined. A project whose `Makefile` is split into included files keeps the block in the top `Makefile`, the one make starts with, before its first `include`. Remove the bare `export`, or `.EXPORT_ALL_VARIABLES`. The block stops when `MAKEFILE_LIST` comes from outside make, including from the environment under `make -e`; a bare `export` exports `MAKEFILE_LIST` too, so while a project is mid-migration, a child make started with `-e` under a parent that still runs a bare `export` stops. Switch the parent and the child together. A listed name that GNU make defines by default, such as `CC`, `AR`, `LINT` or `RM`, now stops make whatever its origin (the list is `reserved_list` in `scripts/env_local.sh`): list a name of your own, such as `PROJECT_CC`, and set `CC := $(PROJECT_CC)` after the block. The block uses `SHQ_NEWLINE`, which the template's `Makefile` defines above it together with `shq`: copy both when the project has neither, and define `SHQ_NEWLINE` with `override define` as the template does, because the block stops otherwise.
4. Run `make env-probe > <scratch>/env-after.txt` and compare the two files, as with `diff <scratch>/env-before.txt <scratch>/env-after.txt`. A name that is only in the first file was exported by the bare `export`: a derived name or another make variable. For each one that a recipe, a script or a sub-make reads from the environment, add `export NAME` after its assignment, such as a value passed to per-directory makefiles or one exported so that sub-makes skip work, and check that it is back in the probe's output. To decide, search the makefiles that recursive makes run for each `$(NAME)` they use without assigning it or getting it on their command line, and the scripts for environment reads of `NAME`; a dry run through such a recipe before and after the export shows the difference. Leave the others out: a derived name that a sub-make computes again with `?=` is the leak the switch removes. Then run the project's recursive targets and its tests.
5. Remove the `unexport` lines that only kept names out of the bare `export`. Keep one whose name can also come from the command line or the environment and must not reach recipes or sub-makes, because make exports those by default. Then remove the probe targets and the scratch files.

**A project that adopted the guard**, whose `Makefile` runs `scripts/env_local.sh --copy` (or the earlier `scripts/check_env_local.sh --copy`) before `include .env.local`:

1. Replace the guard block, from its first comment line through the bare `export` and the `unexport` line after it, with the loader block, placed as in step 3 above.
2. Replace the script with the template's `scripts/env_local.sh` byte for byte. Replace the old copy rather than renaming it: an old copy's self-test hard-codes the file name it was written for, while the template's script uses its own file name ("Renamed and Removed Files" below). `--copy` now gives a usage error.
3. `.env.local` and `.env.local.example` need no change, and the `# path` and `selftest=` markers stay. A path value that the guard refused for blanks before a comment now loads with the blanks removed.
4. The guard also ran a bare `export`, so find the derived names that recipes and sub-makes need with steps 2, 4 and 5 above.

In both cases, run the project's tests, and the loader's self-test: `make check-env-local` when the project has that target, or `ENV_LOCAL_MAKE=make bash scripts/env_local.sh --self-test` when it does not. It checks the block and the script together through throwaway copies of `Makefile` and the makefiles it includes, so it also runs in a project whose `Makefile` is split into included files, such as `include mk/*.mk`. It lists the included makefiles from a throwaway copy, never from the checkout's `.env.local`; the copy holds the project's tracked files named `Makefile`, `makefile`, `GNUmakefile` or `Makefile.*`, or ending in `.mk`, `.mak` or `.make`, and an included file with another name gives one `FAIL` line that names it, so give such a file one of these names. The copies hold only the makefiles, `.env.local.example` and three scripts, so the self-test fails where the makefiles, or the recipes the checks run, need another file, such as a data file read through `$(shell ...)`; when include paths are built from the directory of `Makefile`, the checks that run `make -f` from a directory whose name holds a blank are skipped (the `make check-env-local` row in "Makefile Contract" in `docs/local-development.md`). The role checks also need the `setup-data` and `setup-related-repos` targets.

## Renamed and Removed Files

A diff can make a renamed file look like a deletion plus a new file. This list records every template file that was renamed or removed, newest first, so a downstream project can carry its own copy forward instead of dropping it. Add an entry whenever the template renames or removes a file, and update the references in the same change.

| Date | Change | What a downstream project does |
| --- | --- | --- |
| 2027-01-01 | Renamed `scripts/check_env_local.sh` to `scripts/env_local.sh`, because under the loader planned in `docs/env-local-loader.md` the script loads `.env.local` as well as checking it. | A project that copied the guard replaces its copy with the template's `scripts/env_local.sh` byte for byte, and updates the call in its `Makefile` in the same change. Replace the old copy rather than renaming it, because an old copy's self-test hard-codes its own name; the template's script, since the loader work, uses whatever file name it has. Find the old name with `git grep -n check_env_local`. A project with an older guard switches to the loader block in the same change ("Switching From include .env.local to the Loader" above). A project without the guard has nothing to do. |
| 2026-10-16 | Renamed `docs/scientific-integrity.md` to `docs/integrity.md`. The doc now also holds integrity rules for every project, and its scientific material sits under one section. | Rename the local copy, then update references with `grep -rn scientific-integrity .`. A project without scientific content trims the "Scientific and Scholarly Claims" section and keeps the rest. |

## Updating the Template From Examples

When improving this template based on a real project, separate the reusable pattern from the example project's local facts before committing the change to the template.

Start from the problem the example revealed, not from the example's exact implementation. The template should preserve general conventions, decision prompts, validation expectations, and reusable folder patterns. It should not inherit project names, institution names, private paths, dates, component names, local workflows, policy references, data categories, source subfolders, or domain-specific outputs unless they are intentionally framed as examples.

Run a de-contamination pass before handing the template update back for review:

- Search changed files for project names, people, institutions, acronyms, local paths, private root variables, event names, deadlines, and domain-specific nouns from the example project.
- If the example project is private, remove every reference to it, including links, `owner/repo#N` shorthand, and "adopted from" notes, from the changed files, the commit message, and the pull request text. Follow `docs/writing-guide.md`.
- Replace example-specific names with neutral placeholders or project-owned variable names.
- Move procedural detail into `docs/`; keep `README.md`, `AGENTS.md`, and other top-level files as maps and entrypoints.
- Remove concrete subfolder inventories, source categories, command names, and validation steps unless they are truly reusable across projects.
- Keep examples short and clearly labeled as examples.
- Check that `.env.local.example`, `.gitignore`, and `Makefile` use generic variable names and do not assume one maintainer's machine or storage provider.
- Confirm the resulting text still tells an adopted project what to decide, where to document the decision, and how to validate the convention.

If a useful pattern is only partially reusable, document the generic rule in the template and leave the project-specific implementation in the downstream project.

## What to Review

Pay special attention to changes in:

- `AGENTS.md`
- `README.md`
- `docs/`
- `Makefile`
- `scripts/`, `ruff.toml`, and `ssot.toml`
- `.env.local.example`
- `.gitignore`
- `TEMPLATE_SOURCE.md`

Also check whether the template added new reusable docs that the project should adopt, such as testing, privacy, automation, writing, or local-development guidance.

## Recording Updates

Each update entry in `TEMPLATE_SOURCE.md` should record:

- previous template identifier
- reviewed template identifier
- review date
- changes adopted
- changes skipped and why
- local files updated
- validation run
- follow-up items

This record lets future maintainers understand whether the project is intentionally behind the template, fully caught up, or selectively adapted.

## Agent Behavior

Agents should read `TEMPLATE_SOURCE.md` when present. Before changing shared instructions, agents should preserve the adoption history and update it when reviewing or applying newer template guidance.

When a downstream project asks to catch up with the template, agents should compare the recorded baseline with the latest template version, summarize the upstream changes, ask about project-specific tradeoffs when needed, and apply only the changes that make sense for the project.

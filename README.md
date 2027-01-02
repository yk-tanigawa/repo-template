# [Project Name]

This repository contains [short description of the project]. It is structured so human maintainers and AI agents can understand the project purpose, source files, local commands, and content conventions from the repository itself.

## About This Template

Delete this section after adopting the template into a project. It describes the template repository itself, not the adopting project.

- Maintainer: Yosuke Tanigawa.
- License: MIT No Attribution (`MIT-0`). See `LICENSE`.
- Canonical source: the `yk-tanigawa/repo-template` repository on GitHub.

To adopt it, create a repository with the GitHub "Use this template" button or copy the tracked files into an existing project, then follow the initial adoption steps in `docs/template-adoption.md` and the adoption checklist in `docs/project-specific-guidelines.md`.

Adopted projects choose their own license. MIT-0 imposes no conditions, so there is no obligation to carry this template's `LICENSE` file, reproduce its copyright notice, or credit the template.

Improvements are welcome as pull requests on the GitHub repository. When an improvement comes from a real project, generalize it first with the de-contamination pass in `docs/template-adoption.md`, so project names, institutions, local paths, and domain-specific details do not reach the template.

## What This Repo Is For

Use this section to define the project in one or two paragraphs. State what belongs in the repository, what should stay outside the repository, and which files are the source of truth.

Examples:

- A Hugo or Jekyll academic website where Markdown content and static assets are the source of truth.
- A Quarto notes repository where `.qmd` files and book manifests are the source of truth.
- A documentation repository where Markdown files and structured metadata are the source of truth.

## Design Goals

- Keep the project easy to inspect from `README.md`, `AGENTS.md`, and `docs/`.
- Keep source files versioned and generated artifacts out of git unless they are intentionally published assets.
- Keep sensitive, large, received, or machine-local source material outside git and reference it through documented local configuration.
- Use stable, relative paths in documentation and metadata.
- Prefer small, reviewable changes over broad rewrites.
- Keep reusable procedures in `docs/`; keep source directories focused on source material, current status, and project facts.
- Make local setup and validation commands explicit.
- Preserve project-specific naming, content, and editorial conventions.

## Current Hosting

Fill this in for websites or hosted documentation.

- Site URL: `[production URL]`
- Preview or staging URL: `[preview URL]`
- Hosting provider: `[GitHub Pages, Netlify, other]`
- Build configuration: `[netlify.toml, _config.yml, config/_default/hugo.yaml, other]`
- CI configuration: `[.github/workflows/*.yml, other]`

Delete this section if the repository is not hosted.

## Local Development

Use `make` as the project command interface. The `Makefile` should define the common commands so humans and agents do not have to rediscover framework-specific commands on each machine.

Before running `make` targets that depend on local paths, credentials, external data, or rendering tools, inspect `.env.local.example` and check whether `.env.local` is configured. Non-secret machine-specific values such as local Python paths, conda environment names, Box or Drive roots, and private data roots should live in `.env.local`. Keep credentials out of it and use the relevant tool's own credential storage instead, as described in `docs/local-development.md`. Track `.env.local.example` as documentation and keep `.env.local` untracked. `make` reads `.env.local` through a loader script rather than as make code: it stops unless the file holds only plain `NAME=value` settings, and it leaves out, with a warning, settings that `.env.local.example` does not list.

When the project needs local context from another clone, keep that clone path in `.env.local`, list it in `PROJECT_RELATED_REPOS`, and expose it through the tracked `_repos/` directory as an ignored symlink. Run `make setup` to create or refresh configured `_repos/` links.

Common targets:

```bash
make help
make setup
make install
make dev
make build
make test
make pytest
make lint
make format
make clean
```

Document what each target does in `docs/local-development.md`. Put the underlying project-specific commands in `Makefile`.

## Development Workflow

Use a branch-based workflow for substantive changes.

1. Create a branch from the default branch.
2. Make focused edits.
3. Run the relevant `make` target from `docs/local-development.md`.
4. Review the changed pages or rendered files.
5. Commit the change on the branch.
6. Push the branch and open a pull request.
7. Review CI, preview builds, and the diff before merging.

Small, self-contained edits can be committed directly to the default branch when that matches the project norm.

## Repo Layout

Update this list to match the project. Keep the top-level documentation stable and put project-specific source, asset, and configuration layout in `docs/repository-layout.md` after those conventions are known.

- `AGENTS.md`: agent-specific operating rules and handoff instructions
- `CLAUDE.md`: Claude Code entrypoint that imports or points to `AGENTS.md`
- `README.md`: project overview, workflow, and high-level layout
- `Makefile`: stable command interface for humans and agents
- `docs/`: maintainer notes and durable conventions
- `scripts/`: helper scripts exposed through `Makefile` targets, such as `scripts/git_cleanup.sh` for `make git-cleanup`, `scripts/post_image_assets.sh` for `make post-image-assets`, `scripts/lint.sh` for `make lint`, `scripts/run_pytest.sh` for `make pytest`, and `scripts/worktree_setup.sh` for `make worktree-setup`
- `tests/`: pytest suite and `tests/conftest.py`; `make pytest` runs it
- `.claude/skills/`: Claude Code skills that order the steps of a documented procedure; the rules stay in `docs/`
- `agent-feedback/`: optional tracked notes from agents about repository friction, reviewed in batches; see `agent-feedback/README.md`
- `_inbox/`: short-lived local intake area for unsorted files; contents are ignored except `_inbox/README.md`
- `_data/`: optional per-machine symlink to an external Box, Drive, or data root; ignored by git
- `_repos/`: tracked README plus ignored local symlinks to related repository clones when a project needs cross-repo context
- `LICENSE`: project license; adopted projects choose their own
- `TEMPLATE_SOURCE.md`: record of the template version used to initialize or refresh the project
- `.env.local.example`: documented machine-specific configuration variables
- `ruff.toml`: ruff rules used by `make lint`
- `pytest.ini`: pytest settings used by `make pytest`
- `ssot.toml`: settings for `make check-ssot`, the single-source-of-truth check
- `.gitignore`: local config, dependencies, and generated artifacts

## Common Tasks

See the Docs Map in `AGENTS.md` for the canonical list of `docs/` files and when to use each. Project-specific docs such as `docs/testing.md`, `docs/publications.md`, `docs/navigation.md`, `docs/team-directory.md`, `docs/textbook-notes.md`, or `docs/data-management.md` can be added later when the project needs them.

Use `docs/related-repositories.md` when the project needs local context from sibling or upstream repositories through ignored `_repos/` symlinks.

## Notes for Agents

Contributor and agent instructions live in `AGENTS.md`. Agents should use `Makefile` targets when running project commands and should help maintainers document project-specific conventions as they become clear.

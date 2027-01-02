# Local Development

This document records setup, preview, build, render, and validation commands. The `Makefile` is the canonical command interface for this repository.

Agents and maintainers should prefer `make` targets over rediscovering framework-specific commands from scratch. The underlying command may be Hugo, Jekyll, Quarto, Python, R, Node, or something else, but the public interface should stay stable whenever practical.

## Environment Files

Use `.env.local` for non-secret machine-specific values such as local Python paths, conda environment names, Box or Drive roots, private data roots, or local executable overrides.

Track `.env.local.example` as documentation. Do not track `.env.local`.

Recommended setup flow:

1. Inspect `.env.local.example` to learn the expected variables.
2. Copy `.env.local.example` to `.env.local` if local configuration is needed.
3. Fill in project-specific local values.
4. Verify required paths and commands exist on the current machine.
5. Run the smallest validation command that confirms the environment is ready.

Agents should inspect `.env.local.example` and then check whether `.env.local` exists before environment-dependent work. If `.env.local` exists, inspect it before running `make` targets that may depend on local configuration. Do not print secrets or copy private values into tracked files. If the task depends on local configuration and `.env.local` is missing, ask for missing local values before guessing.

Keep credentials out of `.env.local`. `Makefile` includes the file and exports its variables, so every value reaches the environment of every command a `make` target runs, including subprocesses and any tool those commands invoke. The file is also plaintext on the local filesystem, and agents are instructed to inspect it before environment-dependent work. That is all acceptable for paths, environment names, and data roots, and it is the wrong handling for a secret.

Store API keys, tokens, and passwords with the mechanism the tool already provides, such as its own login command, a credential helper, a system keychain, or a secret manager. If a project genuinely needs a credential in a file, keep it in a separate untracked file that `Makefile` does not include, source it from only the one recipe that needs it, restrict it with `chmod 600`, and document which target needs it and why in a project-specific doc.

If the project uses an external Box, Drive, raw-data, private-data, or other external root, document the root variable in `.env.local.example` and keep the private value in `.env.local`. Projects may expose that root through an ignored `_data/` symlink for local browsing. See `docs/external-data-layout.md`.

### The .env.local Format

git ignores `.env.local`, so nobody reviews it, yet `make` reads it as make code and exports its variables to every recipe. A line such as `X := $(shell ...)` would run during `make help`, a backtick in a value could run inside a recipe, and a setting such as `GIT_CLEANUP_ARGS=--execute` would turn a dry run into a deletion. So before including the file, `Makefile` runs `scripts/env_local.sh --copy .env.local .env.local.example` and stops every target, dry runs (`make -n`) included, when the check refuses a line. The error names the refused line numbers and reasons, never the values. A setting whose name `.env.local.example` does not list, such as `GIT_CLEANUP_ARGS`, is left out with a warning (see "Unlisted names" below).

`.env.local` may hold only:

- blank lines;
- `#` comments, which may be indented and must not end in a backslash;
- `NAME=value` settings, with `NAME` at the start of the line, optional blanks before the `=`, and only a plain `=` (not `:=`, `::=`, `+=`, `?=` or `!=`).

`include`, `override`, `export`, `define`, `$(eval ...)`, target-specific settings, rules, recipe lines, a NUL byte and a carriage return (Windows line endings) are refused.

**Names.** A name is listed when it appears in `.env.local.example` on a line that starts with `NAME=` or `# NAME=`. Names that make reserves (`MAKE*`, `MFLAGS`, `GNUMAKEFLAGS`, `SHELL`, `VPATH`, `CURDIR`, `SUFFIXES`) and make directive words are refused even when listed. Script paths and the destructive `GIT_CLEANUP_ARGS=--execute` flag are deliberately not listed, so they take effect only on the command line. To add a variable, add its line to `.env.local.example`.

**Unlisted names.** A `NAME=value` line whose name `.env.local.example` does not list is left out with a warning, and the run goes on. The warning names the line number and the name, never the value. Such a line usually comes from a newer branch: `make worktree-setup` copies the main checkout's `.env.local` into each worktree, so a variable that the default branch added reaches worktrees on branches cut before it. To silence the warning, rebase the branch or delete the line from that worktree's copy. The value of an unlisted name must still follow the path-variable rules below, so a `$`, a control character or a trailing backslash stops make as for any other line. Spaces at the end of its value are not refused, because make leaves the line out and the value has no effect; once a branch lists the name as a path variable, the refusal below applies. To leave the lines out, the check writes a copy of `.env.local` with them blanked to a new file in `$TMPDIR` that only you can read (`/tmp` when the `$TMPDIR` path has a character other than letters, digits and `_ . / -`), and `make` includes that copy and deletes it.

**Values.** There are two classes:

- A **path variable** is one whose line in `.env.local.example` has a comment starting with `# path` right after the `=`, such as `# PROJECT_PYTHON=# path`, with its description on a comment line above. Its value may hold any character except `$`, a tab or another ASCII control character, and a trailing backslash, and it must not end in spaces (see below). Spaces inside the value, quotes, parentheses, `&`, `;` and non-ASCII folder names, such as Japanese, are accepted. This is safe only because every recipe that uses a setting passes it through the `shq` quoting helper in `Makefile`, as in `root=$(call shq,$(EXTERNAL_DATA_ROOT))` followed by `"$$root"`. Keep to that pattern in new recipes.
- **Any other variable** may hold only letters, digits, spaces and the characters `_ . / : @ % + , = ~ # -`.

Write values without quotes, because make keeps quote characters as part of the value. A `#` starts a make comment, so a value ends at the first `#`. make also keeps the spaces before that `#`, and the spaces at the end of a line, as part of the value. So a path filled in with a comment after it, such as `PROJECT_EXAMPLE_REPO=/data/repo       # a related repository clone`, would name `/data/repo` followed by spaces, a directory that does not exist. The check refuses a path value that ends in spaces, with the reason "path value ends in spaces before a comment", or "path value ends in spaces" when no comment follows. Delete the spaces between the path and the `#`, or delete the comment. A setting with only spaces before its comment, as in `PROJECT_EXAMPLE_REPO=    # c`, has an empty value and is accepted. The check accepts spaces at the end of other values, before a comment or at the end of the line, but it warns about them: a warning on stderr names `.env.local`, the line number and the name, never the value, and make goes on. `PYTEST_WORKERS=4   # c` or `PYTEST_WORKERS=4   ` gives make the value `4` followed by three spaces, and a number or name can then fail in a recipe: `scripts/run_pytest.sh` rejects that `PYTEST_WORKERS` as not a whole number. A recursive make, such as the one `make worktree-setup` runs, does not repeat the warning. **Put each comment on its own line above the setting, not after the value.** `.env.local.example` does so. A `.env.local` file that works today is not refused for this, because the spaces harm only some values.

**Self-test roles.** The make checks of `make check-env-local` set three variables: the external data root, the related-repository list, and one related-repository path. A `selftest=` marker in the trailing comment of a line in `.env.local.example` names the variable for each role: `selftest=external-data-root`, `selftest=related-repos` and `selftest=example-repo`. Put it after `# path` when the line has one, as in `# PROJECT_EXAMPLE_REPO=# path; selftest=example-repo`. The marker stays on the setting line, and the description goes on a comment line above it. A role without a marker uses its template name, `PROJECT_EXTERNAL_DATA_ROOT`, `PROJECT_RELATED_REPOS` or `PROJECT_EXAMPLE_REPO`. The self-test fails, naming the line, when a `selftest=` marker in a trailing comment names no known role, such as a misspelled role, or does not follow `#`, `;` or a blank. So a project that renames these variables keeps the markers on the renamed lines, and the script stays identical to the template's. A make check whose target the project's `Makefile` lacks (`git-cleanup`, `post-image-assets` or `lint`), or the `lint` check without `scripts/lint.sh`, prints a `SKIP` line instead of failing. So do the checks that need `LINT_SKIP` as a listed setting when `.env.local.example` does not list it.

Run `make` from the repository root. `make` reads `.env.local` from the current directory, and the check script and `.env.local.example` from the directory of `Makefile`, so `make -f <path>/Makefile` run from elsewhere checks and reads that directory's `.env.local`. Spaces in the path of `Makefile` are handled, also when make reads another makefile first, from `MAKEFILES` or a wrapper makefile that includes `Makefile`.

`make check-env-local` runs the checker's self-test, which covers each refused form, unlisted names, both value classes, path values that end in spaces, the warning for other values that end in spaces, before a comment or at the end of the line, printed once by a recursive make, `.env.local.example` checking against itself, and hostile `.env.local` files run through a throwaway copy of `Makefile` with the project's self-test roles. `make test` runs it.

A proposal to stop including `.env.local` and read it through a loader instead, not yet in effect, is in `docs/env-local-loader.md` (#43).

## Related Repositories

When a project needs local context from another repository, expose that clone through an ignored `_repos/[repo-name]` symlink and document its machine-specific path with a variable in `.env.local.example`. The template keeps `_repos/README.md` tracked so fresh clones have the directory and its local-use guidance, while all local symlinks under `_repos/` remain ignored.

List configured links in `PROJECT_RELATED_REPOS` as `link-name:ENV_VAR` entries, where `link-name` is the `_repos/` entry and `ENV_VAR` is the variable that stores the clone path. For example, `PROJECT_RELATED_REPOS=example:PROJECT_EXAMPLE_REPO` creates or refreshes `_repos/example` from `$PROJECT_EXAMPLE_REPO` when `make setup` runs.

If the related repository is required for normal development, include it in `PROJECT_RELATED_REPOS` and let `make setup` verify the target. If it is optional, document the workflows that need it and avoid making unrelated targets fail when the clone is absent.

## Working in a Git Worktree

A git worktree is a second checkout of this repository with its own branch, such as the per-task worktrees Claude Code creates under `.claude/worktrees/`. A new worktree has the tracked files only: the ignored `.env.local` and the `_data/` and `_repos/` symlinks are missing, so targets that read `.env.local` variables fall back to their defaults and workflows that need external data or related clones cannot find them.

Run this once in each new worktree, from its top level:

```bash
make worktree-setup
```

- It finds the main worktree (the first entry of `git worktree list --porcelain`) and copies its `.env.local` into the current worktree when the current worktree has none. An existing `.env.local` is never overwritten, and the file's contents are never printed.
- It then runs `make setup` in a fresh `make`, so the copied variables create the `_data/` and `_repos/` symlinks.
- In the main worktree it says there is nothing to copy and runs `make setup`.
- When the main worktree has no `.env.local` either, it says so and `make setup` skips the links; set up the main worktree first (see "Environment Files" above).
- The copy is a snapshot. After changing the main worktree's `.env.local`, delete the worktree's copy and run `make worktree-setup` again. Keep `.env.local` values as absolute paths so the copy works from any checkout.

Name the worktree's branch `<github-user>/<topic>`, such as `octocat/lint-target`, so collaborators can see whose branch it is. Where a tool creates the branch, give it that name if the tool allows it.

`make setup` prints a hint to run `make worktree-setup` when it runs in a linked worktree without `.env.local`. Agents working in a worktree run `make worktree-setup` before any target that needs local configuration. The copy includes `SSOT_MEMORY_DIR`; for how a subagent runs `make test` with it, see "Agent memory" in `docs/agent-instructions.md`. Projects that add a validation target depending on `.env.local`, such as `make check`, can print the same hint with `scripts/worktree_setup.sh --hint`.

## Claude Code Configuration

The template ships `.claude/settings.json.example` as a starter for Claude Code's per-project configuration. The two most-used fields are `permissions.allow` (pre-approved Bash patterns) and `permissions.additionalDirectories` (paths outside the repository Claude Code may read). Mirror any external paths through `.env.local`.

Use `.claude/settings.json` for shared, committed configuration and `.claude/settings.local.json` for per-machine settings; the template's `.gitignore` excludes the latter. Copy the example file to whichever fits. The example also turns on the post-lint hook below.

### Post-Lint Hook

`.claude/settings.json.example` includes an optional `PreToolUse` hook that runs `scripts/post_lint_hook.py` before each Bash call. It puts "Posting From the Command Line" in `docs/issue-comments.md` into effect:

- **What it checks.** `make post-lint` runs on each body file and title it finds:
  - `gh issue` or `gh pr` with `create`, `new`, or `edit`: the body file (`--body-file`, `-F`) with `KIND=issue` or `KIND=pr`, and the title (`--title`, `-t`) with `KIND=title`;
  - `gh issue comment` and `gh pr comment`: the body file with `KIND=comment`;
  - `gh pr review`: the body file with `KIND=comment NO_STATUS=1`, since a review is not a progress comment;
  - `gh api` to an issues, pulls, comments, or reviews endpoint: a `body=@<file>` field, with `KIND` from the endpoint, and a `title` field.

  `CLOSES=1` goes to the post that closes an issue: a `gh api` edit that sets `state=closed`, or a comment on, or edit of, an issue that the same command closes with `gh issue close` or such an edit. Chained commands, subshells, `$(...)`, backtick, `<(...)`, and `>(...)` substitutions, `bash -c`, and `eval` are each checked, and a file that an earlier part of the outer command writes counts as written by the same command. The files it knows are written are redirect targets and the file arguments of `tee`, `cp`, `mv`, `install`, `ln`, `rsync`, `dd`, and `sed` or `perl` with `-i` (as in `-i.bak` or `-pi`). A heredoc body is plain text, with two exceptions. In a body whose delimiter is not quoted (`<<EOF`, not `<<'EOF'`), `$(...)` and backtick substitutions run, also inside `$(( ))` and as nested backticks, so they are checked like any other substitution. And a shell can run the text as code. One way is a heredoc or here-string on the standard input of a shell that reads its script from there: a shell with no `-c` and no script argument once its options are skipped up to the first other word or `--` (`-o`, `+o`, `-O`, and `+O` take a value), with `-s`, or with `-` or `/dev/stdin` as its script, or `source` or `.` with `/dev/stdin`. The text can be on the shell itself or come from an earlier command of the same pipeline, joined by `|` or `|&`, also when a newline or a comment follows the pipe, as in `bash -o pipefail <<'EOF'` or `cat <<'EOF' | tee log | bash`, where a subshell, a `{ ...; }` group, an `if`, a loop, or a `case` counts as one command of the pipeline. That holds on either side of the pipe: a shell inside such a command that a pipe feeds reads the pipe, as in `cat <<'EOF' | { bash; }` or `cat <<'EOF' | if true; then bash; fi`. The other way is a `$(...)`, backtick, or `<(...)` substitution whose output a shell runs: in the script of `bash -c`, the words of `eval`, the script argument of a shell, `source`, or `.`, a `<` redirect into a shell that reads its standard input, or an earlier command of a pipeline into such a shell, as in `eval "$(cat <<'EOF' ... EOF)"`, `bash -c "$(cat <<'EOF' ... EOF)"`, or `source <(cat <<'EOF' ... EOF)`. Such a call is blocked when that text holds a `gh` post, and allowed otherwise. A `<<` counts as a heredoc only when its delimiter starts with a letter, `_`, or a quote and it is outside `(( ))`, `$(( ))`, and the arguments of `let`; otherwise the hook reads the text after it as commands. Bash agrees inside `(( ))` and `$(( ))`, but it reads a heredoc at another such `<<`, as in `cat <<2` or `let x=1<<2`, so the hook then removes no heredoc body from the last check below. As bash does, in a body whose delimiter is not quoted, a line that ends in an odd number of backslashes is joined with the next line before it is compared with the delimiter.
- **What it blocks.** A call is blocked on findings, and also when the hook cannot check the text:
  - inline text: `--body` or `-b`, a `gh api` body field without `@`, and `--comment` or `-c` on a close or reopen, since those subcommands take no file;
  - a body file that does not exist yet or that an earlier part of the same command writes (the hook runs before the command), a body read from stdin, and a body file or title named through a variable;
  - a heredoc, here-string, or substitution whose text a shell runs and that holds a `gh` post (above);
  - `gh` run through `xargs`, `find -exec`, or `parallel`, and a command it cannot parse that has `gh issue`, `gh pr`, or `gh api` in command position;
  - as a last check, a command that, with its heredoc bodies removed and then backslash line continuations joined, has `gh` with a posting subcommand and a body, comment, or title flag more often than the hook found such `gh` commands. The bodies removed include those inside `$(...)`, backticks, and `${...}`, and those inside a quoted script: a whole word in single quotes that follows only plain words other than `let`, as in `bash -c '...'`, `eval '...'`, or `ssh host '...'`, except a body that a shell in that script reads as its script and the bodies inside its substitutions. A double-quoted script is left whole, since the outer shell expands it first. In a body whose delimiter is not quoted, these are not removed: each substitution; each whole `$(( ))`, whatever the hook reads inside it; and the rest of the body from a `$(...)` whose text holds `case`, whose patterns end in a `)` that can end the hook's reading of the substitution too early. Such a body stays whole when one of its lines was joined with the next. This fails closed on `gh` behind a wrapper the hook does not know, in a variable such as `$GH`, or inside quoted text, such as `git commit -m '... gh pr comment --body ...'`. Put such a message in a file or a heredoc.

  Claude Code shows the agent the reason.
- **What it lets through.** Every other command, including `gh pr view`, `gh pr merge`, and `gh issue close` without a comment. It does not check `gh pr create --fill`, `gh pr merge --body`, `gh release create --notes`, inline review comments sent with `gh api .../pulls/<N>/reviews` and a `comments[][body]` field, or GraphQL mutations. It does not follow `gh` aliases or shell functions, or spellings meant to hide `gh`, such as `g""h`. It does not know that a file is written by a program other than those listed above, such as `python3 -c`, so it checks that file's old contents. Beyond the heredoc, here-string, and substitution text above, it does not check the code that a shell runs, such as a script file in `bash script.sh` or a program's output in `python3 gen.py | bash`. It also lets through these shapes, in which a heredoc or a substitution can reach a shell: a heredoc on a compound command that contains a shell, as in `{ bash; } <<'EOF'` or `while ...; do bash; done <<'EOF'`; a process substitution that runs a shell, as in `> >(bash)`; a substitution in command position, as in `$(cat <<'EOF' ... EOF)`; the arguments of `bash -c` after its script, as in `bash -c 'eval "$1"' _ "$(...)"`; a shell that another program starts, as in `| xargs bash -c` or `| busybox sh`; and options of zsh and fish that take a value other than `-o`, such as `fish -C`, whose value it reads as the script argument. It reads `<<` as a heredoc in arithmetic it does not know, as in `$[1<<x]` or `a[1<<x]=3`, and in a bare `<<EOF` inside `${...}`, which bash reads as plain text, so the lines up to the delimiter are not counted.

The hook is opt-in: it runs only from a copy of the example file. To copy the permissions without it, delete the `hooks` key from the copy. The command starts with `test -f "$CLAUDE_PROJECT_DIR/scripts/post_lint_hook.py" || exit 0`, so a checkout without the script lets every call through. Without that guard, `python3` would exit with status 2 on the missing script, and Claude Code would block every Bash call.

Per the Claude Code [hooks reference](https://code.claude.com/docs/en/hooks) (read 2026-12-31), exit status 2 blocks the call and shows the hook's standard error to the agent, and a hook that fails in another way lets the call through. So the script catches its own errors and blocks a command that may post. `$CLAUDE_PROJECT_DIR` is the folder the session started in, so a session started in the main checkout runs the main checkout's script and `make post-lint`, which reads that checkout's `.env.local`. The hook needs `python3` and `make` on `PATH`. When `make post-lint` cannot run, the call is blocked with the reason. A Bash call that does not use `gh` costs one `python3` start, about 0.2 seconds in one timing on macOS.

## Software and Package Setup

Work with the human maintainer to identify the software, system packages, language packages, and local tools needed for the project. Do not assume a particular toolchain when the repository has not documented one.

Agents and users may not already know the best current setup pattern. When tooling choices matter, search online for current official documentation and reputable community practice before recommending a package manager, environment manager, or repository structure.

At the beginning of a project, clarify:

- what the project should produce
- who will run the project and on which platforms
- whether the project needs scripts, a package, a website, reports, notebooks, or data pipelines
- which data roots, credentials, external services, or local tools are needed
- whether reproducibility, speed, compatibility, or ease of onboarding is the highest priority
- which systems must remain compatible with the chosen tooling

Use project-appropriate package managers and document the choice. Common examples include:

- Homebrew for macOS system tools.
- conda or micromamba for Python, R, and scientific computing environments.
- `pip`, `uv`, `poetry`, or `pipenv` for Python packages.
- `npm`, `pnpm`, or `yarn` for Node packages.
- Bundler for Ruby gems.
- language-native tools such as Cargo, Go modules, or renv.

For example, a newer tool may improve speed or lockfile behavior, while an older or more common tool may have better compatibility with institutional systems, deployment platforms, or collaborators' machines. Choose based on the project's use cases rather than tool popularity alone.

The template's pytest starter needs `pytest`, and `pytest-xdist` for parallel runs. When the project uses it, list both in the project's dependency file, such as `requirements.txt`, `environment.yml`, or `pyproject.toml`, and install them with `make install`. See "Keeping the Test Suite Fast" in `docs/testing-guide.md`.

Prefer encoding setup in `make setup` or `make install` once the commands are known. If a tool must be installed outside the repository, document the command, version expectation, and verification step here or in a project-specific setup doc.

Before installing new software or packages, confirm that the dependency is needed, fits the project conventions, and will not conflict with the user's local setup. If network access, system-level installation, or writes outside the repository are required, ask for approval through the normal permission flow.

## PDF and Office Document Tools

Projects that inspect PDFs, render PDF pages, extract PDF metadata, convert Microsoft Office or OpenDocument files, or export office documents to PDF should document the relevant local tool paths in `.env.local.example`.

Common variables to adapt during project setup:

| Variable | Purpose |
| --- | --- |
| `PROJECT_POPPLER_BIN` | Directory containing Poppler command-line tools, such as `pdfinfo`, `pdftoppm`, and `pdftocairo` |
| `PROJECT_PDFINFO` | Path to the `pdfinfo` executable for PDF metadata checks |
| `PROJECT_SOFFICE` | Path to the LibreOffice `soffice` executable for command-line document, spreadsheet, presentation, and PDF conversion |
| `PROJECT_LIBREOFFICE_APP` | Path to the macOS LibreOffice app bundle when workflows need the Homebrew Cask app |

LibreOffice can open and save Microsoft Office formats, including Word, Excel, and PowerPoint Open XML files. Its Document Converter handles Microsoft Word, Excel, and PowerPoint sources, and the command-line conversion filters include Calc spreadsheet formats and PDF export. Use these capabilities for `.docx`, `.xlsx`, `.pptx`, OpenDocument, and PDF conversion workflows when they fit the project. Complex Office formatting, formulas, charts, macros, and layout features may require visual or automated verification after conversion.

Official references:

- [Using Microsoft Office and LibreOffice](https://help.libreoffice.org/latest/en-GB/text/shared/guide/ms_user.html)
- [Document Converter](https://help.libreoffice.org/latest/en-GB/text/shared/autopi/01130000.html)
- [File Conversion Filters Tables](https://help.libreoffice.org/latest/ug/text/shared/guide/convertfilters.html)

This template was first developed on macOS, so the example values in `.env.local.example` and below are macOS paths. They are illustrations of the variable format, not defaults, and no `make` target depends on them.

On Apple Silicon macOS with Homebrew-managed command-line tools and LibreOffice installed via Homebrew Cask, the common paths are `/opt/homebrew/bin` for Poppler tools, `/opt/homebrew/bin/pdfinfo`, `/opt/homebrew/bin/soffice`, and `/Applications/LibreOffice.app`. Intel Homebrew uses `/usr/local/bin` instead.

On Linux, including shared compute clusters, these tools usually come from the system package manager, a conda environment, or an environment module, so paths such as `/usr/bin/pdfinfo`, `/usr/bin/soffice`, or a path under the active conda prefix are more likely. `PROJECT_LIBREOFFICE_APP` points at a macOS application bundle and should be left unset on Linux.

Resolve the actual locations on the current machine before filling in `.env.local`:

```bash
command -v pdfinfo
command -v soffice
```

Put the resolved values in `.env.local`, and keep commands and tracked docs pointed at the variable names.

## Makefile Contract

Create or update `Makefile` when adopting this template. Keep targets small, predictable, and documented by `make help`.

Before running a `make` target, inspect `Makefile` and check whether required `.env.local` values are present. This avoids treating a failing command as discovery when the repository already documents the required environment.

Recommended targets:

| Task | Command |
| --- | --- |
| Show commands | `make help` |
| Prepare local environment | `make setup` |
| Prepare a new git worktree | `make worktree-setup` |
| Install dependencies | `make install` |
| Start local preview or development server | `make dev` |
| Build or render the project | `make build` |
| Run tests | `make test` |
| Routine pytest run, slow tests skipped | `make pytest` |
| Full pytest run | `make pytest-all` |
| Run lint checks | `make lint` |
| Apply formatting | `make format` |
| Remove generated artifacts | `make clean` |
| List merged local branches and worktrees | `make git-cleanup` |
| Check that a pull request is ready to merge | `make merge-check PR=<n>` |

Delete targets that truly do not apply, or keep them as documented no-ops if a consistent interface is more useful for the project.

When a project uses `_data/`, `make setup` should verify the external root and create or refresh the ignored `_data/` symlink when practical. When a project uses `_repos/`, `make setup` should verify each configured related clone and create or refresh the ignored `_repos/[repo-name]` symlink.

## Underlying Commands

Document the underlying commands here after adoption.

| Make target | Underlying command | Notes |
| --- | --- | --- |
| `make setup` | Create or refresh configured `_data/` and `_repos/` symlinks, then run project-specific setup checks | Add required local variables to `.env.local.example` before adoption. In a linked worktree without `.env.local`, first prints a hint to run `make worktree-setup` (`scripts/worktree_setup.sh --hint`) |
| `make worktree-setup` | `scripts/worktree_setup.sh`, then `make setup` | Copies `.env.local` from the main worktree only when the current worktree has none, without printing it. See [Working in a Git Worktree](#working-in-a-git-worktree) |
| `make install` | `[install command]` | `[dependency notes]` |
| `make dev` | `[dev command]` | `[preview URL or behavior]` |
| `make build` | `[build command]` | `[output location]` |
| `make test` | `[test command]` | `[test scope]` |
| `make pytest` | `scripts/run_pytest.sh $(PYTEST_ARGS)`: `<python> -m pytest -m "not slow" -n $(PYTEST_WORKERS) --dist loadfile` | `<python>` is `PROJECT_PYTHON`, or `python3`. Without `pytest-xdist`, with `PYTEST_WORKERS=0`, or with `-p no:xdist`, runs in one process. Sets the math-library thread variables to `1` unless already set. Prints `SKIP` and passes when `tests/` has no `test_*.py` or `*_test.py` file; with test files, a missing pytest or a run that collects no tests fails. `make test` runs it. See "Keeping the Test Suite Fast" in `docs/testing-guide.md` |
| `make pytest-all` | `scripts/run_pytest.sh --all $(PYTEST_ARGS)` | As `make pytest`, without `-m "not slow"`. Run before a merge or release |
| `make lint` | `scripts/lint.sh`: `shellcheck -x -S warning` on tracked shell scripts, and `ruff check` on tracked Python files with the rules pinned in `ruff.toml` | See [Lint](#lint). `make test` runs it |
| `make format` | `[format command]` | `[what it changes]` |
| `make git-cleanup` | `scripts/git_cleanup.sh $(GIT_CLEANUP_ARGS)` | Dry run by default. Worktrees a batch job or process uses, or that changed in the last hour, are kept. It also lists leftover directories under `.claude/worktrees/` that are no longer worktrees, as DELETE when git holds all their content. `GIT_CLEANUP_ARGS=--execute` deletes the local worktrees, leftover directories and branches it marks DELETE, and the dry run ends by printing that command. `GIT_CLEANUP_ARGS='--base origin/master'` compares with a base other than `origin/main`. See [Git Housekeeping](#git-housekeeping) |
| `make check-git-cleanup` | `scripts/git_cleanup.sh --self-test` | Fixture test on a throwaway repository: merged, rebased and unmerged branches, a clean worktree with an ignored `__pycache__` and a dirty worktree, a run from a linked worktree, and the `--execute` and `--include-unmerged` runs. Leftover directories under `.claude/worktrees/`: one with only committed content, `__pycache__`, a `.git` pointer and copies of the main checkout's `.env.local` and `_data` link is deleted; one with a new file is kept and the file named; a registered worktree there is not listed. A stub `git` covers a `worktree remove` that fails after unregistering the worktree (what is left is removed, or kept when it holds a new file or a file whose blob nothing refers to), and a `hash-object` that prints a line too few, a `rev-list --objects` that fails and refs that cannot be read (each keeps the leftover). A leftover whose worktree had a change staged but not committed, and a staged symlink, when it was unregistered is kept, with both files named as in no ref's history, and so are a leftover with content staged only in a registered worktree's index and one with content only in an older stash; a leftover with content from an older commit only, and one with content in the latest stash, are deleted. With `GIT_CLEANUP_DEBUG=1`, the history is walked once for all of these leftovers, in the dry run and in `--execute` with its checks again before deleting; a stub `git` that deletes the tag holding a leftover's content while `--execute` removes a worktree makes the script list the objects again and keep that leftover. In-use checks, each with stub commands first on `PATH`: a stub `squeue` and `scontrol` (a worktree a job runs from, one its command file names, one its `scontrol` batch script names through a symlink, two reached through symlinks that do not contain their names, by a job's working directory and by its script's `--chdir`, and four more: a working directory with a space, a command that is a symlink to a file in the worktree, a quoted `--chdir` with a space, and a job whose command is a binary; a job that appears only before deletion keeps its worktree; a worktree whose name is a prefix of a job's and an unused one are still deleted), a stub `squeue` with an array job of 200 tasks that share one script (a stub `scontrol` counts one read, and the `KEEP` lines name the array job once with its task count) and its `--execute` run (re-checks with an unchanged job list read nothing again, and a new task of the same array job is not read either), a stub `squeue` that lists an array job's pending tasks on one line unless given `-r`, and an array job whose tasks run from two worktrees (each `KEEP` line counts all of the array job's tasks, and the summary counts each array job once), a stub Grid Engine `qstat` (a job's `cwd`, a relative `script_file`, and a job that ends before `qstat -j`; with `--execute`, each running job is asked about once and the one that ended at every check), a stub `qstat` whose first `qstat -j` says a listed job does not exist and whose later answers put it in a worktree (with `--execute` and an unchanged list, the job is asked about again and its worktree kept, and once it is read the list is not read again), a stub `qstat -j` that says on standard output that a listed job does not exist (the job counts as ended), fails with its message on standard output (the note gives that message as the reason), or prints job text containing "do not exist" before an error on standard error (the listing counts as failed), a PBS/Torque-style `qstat` whose list starts with a blank line (every clean, merged worktree is kept, the reason is its first line that is not blank, and the note and `KEEP` lines name `GIT_CLEANUP_SCHEDULER=none`) and the same `qstat` with no jobs, which prints nothing (no note, and the worktree is deleted), a failing `squeue`, an `squeue` that prints an error on standard output, and a `qstat` that prints a usage line (all three keep every clean, merged worktree); two background processes, one working in a worktree and one naming another on its command line, also found with a `find` that has no `-printf` (skipped without `/proc`); a process list whose working-directory field is empty, read without `/proc` (the command line is not taken for the working directory); the helper that resolves every worktree path the script compares (a path through a symlink or with a missing end is resolved, and a relative path or one it cannot resolve is given back as it is); a process list that lacks the script's own process (keeps) and a missing `/proc` (noted); and a worktree and leftover created during the test, kept by the recent rule and deleted with `--recent-minutes 0`. A branch with thousands of unmerged commits (more `git cherry` output than a pipe buffer holds) and a stub `git` whose `cherry` fails each leave the branch listed as unmerged and kept by `--execute`. A second repository, whose default branch is `master`, covers each way of choosing the base and the refused bases. `make test` runs it |
| `make post-image-assets` | `scripts/post_image_assets.sh $(POST_IMAGE_ASSETS_ARGS) $(IMAGE_REF) $(IMAGES)` | Push images to `refs/assets/<IMAGE_REF>` and print Markdown for an issue or pull request comment. See "Images in Issues and Pull Requests" in `docs/issue-comments.md` |
| `make check-post-image-assets` | `scripts/post_image_assets.sh --self-test` | Fixture test on a throwaway repository and image root. `make test` runs it |
| `make post-lint FILE=<path> KIND=comment\|pr\|issue\|title [CLOSES=1] [NO_STATUS=1]` | `scripts/check_post_body.py <FILE> --kind <KIND> [--closes] [--no-status]` | Checks an issue, pull request, or comment draft, or a title, before it is posted, and prints `<file>:<line>: [<check>] <message> (see "<section>" in <doc>)` for each finding, naming each section that states the rule. Reads `POST_LINT_PRIVATE_NAMES` from `.env.local`. The script exits with 0 when clean, 1 on findings, and 2 on a usage error; `make` exits with 2 on either failure. See "Posting From the Command Line" in `docs/issue-comments.md` |
| `make check-post-lint` | `scripts/check_post_body.py --self-test` | Fixtures for each check, positive and negative: the status words read from the doc, each cited section present, the status line right after the agent line, the marker line inside and outside a code fence, negated, `Remaining:` and linked follow-ups (`#N`, `owner/repo#N`, issue and pull request URLs), closing keywords in a pull request body, private names with and without configured names, placeholder, real and `file://` paths, titles, and the exit status and `note:` line of the command line. For `scripts/post_lint_hook.py`, stub hook input covers allowed and blocked commands: inline bodies and close, reopen and review comments; titles; missing, stdin, variable and same-command body files, also written before `bash -c`, `$(...)` and `eval`; `CLOSES=1` only on the post whose issue the command closes; heredoc `gh` text; prefixes such as `caffeinate`, `time -p` and `timeout -s KILL 10`; `elif`, `until` and `ksh -c`; `xargs` and `find -exec`; the fail-closed count on `$GH`, an unknown wrapper and quoted text, also split by a backslash line continuation or with `2>&1` before the flag; heredocs and here-strings that a shell runs, directly or through a pipe, with and without a `gh` post; files written by `perl -pi` and `-i.bak`; an unparsable command; and the crash fallback. One real `make post-lint` run each passes a clean file and blocks a bad file and a bad title, and the command in `.claude/settings.json.example` runs with and without the script. `make test` runs it |
| `make check-lint` | `scripts/lint.sh --self-test` | Fixture test on a throwaway repository: which files are checked, a finding from each tool, and both ways of skipping. Checks that need a missing tool are not run, and the test says so. `make test` runs it |
| `make check-ssot` | `scripts/ssot_check.py --test`, then `scripts/ssot_check.py $(SSOT_CHECK_ARGS)` | Self-test on synthetic fixtures (including a skill bullet that restates a doc rule, its pointer version, canonical bullets that are only a file name, a path, or a command in a code span, which sentences naming them match neither as `restated` nor as `rule`, copies of short canonical rules that name a file in a code span, which are still `restated`, a pointer bullet that is only a path, a broken section pointer, pointers that list several headings (with a serial comma in both forms, and in the forward form also with a comma and no space before `and`, with `or`, or with `and the` before the last heading), an either/or phrase before a path that is not a list, sentences that use both forms, where the last heading of a forward list may be in either file (checked through the link check, also when the second path does not resolve, as in `SKILL.md files`), a copy of a canonical sentence with fewer than `rule_min_words` distinct stems, a `decision` hint next to a canonical sentence below that minimum, a missing heading whose two candidate files lie inside or outside `[links] external_paths`, a missing heading whose other file is inside the repository but does not exist, `[[allow]]` entries that match a whole sentence (also when its score moves between `restated` and `rule`, and by a repeated heading's anchor or a heading without its parenthetical), name only its start, lack a reason, name `fuzzy`, match nothing (`stale_allow`, also turned off per file), or name another section, a memory note that an entry does not cover, a bullet whose allowed sentence is followed by a second copy and a decision sentence, a memory note that restates a rule, and personal memory notes with valid and unknown `scope` values), then the single-source-of-truth checks configured in `ssot.toml`. `SSOT_CHECK_ARGS=--all` also lists the review-only findings; `SSOT_MEMORY_DIR=<path>` adds an agent memory directory. See "The Single-Source-of-Truth Check" in `docs/agent-instructions.md`. `make test` runs it |
| `make check-worktree-setup` | `scripts/worktree_setup.sh --self-test` | Fixture test on a throwaway repository with two linked worktrees: the copy is made from a subdirectory and matches the main worktree's file, its contents are not printed, an existing `.env.local` is not overwritten, the main worktree has nothing to copy, a main worktree without `.env.local` is reported, and the `--hint` output. `make test` runs it |
| `make check-pytest` | `scripts/run_pytest.sh --self-test` | Stub interpreters cover the routine and full arguments, xdist present and missing, `PYTEST_WORKERS` values, `-p no:xdist`, extra arguments, the thread variables, a missing pytest or `python3` with and without test files, a missing `PROJECT_PYTHON`, and pytest exit codes 1, 2 and 5. When the interpreter has pytest, a real run of `tests/conftest.py` and `pytest.ini` on a throwaway project checks the `slow` marker, the thread variables as an early plugin sees them, a `-k` that selects nothing, and, with `pytest-xdist`, two workers and `-p no:xdist`; otherwise it says it skipped them. `make test` runs it |
| `make check-env-local` | `scripts/env_local.sh --self-test` | Fixture test of the `.env.local` check that runs before every target: each refused form with line numbers and no values printed, NUL and carriage return, reserved names, unlisted names (reported by line and name without the value, refused when the value has a `$`, a control character or a trailing backslash), the `--copy` file (unlisted lines blanked, owner-only, not written to a `$TMPDIR` with a space, built from the lines checked rather than a second read), both value classes, path values that end in spaces before a comment or at the end of the line (refused, with the reason and no value printed, while spaces inside a path, an empty value before a comment, an escaped `\#`, plain values ending in spaces and unlisted names with such values are accepted), the warning on stderr for a plain value that ends in spaces before a comment or at the end of the line (naming `.env.local`, listed by line and name, no value printed, none for an empty value, no spaces, an escaped `\#`, a path value that is refused instead, or an unlisted name, and none from `.env.local.example`), `.env.local.example` against itself, and a throwaway copy of `Makefile` where hostile `.env.local` files stop `make help` and `make -n`, a path value with spaces before a comment among them, an unlisted name is warned about and left out of make and the recipe environment with listed settings kept and no copy left behind, `GIT_CLEANUP_ARGS=--execute` is left out of `make -n git-cleanup`, `make -f` from another directory works when the Makefile's directory has a space or two in a row, also with a makefile in `MAKEFILES` or from a wrapper makefile, hostile path values reach `setup-data`, `setup-related-repos` and `lint` without running code, and a missing or broken check script, an `UNLISTED` verdict without a copy, or one that names any file other than an `env_local.XXXXXX` copy in the temporary directory, stops the run without including or deleting that file. The make checks use the variables that the `selftest=` markers in `.env.local.example` name. The checks that use them (`setup-data`, `setup-related-repos` and the `IMAGES` check of `post-image-assets`) run again on copies of `Makefile` and `.env.local.example` with the three role variables renamed to `MYPROJ_DATA_ROOT`, `MYPROJ_RELATED_REPOS` and `MYPROJ_EXAMPLE_REPO`: they pass with the markers, exactly those three fail without them because make leaves the `PROJECT_` names out, and the `PROJECT_` names without markers pass. The marker lookup, and the report of a marker that names no known role, are tested on fixtures. See [The .env.local Format](#the-envlocal-format). `make test` runs it |
| `make merge-check PR=<n>` | `scripts/check_merge_ready.py --pr <n>`, with `--allow-behind` when `ALLOW_BEHIND=1` | Reads only, in the repository of the current directory, with no local fetch: `gh pr view <n> --json headRefOid,baseRefName,body,comments,reviews`, `gh api repos/{owner}/{repo}/compare/<base>...<head>` for `behind_by`, and `gh repo view --json defaultBranchRef`. The base is the branch the pull request targets, so a stacked pull request is compared with the branch below it. When the base is not the default branch, `gh pr list --head <base> --state all` finds the pull request whose branch it is: an open one makes the pull request not ready until that one merges, as a stack merges from the bottom up, and a merged or closed one makes it not ready until it is retargeted. A review record is a line that starts with `Independent review:`, after at most one heading marker (`#` to `######`), bullet (`-`, `*`, `+`) or numbered marker (`1.` or `1)`), each followed by a space, and emphasis markers. It counts only in a comment or a submitted review whose author GitHub marks `OWNER`, `MEMBER` or `COLLABORATOR`; record lines in the body, in hidden comments, and in pending or dismissed reviews are skipped, with a note. Records are read in the order they were posted, and the latest one counts. Its verdict and sha come before the first `;`. The verdict is `merge` or `fix first`, followed by `,` or the end of that part, and a sha of 7 or more characters, bare, in a code span, or as a link, matches the head by prefix. A record line that does not follow the form counts as the latest and is reported. Quoted (`>`) lines, fenced code (closed only by the same fence character, at least as long), code indented by four spaces or a tab, and HTML comments are skipped; a `<!--` inside a code span on the same line does not open a comment. HTML comments follow CommonMark 0.31: a line that starts with `<!--`, after up to three spaces, opens a block that runs to the line with `-->`, or the end of the post, and the text after that `-->` shows and is read; elsewhere, `<!-->` and `<!--->` are whole comments, and `<!--` hides text only when a `-->` follows before the next blank line. A latest record at the head also needs a test line, `make <target>[, make <target>...]: passed at <sha>; <result>`, after the record line in the same comment or review and before any later record line there, with the same leading markers, sha forms and skipped lines. Its targets start with `make `, so a `Range-diff:` or `Findings:` line is not a test line. Under a record in a list item, while the item lasts, it may be indented by up to three spaces more than the item's marker and the spaces after it. The item ends at a line indented less than that which follows a blank line, or is a fence, an HTML block, a list item, a quote, or a heading. Its status and sha come before the first `;`, the status is `passed` in any case, and the sha matches the head by prefix. A missing test line, another sha, or another status, such as `failed`, makes the pull request not ready under the rule `test-line`; a record not at the head gets only its own finding; when there are several test lines, one that says passed at the head is enough. The targets and the text after the sha are not judged, and the check cannot prove the tests ran. The `Allowed departures:` line is not checked. `ALLOW_BEHIND=1` accepts a branch behind its base and prints both shas. When ready, it prints `gh pr merge <n> --merge --match-head-commit <head sha>`. The script exits 0 when ready, 1 when not ready, with each reason, and 2 on a usage error or a failed or unreadable `gh` call, which is never a pass. `make` itself exits 2 whenever the script fails, so read its `Error 1` or `Error 2` line for the script's status; without `PR`, the target prints its usage and stops with `Error 2`. See "Merging Pull Requests" in `docs/manager-agent.md` |
| `make check-merge-check` | `scripts/check_merge_ready.py --self-test` | Runs the script against a stub `gh` first on `PATH`, with no network: a record at the head (with the merge command), at an old sha, saying fix first, and none; a later record replacing an earlier one; a branch behind its base, with and without `ALLOW_BEHIND=1`; records in the body, from each author association, in a hidden comment, and in submitted, pending and dismissed reviews; the sha forms and malformed records, among them a verdict left as `merge|fix first`; records after heading, bullet and numbered markers (counted) and the same in a quote, a fence and a comment (skipped); quoted lines, fences of both kinds and lengths, indented code, and one-line and multi-line HTML comments; a `<!--` in a code span (no comment) and after an unclosed or escaped backtick (a comment); `<!-->` and `<!--->` inline and at the start of a line, a `<!--` with no `-->` in its paragraph, and a record after the `-->` that closes a one-line or multi-line block (each hides nothing), and a comment block past blank lines, indented, or never closed, and an inline comment across lines (each hides); a test line at the head (ready), at an old sha, with a six-character sha, saying `failed`, missing, in another comment, before the record line, left from an earlier record, in a quote, fence, comment or indented code, with `passed` after the first `;`, labeled `Range-diff:` or `Findings:`, indented four spaces past a list item's content, and indented four spaces after the list item ends (each not ready), one indented under a list item, also after a blank line, one passing line among several, `PASSED`, code-span targets and a linked sha (each ready), and no test-line finding for a record at an old sha; a stacked pull request whose base's pull request is open, merged or closed (each not ready, with no merge command), one from a fork with the same branch name, and a non-default base with no pull request; and failed `gh` calls, unreadable output and a bad argument as exit 2. `make test` runs it |

If an agent discovers a command that should be reused, it should add or update a `Makefile` target rather than relying on a one-off shell command in future work.

## Lint

`make lint` runs two static checkers on the tracked scripts:

- **shellcheck** on shell scripts: files ending in `.sh`, `.bash`, `.qsub`, `.pbs`, or `.sbatch`, and other files whose first line is a `bash` or `sh` shebang. It fails on warning and error severity (`-S warning`); info and style findings are not reported.
- **ruff** on `*.py` files, with the rule set pinned in `ruff.toml`: pyflakes (`F`) and the pycodestyle error groups `E4`, `E7`, and `E9`. Pinning keeps a new ruff release from changing what the check enforces. Widen or narrow the set there.

Symlinks are skipped, so a file is checked once, through its target. `scripts/lint.sh --list` prints the files each tool would check.

**Skipping.** A tool that is not installed is skipped with a `SKIP` line, and the target still passes, so `make lint` and `make test` work on any machine. A project that has a tool but does not want it sets `LINT_SKIP` in `.env.local` or on the command line, such as `make lint LINT_SKIP=ruff` or `LINT_SKIP="shellcheck ruff"`. When a tool is installed somewhere not on `PATH`, such as a conda environment or an environment module, set `LINT_SHELLCHECK` or `LINT_RUFF` to its path in `.env.local`.

**Installing.** Both tools ship as single binaries: `brew install shellcheck ruff` on macOS, the distribution's `shellcheck` package or a release binary from GitHub (`koalaman/shellcheck`, `astral-sh/ruff`) on Linux, or `pip install ruff`. Tool versions are not pinned, so a newer shellcheck may report new warnings; `make lint` prints each tool's version.

**Intended findings.** Mark a shellcheck finding that is intended with a directive and the reason on the line before it: `# shellcheck disable=SC2034  # read indirectly by name`. For ruff, use `# noqa: F401` with a comment saying why. Because shellcheck reads any comment line that starts with the word `shellcheck` as a directive, reword prose comments that would start that way.

**What lint does not catch.** A clean lint is not proof that a script is correct. For example, shellcheck does not flag `printf '%s\n' "$out" | grep -q PATTERN` under `set -o pipefail`: when `grep -q` exits on the first match, `printf` can get SIGPIPE and the pipeline then fails as if nothing matched. Match against a here-string instead (`grep -q PATTERN <<<"$out"`), and cover behavior with tests.

## Git Housekeeping

Agent tools such as Claude Code often work in a separate git worktree per task, a second checkout with its own branch (Claude Code puts these under `.claude/worktrees/`, which `.gitignore` excludes). The worktree and branch stay after the pull request merges, and they pile up quickly. To prepare a new worktree, see [Working in a Git Worktree](#working-in-a-git-worktree).

`make git-cleanup` lists what can go and changes nothing:

```bash
make git-cleanup                                    # dry run
make git-cleanup GIT_CLEANUP_ARGS=--execute         # delete what the dry run marked DELETE
make git-cleanup GIT_CLEANUP_ARGS='--base origin/master'   # a checkout whose default branch is master
```

Set `GIT_CLEANUP_ARGS` on the command line. `.env.local.example` does not list it, so `make` leaves it out of `.env.local` with a warning, and a stored `--execute` cannot turn the dry run into a deletion.

- **Base branch.** Branches are compared with a remote-tracking branch, the base, chosen in this order: `--base`, for example `--base origin/master`; the `GIT_CLEANUP_BASE` environment variable, for example `GIT_CLEANUP_BASE=upstream/trunk` in `.env.local`; `origin/main`; and the branch that `origin/HEAD` points to. `origin/HEAD` records the remote's default branch; `git clone` sets it, and `git fetch` also does since git 2.48. The script stops if none of these resolves, or if the chosen base is not a remote-tracking branch, such as a local branch or a commit. The first lines of the output name the base used. Below, `main` and `origin/main` mean the base.
- **What counts as merged.** A branch or worktree is deleted only when every commit on it is in `origin/main`, either as an ancestor or as the same change applied again (`git cherry`). A branch rebased before merging therefore counts. A squash merge of several commits does not, because it makes one new commit out of many, so its branch shows as unmerged. Projects that squash-merge will see such branches listed as unmerged and should read the listed commits before deleting.
- **Unmerged branches are shown, not deleted.** The dry run lists each commit that is not in `main`. Read them before adding `--include-unmerged`: a pull request can show as merged on GitHub when it was merged into another branch instead of `main`, as with stacked pull requests, and its commits are then not in `main`.
- **Never touched:** `main`, the main checkout and the worktree the script runs from (with the branches checked out in them), branches with an open pull request, and worktrees that are locked or have uncommitted changes. It can be run from the main checkout or from any linked worktree.
- **Locked worktrees.** A locked worktree is listed as `KEEP <path> [<branch>] locked`, and its branch as `checked out in a kept worktree`. A tool or a person locks a worktree with `git worktree lock`, which can record a reason; `git worktree list --porcelain` prints that reason on the worktree's `locked` line. If the session that locked the worktree has ended, run `git worktree unlock <path>` and run the cleanup again. Never unlock a worktree that a running session still uses. The script never unlocks a worktree itself.
- **Worktrees in use.** A clean worktree whose commits are all in `main` is still kept, as `KEEP` with the reason, while it is in use:
  - **Batch jobs:** `KEEP ... in use by job N (runs from PATH)` when one of your running or pending jobs runs from it: its working directory, its batch script, or the script's `#SBATCH --chdir` (or `#$ -wd`) resolves into the worktree, through any symlink. `KEEP ... in use by job N (its script names it)` when the job's text names the worktree's path in another way, such as a `cd` in the script, or names a path that contains the worktree's name and resolves into it. A quoted `--chdir` or `-wd` path may contain spaces. A binary command, as with `qsub -b y`, is not read as a script. Under Slurm the script makes one `squeue -u $USER -h -r -o '%A<tab>%F<tab>%Z<tab>%o'` call (job, array job, working directory, command; `-r` lists each task of an array job on its own line) and reads each batch script from disk, falling back to `scontrol write batch_script` when the file cannot be read; `scontrol show job` can take seconds per job on a busy cluster, so it is not called for each. Under Grid Engine it uses `qstat -u` and `qstat -j`, reads a relative `script_file` from the job's `sge_o_workdir`, and skips a job that ended between the two calls, whether `qstat -j` says so on standard error or, when standard error is empty, on a standard-output line that starts `Following jobs do not exist`. The tasks of an array job, those with the same array job ID (`%F`), working directory and command, count as one job: its script is read and its paths resolved once, and the `KEEP` line names it once, as `in use by array job N, M task(s) (runs from PATH)`. M counts every task with that array job ID, including pending ones and those with another working directory or command. Without `-r`, `squeue` would show an array job's pending tasks on one line, under the array job's own ID, as if it were one job that is not an array. Each job's paths are resolved once per run, into one table that each worktree is looked up in, so many jobs do not slow the check for each worktree.
  - **Which scheduler:** the script uses Slurm when `squeue` is on `PATH`, else Grid Engine when `qstat` is, and otherwise skips the job check. `GIT_CLEANUP_SCHEDULER` overrides that choice with `slurm`, `sge` or `none` (`auto`, the default, detects as above). Set it in `.env.local` (`.env.local.example` lists it) or in the environment. PBS, Torque and PBS Pro also have a `qstat`, but its list does not have Grid Engine's `job-ID` header, so on such a cluster the script keeps every clean, merged worktree whenever you have a job queued or running. With no jobs, that `qstat -u` prints nothing, which passes as an empty Grid Engine list, so the run goes on as if no job used a worktree, with no note. With jobs, the note says that this `qstat` does not look like Grid Engine and names `GIT_CLEANUP_SCHEDULER=none`, and each `KEEP` line says to set it. With `GIT_CLEANUP_SCHEDULER=none`, the job check is skipped, so a job that runs from a worktree no longer keeps it: read the dry run for the worktrees your jobs use.
  - **Processes:** `KEEP ... in use by process PID (command, working directory)` when one of your processes on this host has its working directory in the worktree, or `(command, command line)` when its command line names the worktree, such as an agent session started in it. It reads `/proc`; processes on other hosts are not seen, and on a system without `/proc`, such as macOS, the check is skipped.
  - **Recent changes:** `KEEP ... created or changed N min ago` when the worktree directory, its index, `HEAD` or `HEAD` reflog changed within `--recent-minutes` (default 60; `--recent-minutes 0` turns this off), as for a worktree a subagent has just created. For a leftover directory, any file in it counts. The uncommitted-change check runs `git --no-optional-locks status` so that it does not rewrite the index this check reads.
  - **Fail safe:** when `squeue` or `qstat` fails, `squeue` prints a line that is not a job, or `qstat -u` prints something other than a list under Grid Engine's `job-ID` header (such as the usage line of a site's `qstat` wrapper that is not Grid Engine, or the list of PBS or Torque, under "Which scheduler" above), or when the `/proc` listing does not include the script's own process, every clean, merged worktree and leftover directory is kept with the reason. With no scheduler command at all, or no `/proc`, that check is skipped and the dry run says so in a `note:` line. The first lines of the worktree section say how many jobs and processes were checked.
  - **Again before deleting:** `--execute` reads the jobs and processes again right before it deletes each worktree or leftover directory, and keeps one that came into use since the listing, with its branch. When the job list is the same as at the previous check, nothing more is read, unless `qstat -j` said a job on it does not exist: such a job is asked about again at every check, so that a wrong answer cannot let its worktree be deleted. Otherwise only the scripts of new jobs are read. `/proc` is scanned in full each time, with one `find` for every process's working directory.
  - Read the dry run before `--execute` all the same: a job of another user, a process on another host, an agent idle for longer than `--recent-minutes` in a worktree it has not changed, a `cd` in a script body through a symlink whose name is not the worktree's, and a process that names a worktree only by a relative path are not seen.
- **Open pull requests** are looked up with the GitHub CLI (`gh`) on `PATH`. Without it, or when `gh auth status` fails, the script says that open pull requests were not checked and still deletes only branches whose commits are all in `origin/main`.
- **Remote branches** already in `main` are listed with the command that deletes them, but the script does not run it: deleting a remote branch affects everyone.
- **Half-removed worktrees.** On some network file systems, `git worktree remove` can stop with `Directory not empty` after it has unregistered the worktree and deleted part of it; the cause is not known. `--execute` deletes a worktree's `__pycache__` directories before `git worktree remove`, which leaves git less to delete but does not prevent this. In the cases seen, what was left was content git already held, and `__pycache__`. So after such a failure the script checks what is left: when nothing would be lost (below), it removes the directory with `rm -rf`, trying once more if that fails, and prints `removed leftover files in <path> (all content in git)`; otherwise it keeps the directory, prints `KEEP` with up to five files git does not hold, and reports the removal as failed.
- **Leftover directories.** Directories directly under `.claude/worktrees/` of the main checkout that git does not list as worktrees, such as those an earlier failed removal left, are in their own section of the dry run. Each is `DELETE` when nothing would be lost and `KEEP` otherwise, with up to five example files. `--execute` checks again that each `DELETE` one is still not a worktree and that nothing would be lost, then deletes it, and the summary counts them.
- **Nothing would be lost** when, outside `__pycache__/` directories, every regular file's content is a blob git holds or is identical to the file at the same path in the main checkout, such as the `.env.local` that `make worktree-setup` copies; every symlink has the same target as the one at the same path in the main checkout, such as `_data`, or its target text is a blob git holds (a tracked symlink); and a `.git` file at the top only points to a git directory. Any other entry, such as a pipe or socket, keeps the directory. The check fails closed: if `find`, `hash-object`, `cat-file` or `rev-list` fails, or prints a different number of lines than there are files (a file deleted during the check, say), or a file name contains a newline, the directory is kept and the error shown.
- **A blob git holds** is one in the history of a ref or of a worktree's `HEAD`: a commit reachable from local and remote-tracking branches, tags, the latest stash (`refs/stash`) or the `HEAD` of any worktree refers to it. Being in the object store is not enough. `git add` writes the staged content there, and once a worktree is no longer registered, its index is gone, so a change that was staged but never committed is a blob nothing refers to, and `git gc` will prune it. Such a file is listed under `KEEP` as `<path> (in no ref's history)`. A worktree's index does not count even while the worktree is registered, because an index is as short-lived as a reflog: a later `git add` or `git reset` replaces what it refers to. Older stashes (`stash@{1}` and beyond) live in the stash reflog, and reflogs do not count, because they expire. `git rev-list --all` has covered the `HEAD` of every worktree since git 2.15. With git 2.17 to 2.19, a commit reachable only from another worktree's own refs, such as its `refs/bisect/`, may not be seen (the git 2.20 release notes add those refs to reachability), which can only keep a directory. The script hashes every file with one `git hash-object --stdin-paths` and checks them with one `git cat-file --batch-check`. The blobs found are looked up in a list of the objects in the trees at the tips (`git rev-list --objects --no-walk --all`), and only those not found there, such as a file that has changed in `main` since the worktree was created or a staged-only file, in a list of the objects in the whole history (the same command without `--no-walk`). Each list is made at most once per run, the first time a directory needs it, and kept in the run's temporary directory. That walk of the whole history is the slow part on a repository with a long history, and its list can take tens of megabytes on a very large one. The lists are made again when the refs or a worktree's `HEAD` change, as when `--execute` deletes a worktree or another process moves a branch between its checks: before each check, the script compares the output of `git for-each-ref` and `git rev-list --no-walk --all` with what it was when the lists were made.
- **Backup.** Before `--execute` deletes anything, it writes every branch name and tip to `.git/cleanup-backups/`. `git branch <name> <sha>` restores one until git garbage-collects the commit.
- **git version.** The script needs git 2.17 or newer, and stops if `git worktree list` fails.

The script and its self-test run with the macOS system bash 3.2, so keep it free of bash 4 features such as `mapfile`.

For agents, `.claude/skills/git-cleanup/SKILL.md` gives the order of steps and leaves every deletion to the person.

## Automation Workflow

When a manual command sequence or editing pattern recurs, consider turning it into a script, `make` target, test, or project-specific workflow. This reduces variance across runs and users, improves consistency, and can avoid inefficient repeated computation.

Prefer adding a small deterministic script and exposing it through `make` over repeating ad hoc commands. Pair the automation with a test, fixture, or smoke check when practical. Document inputs, outputs, generated files, local configuration, and validation steps.

## Testing Workflow

For coding projects, `make test` should run the primary automated test suite. In the template, `make test` runs the script self-tests and `make pytest`, the routine pytest run; `make pytest-all` is the full run. Tests should cover expected behavior with positive controls, failure behavior with negative controls, and edge cases that are easy to break.

Prefer adding or updating tests before implementation when practical. If the project has little or no test coverage, work with the human maintainer to identify the smallest meaningful testing scenario and document it in `docs/testing.md` or another focused project-specific doc.

For websites and rendered-output projects, `make build` is the minimum validation when practical. Add `make test` or `make lint` checks for broken links, missing assets, generated routes, or smoke tests when those checks become useful.

## Preview and Build Checklist

For visual or hosted-output changes:

- Start the local preview server with `make dev` if visual inspection is needed.
- Build locally with `make build` before publishing substantive changes.
- Check the changed output in the relevant viewer when practical.
- Confirm links, images, assets, and generated routes resolve when applicable.

For rendered document or notebook-style changes:

- Render the changed file when practical, preferably through a documented `make` target.
- Prefer rendering the source file without overriding its declared output format.
- Keep rendered artifacts out of git unless this project intentionally tracks them.
- Confirm external source files such as data, media, or source documents resolve from documented local config.

For external-data or inbox changes:

- Confirm `_data/` points to the documented external root when needed.
- Confirm `_repos/[repo-name]` points to the documented related clone when cross-repo context is needed.
- Keep `_inbox/` contents, `_data/`, and `_repos/` entries other than `_repos/README.md` ignored by git.
- Use `docs/inbox-triage.md` before moving incoming files.
- Refer to external files through the documented environment variable in tracked documentation.

For Markdown-only documentation changes:

- Review headings, links, relative paths, and remaining placeholders.
- Confirm docs agree with `README.md` and `AGENTS.md`.

## Generated Artifacts

Document which generated files should stay out of git after the project type is known.

For each generated path, record:

- which `make` target creates it
- whether it is safe to delete
- whether it should be ignored by git
- whether any generated artifact is intentionally tracked

Avoid broad ignore rules for file types that may also contain intentional source or published assets.

## Troubleshooting Notes

Record durable fixes here when local setup has project-specific constraints, such as a pinned Ruby version, a required Quarto extension, a specific Hugo module, or a Python environment needed for PDF tooling.

- **`make` warns that `.env.local.example` does not list a name.** The line usually holds a variable that a newer branch added, in a `.env.local` copied from the main checkout. `make` leaves the line out and goes on. Rebase the branch, or delete the line from this worktree's `.env.local`. See "Unlisted names" in [The .env.local Format](#the-envlocal-format).

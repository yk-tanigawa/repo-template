# .env.local Loader (Proposal)

**Status: proposal, not in effect.** This document answers the five design questions of #43 with a recommended design, for the maintainer to approve. `Makefile` still includes `.env.local` behind the guard, as "The .env.local Format" in `docs/local-development.md` describes, and that section stays the description of current behavior until the implementation below lands.

## Problem

`Makefile` reads `.env.local` with `include`, so make parses a file that git ignores and nobody reviews as make code. Most of the recent `.env.local` work follows from that choice:

- #28 added the guard, `scripts/check_env_local.sh`, which checks the file before make includes it.
- #33 and #36 added the filtered copy for names that `.env.local.example` does not list, and the checks on the copy's path before make includes and deletes it.
- #32 and #37 added the `selftest=` role markers.
- #42: make keeps the blanks before an inline `#` comment, and at the end of a line, as part of a value. #44 refuses such path values, which catches the mistake without removing its cause. Plain values still keep the blanks, so `PYTEST_WORKERS=4   # c` gives make `4` followed by three spaces.

The comments on #43 add two more problems:

- **The bare `export` leaks.** After the include, `Makefile` runs `export` with no arguments, which exports every make variable, including values make derived for one run. In a project that runs a recursive `$(MAKE)`, the child saw those values in its environment, its `?=` assignments were skipped, and it built the wrong output.
- **`BASH_ENV` reaches the guard's verdict.** In the reproduction on #43, make ran the guard's `$(shell ...)` through `SHELL`, which is `/bin/bash`. A non-interactive bash first runs the file `BASH_ENV` names, so that file's output became part of the verdict, and a `BASH_ENV` file that prints anything stopped every target.

## Proposed Design

The check script gains a loader mode. It reads `.env.local` once, keeps the names `.env.local.example` lists, and prints their values in an encoded form. `Makefile` reads that output with one `$(shell ...)` call, decodes it with make functions, assigns each value to its name, and exports exactly those names to recipes. No text from `.env.local` is ever parsed as make code. The values arrive in make as function results, and make uses a function result as text without expanding it again.

**Loader output.** `scripts/check_env_local.sh --make <file> <example>` prints to stdout either `OK` followed by one `NAME=value` word per setting, or the refusal line the check prints today, such as `line 3 (reason); line 7 (reason)`. In each value, `%` is written `%25` and a space `%20`, so each setting is one word. The loader reports unlisted names on stderr, by line and name, and leaves them out. Values never hold a tab, a newline or another control character, because the check refuses them, so no other character needs encoding.

**Values.** The loader accepts the lines the check accepts today, and also the path values ending in blanks that #44 refuses. It gives each setting the value make gives it today, with one change: blanks at the end of a value are removed, before an inline comment or at the end of the line. That is the fix for #42. A value starts after the `=` and its leading blanks and ends at the first `#` that no backslash escapes. `\#` gives `#`, and other backslashes stay, as make reads them (`A=a\#b` gives `a#b`, `B=a\\#b` gives `a\`). Quotes stay part of the value, as today. When a name appears twice, the last line wins, as with make.

**Makefile sketch.** The block replaces the guard block, from `ENV_LOCAL_GUARD_HASH` through the bare `export`. It keeps the guard's code that finds the script's directory (`ENV_LOCAL_GUARD_DIR` today). A prototype of the decoding and name check, with a stub loader, ran on GNU Make 3.81; the implementation pull request settles the names and messages.

```make
ifneq (,$(wildcard .env.local))
# /bin/sh does not read BASH_ENV; env -u keeps it from the inner bash.
SHELL := /bin/sh
ENV_LOCAL_OUT := $(shell env -u BASH_ENV -u SHELLOPTS -u BASHOPTS /bin/bash $(call shq,$(ENV_LOCAL_DIR)scripts/check_env_local.sh) --make .env.local $(call shq,$(ENV_LOCAL_DIR).env.local.example))
SHELL := /bin/bash
# Stop when the output is empty or does not start with OK (checks omitted here).
env_local_pairs := $(wordlist 2,$(words $(ENV_LOCAL_OUT)),$(ENV_LOCAL_OUT))
env_local_names := $(foreach p,$(env_local_pairs),$(firstword $(subst =, ,$(p))))
# Stop unless every name is letters, digits and _, and none is a name make reserves.
env_local_value = $(subst %25,%,$(subst %20, ,$(patsubst $1=%,%,$(filter $1=%,$(env_local_pairs)))))
$(foreach n,$(env_local_names),$(eval $(n) := $$(call env_local_value,$(n))))
export $(env_local_names)
endif
```

The text that `$(eval ...)` parses is `NAME := $(call env_local_value,NAME)`, which holds a name and never a value. Before the `$(eval ...)`, the block stops when a name holds a character other than letters, digits and `_`, or is a name make reserves (`SHELL`, `MAKE*`, `MFLAGS`, `GNUMAKEFLAGS`, `VPATH`, `CURDIR`, `SUFFIXES`), so a broken script cannot define a rule or change how make runs. The loader refuses those names already; this check in `Makefile` covers a broken or edited script, as the copy-path checks do today.

## Decisions

### 1. Make-Level Uses

**Recommendation: make keeps holding every setting as a make variable, filled from the loader's output as sketched above.** Every make-level use keeps working unchanged: `EXTERNAL_DATA_ROOT ?= $(PROJECT_EXTERNAL_DATA_ROOT)`, `ifeq` tests on a setting, a path built at make level from a data root and used as a target or prerequisite, and a command-line value that names a setting, such as `IMAGES='$(PROJECT_EXTERNAL_DATA_ROOT)/screenshots/before.png'` in "Images in Issues and Pull Requests" in `docs/issue-comments.md`. A project with a dozen such lines needs no change to them.

This brings back a little decoding in make, and no parser. make splits the output into words, matches a word by its name, and undoes the two encodings with `$(subst ...)`. It never interprets the characters of a value. `$(value ...)` and `$$` escaping are not needed, because the value never passes through make's parser.

Alternatives considered:

- **Move the make-level uses into scripts.** Each `X ?= $(NAME)` would become a shell default such as `"$${X:-$$NAME}"` in a recipe. It was rejected because make needs some values while it reads the makefile, before any recipe runs: a target or prerequisite built from a data root, an `ifeq` on a setting, and `$(NAME)` in a command-line value. Downstream projects would also have to rewrite every make-level use, which the comments on #43 name as the main cost.
- **Generate make assignments and include or `$(eval ...)` them**, with `$` written `$$`, `#` written `\#`, and tricks for a leading blank or a trailing backslash. It was rejected because the values become make code again. Safety would rest on escaping every make metacharacter correctly, and including a generated file would bring back a temporary file and the checks on its path.
- **One `$(shell ...)` per name**, as in `NAME := $(shell <loader> --get NAME)`. It is the simplest make code, but it starts the loader once per name on every make run, including each recursive `$(MAKE)`. One run of the check takes about 13 ms here, so a file with 15 names would add about 0.2 s per make run. It also cannot tell an empty value from a name that `.env.local` does not set without another call.
- **`$(file <.env.local)`.** GNU Make added reading with `$(file <...)` in 4.2, and macOS ships 3.81. make would also have to parse the text itself.
- **Pass the values to make through its environment**, for example by running make again under a wrapper. make imports each environment variable as a recursively expanded variable, so a `$(...)` in a value would run when make expands it (checked on 3.81).

### 2. How Recipes Get the Values

**Recommendation: neither a wrapper nor `SHELL`. make exports exactly the names the loader set, with `export $(env_local_names)`.** Because make already holds the values (question 1), recipes get them the way they always have, from make's environment. Recipes stay as they are, `make -n` prints them as today, and no recipe line changes. The GNU make manual recommends this form: instead of the bare `export`, "explicitly export the relevant variables by name" ("Communicating Variables to a Sub-make").

Only names that `.env.local` sets are exported. An `export` of a name make has not defined puts it in the environment as an empty string (checked on 3.81), which would hide an unset name from a script that tells unset from empty. Names set on the command line or in the environment reach recipes anyway, because make exports those by default.

The loader's own `$(shell ...)` runs under `SHELL := /bin/sh`, with `env -u BASH_ENV -u SHELLOPTS -u BASHOPTS` in front of the inner bash. A non-interactive `sh` reads no startup file, and `env -u` removes `BASH_ENV` before bash starts, so no `BASH_ENV` file runs before the loader and its output cannot become part of the verdict. `SHELL` goes back to `/bin/bash` for recipes on the next line. Recipes keep today's exposure: bash runs the `BASH_ENV` file before each recipe line it runs, as it does now. Whoever sets `BASH_ENV` can already run code, so the point is only that it can no longer decide what make loads.

Alternatives considered:

- **A wrapper in every recipe**, such as `scripts/env_run.sh bash scripts/run_pytest.sh`. `make -n` would print the wrapper and hide the values, and every recipe line that needs a setting would change, in the template and downstream. The recipe's own bash runs the `BASH_ENV` file before the wrapper starts. To avoid that, the wrapper must be started by a parent that is not bash, such as a recipe under `SHELL := /bin/sh`, which breaks the bash-only recipes, such as `$${!var}` in `setup-related-repos`. Dropping `BASH_ENV` inside the wrapper is too late, because the file has already run. The wrapper would also need make's `$(origin ...)` for each name to let the command line beat `.env.local`, since both arrive in its environment. Make-level uses would still need question 1's answer, so the same values would reach recipes by two routes that can disagree.
- **`SHELL` set to a wrapper.** `make -n` would print recipes that do not show the wrapper, and a printed line pasted into a terminal would run without the settings. Every recipe line would start the wrapper and read `.env.local` again, including recipes that need no setting. `$(shell ...)` calls also run through `SHELL`, so the wrapper would wrap the loader's own call unless `SHELL` is switched around it. A bash wrapper started by make runs the `BASH_ENV` file first, because bash reads it before the wrapper's code; the wrapper would have to be a POSIX `sh` script that starts bash with `env -u BASH_ENV`.

### 3. Precedence

**Recommendation: keep today's order, for `.env.local` names and derived names alike.** The design gets it from make's own rules with no extra code.

| Source | `.env.local` names, such as `PROJECT_PYTHON` | Derived names, such as `EXTERNAL_DATA_ROOT` or a project's `PYTHON ?= $(PREFIX_PYTHON)` |
| --- | --- | --- |
| `make NAME=value` on the command line | wins | wins |
| `.env.local` | next | does not set them |
| the environment, as in `NAME=value make` | used when `.env.local` does not set the name | beats the Makefile default |
| the Makefile default (`?=`) | last | last |

- The loader's assignments are ordinary makefile assignments (`:=` without `override`), so a command-line value wins over them, and they win over the environment. With `make -e`, the environment wins over `.env.local`, as today.
- A derived name is assigned with `?=`, so `make PYTHON=...` and `PYTHON=... make` both replace the default, as today. Error messages that tell people to run `make NAME=value` stay correct.
- Command-line values still reach sub-makes through `MAKEFLAGS`, where they count as command-line values again (checked on 3.81).
- Derived names are no longer exported. A recursive `$(MAKE)` computes its own `?=` defaults, which removes the leak described above (reproduced on 3.81 with a bare `export` and gone without it). A project whose recipes or scripts read a derived name from the environment exports it by name (question 4).
- The sentence in "Agent memory" in `docs/agent-instructions.md`, that only a command-line value overrides `SSOT_MEMORY_DIR` from `.env.local`, stays true.

Alternative considered: **the environment wins over `.env.local`**, as most dotenv loaders do. It was rejected because it changes documented behavior, and because a variable left exported in a person's shell would silently replace the value in `.env.local`.

### 4. The Migration Note

**Recommendation: the pull request that switches `Makefile` adds a subsection under "Catching Up With Upstream" in `docs/template-adoption.md`, with one path for projects that adopted the guard and one for projects that never did.** The note is written when the change takes effect, so it describes the real code. It covers:

- **Both paths.** Copy `scripts/check_env_local.sh` and the `Makefile` loader block in the same change, because the output format ties them together. Make-level uses, `make NAME=value` overrides and the order in question 3 keep working unchanged. Remove the bare `export` (or `.EXPORT_ALL_VARIABLES`), then look for recipes and scripts that read from the environment a name that `.env.local.example` does not list, such as a derived `PYTHON`, and add `export NAME` for each. `unexport` lines that only kept names out of the bare `export` can go.
- **From the guard.** Replace the guard block with the loader block. `.env.local` and `.env.local.example` need no change, and the `# path` and `selftest=` markers stay. A path line the guard refused for blanks before a comment now loads with the blanks removed.
- **Without the guard.** Replace `include .env.local` or `-include .env.local` with the loader block directly; there is no need to adopt the guard first. Before switching, run `bash scripts/check_env_local.sh .env.local .env.local.example`, which prints the lines the loader would refuse and the names it would leave out. List every name in `.env.local.example`, mark each path variable `# path`, and move any make syntax in `.env.local`, such as `:=` or `$(...)`, into `Makefile` as a derived name. A file that already holds only plain `NAME=value` lines with listed names, as in the project described on #43, needs no change.

No file is renamed or removed, so "Renamed and Removed Files" gets no entry.

### 5. The Guard During the Migration

**Recommendation: the template drops the include in the same change that adds the loader, with no fallback to it, and keeps the script's `--copy` mode for one transition period.** The guard's rules do not go away: they become the loader's rules, in the same script, with the same self-test cases. A fallback that includes `.env.local` when the loader fails would bring back every problem above, and running both paths would double the make checks. A project that never adopted the guard skips it and moves straight to the loader (question 4).

`scripts/check_env_local.sh` is copied byte for byte into adopting projects ("Shared Scripts and Local Configuration" in `docs/template-adoption.md`). A project that copies the new script before it changes its `Makefile` still calls `--copy`, so the switch keeps `--copy` working as it does today, and a later pull request removes it and its checks. Removing it at once would make the guard stop every target in such a project, which is loud but avoidable.

## What It Fixes and What It Costs

It fixes:

- **#42's cause.** The loader decides how blanks are read and removes them at the end of every value, so `PYTEST_WORKERS=4   # c` gives `4`. The refusal from #44 is no longer needed in loader mode.
- **The bare-`export` leak.** Only the names `.env.local` sets are exported. Values make derives stay inside make.
- **The `BASH_ENV` verdict problem.** The loader runs under `/bin/sh` with `BASH_ENV` removed, so a `BASH_ENV` file can neither add to the verdict nor replace it.
- **The include and its safeguards.** make no longer parses `.env.local`, so the filtered copy, its path checks and the delete step go away once `--copy` is removed. The verdict and the values come from the same read of the file, which closes the check-then-include gap noted in the review of #36.

It costs:

- About twenty lines of make plumbing, including one `$(eval ...)` and a name check. The `$(eval ...)` text holds only names the block has checked.
- The value rules stay as they are. Recipes still put values into shell commands, and the character rules and `shq` are what keep that safe, so the guard shrinks less than #43 hoped: it loses the copy and keeps its parser and rules.
- The output format ties the script to the `Makefile` block, so adopting projects update both together.
- A project whose recipes relied on the bare `export` for a derived name must export that name itself.
- One `$(shell ...)` still runs on every make run, including `make -n` and each recursive `$(MAKE)`, as the guard's does today.
- `SHELL` is switched around one call. A `SHELL` given on the command line overrides both assignments, as it overrides any `SHELL` assignment today.

## Make Behavior the Design Relies On

Each point was checked in the GNU make manual or by a small experiment with GNU Make 3.81, the version macOS ships. No 4.x binary was available for the experiments, so 4.x behavior rests on the manual.

- A simply expanded variable (`:=`) is expanded once when assigned, and "the stored value is used verbatim" after that ("Simply Expanded Variable Assignment"). On 3.81, a decoded value holding `$(shell touch ...)`, a backtick, `#` and a trailing backslash reached make-level uses, a recipe and the recipe's environment unchanged, and created no file.
- `$(eval ...)` expands its argument and then parses the result as makefile syntax ("The eval Function"). It exists since 3.80, and `$(file <...)` since 4.2 (GNU make NEWS).
- `$(shell ...)` turns each newline of the output into a space and drops a trailing newline ("The shell Function"). On 3.81 it used the value `SHELL` had when the call was expanded: the same command ran under `/bin/sh` after `SHELL := /bin/sh` and under `/bin/bash` after `SHELL := /bin/bash`. make does not take `SHELL` from the environment ("Choosing the Shell"; NEWS for 3.63), which was also confirmed on 3.81.
- Since 4.4, variables marked for export are also exported to `$(shell ...)` commands (NEWS for 4.4). The loader's call runs before the `export` line, so this does not affect it.
- An assignment in the makefile overrides the environment unless `-e` is given ("Variables from the Environment"). A command-line assignment overrides ordinary makefile assignments ("The override Directive"). Both confirmed on 3.81, with `-e`.
- By default make exports only variables from its environment or its command line, and it passes command-line values to sub-makes in `MAKEFLAGS` ("Communicating Variables to a Sub-make"). Confirmed on 3.81, where the sub-make reported the origin `command line`.
- An environment variable becomes a recursively expanded make variable: on 3.81, `X='$(shell touch f)' make` with `Y := $(X)` in the makefile created `f`.
- `include` keeps blanks before an inline comment and at the end of a line (3.81: `V=/a/b    # c` gave `/a/b` and four spaces), and reads `\#` as `#` and `\\#` as `\` followed by a comment.
- `BASH_ENV` and `$(shell ...)`, on 3.81 with a `BASH_ENV` file that prints `NOISE`: a `$(shell ...)` command that needs a shell returned `NOISE` in its output under `SHELL := /bin/bash` and returned clean output under `SHELL := /bin/sh`, and an inner bash behind `env -u BASH_ENV` printed nothing extra. With the guard's own command, which has no shell syntax, the verdict stayed `OK`, which suggests that 3.81 ran it without a shell; the failure of the verdict is as reported on #43 and was not reproduced with the guard here. A non-interactive `/bin/sh -c` read neither `BASH_ENV` nor `ENV`.

## Implementation Plan

Each step is one pull request. Tests come first and fail before the change, following `docs/testing-guide.md`. Run `make check-env-local` on 3.81 and on a 4.x make, and `make test SSOT_MEMORY_DIR=`.

1. **Loader mode in the script.** Add `--make` to `scripts/check_env_local.sh`. `Makefile` does not change.
   - Positive controls: plain values; path values with spaces, quotes, parentheses, `&`, `;` and non-ASCII characters; `%`, a literal `%20` and `%25`; an empty value; a value holding `=`; blanks after `=`; blanks before an inline comment and at the end of a line removed, for path and plain values (the #42 lines `PYTEST_WORKERS=4   # c` and `GIT_CLEANUP_BASE=upstream/trunk   # c`); `\#` and `\\#`; a name set twice, where the last wins and one word is printed; a listed name that `.env.local` does not set, which prints no word.
   - Negative controls: every form the check refuses today gives the same refusal line, no `OK` and no values, with exit status 1; an unlisted name is left out of stdout and named with its line on stderr, without its value.
   - Round trip: for each positive case, a throwaway makefile with the decoding lines prints `$(NAME)` and `$$NAME`, and both match the expected bytes.
   - Regression: the existing `--copy` cases pass unchanged.
2. **Switch `Makefile` to the loader.** Replace the include, the copy handling and the bare `export` with the loader block and the named `export`; keep `--copy` in the script. Rewrite "The .env.local Format" in `docs/local-development.md` to describe the loader, and update the `.env.local.example` header, the sentence in "Environment Files" that says `Makefile` includes the file, the `.env.local` sentence in `README.md`, and the `make check-env-local` row. Add the migration note (question 4), and reduce this document to the design rationale and the alternatives.
   - Positive controls, in the self-test's throwaway copy of `Makefile`: a setting reaches make-level uses (`setup-data` through `EXTERNAL_DATA_ROOT`) and the recipe environment (`${!var}` in `setup-related-repos`); `PYTEST_WORKERS=4   # c` reaches `scripts/run_pytest.sh` as `4`; `IMAGES='$(PROJECT_EXTERNAL_DATA_ROOT)/...'` on the command line still expands; hostile path values still reach `setup-data`, `setup-related-repos` and `lint` without running code; `make -f` from another directory still works.
   - Precedence: each row of the table in question 3, including `make -e`, and a derived name on the command line.
   - Negative controls: hostile lines still stop `make help` and `make -n`; a derived name is missing from a recursive `$(MAKE)`'s environment, and the child computes its own `?=` value; a listed name that `.env.local` does not set is unset in a recipe, not empty; the block's internal names are not in a recipe's environment; a `BASH_ENV` file that prints changes neither the values nor the verdict, and one that prints `OK` and hides the rest cannot load a refused file; a stub loader that prints nothing, a refusal, a rule-like name, or `SHELL` or `MAKEFLAGS` stops make before any assignment; no temporary file is written.
   - Regression: `GIT_CLEANUP_ARGS=--execute` in `.env.local` stays out of `make -n git-cleanup`.
3. **Remove `--copy`.** After the transition period, remove `--copy`, its copy checks and the #44 refusal that only `--copy` uses, with their tests. Test that `--copy` now gives a usage error (exit status 2), and that the rest of the self-test passes. Add a line to the migration note.

An optional step 0 could run the current guard's `$(shell ...)` under `/bin/sh` now, if step 2 is far off, so a `BASH_ENV` file that prints stops breaking `make` in the meantime.

## Open Questions

1. **Question 2 departs from the proposal in #43**, which had the loader pass values to each recipe. This design has make export them instead, because make must hold them anyway for question 1. Is that acceptable?
2. **How long does `--copy` stay** after step 2: a fixed period, or until the maintainer decides? Or should step 2 remove it at once?
3. **Step 0:** is the interim `BASH_ENV` fix to the current guard worth a pull request?
4. **The script's name.** The recommendation keeps `scripts/check_env_local.sh`, which avoids a rename entry and a change in every adopting project, although the script now also loads. Is a rename wanted?
5. **Quotes.** The loader keeps quotes as part of a value, as make does today. Many dotenv loaders strip one pair of surrounding quotes. Keeping them avoids changing the meaning of existing files; should the loader strip them instead?

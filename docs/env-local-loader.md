# .env.local Loader

**Status: in effect** (#66). This document records why `Makefile` reads `.env.local` through a loader instead of `include`, and the alternatives considered. How the file is read, its format and its precedence are described in "The .env.local Format" in `docs/local-development.md`; the loader block itself is in `Makefile`, and the loader mode in `scripts/env_local.sh`. How an adopting project switches is in "Switching From include .env.local to the Loader" in `docs/template-adoption.md`. The maintainer's decisions on the five design questions of #43 are recorded in a comment on #43, dated 2027-01-01.

## Problem

`Makefile` used to read `.env.local` with `include`, so make parsed a file that git ignores and nobody reviews as make code. Most of the `.env.local` work before the switch followed from that choice:

- #28 added the guard, `scripts/env_local.sh`, which checked the file before make included it.
- #33 and #36 added the filtered copy for names that `.env.local.example` does not list, and the checks on the copy's path before make included and deleted it.
- #32 and #37 added the `selftest=` role markers.
- #42: make keeps the blanks before an inline `#` comment, and at the end of a line, as part of a value. #44 refused such path values, which caught the mistake without removing its cause. Plain values still kept the blanks, so `PYTEST_WORKERS=4   # c` gave make `4` followed by three spaces.

The comments on #43 added two more problems:

- **The bare `export` leaked.** After the include, `Makefile` ran `export` with no arguments, which exports every make variable, including values make derived for one run. In a project that runs a recursive `$(MAKE)`, the child saw those values in its environment, its `?=` assignments were skipped, and it built the wrong output.
- **`BASH_ENV` reached the guard's verdict.** In the reproduction on #43, make ran the guard's `$(shell ...)` through `SHELL`, which is `/bin/bash`. A non-interactive bash first runs the file `BASH_ENV` names, so that file's output became part of the verdict, and a `BASH_ENV` file that prints anything stopped every target.

## The Design in Brief

`scripts/env_local.sh --make <file> <example>` reads `.env.local` once, keeps the names `.env.local.example` lists, and prints `OK` followed by one `NAME=value` word per setting, with `%` written `%25` and a space `%20`, or the refused lines. `Makefile` reads that output with one `$(shell ...)` call, decodes it with make functions, assigns each value to its name, and exports exactly those names. No text from `.env.local` is ever parsed as make code: the values arrive in make as function results, and make uses a function result as text without expanding it again. Values never hold a tab, a newline or another control character, because the check refuses them, so no other character needs encoding.

The loader gives each setting the value make's `include` gave it, with one change: blanks at the end of a value are removed, before an inline comment or at the end of the line, which is the fix for #42. Backslashes before a `#` follow make's rule, so a value means what it meant under `include`. Quotes stay part of the value, as they did.

The text that `$(eval ...)` parses holds a name and never a value: first `env_local.v.NAME := $(call env_local.value,NAME)`, then `NAME := $(env_local.v.NAME)`. Before any `$(eval ...)`, the block refuses a word that is not `NAME=value` and four kinds of name, so a broken or edited script cannot define a rule, include a file, change how make runs, or replace a variable the Makefile itself uses. The loader refuses the first three kinds already; the check in `Makefile` covers a broken or edited script.

- A name with a character other than letters, digits and `_`.
- A directive word: `include`, `sinclude`, `override`, `export`, `unexport`, `define`, `endef`, `undefine`, `ifdef`, `ifndef`, `ifeq`, `ifneq`, `else`, `endif`, `vpath`, `private` or `load`. On 3.81 a first prototype without this rule, given `include=evil.mk`, included `evil.mk`.
- A name make reserves: `SHELL`, `MAKE*`, `MFLAGS`, `GNUMAKEFLAGS`, `VPATH`, `GPATH`, `CURDIR` or `SUFFIXES`. Some of these come from the environment in a sub-make, and `GPATH` is undefined until set, so the origin rule below does not catch them all.
- A name that is already defined when the block runs, with any origin other than `undefined`, `environment` or `command line`. This covers the Makefile's own variables, such as `shq`, and make's defaults, such as `CC`. On 3.81 the first prototype, whose internal variables had plain names, let a setting named `env_local_pairs` replace the pair list in the middle of the assignment loop. Internal names now hold a dot, which no setting name can hold.

The block also stops when a name appears twice, which the loader never prints, because `$(filter ...)` would return both words and join their values (`A=1` and `A=2` gave `1 2` in the first prototype). Every value is decoded before any name is assigned.

The block must sit in `Makefile` before any `include`, because it finds its own directory from the last word of `MAKEFILE_LIST`. When that list has several words (a path with a space, a makefile in `MAKEFILES`, a wrapper makefile), it takes the longest tail that names a file, with a POSIX `sh` lookup that reads `${f#* }` through a variable holding `#`, because 3.81 reads a literal `#` in that line as the start of a comment. The old guard's lookup hit `unterminated call to function 'or'` on 3.81 for that reason. The block stops when `MAKEFILE_LIST` holds a newline, which 3.81 dropped from a `$(shell ...)` command in a test.

## Decisions and Alternatives

### 1. Make-Level Uses

**Decision: make keeps holding every setting as a make variable, filled from the loader's output.** Every make-level use keeps working unchanged: `EXTERNAL_DATA_ROOT ?= $(PROJECT_EXTERNAL_DATA_ROOT)`, `ifeq` tests on a setting, a path built at make level from a data root and used as a target or prerequisite, and a command-line value that names a setting, such as `IMAGES='$(PROJECT_EXTERNAL_DATA_ROOT)/screenshots/before.png'` in "Images in Issues and Pull Requests" in `docs/issue-comments.md`. A project with a dozen such lines needs no change to them.

This brings back a little decoding in make, and no parser. make splits the output into words, matches a word by its name, and undoes the two encodings with `$(subst ...)`. It never interprets the characters of a value. `$(value ...)` and `$$` escaping are not needed, because the value never passes through make's parser.

Alternatives considered:

- **Move the make-level uses into scripts.** Each `X ?= $(NAME)` would become a shell default such as `"$${X:-$$NAME}"` in a recipe. It was rejected because make needs some values while it reads the makefile, before any recipe runs: a target or prerequisite built from a data root, an `ifeq` on a setting, and `$(NAME)` in a command-line value. Downstream projects would also have to rewrite every make-level use, which the comments on #43 name as the main cost.
- **Generate make assignments and include or `$(eval ...)` them**, with `$` written `$$`, `#` written `\#`, and tricks for a leading blank or a trailing backslash. It was rejected because the values become make code again. Safety would rest on escaping every make metacharacter correctly, and including a generated file would bring back a temporary file and the checks on its path.
- **One `$(shell ...)` per name**, as in `NAME := $(shell <loader> --get NAME)`. It is the simplest make code, but it starts the loader once per name on every make run, including each recursive `$(MAKE)`. One run of the check took about 13 ms when this was measured, so a file with 15 names would add about 0.2 s per make run. It also cannot tell an empty value from a name that `.env.local` does not set without another call.
- **`$(file <.env.local)`.** GNU Make added reading with `$(file <...)` in 4.2, and macOS ships 3.81. make would also have to parse the text itself.
- **Pass the values to make through its environment**, by running make again under a wrapper that sets them. A plain `make` would no longer read `.env.local` unless the makefile starts that second run itself, which runs every invocation twice and has to carry goals, `-n`, `-j` and the exit status across. Values from the environment lose to makefile assignments, so a project's plain `NAME = default` would silently beat `.env.local`. The wrapper also could not tell a value from `.env.local` apart from one the person exported, so it would need extra plumbing to keep the order in question 3. Finally, make imports environment values as recursively expanded variables (checked on 3.81), so the check's refusal of `$` in values would become the only thing that stops code at make level. In the chosen design make never expands a value, and that refusal only protects recipes and sub-makes.

### 2. How Recipes Get the Values

**Decision: neither a wrapper nor `SHELL`. make exports exactly the names the loader set, with `export $(env_local.names)`.** Because make already holds the values (question 1), recipes get them the way they always have, from make's environment. Recipes stay as they are, `make -n` prints them as before, and no recipe line changes. The GNU make manual recommends this form over the export-by-default facility: "explicitly export the relevant variables by name" (node `Variables/Recursion`). This departs from the proposal in #43, in which the loader passed the values to each recipe; the departure was accepted.

Only names that `.env.local` sets are exported. An `export` of a name make has not defined puts it in the environment as an empty string (checked on 3.81), which would hide an unset name from a script that tells unset from empty. Names set on the command line or in the environment reach recipes anyway, because make exports those by default. The `export` line is skipped when no name is set, so that it can never become a bare `export`.

Both of the block's `$(shell ...)` calls, the lookup of the Makefile's directory and the loader call, run under `SHELL := /bin/sh` and `.SHELLFLAGS := -c`, and the loader call has `env -u BASH_ENV -u SHELLOPTS -u BASHOPTS` in front of the inner bash. A non-interactive `sh` reads no startup file, and `env -u` removes `BASH_ENV` before bash starts, so no `BASH_ENV` file runs before either call. Its output can become part of neither the directory that names the loader script nor the verdict. The block saves `SHELL` and `.SHELLFLAGS` first and restores them after the call, so recipes run under whatever the Makefile set, `/bin/bash` in the template. (`.SHELLFLAGS` exists in GNU Make 3.82 and later; 3.81 ignores it.)

- **`make SHELL=...` on the command line, or `override SHELL` in the Makefile.** make ignores a plain makefile assignment to a variable given on the command line or set by an `override` directive, so a plain `SHELL := /bin/sh` would not take effect, and on 3.81 `make SHELL=/bin/bash` put a `BASH_ENV` file's output back into the loader's output. When the origin of `SHELL` or `.SHELLFLAGS` is `command line` or `override`, the block therefore switches and restores both with `override`, so the protection holds whatever `SHELL` is given. The cost is that both then count as `override` variables, so a later plain assignment to either in the Makefile is ignored, as it already is for a command-line value. Using `override` always would ignore a project's later plain `SHELL` assignment even without a command-line value, so the block uses it only when needed. A conditional prefix such as `$(if ...,override) SHELL := /bin/sh` does not work: on 3.81, a line that starts with a reference expanding to nothing did not assign `SHELL`.
- **Quoting.** `shq` quotes for bash: it writes a newline as `$'\n'`, which bash reads and `dash`, the `/bin/sh` of Debian and Ubuntu, does not: `printf '[%s]' 'a'$'\n''b'`, in the form `shq` writes, printed `[a$\nb]` under `/bin/dash` and `a`, a newline and `b` under bash. Recipes still run under the Makefile's `SHELL`, `/bin/bash`, so `shq` stays as it is for them, and its comment says that it assumes bash. The loader call runs under `/bin/sh`, so it quotes its two paths with a POSIX form, `env_local.q`, which only writes each `'` as `'\''`.

Recipes keep their exposure: bash runs the `BASH_ENV` file before each recipe line it runs. Whoever sets `BASH_ENV` can already run code, and so can whoever exports a bash function (`BASH_FUNC_<name>%%` in the environment): `env -u` does not remove such functions, and because `/bin/sh` is bash on macOS, an exported function named `printf` or `dirname` can still change what the directory lookup prints. Neither gives more power than the person already has over their own shell, so the point is only that `BASH_ENV` can no longer decide which loader runs or what make loads by accident, such as through a shell setup that prints. On 3.81 in review, the guard's directory lookup, kept as a bash `$(shell ...)` outside the switch, let a `BASH_ENV` file that prints `evil` move the directory to `evil<dir>/`, where another script supplied the values, when `MAKEFILE_LIST` had several words. With the lookup inside the switch, the same file left the directory and the values unchanged. The self-test checks both, under 3.81 and 4.x.

Alternatives considered:

- **A wrapper in every recipe**, such as `scripts/env_run.sh bash scripts/run_pytest.sh`. `make -n` would print the wrapper and hide the values, and every recipe line that needs a setting would change, in the template and downstream. The recipe's own bash runs the `BASH_ENV` file before the wrapper starts. To avoid that, the wrapper must be started by a parent that is not bash, such as a recipe under `SHELL := /bin/sh`, which breaks the bash-only recipes, such as `$${!var}` in `setup-related-repos`. Dropping `BASH_ENV` inside the wrapper is too late, because the file has already run. The wrapper would also need make's `$(origin ...)` for each name to let the command line beat `.env.local`, since both arrive in its environment. Make-level uses would still need question 1's answer, so the same values would reach recipes by two routes that can disagree.
- **`SHELL` set to a wrapper.** `make -n` would print recipes that do not show the wrapper, and a printed line pasted into a terminal would run without the settings. Every recipe line would start the wrapper and read `.env.local` again, including recipes that need no setting. `$(shell ...)` calls also run through `SHELL`, so the wrapper would wrap the loader's own call unless `SHELL` is switched around it. A bash wrapper started by make runs the `BASH_ENV` file first, because bash reads it before the wrapper's code; the wrapper would have to be a POSIX `sh` script that starts bash with `env -u BASH_ENV`.

### 3. Precedence

**Decision: keep the order `include` gave, for `.env.local` names and derived names alike.** The design gets it from make's own rules with no extra code.

| Source | `.env.local` names, such as `PROJECT_PYTHON` | Derived names, such as `EXTERNAL_DATA_ROOT` or a project's `PYTHON ?= $(PREFIX_PYTHON)` |
| --- | --- | --- |
| `make NAME=value` on the command line | wins | wins |
| `.env.local` | next | does not set them |
| the environment, as in `NAME=value make` | used when `.env.local` does not set the name | beats the Makefile default |
| the Makefile default (`?=`) | last | last |

- The loader's assignments are ordinary makefile assignments (`:=` without `override`), so a command-line value wins over them, and they win over the environment. With `make -e`, the environment wins over `.env.local`, as before.
- A derived name is assigned with `?=`, so `make PYTHON=...` and `PYTHON=... make` both replace the default. Error messages that tell people to run `make NAME=value` stay correct.
- Command-line values still reach sub-makes through `MAKEFLAGS`, where they count as command-line values again (checked on 3.81).
- Derived names are no longer exported. A recursive `$(MAKE)` computes its own `?=` defaults, which removes the leak described above (reproduced on 3.81 with a bare `export` and gone without it). A project whose recipes or scripts read a derived name from the environment exports it by name.

Alternative considered: **the environment wins over `.env.local`**, as most dotenv loaders do. It was rejected because it changes documented behavior, and because a variable left exported in a person's shell would silently replace the value in `.env.local`.

### 4. The Migration Note

**Decision:** the note is in "Switching From include .env.local to the Loader" in `docs/template-adoption.md`, written when the switch took effect so that it describes the real code. The path for a project that never adopted the guard, one that uses `include .env.local` with a bare `export`, comes first, because that is where the known adopters are. It gives a way to find the derived names that recipes and sub-makes read from the environment, by comparing `env | sort` in a recipe and in a recursive `$(MAKE)` before and after the switch, then exporting by name each one that is needed, such as a value passed to per-directory makefiles or one exported so that sub-makes skip work, and removing the `unexport` lines that only kept names out of the bare `export`. The note places the block before any `include`, in the top `Makefile` of a project whose `Makefile` is split into included files. Before the switch merged, the block was tried in an adopting project that runs recursive makes and splits its `Makefile` into included files, following the note's path for a project without the guard; the time the block adds is under "What It Fixes and What It Costs".

### 5. The Guard During the Migration

**Decision: the template dropped the include in the same change that added the loader block, with no fallback to it, and removed the script's `--copy` mode in that change too, with no transition period, because no known adopter used the guard.** The guard's rules did not go away: they became the loader's rules, in the same script, with the same self-test cases. A fallback that includes `.env.local` when the loader fails would bring back every problem above, and running both paths would double the make checks. The script was renamed from `scripts/check_env_local.sh` to `scripts/env_local.sh` before the switch ("Renamed and Removed Files" in `docs/template-adoption.md`), because it now loads `.env.local` as well as checking it.

### Other Decisions

The decision comment on #43 also settled the open questions of the proposal: the departure from #43's proposal in question 2 is accepted; `--copy` goes in the switch, so the plan's separate step for removing it was dropped; the interim step that would have run the guard's `$(shell ...)` under `/bin/sh` was not done; the script was renamed to `scripts/env_local.sh` in its own pull request before the loader work, and the self-test target stays `make check-env-local`; and quotes stay part of the value.

## What It Fixes and What It Costs

It fixes:

- **#42's cause.** The loader decides how blanks are read and removes them at the end of every value, so `PYTEST_WORKERS=4   # c` gives `4`. The refusal from #44, and the warning about such values from #54, are gone.
- **The bare-`export` leak.** Only the names `.env.local` sets are exported. Values make derives stay inside make.
- **The `BASH_ENV` verdict problem.** The lookup of the Makefile's directory and the loader both run under `/bin/sh`, the loader's bash with `BASH_ENV` removed, also when `SHELL` is given on the command line or set with `override`. So a `BASH_ENV` file can neither choose the loader script nor add to or replace the verdict, whether `MAKEFILE_LIST` has one word or several.
- **The include and its safeguards.** make no longer parses `.env.local`, so the filtered copy, its path checks and the delete step went away with `--copy`. The verdict and the values come from the same read of the file, which closes the check-then-include gap noted in the review of #36.

It costs:

- About a hundred lines of make, comments included: the directory lookup, the switch of `SHELL`, written twice for the `override` case, two `$(eval ...)` loops, and the name checks. The block must sit in `Makefile` before any `include`.
- A setting cannot use a name make defines by default, such as `CC`; a project lists a name of its own, such as `PROJECT_CC`, and sets `CC := $(PROJECT_CC)` after the block.
- The value rules stay as they were. Recipes still put values into shell commands, and the character rules and `shq` are what keep that safe, so the guard shrank less than #43 hoped: it lost the copy and kept its parser and rules.
- The output format ties the script to the `Makefile` block, so adopting projects update both together.
- A project whose recipes relied on the bare `export` for a derived name must export that name itself.
- One `$(shell ...)` still runs on every make run, including `make -n` and each recursive `$(MAKE)`, as the guard's did. In a trial in an adopting project with 20 settings, a makefile holding only the block took about 16 ms longer per run than an empty one, under GNU Make 3.81 and 4.4.1 alike (12 ms of it the script itself), and about 33 ms longer for a run that starts one recursive `$(MAKE)`. For that project's own `Makefile`, the median time of a trivial target went from about 53 ms to about 66 ms under 4.4.1 after the switch, and from about 190 ms to about 76 ms under 3.81, where removing the bare `export` saved more than the block added.
- `SHELL` and `.SHELLFLAGS` are switched around one call. When either is given on the command line, both become `override` variables, so a later plain assignment to either in the Makefile is ignored.

## Make Behavior the Design Relies On

Each point was checked in the GNU make manual or by a small experiment with GNU Make 3.81, the version macOS ships, while the design was written. The manual was read in its Texinfo source, `doc/make.texi`, and the nodes are named below; quoted words are verbatim from it. No 4.x binary was available for those experiments; since the switch, `make check-env-local` and `gmake check-env-local` run the self-test's make checks under both 3.81 and 4.4.1.

- The value of a simply expanded variable (`:=`) is expanded once when it is assigned, and after that "the stored value is used verbatim" (node `Simple Variables`). On 3.81, a decoded value holding `$(shell touch ...)`, a backtick, `#` and a trailing backslash reached make-level uses, a recipe and the recipe's environment unchanged, and created no file.
- `$(eval ...)` expands its argument, then parses the result as makefile syntax (node `Eval Function`). It exists since 3.80, `.SHELLFLAGS` since 3.82, and `$(file <...)` since 4.2 (NEWS).
- `$(shell ...)` turns each newline of the output into a space and drops a trailing newline (node `Shell Function`). On 3.81 it used the value `SHELL` had when the call was expanded: the same command ran under `/bin/sh` after `SHELL := /bin/sh` and under `/bin/bash` after `SHELL := /bin/bash`. On 3.81, a newline inside a `$(shell ...)` command was dropped. make does not take `SHELL` from the environment (node `Choosing the Shell`; NEWS for 3.63), which was also confirmed on 3.81.
- On 3.81, a line such as `$(h) SHELL := /bin/sh`, with `h` empty, did not assign `SHELL`, so the block uses `ifneq` to choose between the plain and the `override` form.
- Since 4.4, variables marked for export are also exported to `$(shell ...)` commands (NEWS for 4.4). The loader's call runs before the `export` line, so this does not affect it.
- An assignment in the makefile overrides the environment unless `-e` is given (node `Environment`). If a variable was set on the command line, ordinary assignments to it in the makefile are ignored unless they use `override` (node `Override Directive`). Both confirmed on 3.81, and with `-e`. On 3.81, `make SHELL=/bin/bash` kept a plain `SHELL := /bin/sh` from taking effect, and the `override` form took effect.
- By default make exports only variables from its environment or its command line, and it passes command-line values to sub-makes in `MAKEFLAGS` (node `Variables/Recursion`). Confirmed on 3.81, where the sub-make reported the origin `command line`.
- An environment variable becomes a recursively expanded make variable: on 3.81, `X='$(shell touch f)' make` with `Y := $(X)` in the makefile created `f`.
- `include` keeps blanks before an inline comment and at the end of a line (3.81: `V=/a/b    # c` gave `/a/b` and four spaces). Before a `#`, a run of backslashes is halved and an odd run makes the `#` literal; other backslashes stay. On 3.81, `a\#b` gave `a#b`, `a\\#b` gave `a\`, `a\\\#b` gave `a\#b`, `a\\\\#b` gave `a\\`, `a\\\\\#b` gave `a\\#b`, and `a\\b` gave `a\\b`; 4.4.1 gave the same in the self-test.
- Names: on 3.81, the first prototype's block given `include=evil.mk` included `evil.mk`; given `env_local_pairs=...` first, it assigned values from the replaced pair list; given `A=1` and `A=2`, it set `A` to `1 2`.
- `BASH_ENV` and `$(shell ...)`, on 3.81 with a `BASH_ENV` file that prints `NOISE`: a `$(shell ...)` command that needs a shell returned `NOISE` in its output under `SHELL := /bin/bash` and returned clean output under `SHELL := /bin/sh`, and an inner bash behind `env -u BASH_ENV` printed nothing extra. A command with no shell syntax, such as the real loader call, may run without a shell, so the self-test's `BASH_ENV` checks also run on copies whose loader call is made to need one. A non-interactive `/bin/sh -c` read neither `BASH_ENV` nor `ENV`.

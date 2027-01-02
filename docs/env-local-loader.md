# .env.local Loader (Proposal)

**Status: approved on #43 (2027-01-01, [decision comment](https://github.com/yk-tanigawa/repo-template/issues/43#issuecomment-8289531117)), being implemented in #64, #65 and #66; not in effect until #66.** This document answers the five design questions of #43 with the recommended design. `Makefile` still includes `.env.local` behind the guard, as "The .env.local Format" in `docs/local-development.md` describes, and that section stays the description of current behavior until the implementation below lands.

The maintainer's decision on this design, approval or changes to any of the five answers, is also recorded as a comment on #43, so that it can be found from the design issue ("Design Issues and Decisions" in `docs/issue-comments.md`).

## Problem

`Makefile` reads `.env.local` with `include`, so make parses a file that git ignores and nobody reviews as make code. Most of the recent `.env.local` work follows from that choice:

- #28 added the guard, `scripts/env_local.sh`, which checks the file before make includes it.
- #33 and #36 added the filtered copy for names that `.env.local.example` does not list, and the checks on the copy's path before make includes and deletes it.
- #32 and #37 added the `selftest=` role markers.
- #42: make keeps the blanks before an inline `#` comment, and at the end of a line, as part of a value. #44 refuses such path values, which catches the mistake without removing its cause. Plain values still keep the blanks, so `PYTEST_WORKERS=4   # c` gives make `4` followed by three spaces.

The comments on #43 add two more problems:

- **The bare `export` leaks.** After the include, `Makefile` runs `export` with no arguments, which exports every make variable, including values make derived for one run. In a project that runs a recursive `$(MAKE)`, the child saw those values in its environment, its `?=` assignments were skipped, and it built the wrong output.
- **`BASH_ENV` reaches the guard's verdict.** In the reproduction on #43, make ran the guard's `$(shell ...)` through `SHELL`, which is `/bin/bash`. A non-interactive bash first runs the file `BASH_ENV` names, so that file's output became part of the verdict, and a `BASH_ENV` file that prints anything stopped every target.

## Proposed Design

The check script gains a loader mode. It reads `.env.local` once, keeps the names `.env.local.example` lists, and prints their values in an encoded form. `Makefile` reads that output with one `$(shell ...)` call, decodes it with make functions, assigns each value to its name, and exports exactly those names to recipes. No text from `.env.local` is ever parsed as make code. The values arrive in make as function results, and make uses a function result as text without expanding it again.

**Loader output.** `scripts/env_local.sh --make <file> <example>` prints to stdout either `OK` followed by one `NAME=value` word per setting, or the refusal line the check prints today, such as `line 3 (reason); line 7 (reason)`. In each value, `%` is written `%25` and a space `%20`, so each setting is one word. The loader reports unlisted names on stderr, by line and name, and leaves them out. Values never hold a tab, a newline or another control character, because the check refuses them, so no other character needs encoding.

**Values.** The loader accepts the lines the check accepts today, and also the path values ending in blanks that #44 refuses. It gives each setting the value make gives it today, with one change: blanks at the end of a value are removed, before an inline comment or at the end of the line. That is the fix for #42. A value starts after the `=` and its leading blanks. Backslashes follow make's rule for a run of backslashes directly before a `#`: the run is halved (rounded down), and the `#` is a literal character when the run is odd and starts a comment when it is even. Backslashes anywhere else stay as written. So `a\#b` gives `a#b`, `a\\#b` gives `a\`, `a\\\#b` gives `a\#b`, and `a\\b` gives `a\\b` (checked on 3.81). A value that then ends in a backslash, as from `a\\#b` or `/a\  # c`, is refused with the check's reason for a trailing backslash, "path value ends in a backslash". Quotes stay part of the value, as today. When a name appears twice, the last line wins, as with make.

**Makefile sketch.** The block replaces the guard block, from the guard's comment through the bare `export`. It must sit in `Makefile` itself, not in an included file, because it finds its own directory from the last word of `MAKEFILE_LIST`, and it must come before any `include` in `Makefile`, which would add a later word to the list. It keeps the guard's way of finding the directory of `Makefile`, the longest tail of `MAKEFILE_LIST` that names a file, but rewrites that lookup for POSIX `sh` and runs it inside the same switch of `SHELL` as the loader call. The guard's lookup is a bash `$(shell ...)` under `SHELL := /bin/bash`: when `MAKEFILE_LIST` has more than one word, a `BASH_ENV` file's output would become part of the directory, and so could choose another loader script (reproduced on 3.81 in review). The rewrite reads `${f#* }` through a variable holding `#`, which also avoids a literal `#` in the `$(shell ...)` line. The block stops when `MAKEFILE_LIST` holds a newline, which 3.81 dropped from a `$(shell ...)` command in a test. The block below, copied as written, ran on GNU Make 3.81 with a stub in place of the check script; the implementation pull request settles the names and messages.

```make
ifneq (,$(wildcard .env.local))
# Internal names hold a dot, which no setting name can hold.
# env_local.q quotes for /bin/sh: shq writes a newline as $'\n', which bash reads and dash does not.
env_local.q = '$(subst ','\'',$1)'
env_local.hash := \#
define env_local.nl


endef
ifneq (,$(findstring $(env_local.nl),$(MAKEFILE_LIST)))
$(error .env.local was not read: a makefile path holds a newline)
endif
# The directory of this Makefile: the last word of MAKEFILE_LIST, or, when the list has
# several words (a path with a space, MAKEFILES, a wrapper makefile), its longest tail
# that names a file. POSIX sh, run inside the switch below.
env_local.dir0 := $(dir $(lastword $(MAKEFILE_LIST)))
env_local.find = f=$(call env_local.q,$(MAKEFILE_LIST)); while [ ! -f "$$f" ]; do case $$f in *" "*) f="$${f$(env_local.hash)* }" ;; *) break ;; esac; done; [ -f "$$f" ] && printf '%s/' "$$(dirname -- "$$f")"
env_local.dir = $(if $(filter 1,$(words $(MAKEFILE_LIST))),$(env_local.dir0),$(or $(shell $(env_local.find)),$(env_local.dir0)))
env_local.cmd = env -u BASH_ENV -u SHELLOPTS -u BASHOPTS /bin/bash $(call env_local.q,$(env_local.d)scripts/env_local.sh) --make .env.local $(call env_local.q,$(env_local.d).env.local.example)
# Run both $(shell ...) calls under /bin/sh, which reads no BASH_ENV, then restore SHELL
# and .SHELLFLAGS. override when either came from the command line or an override
# directive, where a plain assignment is ignored.
env_local.shell := $(SHELL)
env_local.flags := $(.SHELLFLAGS)
ifneq (,$(filter command override,$(origin SHELL) $(origin .SHELLFLAGS)))
override SHELL := /bin/sh
override .SHELLFLAGS := -c
env_local.d := $(env_local.dir)
env_local.out := $(shell $(env_local.cmd))
override SHELL := $(env_local.shell)
override .SHELLFLAGS := $(env_local.flags)
else
SHELL := /bin/sh
.SHELLFLAGS := -c
env_local.d := $(env_local.dir)
env_local.out := $(shell $(env_local.cmd))
SHELL := $(env_local.shell)
.SHELLFLAGS := $(env_local.flags)
endif
ifeq (,$(env_local.out))
$(error .env.local was not read: the loader printed nothing)
endif
ifneq (OK,$(firstword $(env_local.out)))
$(error .env.local is not plain settings: $(env_local.out))
endif
env_local.pairs := $(wordlist 2,$(words $(env_local.out)),$(env_local.out))
env_local.names := $(foreach env_local.p,$(env_local.pairs),$(firstword $(subst =, ,$(env_local.p))))
# Refuse a name that holds a character other than letters, digits and _, is a directive
# word or a name make reserves, or is already defined (origin other than undefined,
# environment or command line), such as shq or a default such as CC.
env_local.idchars := A B C D E F G H I J K L M N O P Q R S T U V W X Y Z a b c d e f g h i j k l m n o p q r s t u v w x y z 0 1 2 3 4 5 6 7 8 9 _
env_local.strip = $(if $2,$(call env_local.strip,$(subst $(firstword $2),,$1),$(wordlist 2,$(words $2),$2)),$1)
env_local.words := include sinclude override export unexport define endef undefine ifdef ifndef ifeq ifneq else endif vpath private load
env_local.bad := $(strip \
  $(foreach env_local.n,$(env_local.names),$(if $(call env_local.strip,$(env_local.n),$(env_local.idchars)),$(env_local.n))) \
  $(filter $(env_local.words) SHELL MAKE% MFLAGS GNUMAKEFLAGS VPATH GPATH CURDIR SUFFIXES,$(env_local.names)) \
  $(foreach env_local.n,$(env_local.names),$(if $(filter undefined environment command,$(origin $(env_local.n))),,$(env_local.n))))
ifneq (,$(env_local.bad))
$(error the loader named something that is not a setting: $(sort $(env_local.bad)))
endif
ifneq ($(words $(env_local.names)),$(words $(sort $(env_local.names))))
$(error the loader named a setting twice)
endif
env_local.value = $(subst %25,%,$(subst %20, ,$(patsubst $1=%,%,$(filter $1=%,$(env_local.pairs)))))
# Decode every value first, then assign each name from its decoded copy.
$(foreach env_local.n,$(env_local.names),$(eval env_local.v.$(env_local.n) := $$(call env_local.value,$(env_local.n))))
$(foreach env_local.n,$(env_local.names),$(eval $(env_local.n) := $$(env_local.v.$(env_local.n))))
export $(env_local.names)
endif
```

The text that `$(eval ...)` parses holds a name and never a value: first `env_local.v.NAME := $(call env_local.value,NAME)`, then `NAME := $(env_local.v.NAME)`. Before any `$(eval ...)`, the block refuses four kinds of name, so a broken or edited script cannot define a rule, include a file, change how make runs, or replace a variable the Makefile itself uses. The loader refuses the first three already; the check in `Makefile` covers a broken or edited script, as the copy-path checks do today.

- A name with a character other than letters, digits and `_`.
- A directive word: `include`, `sinclude`, `override`, `export`, `unexport`, `define`, `endef`, `undefine`, `ifdef`, `ifndef`, `ifeq`, `ifneq`, `else`, `endif`, `vpath`, `private` or `load`. On 3.81 a first prototype without this rule, given `include=evil.mk`, included `evil.mk`.
- A name make reserves: `SHELL`, `MAKE*`, `MFLAGS`, `GNUMAKEFLAGS`, `VPATH`, `GPATH`, `CURDIR` or `SUFFIXES`. Some of these come from the environment in a sub-make, and `GPATH` is undefined until set, so the origin rule below does not catch them all. The check script's list gains `GPATH` in step 1.
- A name that is already defined when the block runs, with any origin other than `undefined`, `environment` or `command line`. This covers the Makefile's own variables, such as `shq`, and make's defaults, such as `CC`. On 3.81 the first prototype, whose internal variables had plain names, let a setting named `env_local_pairs` replace the pair list in the middle of the assignment loop. A project that wants `.env.local` to set a default such as `CC` lists a name of its own, such as `PROJECT_CC`, and sets `CC := $(PROJECT_CC)` after the block.

The block also stops when a name appears twice, which the loader never prints, because `$(filter ...)` would return both words and join their values (`A=1` and `A=2` gave `1 2` in the first prototype). Internal names hold a dot, so no setting can name one, and every value is decoded before any name is assigned.

## Decisions

### 1. Make-Level Uses

**Recommendation: make keeps holding every setting as a make variable, filled from the loader's output as sketched above.** Every make-level use keeps working unchanged: `EXTERNAL_DATA_ROOT ?= $(PROJECT_EXTERNAL_DATA_ROOT)`, `ifeq` tests on a setting, a path built at make level from a data root and used as a target or prerequisite, and a command-line value that names a setting, such as `IMAGES='$(PROJECT_EXTERNAL_DATA_ROOT)/screenshots/before.png'` in "Images in Issues and Pull Requests" in `docs/issue-comments.md`. A project with a dozen such lines needs no change to them.

This brings back a little decoding in make, and no parser. make splits the output into words, matches a word by its name, and undoes the two encodings with `$(subst ...)`. It never interprets the characters of a value. `$(value ...)` and `$$` escaping are not needed, because the value never passes through make's parser.

Alternatives considered:

- **Move the make-level uses into scripts.** Each `X ?= $(NAME)` would become a shell default such as `"$${X:-$$NAME}"` in a recipe. It was rejected because make needs some values while it reads the makefile, before any recipe runs: a target or prerequisite built from a data root, an `ifeq` on a setting, and `$(NAME)` in a command-line value. Downstream projects would also have to rewrite every make-level use, which the comments on #43 name as the main cost.
- **Generate make assignments and include or `$(eval ...)` them**, with `$` written `$$`, `#` written `\#`, and tricks for a leading blank or a trailing backslash. It was rejected because the values become make code again. Safety would rest on escaping every make metacharacter correctly, and including a generated file would bring back a temporary file and the checks on its path.
- **One `$(shell ...)` per name**, as in `NAME := $(shell <loader> --get NAME)`. It is the simplest make code, but it starts the loader once per name on every make run, including each recursive `$(MAKE)`. One run of the check takes about 13 ms here, so a file with 15 names would add about 0.2 s per make run. It also cannot tell an empty value from a name that `.env.local` does not set without another call.
- **`$(file <.env.local)`.** GNU Make added reading with `$(file <...)` in 4.2, and macOS ships 3.81. make would also have to parse the text itself.
- **Pass the values to make through its environment**, by running make again under a wrapper that sets them. A plain `make` would no longer read `.env.local` unless the makefile starts that second run itself, which runs every invocation twice and has to carry goals, `-n`, `-j` and the exit status across. Values from the environment lose to makefile assignments, so a project's plain `NAME = default` would silently beat `.env.local`. The wrapper also could not tell a value from `.env.local` apart from one the person exported, so it would need extra plumbing to keep the order in question 3. Finally, make imports environment values as recursively expanded variables (checked on 3.81), so the check's refusal of `$` in values would become the only thing that stops code at make level. In the recommended design make never expands a value, and that refusal only protects recipes and sub-makes.

### 2. How Recipes Get the Values

**Recommendation: neither a wrapper nor `SHELL`. make exports exactly the names the loader set, with `export $(env_local.names)`.** Because make already holds the values (question 1), recipes get them the way they always have, from make's environment. Recipes stay as they are, `make -n` prints them as today, and no recipe line changes. The GNU make manual recommends this form over the export-by-default facility: "explicitly export the relevant variables by name" (node `Variables/Recursion`).

Only names that `.env.local` sets are exported. An `export` of a name make has not defined puts it in the environment as an empty string (checked on 3.81), which would hide an unset name from a script that tells unset from empty. Names set on the command line or in the environment reach recipes anyway, because make exports those by default.

Both of the block's `$(shell ...)` calls, the lookup of the Makefile's directory and the loader call, run under `SHELL := /bin/sh` and `.SHELLFLAGS := -c`, and the loader call has `env -u BASH_ENV -u SHELLOPTS -u BASHOPTS` in front of the inner bash. A non-interactive `sh` reads no startup file, and `env -u` removes `BASH_ENV` before bash starts, so no `BASH_ENV` file runs before either call. Its output can become part of neither the directory that names the loader script nor the verdict. The block saves `SHELL` and `.SHELLFLAGS` first and restores them after the call, so recipes run under whatever the Makefile set, `/bin/bash` in the template. (`.SHELLFLAGS` exists in GNU Make 3.82 and later; 3.81 ignores it.)

- **`make SHELL=...` on the command line, or `override SHELL` in the Makefile.** make ignores a plain makefile assignment to a variable given on the command line or set by an `override` directive, so a plain `SHELL := /bin/sh` would not take effect, and on 3.81 `make SHELL=/bin/bash` put a `BASH_ENV` file's output back into the loader's output. When the origin of `SHELL` or `.SHELLFLAGS` is `command line` or `override`, the block therefore switches and restores both with `override`, so the protection holds whatever `SHELL` is given. The cost is that both then count as `override` variables, so a later plain assignment to either in the Makefile is ignored, as it already is for a command-line value. Using `override` always would ignore a project's later plain `SHELL` assignment even without a command-line value, so the block uses it only when needed. A conditional prefix such as `$(if ...,override) SHELL := /bin/sh` does not work: on 3.81, a line that starts with a reference expanding to nothing did not assign `SHELL`.
- **Quoting.** `shq` quotes for bash: it writes a newline as `$'\n'`, which bash reads and `dash`, the `/bin/sh` of Debian and Ubuntu, does not: `printf '[%s]' 'a'$'\n''b'`, in the form `shq` writes, printed `[a$\nb]` under `/bin/dash` here and `a`, a newline and `b` under bash. Recipes still run under the Makefile's `SHELL`, `/bin/bash`, so `shq` stays as it is for them, and its comment should say that it assumes bash. The loader call runs under `/bin/sh`, so it quotes its two paths with a POSIX form, `env_local.q`, which only writes each `'` as `'\''`. A newline cannot be passed that way either, because 3.81 dropped a newline from a `$(shell ...)` command in a test, so the block stops when `MAKEFILE_LIST` holds a newline.

Recipes keep today's exposure: bash runs the `BASH_ENV` file before each recipe line it runs, as it does now. Whoever sets `BASH_ENV` can already run code, and exported bash functions (`BASH_FUNC_<name>%%` in the environment) can still change the `printf` and `dirname` that the directory lookup runs, because `/bin/sh` is bash on macOS and `env -u` does not remove them; that gives no more power than `BASH_ENV`. So the point is only that it can no longer decide which loader runs or what make loads. On 3.81 in review, the guard's directory lookup, kept as a bash `$(shell ...)` outside the switch, let a `BASH_ENV` file that prints `evil` move the directory to `evil<dir>/`, where another script supplied the values, when `MAKEFILE_LIST` had several words. With the lookup inside the switch, as in the sketch, the same file left the directory and the values unchanged.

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

**Recommendation: the pull request that switches `Makefile` adds a subsection under "Catching Up With Upstream" in `docs/template-adoption.md`, with one path for projects that never adopted the guard, listed first because that is where the known adopters are, and one for projects that adopted it.** The note is written when the change takes effect, so it describes the real code. It covers:

- **Without the guard.** Replace `include .env.local` or `-include .env.local` with the loader block directly; there is no need to adopt the guard first. Before switching, run `bash scripts/env_local.sh .env.local .env.local.example`, which prints the lines the loader would refuse and the names it would leave out. List every name in `.env.local.example`, mark each path variable `# path`, and move any make syntax in `.env.local`, such as `:=` or `$(...)`, into `Makefile` as a derived name. A file that already holds only plain `NAME=value` lines with listed names, as in the project described on #43, needs no change.
- **From the guard.** Replace the guard block with the loader block, and replace the script with the template's `scripts/env_local.sh` byte for byte (do not rename the old copy, whose self-test hard-codes its name). `.env.local` and `.env.local.example` need no change, and the `# path` and `selftest=` markers stay. A path line the guard refused for blanks before a comment now loads with the blanks removed.
- **Both paths.** Copy `scripts/env_local.sh` and the `Makefile` loader block in the same change, because the output format ties them together. Make-level uses, `make NAME=value` overrides and the order in question 3 keep working unchanged. Remove the bare `export` (or `.EXPORT_ALL_VARIABLES`), then look for recipes and scripts that read from the environment a name that `.env.local.example` does not list, such as a derived `PYTHON`, and add `export NAME` for each. To find those names, compare `env | sort` in a recipe and in a recursive `$(MAKE)` before and after the switch, and export by name each one that is needed, such as a value passed to per-directory makefiles or one exported so that sub-makes skip work. Remove the `unexport` lines that only kept names out of the bare `export`.

### 5. The Guard During the Migration

**Recommendation: the template drops the include in the same change that adds the loader, with no fallback to it, and removes the script's `--copy` mode in the switch itself, with no transition period, because no known adopter uses the guard (decision on #43, 2027-01-01).** The guard's rules do not go away: they become the loader's rules, in the same script, with the same self-test cases. A fallback that includes `.env.local` when the loader fails would bring back every problem above, and running both paths would double the make checks. A project that never adopted the guard skips it and moves straight to the loader (question 4).

`scripts/env_local.sh` is copied byte for byte into adopting projects ("Shared Scripts and Local Configuration" in `docs/template-adoption.md`). Because no known adopter uses the guard, `--copy` goes in the switch, together with its checks and the #44 refusal that only `--copy` uses.

## What It Fixes and What It Costs

It fixes:

- **#42's cause.** The loader decides how blanks are read and removes them at the end of every value, so `PYTEST_WORKERS=4   # c` gives `4`. The refusal from #44 is no longer needed in loader mode.
- **The bare-`export` leak.** Only the names `.env.local` sets are exported. Values make derives stay inside make.
- **The `BASH_ENV` verdict problem.** The lookup of the Makefile's directory and the loader both run under `/bin/sh`, the loader's bash with `BASH_ENV` removed, also when `SHELL` is given on the command line or set with `override`. So a `BASH_ENV` file can neither choose the loader script nor add to or replace the verdict, whether `MAKEFILE_LIST` has one word or several.
- **The include and its safeguards.** make no longer parses `.env.local`, so the filtered copy, its path checks and the delete step go away once `--copy` is removed. The verdict and the values come from the same read of the file, which closes the check-then-include gap noted in the review of #36.

It costs:

- About fifty lines of make plumbing: the directory lookup, the switch of `SHELL`, written twice for the `override` case, two `$(eval ...)` loops, and the name checks. The block must sit in `Makefile` itself, because the lookup reads the last word of `MAKEFILE_LIST`, as the guard's does. The `$(eval ...)` text holds only names the block has checked.
- A setting cannot use a name make defines by default, such as `CC`; a project sets it from a name of its own after the block.
- The value rules stay as they are. Recipes still put values into shell commands, and the character rules and `shq` are what keep that safe, so the guard shrinks less than #43 hoped: it loses the copy and keeps its parser and rules.
- The output format ties the script to the `Makefile` block, so adopting projects update both together.
- A project whose recipes relied on the bare `export` for a derived name must export that name itself.
- One `$(shell ...)` still runs on every make run, including `make -n` and each recursive `$(MAKE)`, as the guard's does today.
- `SHELL` and `.SHELLFLAGS` are switched around one call. When either is given on the command line, both become `override` variables, so a later plain assignment to either in the Makefile is ignored.

## Make Behavior the Design Relies On

Each point was checked in the GNU make manual or by a small experiment with GNU Make 3.81, the version macOS ships. The manual was read in its Texinfo source, `doc/make.texi`, and the nodes are named below; quoted words are verbatim from it. No 4.x binary was available for the experiments, so 4.x behavior rests on the manual and the GNU make NEWS file.

- The value of a simply expanded variable (`:=`) is expanded once when it is assigned, and after that "the stored value is used verbatim" (node `Simple Variables`). On 3.81, a decoded value holding `$(shell touch ...)`, a backtick, `#` and a trailing backslash reached make-level uses, a recipe and the recipe's environment unchanged, and created no file.
- `$(eval ...)` expands its argument, then parses the result as makefile syntax (node `Eval Function`). It exists since 3.80, `.SHELLFLAGS` since 3.82, and `$(file <...)` since 4.2 (NEWS).
- `$(shell ...)` turns each newline of the output into a space and drops a trailing newline (node `Shell Function`). On 3.81 it used the value `SHELL` had when the call was expanded: the same command ran under `/bin/sh` after `SHELL := /bin/sh` and under `/bin/bash` after `SHELL := /bin/bash`. On 3.81, a newline inside a `$(shell ...)` command was dropped. make does not take `SHELL` from the environment (node `Choosing the Shell`; NEWS for 3.63), which was also confirmed on 3.81.
- On 3.81, a line such as `$(h) SHELL := /bin/sh`, with `h` empty, did not assign `SHELL`, so the block uses `ifneq` to choose between the plain and the `override` form.
- Since 4.4, variables marked for export are also exported to `$(shell ...)` commands (NEWS for 4.4). The loader's call runs before the `export` line, so this does not affect it.
- An assignment in the makefile overrides the environment unless `-e` is given (node `Environment`). If a variable was set on the command line, ordinary assignments to it in the makefile are ignored unless they use `override` (node `Override Directive`). Both confirmed on 3.81, and with `-e`. On 3.81, `make SHELL=/bin/bash` kept a plain `SHELL := /bin/sh` from taking effect, and the `override` form took effect.
- By default make exports only variables from its environment or its command line, and it passes command-line values to sub-makes in `MAKEFLAGS` (node `Variables/Recursion`). Confirmed on 3.81, where the sub-make reported the origin `command line`.
- An environment variable becomes a recursively expanded make variable: on 3.81, `X='$(shell touch f)' make` with `Y := $(X)` in the makefile created `f`.
- `include` keeps blanks before an inline comment and at the end of a line (3.81: `V=/a/b    # c` gave `/a/b` and four spaces). Before a `#`, a run of backslashes is halved and an odd run makes the `#` literal; other backslashes stay. On 3.81, `a\#b` gave `a#b`, `a\\#b` gave `a\`, `a\\\#b` gave `a\#b`, `a\\\\#b` gave `a\\`, `a\\\\\#b` gave `a\\#b`, and `a\\b` gave `a\\b`.
- Names: on 3.81, the first prototype's block given `include=evil.mk` included `evil.mk`; given `env_local_pairs=...` first, it assigned values from the replaced pair list; given `A=1` and `A=2`, it set `A` to `1 2`. The block in the sketch stopped with an error in each case, refused `override`, `shq` and `CC`, and accepted names from the environment and the command line.
- `BASH_ENV` and `$(shell ...)`, on 3.81 with a `BASH_ENV` file that prints `NOISE`: a `$(shell ...)` command that needs a shell returned `NOISE` in its output under `SHELL := /bin/bash` and returned clean output under `SHELL := /bin/sh`, and an inner bash behind `env -u BASH_ENV` printed nothing extra. With the guard's own command, which has no shell syntax, the verdict stayed `OK`, which suggests that 3.81 ran it without a shell; the failure of the verdict is as reported on #43 and was not reproduced with the guard here. A non-interactive `/bin/sh -c` read neither `BASH_ENV` nor `ENV`. With a loader command that needs a shell, the block in the sketch returned clean values, with and without `make SHELL=/bin/bash`; the same block without the switch, and with the plain switch under `make SHELL=/bin/bash`, put `NOISE` into the loader's output.
- The directory lookup, on 3.81 with `make -f '<dir with space>/Makefile'`, alone and with a makefile in `MAKEFILES`, so that `MAKEFILE_LIST` had several words: the sketch found the right directory and loaded the right values with no `BASH_ENV`, with a `BASH_ENV` file that prints `NOISE`, with one that prints `evil`, with that file and `make SHELL=/bin/bash`, and with `override SHELL := /bin/bash` before the block. As a positive control, a copy that runs the lookup before the switch, as the guard does, moved the directory to `evil<dir>/` and took its values from the script there. With a one-word `MAKEFILE_LIST` the directory was `./`. The sketch refused `GPATH`, whose origin is `undefined` until set.

## Implementation Plan

Each step is one pull request. Tests come first and fail before the change, following `docs/testing-guide.md`. Run `make check-env-local` on 3.81 and on a 4.x make, and `make test SSOT_MEMORY_DIR=`.

1. **Loader mode in the script.** Add `--make` to `scripts/env_local.sh`. `Makefile` does not change. Tracked in #65, which is step 2 of the plan on #43 because the rename (#64) came first. Its one `Makefile` change is the `check-env-local` recipe, which passes the running make to the self-test as `ENV_LOCAL_MAKE`. With it, the new checks of `make check-env-local` pass under GNU Make 3.81 and `gmake check-env-local` runs them under 4.4.1, where make's `include` gave the same value as on 3.81 for each backslash case. The known failures stay as they were at the base: 6 under 3.81 (5 with a space in the Makefile's directory, and "MYPROJ_ names without markers") and that last one under 4.4.1.
   - Positive controls: plain values; path values with spaces, quotes, parentheses, `&`, `;` and non-ASCII characters; `%`, a literal `%20` and `%25`; an empty value; a value holding `=`; blanks after `=`; blanks before an inline comment and at the end of a line removed, for path and plain values (the #42 lines `PYTEST_WORKERS=4   # c` and `GIT_CLEANUP_BASE=upstream/trunk   # c`); backslash runs before `#` and elsewhere, each compared with what make's `include` gives on the same line (`a\#b`, `a\\#b`, `a\\\#b`, `a\\\\#b`, `a\\b`, and a backslash inside a path); a name set twice, where the last wins and one word is printed; a listed name that `.env.local` does not set, which prints no word.
   - Negative controls: `GPATH` joins the script's reserved names and is refused even when listed; every form the check refuses today gives the same refusal line, no `OK` and no values, with exit status 1; an unlisted name is left out of stdout and named with its line on stderr, without its value.
   - Round trip: for each positive case, a throwaway makefile with the decoding lines prints `$(NAME)` and `$$NAME`, and both match the expected bytes.
   - Regression: the existing `--copy` cases pass unchanged (step 2 removes them).
2. **Switch `Makefile` to the loader.** Replace the include, the copy handling and the bare `export` with the loader block and the named `export`, and remove `--copy`, its copy checks and the #44 refusal that only `--copy` uses, with their tests. Test that `--copy` gives a usage error (exit status 2) and that the rest of the self-test passes. Rewrite "The .env.local Format" in `docs/local-development.md` to describe the loader, and update the `.env.local.example` header, the sentence in "Environment Files" that says `Makefile` includes the file, the `.env.local` sentence in `README.md`, the comment on `shq` in `Makefile` (it assumes bash), and the `make check-env-local` row. Add the migration note (question 4), and reduce this document to the design rationale and the alternatives.
   - Acceptance trial: try the block in an adopting project that runs recursive makes and splits its `Makefile` into included files, and measure the time the loader adds to each recursive make.
   - Positive controls, in the self-test's throwaway copy of `Makefile`: a setting reaches make-level uses (`setup-data` through `EXTERNAL_DATA_ROOT`) and the recipe environment (`${!var}` in `setup-related-repos`); `PYTEST_WORKERS=4   # c` reaches `scripts/run_pytest.sh` as `4`; `IMAGES='$(PROJECT_EXTERNAL_DATA_ROOT)/...'` on the command line still expands; hostile path values still reach `setup-data`, `setup-related-repos` and `lint` without running code; `make -f` from another directory still works.
   - Precedence: each row of the table in question 3, including `make -e`, and a derived name on the command line.
   - Negative controls: hostile lines still stop `make help` and `make -n`; a derived name is missing from a recursive `$(MAKE)`'s environment, and the child computes its own `?=` value; a listed name that `.env.local` does not set is unset in a recipe, not empty; the block's internal names are not in a recipe's environment; a stub loader that prints nothing, a refusal, a rule-like name, a directive word such as `include=evil.mk`, a reserved name such as `SHELL`, `MAKEFLAGS` or `GPATH`, a name the Makefile defines such as `shq`, a default such as `CC`, or the same name twice stops make before any assignment, and `evil.mk` is not read; a makefile path that holds a newline stops make; no temporary file is written.
   - `BASH_ENV`: a `BASH_ENV` file that prints changes neither the values nor the verdict, and one that prints `OK` and hides the rest cannot load a refused file, with and without `make SHELL=/bin/bash` and with `override SHELL` before the block. The same holds with a several-word `MAKEFILE_LIST` (`make -f` on a path with a space, a makefile in `MAKEFILES`, and a wrapper makefile): a `BASH_ENV` file that prints a prefix such as `evil` must not change the directory the loader script is taken from, with a second script placed under `evil<dir>/scripts/` to catch it, and the check must be seen to fail on a copy that runs the lookup outside the switch. This part needs a shell on 3.81 too, because the lookup has shell syntax, so it can fail there. On 3.81 the real loader call has no shell syntax, so make runs it without a shell and the check of the loader call cannot fail there. The check must therefore run under a 4.x make, or in a throwaway copy whose loader command is made to need a shell (for example by appending `; :`), and it must be seen to fail on a copy without the `SHELL` switch, and on one with the plain switch under `make SHELL=/bin/bash`, before it counts.
   - `SHELL` and `.SHELLFLAGS`: recipes run under the Makefile's `SHELL` after the block, with and without `make SHELL=...`, and under 4.x `.SHELLFLAGS` keeps its value.
   - Regression: `GIT_CLEANUP_ARGS=--execute` in `.env.local` stays out of `make -n git-cleanup`.
(The former step 3, removing `--copy` later, is dropped: step 2 removes it.)

Step 0, running the current guard's `$(shell ...)` under `/bin/sh` in the meantime so that a `BASH_ENV` file that prints stops breaking `make`, is not done (decision on #43, 2027-01-01).

## Open Questions

All five are settled by the decision comment on #43 (2027-01-01).

1. **Departure from the proposal in #43** (make exports the values instead of the loader passing them to each recipe): accepted.
2. **`--copy`:** removed in the switch itself, so the former step 3 is dropped.
3. **Step 0** (the interim `BASH_ENV` fix): not done.
4. **The script's name:** renamed to `scripts/env_local.sh` (decision on #43, 2027-01-01), because it now loads `.env.local` as well as checking it.
5. **Quotes:** stay part of the value, as make treats them today.

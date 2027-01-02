SHELL := /bin/bash

# shq quotes $1 as one bash word: it wraps the value in single quotes, writes
# each ' as '\'' and each newline as $'\n'. bash reads $'\n' and a POSIX sh
# such as dash does not, so shq assumes that SHELL is bash. Pass every setting
# that a recipe uses through it, such as root=$(call shq,$(EXTERNAL_DATA_ROOT)),
# and then use "$$root" in the shell. SHQ_NEWLINE is defined with override, so
# a value on the command line cannot empty it; the .env.local loader below
# checks that.
override define SHQ_NEWLINE


endef
shq = '$(subst $(SHQ_NEWLINE),'$$'\n'',$(subst ','\'',$1))'

# .env.local loader. git ignores .env.local, so nobody reviews it, and make
# never parses it as make code. scripts/env_local.sh --make checks the file and
# prints OK and one NAME=value word for each setting whose name
# .env.local.example lists, with % written %25 and a space %20, or the refused
# lines. make decodes the words, assigns each value to its name, and exports
# exactly those names to recipes. A refused line stops every target, dry runs
# included. See "The .env.local Format" in docs/local-development.md and the
# design in docs/env-local-loader.md.
# Keep this block before any include and before the Makefile assigns its own
# variables. It finds the directory of this Makefile, where the script and
# .env.local.example are, from the last word of MAKEFILE_LIST, which an include
# changes; and it refuses a setting whose name the Makefile already defines,
# such as one with a default below. It uses SHQ_NEWLINE, defined above.
ifneq (,$(wildcard .env.local))
# Internal names hold a dot, which no setting name can hold, and are set with
# override, so that a value on the command line or in MAKEFLAGS cannot replace
# them. env_local.q quotes for /bin/sh, which runs the two $(shell ...) calls
# below.
override env_local.q = '$(subst ','\'',$1)'
override env_local.hash := \#
# MAKEFILE_LIST must be make's own: a value from the command line, from
# MAKEFLAGS or, under make -e, from the environment would choose the directory
# the loader script is taken from. And SHQ_NEWLINE, which the newline check
# looks for, must be a nonempty override, so a command-line value cannot
# empty it.
ifneq (file,$(origin MAKEFILE_LIST))
$(error .env.local was not read: MAKEFILE_LIST was set from outside make ($(origin MAKEFILE_LIST)), so the directory of this Makefile is unknown)
endif
ifneq (override,$(origin SHQ_NEWLINE))
$(error .env.local was not read: SHQ_NEWLINE must be defined with override define, as in the template's Makefile)
endif
ifeq (,$(SHQ_NEWLINE))
$(error .env.local was not read: SHQ_NEWLINE is empty, so the newline check would find nothing; define it as in the template's Makefile)
endif
ifneq (,$(findstring $(SHQ_NEWLINE),$(MAKEFILE_LIST)))
$(error .env.local was not read: a makefile path holds a newline)
endif
# The directory of this Makefile: the last word of MAKEFILE_LIST, or, when the
# list has several words (a path with a space, MAKEFILES, a wrapper makefile),
# its longest tail that names a file; make stops when no tail does, as when
# 3.81 records a path holding $ differently. POSIX sh, run inside the switch
# below.
# ${f#* } is written with env_local.hash, because 3.81 reads a # in this line
# as the start of a comment.
override env_local.dir0 := $(dir $(lastword $(MAKEFILE_LIST)))
override env_local.find = f=$(call env_local.q,$(MAKEFILE_LIST)); while [ ! -f "$$f" ]; do case $$f in *" "*) f="$${f$(env_local.hash)* }" ;; *) break ;; esac; done; [ -f "$$f" ] && printf '%s/' "$$(dirname -- "$$f")"
override env_local.dir = $(if $(filter 1,$(words $(MAKEFILE_LIST))),$(env_local.dir0),$(or $(shell $(env_local.find)),$(error .env.local was not read: no tail of MAKEFILE_LIST names a file, so the directory of this Makefile is unknown)))
# Only stdout is the verdict. BASH_ENV, SHELLOPTS and BASHOPTS are dropped so
# the caller's shell setup cannot change the loader or trace values in it.
# ENV_LOCAL_QUIET=1 in a recursive make whose parent loaded .env.local
# (ENV_LOCAL_LOADED, set at the end of this block) prints the unlisted-name
# warning once; a recursive make whose parent had no .env.local, as in make
# worktree-setup, still prints it.
override env_local.cmd = env -u BASH_ENV -u SHELLOPTS -u BASHOPTS ENV_LOCAL_QUIET=$(if $(filter-out 0,$(MAKELEVEL)),$(if $(ENV_LOCAL_LOADED),1)) /bin/bash $(call env_local.q,$(env_local.d)scripts/env_local.sh) --make .env.local $(call env_local.q,$(env_local.d).env.local.example)
# Run both $(shell ...) calls under /bin/sh, which reads no BASH_ENV, then
# restore SHELL and .SHELLFLAGS. Each is switched with override only when its
# own value came from the command line or an override directive, where a plain
# assignment is ignored, so a later plain assignment to the other one still
# applies. Each switch is written out in both forms, because a conditional
# prefix, as in $(if ...,override) SHELL := /bin/sh, did not assign SHELL on
# GNU Make 3.81 (docs/env-local-loader.md).
override env_local.shell := $(SHELL)
override env_local.flags := $(.SHELLFLAGS)
override env_local.shell.o := $(filter command override,$(origin SHELL))
override env_local.flags.o := $(filter command override,$(origin .SHELLFLAGS))
ifneq (,$(env_local.shell.o))
override SHELL := /bin/sh
else
SHELL := /bin/sh
endif
ifneq (,$(env_local.flags.o))
override .SHELLFLAGS := -c
else
.SHELLFLAGS := -c
endif
override env_local.d := $(env_local.dir)
override env_local.out := $(shell $(env_local.cmd))
ifneq (,$(env_local.shell.o))
override SHELL := $(env_local.shell)
else
SHELL := $(env_local.shell)
endif
ifneq (,$(env_local.flags.o))
override .SHELLFLAGS := $(env_local.flags)
else
.SHELLFLAGS := $(env_local.flags)
endif
ifeq (,$(env_local.out))
$(error .env.local was not read: scripts/env_local.sh is missing or broken, as it printed nothing)
endif
ifneq (OK,$(firstword $(env_local.out)))
ifeq (line,$(firstword $(env_local.out)))
$(error .env.local is not plain settings: $(env_local.out). It may hold only blank lines, $(env_local.hash) comments, and NAME=value lines with a plain = and an allowed value; see "The .env.local Format" in docs/local-development.md)
endif
$(error .env.local was not read: $(env_local.out))
endif
override env_local.pairs := $(wordlist 2,$(words $(env_local.out)),$(env_local.out))
override env_local.names := $(foreach env_local.p,$(env_local.pairs),$(firstword $(subst =, ,$(env_local.p))))
# Before any assignment, refuse a word that is not NAME=value, and a name that
# holds a character other than letters, digits and _, that the loader refuses
# whatever its origin (env_local.reserved: names make reserves, directive
# words and the variables GNU make defines by default, the same list as
# reserved_name in scripts/env_local.sh, with % for *), or that the Makefile
# itself defines (origin file or override), such as shq. The loader refuses
# the first two already; this covers a broken or edited script.
ifneq ($(words $(env_local.pairs)),$(words $(foreach env_local.p,$(env_local.pairs),$(filter $(firstword $(subst =, ,$(env_local.p)))=%,$(env_local.p)))))
$(error .env.local was not read: the loader printed a word that is not NAME=value)
endif
override env_local.idchars := A B C D E F G H I J K L M N O P Q R S T U V W X Y Z a b c d e f g h i j k l m n o p q r s t u v w x y z 0 1 2 3 4 5 6 7 8 9 _
override env_local.strip = $(if $2,$(call env_local.strip,$(subst $(firstword $2),,$1),$(wordlist 2,$(words $2),$2)),$1)
override env_local.reserved := MAKE% MFLAGS GNUMAKEFLAGS SHELL VPATH GPATH CURDIR SUFFIXES include sinclude override export unexport define endef undefine ifdef ifndef ifeq ifneq else endif vpath private load AR ARFLAGS AS CC CO COFLAGS CPP CTANGLE CWEAVE CXX F77 F77FLAGS FC GET GNUMAKE LD LEX LINT M2C OBJC OUTPUT_OPTION PC RM TANGLE TEX TEXI2DVI WEAVE YACC
override env_local.bad := $(strip \
  $(foreach env_local.n,$(env_local.names),$(if $(call env_local.strip,$(env_local.n),$(env_local.idchars)),$(env_local.n))) \
  $(filter $(env_local.reserved),$(env_local.names)) \
  $(foreach env_local.n,$(env_local.names),$(if $(filter file override,$(firstword $(origin $(env_local.n)))),$(env_local.n))))
ifneq (,$(env_local.bad))
$(error .env.local was not read: the loader named something that is not a setting: $(sort $(env_local.bad)))
endif
ifneq ($(words $(env_local.names)),$(words $(sort $(env_local.names))))
$(error .env.local was not read: the loader named a setting twice)
endif
override env_local.value = $(subst %25,%,$(subst %20, ,$(patsubst $1=%,%,$(filter $1=%,$(env_local.pairs)))))
# Decode every value first, then assign each name from its decoded copy. The
# text that $(eval ...) parses holds a checked name and never a value, and make
# uses a function's result as text without expanding it again. The settings
# themselves are plain assignments, so a command-line value still wins.
$(foreach env_local.n,$(env_local.names),$(eval override env_local.v.$(env_local.n) := $$(call env_local.value,$(env_local.n))))
$(foreach env_local.n,$(env_local.names),$(eval $(env_local.n) := $$(env_local.v.$(env_local.n))))
# Export only the names .env.local sets. export of an undefined name would put
# it in the environment as an empty string, and this line must never become a
# bare export, which exports every make variable.
ifneq (,$(env_local.names))
export $(env_local.names)
endif
# Tells a recursive make that this make loaded .env.local (see env_local.cmd).
override ENV_LOCAL_LOADED := 1
export ENV_LOCAL_LOADED
endif

EXTERNAL_DATA_ROOT ?= $(PROJECT_EXTERNAL_DATA_ROOT)
PROJECT_RELATED_REPOS ?=
GIT_CLEANUP ?= scripts/git_cleanup.sh
GIT_CLEANUP_ARGS ?=
WORKTREE_SETUP ?= scripts/worktree_setup.sh
LINT_SKIP ?=
LINT_SHELLCHECK ?= shellcheck
LINT_RUFF ?= ruff
SSOT_CHECK ?= scripts/ssot_check.py
SSOT_CHECK_ARGS ?=
RUN_PYTEST ?= scripts/run_pytest.sh
MERGE_CHECK ?= scripts/check_merge_ready.py
PR ?=
ALLOW_BEHIND ?=
PYTEST_WORKERS ?= 4
PYTEST_ARGS ?=

.PHONY: help setup setup-data setup-related-repos install dev build test lint format clean git-cleanup check-git-cleanup
.PHONY: post-image-assets check-post-image-assets check-lint worktree-setup check-worktree-setup check-env-local check-ssot
.PHONY: pytest pytest-all check-pytest post-lint check-post-lint merge-check check-merge-check

help:
	@echo "Available commands:"
	@echo "  make setup    - Prepare local machine-specific configuration"
	@echo "  make worktree-setup - In a new git worktree: copy .env.local from the main worktree"
	@echo "                 (never overwrites), then run make setup"
	@echo "  make install  - Install project dependencies"
	@echo "  make dev      - Start local preview or development server"
	@echo "  make build    - Build or render the project"
	@echo "  make test     - Run the self-tests below and make pytest"
	@echo "  make pytest   - Routine pytest run: skips tests marked slow; PYTEST_WORKERS=<n> xdist workers"
	@echo "                 (default 4; one process without pytest-xdist); PYTEST_ARGS='<args>' passes more"
	@echo "  make pytest-all - Full pytest run, slow tests included; run before a merge or release"
	@echo "  make lint     - Run shellcheck and ruff on tracked scripts (a missing tool is skipped;"
	@echo "                 LINT_SKIP='shellcheck ruff' skips installed ones)"
	@echo "  make format   - Apply formatting"
	@echo "  make clean    - Remove generated artifacts"
	@echo "  make git-cleanup - Dry run: list local worktrees and branches already in origin/main"
	@echo "                     (GIT_CLEANUP_ARGS=--execute deletes them;"
	@echo "                     GIT_CLEANUP_ARGS='--base origin/master' compares with another branch)"
	@echo "  make post-image-assets IMAGE_REF=<name> IMAGES='<files>'"
	@echo "                 - Push images to refs/assets/<name> and print comment Markdown"
	@echo "  make check-post-image-assets - Self-test scripts/post_image_assets.sh"
	@echo "  make post-lint FILE=<path> KIND=comment|pr|issue|title [CLOSES=1] [NO_STATUS=1]"
	@echo "                 - Check an issue, pull request, or comment draft, or a title, before posting"
	@echo "  make check-post-lint - Self-test scripts/check_post_body.py and scripts/post_lint_hook.py"
	@echo "  make check-lint - Self-test scripts/lint.sh"
	@echo "  make check-worktree-setup - Self-test scripts/worktree_setup.sh"
	@echo "  make check-pytest - Self-test scripts/run_pytest.sh"
	@echo "  make check-env-local - Self-test scripts/env_local.sh, the .env.local loader"
	@echo "  make check-ssot - Self-test scripts/ssot_check.py, then check that instructions have one"
	@echo "                    canonical home (config: ssot.toml; SSOT_CHECK_ARGS=--all lists review-only findings)"
	@echo "  make merge-check PR=<n> - Before merging: the latest review record is at the head with verdict"
	@echo "                    merge and a test line passed at the head, and the branch contains its base"
	@echo "                    (ALLOW_BEHIND=1 accepts one behind it)"
	@echo "  make check-merge-check - Self-test scripts/check_merge_ready.py with a stub gh"

setup: setup-data setup-related-repos
	@echo "Add project-specific setup checks"

# Prepare a linked git worktree (such as a Claude Code worktree under
# .claude/worktrees/): copy the ignored .env.local from the main worktree when
# this one has none, then run setup in a fresh make so it reads the copied file.
# See docs/local-development.md ("Working in a Git Worktree").
worktree-setup:
	@bash "$(WORKTREE_SETUP)"
	@$(MAKE) --no-print-directory setup

check-worktree-setup:
	@bash "$(WORKTREE_SETUP)" --self-test

setup-data:
	@bash "$(WORKTREE_SETUP)" --hint
	@root=$(call shq,$(EXTERNAL_DATA_ROOT)); \
	if [ -n "$$root" ]; then \
		if [ ! -d "$$root" ]; then \
			echo "ERROR: external data root not found: $$root"; \
			exit 1; \
		fi; \
		if [ -L _data ]; then \
			current=$$(readlink _data); \
			if [ "$$current" != "$$root" ]; then \
				echo "Updating stale _data/ symlink: $$current -> $$root"; \
				rm _data && ln -s "$$root" _data; \
			fi; \
		elif [ -e _data ]; then \
			echo "ERROR: '_data' exists and is not a symlink. Move it manually before re-running 'make setup'."; \
			exit 1; \
		else \
			echo "Creating _data/ symlink -> $$root"; \
			ln -s "$$root" _data; \
		fi; \
		echo "OK: _data/ -> $$(readlink _data)"; \
	else \
		echo "PROJECT_EXTERNAL_DATA_ROOT not set; skipping _data/ symlink setup"; \
	fi

setup-related-repos:
	@repos=$(call shq,$(PROJECT_RELATED_REPOS)); \
	if [ -n "$$repos" ]; then \
		mkdir -p _repos; \
		set -f; \
		for spec in $$repos; do \
			name=$${spec%%:*}; \
			var=$${spec#*:}; \
			if [ "$$name" = "$$spec" ] || [ -z "$$name" ] || [ -z "$$var" ]; then \
				echo "ERROR: invalid PROJECT_RELATED_REPOS entry '$$spec'. Use link-name:ENV_VAR."; \
				exit 1; \
			fi; \
			case "$$var" in \
				[0-9]*|*[!A-Za-z0-9_]*) \
					echo "ERROR: invalid environment variable name '$$var' in PROJECT_RELATED_REPOS."; \
					exit 1; \
					;; \
			esac; \
			case "$$name" in \
				*/*|.*|*:*) \
					echo "ERROR: invalid _repos link name '$$name'. Use a plain directory name."; \
					exit 1; \
					;; \
			esac; \
			target="$${!var}"; \
			if [ -z "$$target" ]; then \
				echo "ERROR: $$var is not set for related repository '$$name'."; \
				exit 1; \
			fi; \
			if [ ! -d "$$target" ]; then \
				echo "ERROR: related repository target not found for $$name: $$target"; \
				exit 1; \
			fi; \
			link="_repos/$$name"; \
			if [ -L "$$link" ]; then \
				current=$$(readlink "$$link"); \
				if [ "$$current" != "$$target" ]; then \
					echo "Updating stale $$link symlink: $$current -> $$target"; \
					rm "$$link" && ln -s "$$target" "$$link"; \
				fi; \
			elif [ -e "$$link" ]; then \
				echo "ERROR: '$$link' exists and is not a symlink. Move it manually before re-running 'make setup'."; \
				exit 1; \
			else \
				echo "Creating $$link -> $$target"; \
				ln -s "$$target" "$$link"; \
			fi; \
			echo "OK: $$link -> $$(readlink "$$link")"; \
		done; \
	else \
		echo "PROJECT_RELATED_REPOS not set; skipping _repos/ symlink setup"; \
	fi

install:
	@echo "Replace with project-specific dependency installation"

dev:
	@echo "Replace with project-specific development server command"

build:
	@echo "Replace with project-specific build or render command"

test: lint check-git-cleanup check-post-image-assets check-post-lint check-lint check-worktree-setup check-env-local check-ssot check-merge-check check-pytest pytest
	@echo "Replace with project-specific test command"

# Routine and full pytest runs. scripts/run_pytest.sh adds -m "not slow" to the
# routine run, adds -n $(PYTEST_WORKERS) --dist loadfile when pytest-xdist is
# installed, and skips with a SKIP line when tests/ has no test files; with test
# files, a missing pytest fails. See "Keeping the Test Suite Fast" in
# docs/testing-guide.md.
pytest:
	@PROJECT_PYTHON=$(call shq,$(PROJECT_PYTHON)) PYTEST_WORKERS=$(call shq,$(PYTEST_WORKERS)) bash "$(RUN_PYTEST)" $(PYTEST_ARGS)

pytest-all:
	@PROJECT_PYTHON=$(call shq,$(PROJECT_PYTHON)) PYTEST_WORKERS=$(call shq,$(PYTEST_WORKERS)) bash "$(RUN_PYTEST)" --all $(PYTEST_ARGS)

check-pytest:
	@PROJECT_PYTHON=$(call shq,$(PROJECT_PYTHON)) bash "$(RUN_PYTEST)" --self-test

lint:
	@LINT_SKIP=$(call shq,$(LINT_SKIP)) LINT_SHELLCHECK=$(call shq,$(LINT_SHELLCHECK)) LINT_RUFF=$(call shq,$(LINT_RUFF)) bash scripts/lint.sh

check-lint:
	@LINT_SHELLCHECK=$(call shq,$(LINT_SHELLCHECK)) LINT_RUFF=$(call shq,$(LINT_RUFF)) bash scripts/lint.sh --self-test

# The make that runs this Makefile, for the self-test's make checks, so that
# gmake check-env-local tests gmake. A := copy, because a recipe line that
# names $(MAKE) runs even under make -n.
MAKE_SELF := $(MAKE)
check-env-local:
	@ENV_LOCAL_MAKE=$(call shq,$(MAKE_SELF)) bash scripts/env_local.sh --self-test

format:
	@echo "Replace with project-specific format command"

clean:
	@echo "Replace with project-specific cleanup command"

git-cleanup:
	@bash "$(GIT_CLEANUP)" $(GIT_CLEANUP_ARGS)
ifeq (,$(findstring --execute,$(GIT_CLEANUP_ARGS)))
	@echo ""
	@echo "To delete what is marked DELETE:  make git-cleanup GIT_CLEANUP_ARGS='$(strip $(GIT_CLEANUP_ARGS) --execute)'"
	@echo "To also drop unmerged branches:   make git-cleanup GIT_CLEANUP_ARGS='$(strip $(GIT_CLEANUP_ARGS) --execute --include-unmerged)'"
endif

check-git-cleanup:
	@bash "$(GIT_CLEANUP)" --self-test

POST_IMAGE_ASSETS ?= scripts/post_image_assets.sh
POST_IMAGE_ASSETS_ARGS ?=
IMAGE_REF ?=
IMAGES ?=

# IMAGES usually holds $(PROJECT_EXTERNAL_DATA_ROOT), a path from .env.local
# that may contain spaces, quotes or backticks. The root is swapped for a token
# while make splits IMAGES into files, then put back, and each file is quoted
# with shq.
IMAGES_ROOT_TOKEN = @@PROJECT_EXTERNAL_DATA_ROOT@@
IMAGES_WORDS = $(if $(PROJECT_EXTERNAL_DATA_ROOT),$(subst $(PROJECT_EXTERNAL_DATA_ROOT),$(IMAGES_ROOT_TOKEN),$(IMAGES)),$(IMAGES))

post-image-assets:
ifeq (,$(and $(strip $(IMAGE_REF)),$(strip $(IMAGES))))
	@echo "Usage: make post-image-assets IMAGE_REF=<name> IMAGES='<file> [<file> ...]' [POST_IMAGE_ASSETS_ARGS=--dry-run]"
	@exit 2
else
	@bash "$(POST_IMAGE_ASSETS)" $(POST_IMAGE_ASSETS_ARGS) $(call shq,$(IMAGE_REF)) $(foreach f,$(IMAGES_WORDS),$(call shq,$(subst $(IMAGES_ROOT_TOKEN),$(PROJECT_EXTERNAL_DATA_ROOT),$(f))))
endif

check-post-image-assets:
	@bash "$(POST_IMAGE_ASSETS)" --self-test

POST_LINT ?= scripts/check_post_body.py
FILE ?=
KIND ?=
CLOSES ?=
NO_STATUS ?=

# Check an issue, pull request, or comment draft before posting it. The script
# reads POST_LINT_PRIVATE_NAMES, which make exports from .env.local. See
# "Posting From the Command Line" in docs/issue-comments.md.
post-lint:
ifeq (,$(and $(strip $(FILE)),$(strip $(KIND))))
	@echo "Usage: make post-lint FILE=<path> KIND=comment|pr|issue|title [CLOSES=1] [NO_STATUS=1]"
	@exit 2
else
	@python3 "$(POST_LINT)" $(call shq,$(FILE)) --kind $(call shq,$(KIND)) $(if $(filter 1,$(strip $(CLOSES))),--closes) $(if $(filter 1,$(strip $(NO_STATUS))),--no-status)
endif

check-post-lint:
	@python3 "$(POST_LINT)" --self-test

# Single-source-of-truth check for instructions: duplicated or restated rules,
# pointers to missing sections, and (with SSOT_MEMORY_DIR set) agent memory
# notes. See "One Source for Each Instruction" in docs/agent-instructions.md.
check-ssot:
	@python3 "$(SSOT_CHECK)" --test
	@python3 "$(SSOT_CHECK)" $(SSOT_CHECK_ARGS)

# Merge readiness: reads the pull request and its compare result with gh and
# changes nothing. ALLOW_BEHIND=1 accepts a branch behind its base. See
# "Merging Pull Requests" in docs/manager-agent.md.
merge-check:
ifeq (,$(strip $(PR)))
	@echo "Usage: make merge-check PR=<n> [ALLOW_BEHIND=1]"
	@exit 2
else
	@python3 "$(MERGE_CHECK)" --pr $(call shq,$(strip $(PR))) $(if $(filter 1,$(ALLOW_BEHIND)),--allow-behind)
endif

check-merge-check:
	@python3 "$(MERGE_CHECK)" --self-test

SHELL := /bin/bash

# shq quotes $1 as one shell word: it wraps the value in single quotes, writes
# each ' as '\'' and each newline as $'\n'. Pass every setting that a recipe
# uses through it, such as root=$(call shq,$(EXTERNAL_DATA_ROOT)), and then use
# "$$root" in the shell.
define SHQ_NEWLINE


endef
shq = '$(subst $(SHQ_NEWLINE),'$$'\n'',$(subst ','\'',$1))'

# .env.local guard. git ignores .env.local, so nobody reviews it, yet make reads
# it as make code and exports its variables to every recipe. Before including
# it, scripts/env_local.sh checks that it holds only blank lines,
# comments, and NAME=value settings with values in the allowed character set.
# Anything else stops every target, dry runs included. A setting whose name
# .env.local.example does not list, such as one a newer branch added, is left
# out with a warning: the script writes a copy of .env.local with those lines
# blanked, and make includes the copy and deletes it. See "The .env.local
# Format" in docs/local-development.md.
# Only stdout is the verdict: a warning bash prints to stderr shows on the
# terminal and does not decide it. BASH_ENV and SHELLOPTS are dropped so the
# caller's shell setup cannot change the check or trace values in it.
# make runs from the repository root and reads .env.local from the current
# directory. The script and .env.local.example come from the Makefile's
# directory. When that path has a space, as with make -f '/a b/Makefile',
# MAKEFILE_LIST is several words. It may also start with makefiles read
# earlier, from MAKEFILES or a wrapper that includes this one. So the path is
# the longest tail of MAKEFILE_LIST, as written with its spaces, that starts
# after a space and names a file.
override ENV_LOCAL_GUARD_DIR := $(dir $(lastword $(MAKEFILE_LIST)))
ifneq (1,$(words $(MAKEFILE_LIST)))
override ENV_LOCAL_GUARD_DIR := $(or $(shell f=$(call shq,$(MAKEFILE_LIST)); while [ ! -f "$$f" ] && [[ $$f == *" "* ]]; do f="$${f#* }"; done; [ -f "$$f" ] && printf '%s/' "$$(dirname -- "$$f")"),$(ENV_LOCAL_GUARD_DIR))
endif
override ENV_LOCAL_GUARD_HASH := \#
ifneq (,$(wildcard .env.local))
override ENV_LOCAL_GUARD_OUT := $(shell env -u BASH_ENV -u SHELLOPTS -u BASHOPTS ENV_LOCAL_QUIET=$(if $(filter-out 0,$(MAKELEVEL)),1) /bin/bash $(call shq,$(ENV_LOCAL_GUARD_DIR)scripts/env_local.sh) --copy .env.local $(call shq,$(ENV_LOCAL_GUARD_DIR).env.local.example))
ifeq (,$(ENV_LOCAL_GUARD_OUT))
$(error .env.local was not checked: scripts/env_local.sh is missing or broken, as it printed nothing)
endif
ifeq (OK,$(ENV_LOCAL_GUARD_OUT))
# Not atomic with the check, on purpose: who can edit .env.local can edit this.
include .env.local
else
ifeq (UNLISTED,$(firstword $(ENV_LOCAL_GUARD_OUT)))
# The copy is included and deleted only when it is what the script writes: a
# regular file of yours, not a symlink, that mktemp named env_local.XXXXXX in
# $TMPDIR or /tmp. Anything else, as from a broken or edited script, stops make
# before it includes or deletes the named file.
override ENV_LOCAL_GUARD_COPY := $(shell f=$(call shq,$(word 2,$(ENV_LOCAL_GUARD_OUT))); d="$${f%/*}"; [[ $$f =~ ^/[A-Za-z0-9_./-]+/env_local\.[A-Za-z0-9]{6}$$ ]] && { [ "$$d" = "$${TMPDIR:-/tmp}" ] || [ "$$d" = /tmp ]; } && [ -f "$$f" ] && [ ! -L "$$f" ] && [ -O "$$f" ] && printf '%s' "$$f")
ifeq (,$(ENV_LOCAL_GUARD_COPY))
$(error .env.local was not checked: the check script did not name a copy it writes: $(ENV_LOCAL_GUARD_OUT))
endif
$(warning warning: .env.local.example does not list the names on these .env.local lines, so make leaves them out: $(wordlist 3,$(words $(ENV_LOCAL_GUARD_OUT)),$(ENV_LOCAL_GUARD_OUT)). They may belong to a newer branch; see "The .env.local Format" in docs/local-development.md)
# -include: the copy is deleted next, and make would otherwise stop when it
# looks for a rule to remake an included file that no longer exists.
-include $(ENV_LOCAL_GUARD_COPY)
override ENV_LOCAL_GUARD_RM := $(shell rm -f -- $(call shq,$(ENV_LOCAL_GUARD_COPY)))
else
ifeq (line,$(firstword $(ENV_LOCAL_GUARD_OUT)))
$(error .env.local is not plain settings: $(ENV_LOCAL_GUARD_OUT). It may hold only blank lines, $(ENV_LOCAL_GUARD_HASH) comments, and NAME=value lines with a plain = and an allowed value; see "The .env.local Format" in docs/local-development.md)
endif
$(error .env.local was not checked: $(ENV_LOCAL_GUARD_OUT))
endif
endif
export
endif
unexport SHQ_NEWLINE shq ENV_LOCAL_GUARD_DIR ENV_LOCAL_GUARD_HASH ENV_LOCAL_GUARD_OUT ENV_LOCAL_GUARD_COPY ENV_LOCAL_GUARD_RM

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
	@echo "  make check-env-local - Self-test scripts/env_local.sh, the .env.local guard"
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
unexport MAKE_SELF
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
unexport IMAGES_ROOT_TOKEN IMAGES_WORDS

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

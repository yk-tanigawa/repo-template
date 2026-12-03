SHELL := /bin/bash

ifneq (,$(wildcard .env.local))
include .env.local
export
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

.PHONY: help setup setup-data setup-related-repos install dev build test lint format clean git-cleanup check-git-cleanup
.PHONY: post-image-assets check-post-image-assets check-lint worktree-setup check-worktree-setup check-ssot

help:
	@echo "Available commands:"
	@echo "  make setup    - Prepare local machine-specific configuration"
	@echo "  make worktree-setup - In a new git worktree: copy .env.local from the main worktree"
	@echo "                 (never overwrites), then run make setup"
	@echo "  make install  - Install project dependencies"
	@echo "  make dev      - Start local preview or development server"
	@echo "  make build    - Build or render the project"
	@echo "  make test     - Run tests"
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
	@echo "  make check-lint - Self-test scripts/lint.sh"
	@echo "  make check-worktree-setup - Self-test scripts/worktree_setup.sh"
	@echo "  make check-ssot - Self-test scripts/ssot_check.py, then check that instructions have one"
	@echo "                    canonical home (config: ssot.toml; SSOT_CHECK_ARGS=--all lists review-only findings)"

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
	@if [ -n "$(EXTERNAL_DATA_ROOT)" ]; then \
		if [ ! -d "$(EXTERNAL_DATA_ROOT)" ]; then \
			echo "ERROR: external data root not found: $(EXTERNAL_DATA_ROOT)"; \
			exit 1; \
		fi; \
		if [ -L _data ]; then \
			current=$$(readlink _data); \
			if [ "$$current" != "$(EXTERNAL_DATA_ROOT)" ]; then \
				echo "Updating stale _data/ symlink: $$current -> $(EXTERNAL_DATA_ROOT)"; \
				rm _data && ln -s "$(EXTERNAL_DATA_ROOT)" _data; \
			fi; \
		elif [ -e _data ]; then \
			echo "ERROR: '_data' exists and is not a symlink. Move it manually before re-running 'make setup'."; \
			exit 1; \
		else \
			echo "Creating _data/ symlink -> $(EXTERNAL_DATA_ROOT)"; \
			ln -s "$(EXTERNAL_DATA_ROOT)" _data; \
		fi; \
		echo "OK: _data/ -> $$(readlink _data)"; \
	else \
		echo "PROJECT_EXTERNAL_DATA_ROOT not set; skipping _data/ symlink setup"; \
	fi

setup-related-repos:
	@if [ -n "$(PROJECT_RELATED_REPOS)" ]; then \
		mkdir -p _repos; \
		for spec in $(PROJECT_RELATED_REPOS); do \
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

test: lint check-git-cleanup check-post-image-assets check-lint check-worktree-setup check-ssot
	@echo "Replace with project-specific test command"

lint:
	@LINT_SKIP="$(LINT_SKIP)" LINT_SHELLCHECK="$(LINT_SHELLCHECK)" LINT_RUFF="$(LINT_RUFF)" bash scripts/lint.sh

check-lint:
	@LINT_SHELLCHECK="$(LINT_SHELLCHECK)" LINT_RUFF="$(LINT_RUFF)" bash scripts/lint.sh --self-test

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

post-image-assets:
	@if [ -z "$(IMAGE_REF)" ] || [ -z "$(IMAGES)" ]; then \
		echo "Usage: make post-image-assets IMAGE_REF=<name> IMAGES='<file> [<file> ...]' [POST_IMAGE_ASSETS_ARGS=--dry-run]"; \
		exit 2; \
	fi
	@bash "$(POST_IMAGE_ASSETS)" $(POST_IMAGE_ASSETS_ARGS) "$(IMAGE_REF)" $(IMAGES)

check-post-image-assets:
	@bash "$(POST_IMAGE_ASSETS)" --self-test

# Single-source-of-truth check for instructions: duplicated or restated rules,
# pointers to missing sections, and (with SSOT_MEMORY_DIR set) agent memory
# notes. See "One Source for Each Instruction" in docs/agent-instructions.md.
check-ssot:
	@python3 "$(SSOT_CHECK)" --test
	@python3 "$(SSOT_CHECK)" $(SSOT_CHECK_ARGS)

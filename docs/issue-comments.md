# Issue Comments

This document describes how to write an issue body, progress comments on an issue, review comments and replies to them on an issue or pull request, and reports to other repositories, in GitHub or a similar tracker. It applies to people and agents. The goal is that anyone can tell where an issue stands by reading its latest comment.

## Status Words

Many trackers record only whether an issue is open or closed. Record a finer status on the first line of each progress comment, or, in a comment written with an agent, on the line right after the agent line ("Comments Written With an Agent"). Use one of these words:

| Status | Meaning |
| --- | --- |
| `todo` | The work is agreed and actionable. Nobody has started it. |
| `in_progress` | Someone is actively working on it. Name that person. |
| `in_review` | The work waits on a named person's review, decision, or approval. A request to nobody in particular does not count. |
| `blocked` | The work cannot continue until something specific changes. Name the blocker and who must act. Link the blocking issue if there is one. |
| `done` | The work is complete and needs no follow-up. Close the issue in the same step. |

A `done` comment lists no follow-up work. If follow-up remains, keep a status other than `done`. You can also open a new issue for the follow-up, link it, and then close the original issue.

An adopting project may rename these words or map them to tracker labels. If it does, it updates the table in this file so the table stays the single source of truth.

## Comment Format

Start with a status line, right after the agent line in a comment written with an agent. It holds the status word and a brief reason. For `in_progress`, `in_review`, and `blocked`, it also names who acts next.

Follow the status line with short bullets for what is done, what remains, what blocks progress, and the next action with its owner. Omit any bullet that would be empty. Every progress comment states the next action and its owner.

Example:

```markdown
in_review: waiting on @owner to approve the new build step.

- Done: added a `make lint` target and documented it in `docs/local-development.md` (#123).
- Remaining: run the lint target in CI after approval.
- Next: @owner reviews #123.
```

## Content Rules

- Refer to issues and pull requests as `#N`. Refer to files by repository-relative path.
- Report only what changed since the last comment.
- Put long logs or output in a file, gist, or CI run, and link to it.
- Do not repeat a `blocked` comment when nothing has changed. Comment again only when there is new information, such as a reply, a status change, or the blocker clearing.
- Follow "Reporting What Was Done" in `docs/integrity.md` for claims about completed work.

## Issue Body and Comments

The issue body holds the current plan. When the plan changes, edit the body and add a comment that says what changed in it. Comments record progress and decisions over time.

A change request for code in an open pull request goes on that pull request as a comment, and the reply names the commits where the change landed. The spec or tracking issue gets plan-level decisions and status.

## Design Issues and Decisions

A new feature that needs the maintainer's design calls starts as a design issue. Its body gives the problem, the design, the tests, and the numbered calls the maintainer has to make, each with a recommendation. When the design widens what an agent may read or post, the body says so up front. Building starts only after the maintainer approves the design on the issue, with one issue per plan step.

Any other plan that needs the maintainer's calls is also posted as an issue, and the answers are recorded as a comment on it. Decisions made in a chat are not discoverable later; decisions on the issue are.

## When a Pull Request Merges

After a pull request merges, update each issue it resolves or works toward, so the issue shows the outcome without anyone opening the pull request.

1. **Confirm the merge and test the default branch.** Fetch, and confirm that every commit of the pull request is on the default branch, for example with `git merge-base --is-ancestor <sha> origin/HEAD` for each commit (`origin/HEAD` points to the remote's default branch). A squash or rebase merge makes new commits, so for those, compare the changes instead. Then run `make test SSOT_MEMORY_DIR=` on an up-to-date checkout of the default branch, so that your own memory notes do not decide the result (see "Agent memory" in `docs/agent-instructions.md`). If it fails, the status is not `done`, and the comment says what failed.
2. **Check the issue's state**, for example with `gh issue view <N> --json state`. A closing keyword such as `Closes #N` in the pull request description closes the issue when the pull request merges into the default branch, so the issue may already be closed.
3. **Comment.** Post a short comment that names the merged pull request and what it did, with a status line as in "Comment Format". Use `done` only when the pull request fully resolves the issue.
4. **Edit the body.** Where the issue body carries a status, checklist, or plan that the merge made out of date, edit it (see "Issue Body and Comments").
5. **Close the issue** when the pull request fully resolves it and it is still open.

When the pull request resolves only part of the issue, leave the issue open. The comment uses a status other than `done`, says what is left, and names who owns the next step.

Do not close an issue the person asked to keep open. Ask before closing an issue that someone else filed in a repository that belongs to another person.

Example:

```markdown
done: #123 merged and added the `make lint` target this issue asked for.
```

## Review Findings

Each finding in a review of someone else's pull request says whether it is required or FYI only. The author then knows when no action is expected.

## Replying to Review Comments

When a reviewer comments on an issue or pull request and someone takes the work on, reply in two steps, so the reviewer can tell at a glance that the comment has been seen, and then what came of it.

1. **Acknowledge when you start.** Post a short reply in the same thread before doing the work. Say what you are doing, and that the reply will be replaced with the result:

   ```markdown
   On it: checking the cited paper's Methods for how the cutoff was chosen. I'll replace this comment with the result.
   ```

2. **Replace the acknowledgement with the result.** When the work is pushed, edit that same comment rather than posting a new one. The thread then holds one reply per review comment. The finished reply states:
   - what changed, with the commit and the file;
   - the evidence, such as a source quoted, a test run, or a job ID;
   - what was not done, and any new issue opened for it, linked as `#N`;
   - any decision left to the reviewer.

3. **Update the description.** A pull request's description, like an issue body, is the current state. Edit the description with what the review changed, for example in an "Update after review" section that names the commits. Keep the rest of the description accurate, such as counts or file names that the change made stale.

### Editing a Comment From the Command Line

Take the comment's ID from its URL (`#issuecomment-<ID>`), write the reply to a local file, and run:

```bash
gh api -X PATCH repos/<owner>/<repo>/issues/comments/<ID> -F body=@reply.md
```

Keep the reply file outside tracked paths, or delete it after use.

### Public Repositories

In a public repository, follow "References Involving a Private Repository" in `docs/writing-guide.md`. Do not cite issues, pull requests, commits, or files from a private repository in a reply, even when the work was motivated there.

## Posting From the Command Line

An agent that posts an issue, a pull request, or a comment with `gh` writes the body to a file, checks the file, and then posts that same file:

1. Write the body to a file outside tracked paths, such as the task's scratch folder.
2. Run `make post-lint FILE=<file> KIND=comment|pr|issue`. Add `CLOSES=1` when the post closes an issue, and `NO_STATUS=1` for a comment that is not a progress comment (see below). A pull request body with a GitHub closing keyword, such as `Fixes #4`, is checked as closing without `CLOSES=1`. To check a title, write it to a file and use `KIND=title`. Fix each finding and run it again until it passes.
3. Post the file in a separate command: `gh issue comment <N> --body-file <file>`, `gh issue create --body-file <file>`, `gh pr create --body-file <file>`, `gh pr edit <N> --body-file <file>`, or `gh api ... -F body=@<file>` to edit a comment ("Editing a Comment From the Command Line"). A body passed inline with `--body` is not the file that was checked.

Each finding prints its line number and the section that states its rule:

| Check | What it flags | Section |
| --- | --- | --- |
| `agent-line` | a comment whose first line does not say that an agent wrote it | "Comments Written With an Agent" |
| `status-word` | a comment whose line right after the agent line does not start with a word from the table in "Status Words" | "Status Words" |
| `follow-up` | in a post that closes an issue, or a comment whose status is `done`, a line that names follow-up work, such as a "Remaining:" bullet, without a link to an issue (`#N`, `owner/repo#N`, or an issue or pull request URL) | "Status Words" |
| `private-name` | a name listed in `POST_LINT_PRIVATE_NAMES`, also in a title | "References Involving a Private Repository" in `docs/writing-guide.md` |
| `local-path` | an absolute path into a home folder, such as `/Users/<name>/` or a `file://` URL to one, or into a macOS temporary folder, also in a title | "Links and Paths" in `docs/writing-guide.md`; "Content Rules" |

**Comments that are not progress comments.** A reply to a review comment, a review finding, an image post, or a decision record needs no status word. Pass `NO_STATUS=1`, or add the line `<!-- post-lint: no-status -->` to the body. GitHub does not show that line, and the hook below reads it, since the hook cannot pass `NO_STATUS=1`.

**Private repository names.** Tracked files cannot name private repositories, so the names come from `POST_LINT_PRIVATE_NAMES` in `.env.local`: the private repositories that posts from this checkout must not name, as `owner/repo` or `repo`, separated by spaces. Leave out the repository itself and any name that a recorded exemption covers ("Exemptions" in `docs/writing-guide.md`). With no names set, the check is skipped, and the output says so in a `note:` line.

**Limits.** The checks are heuristics. The follow-up check looks for words such as "follow-up", "left for", and "deferred", and misses other wording. The path check knows only common home and temporary folders. A clean run does not replace reading the draft, and the approval step in "Before Posting or Pushing Text That Involves a Private Repository" in `docs/writing-guide.md` still applies.

In Claude Code, the optional post-lint hook runs this check on the body files and titles of `gh` posts and blocks inline bodies and comments. See "Post-Lint Hook" in `docs/local-development.md`.

## Reports to Other Repositories

An issue or pull request in another repository, such as a bug report to an upstream project, is written for that project's readers:

- Leave out internal details: internal module names, cluster or file-system paths, job IDs, and host names.
- Open with thanks, and say briefly who is reporting, without naming private projects or internal work.
- Put version details in a footer.
- Draft it separately from any internal issue about the same problem.

Before posting, follow "References Involving a Private Repository" in `docs/writing-guide.md`.

## Images in Issues and Pull Requests

Screenshots, plots, and rendered pages often say more than a description. A person can drag an image into the comment box on GitHub, but GitHub's API cannot attach files to a comment, so an agent working from the command line cannot do that. Use `scripts/post_image_assets.sh` instead, through `make`:

```bash
make post-image-assets IMAGE_REF=pr-42/before-after IMAGES='$(PROJECT_EXTERNAL_DATA_ROOT)/screenshots/before.png $(PROJECT_EXTERNAL_DATA_ROOT)/screenshots/after.png'
```

`make` fills in `$(PROJECT_EXTERNAL_DATA_ROOT)` from `.env.local` and passes each file to the script as one quoted word, so a root with spaces, quotes or parentheses works. Keep the single quotes, so the shell passes it through unchanged. A file name of its own must not contain spaces, because `make` splits `IMAGES` at spaces.

- **How it works.** The script commits the images on their own, in a commit with no parent, and pushes it to `refs/assets/<IMAGE_REF>`. A normal `git clone` fetches only branches and tags, so the images never enlarge clones or appear on any branch. The ref keeps the commit from being garbage collected, so the image links keep working.
- **What it prints.** Markdown for the comment. Each image links to the commit, followed by its source path written as `$PROJECT_EXTERNAL_DATA_ROOT/<relative path>`. Paste it into the comment and keep the source lines: if the images ever stop showing, that path finds the file to regenerate or post again. Say next to the images how they were made, such as the command, the commit, or the run.
- **Ref names.** Name the ref after the thread and the content, such as `pr-42/before-after` or `issue-17/coverage-plot`. The script refuses to overwrite an existing ref, so post a corrected image under a new name.
- **What it accepts.** PNG, JPEG, and GIF files with distinct base names, from under the root named by `--root-var` (default `PROJECT_EXTERNAL_DATA_ROOT`; see `docs/external-data-layout.md`). Images inside the repository do not need this script: a tracked image can be linked by its path on a branch. Add `POST_IMAGE_ASSETS_ARGS=--dry-run` to print the Markdown without pushing.
- **Who can see them.** The images are as visible as the repository. In a public repository anyone can open them, so check each image against `docs/privacy-guide.md` before posting: no individual-level data, personal information, or private paths. In a private repository, only people with access can see them.
- **Removing them.** `git push origin --delete refs/assets/<IMAGE_REF>` removes the images and breaks every comment that shows them. Deleting the ref does not guarantee that copies are gone, so check images before posting rather than relying on deletion to withdraw one.

## Comments Written With an Agent

When an agent posts a comment on a person's behalf, the comment starts with a line that says so, such as "Written with Claude Code". In a progress comment, the status line follows it directly ("Comment Format"). When the comment records that person's decisions, keep their decisions in a separate section from the agent's own notes.

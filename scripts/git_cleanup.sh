#!/usr/bin/env bash
# git_cleanup.sh — remove local git worktrees and branches whose work is already
# in the base branch (origin/main by default). A dry run by default: it prints
# what it would do and changes nothing. See docs/local-development.md
# ("Git Housekeeping").
#
# Usage:
#   scripts/git_cleanup.sh [REPO]                      dry run (REPO defaults to .)
#   scripts/git_cleanup.sh [REPO] --execute            delete what the dry run lists under DELETE
#   scripts/git_cleanup.sh [REPO] --execute --include-unmerged
#                                                      also delete the branches listed as unmerged
#   scripts/git_cleanup.sh --base REF ...              compare with REF, a remote-tracking
#                                                      branch such as origin/master
#   scripts/git_cleanup.sh --no-gh ...                 do not look up open PRs
#   scripts/git_cleanup.sh --recent-minutes N ...      keep worktrees changed in the last N
#                                                      minutes (default 60; 0 turns this off)
#   scripts/git_cleanup.sh --self-test                 run the fixture test
#
# The base is the first of: --base REF; the GIT_CLEANUP_BASE environment
# variable; origin/main; the branch that origin/HEAD points to (the remote's
# default branch). It must be a remote-tracking branch, and the script stops if
# none of these resolves. The first lines of the output name the base used.
# Below, "main" means the base's branch name, such as master for origin/master.
#
# A worktree or branch is deleted only when every commit on it is in the base,
# as an ancestor or as the same change applied again (git cherry), so a branch
# that was rebased before merging counts as merged. A squash merge does not: its
# branch is listed as unmerged. Never touched: the base branch (main), the main
# checkout and the checkout the script runs from, with their branches, branches
# with an open PR, worktrees with uncommitted changes, and locked worktrees.
# Remote branches are only listed, never deleted.
#
# A worktree that would be deleted is also kept while it is in use:
#   - in use by a job: one of your running or pending batch jobs runs from it
#     (its working directory, its batch script, or the script's --chdir or -wd
#     resolves into the worktree), or its job text names the worktree's path.
#     Slurm: one squeue call, and the script read from disk (scontrol write
#     batch_script when it cannot be), once for all the tasks of an array job
#     (squeue's %F), which a KEEP line names once with its task count. Grid
#     Engine: qstat. With neither, this check is skipped and the script says
#     so.
#   - in use by a process: one of your processes on this host has its working
#     directory in the worktree, or names it on its command line (/proc; on a
#     system without /proc, such as macOS, this check is skipped and the script
#     says so). Processes on other hosts are not seen.
#   - changed recently: the worktree directory, its index, HEAD or HEAD reflog
#     changed within --recent-minutes (default 60), as for a worktree a subagent
#     has just created.
# When the job list or the process list cannot be read, every clean, merged
# worktree is kept, with the reason. --execute runs the checks again right
# before it deletes each worktree or leftover directory; a job list identical
# to the previous one is not read again, and only new jobs' scripts are read.
# GIT_CLEANUP_SCHEDULER=slurm|sge|none overrides the scheduler detection,
# GIT_CLEANUP_PROC_ROOT the /proc it reads, and GIT_CLEANUP_DEBUG=1 prints
# what the job check reads (the self-test uses all three). The detection
# (auto) takes Slurm when squeue is on PATH, else Grid Engine when qstat is.
# A qstat that is not Grid Engine, such as that of PBS or Torque, does not
# print Grid Engine's job list, so while any job is listed, every clean,
# merged worktree is kept, with a note that names GIT_CLEANUP_SCHEDULER=none,
# which turns the check off. With no jobs, it prints nothing, which passes as
# an empty list.
#
# Leftover directories: directories directly under
# <main worktree>/.claude/worktrees/ that git does not list as worktrees, such
# as what a failed `git worktree remove` leaves. Each is listed as DELETE when
# nothing would be lost, else KEEP with up to 5 files git does not hold.
# Nothing is lost when every file outside __pycache__/ has content that git
# holds, or is identical to the same path in the main checkout (such as
# .env.local), every symlink matches the same path in the main checkout (such
# as _data) or is a tracked symlink, and a top-level .git file only points to a
# git dir. git holds a content when it is a blob in the history of a ref or of
# a worktree's HEAD that the run does not delete or list for deletion; the
# branches, remote branches and worktrees the run deletes or lists do not
# count (a KEEP line names them as what holds such a file), nor does a blob
# only `git add` wrote, the index of any worktree, an older stash, or a
# reflog. Files are hashed as they are on disk, without .gitattributes
# filters.
# Any other entry, or a failed or short hash-object, cat-file or rev-list run,
# keeps the directory. The in-use checks above apply, with "changed
# recently" meaning any file in it. --execute checks registration and content
# again right before it deletes each leftover, reading the refs again for each. When `git worktree remove` fails after
# git has unregistered the worktree, the same check runs on what is left and,
# if it passes, rm -rf finishes the job; if not, what is left and the
# worktree's branch are kept.
#
# Before --execute deletes anything, every branch name and tip SHA is written to
# <git dir>/cleanup-backups/, so `git branch <name> <sha>` restores a branch.
#
# Open PRs are looked up with the GitHub CLI (gh) on PATH. Without gh, or when
# gh is not logged in, the open-PR guard is off and the script says so.

set -euo pipefail

base=""         # the ref branches are compared with, such as origin/main; set by resolve_base
remote=""       # its remote, such as origin
main_branch=""  # its branch name on that remote, such as main; the local branch of this name is kept

# The comment block at the top of this file, without the shebang and the "# ".
usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; }

# Set base, remote and main_branch. $1 is the --base value and $2 the
# GIT_CLEANUP_BASE value; either may be empty. The base must be a remote-tracking
# branch, so that "merged" means merged on the remote.
resolve_base() {
    local want how full
    if [ -n "$1" ]; then
        want="$1" how="from --base"
    elif [ -n "$2" ]; then
        want="$2" how="from GIT_CLEANUP_BASE"
    elif git rev-parse -q --verify refs/remotes/origin/main >/dev/null; then
        want=origin/main how="default"
    elif full="$(git symbolic-ref -q refs/remotes/origin/HEAD)"; then
        want="${full#refs/remotes/}" how="origin/main not found; from origin/HEAD"
    else
        echo "ERROR: origin/main not found and origin/HEAD is not set." >&2
        echo "Name the default branch with --base, for example --base origin/master." >&2
        return 1
    fi
    if ! git rev-parse -q --verify "$want^{commit}" >/dev/null; then
        echo "ERROR: base $want ($how) not found" >&2
        return 1
    fi
    full="$(git rev-parse --symbolic-full-name "$want" 2>/dev/null || true)"
    case "$full" in
        refs/remotes/*/*) ;;
        *)
            echo "ERROR: base $want ($how) is not a remote-tracking branch; use, for example, origin/master" >&2
            return 1
            ;;
    esac
    base="${full#refs/remotes/}"
    remote="${base%%/*}"
    main_branch="${base#*/}"
    echo "base: $base ($how)"
}

# 0 when every commit on $1 that is not in $base has an identical change in $base.
in_main() {
    git merge-base --is-ancestor "$1" "$base" && return 0
    # Capture the output, then search it. In `git cherry | grep -q`, grep exits
    # at the first match, git can die of SIGPIPE while it still has output, and
    # under pipefail the `!` would read that as "no unmerged commits". A git
    # cherry that fails (a bad ref) counts as not merged.
    local cherry
    cherry="$(git cherry "$base" "$1")" || return 1
    ! grep -q '^+' <<<"$cherry"
}

contains_line() { grep -qxF -- "$2" <<<"$1"; }

# ---- in-use checks ----
# Every check fails safe: when it cannot decide, the worktree is kept.
#
# Batch jobs: sched is slurm, sge or none. job_ids lists the cache entries of
# the user's running and pending jobs, one per job, with every task of a Slurm
# array job in one entry; job_cache/<entry> holds the text searched for a
# worktree path, and job_cache/<entry>.dirs the paths the job runs from,
# resolved once (see cache_job_dirs). job_labels maps each entry to how a KEEP
# line names it ("job 4242", or "array job 5000, 200 task(s)"), and job_tasks
# counts the jobs listed. The cache lasts one run, so each job is read once,
# and a job list identical to the previous one is not read again, unless a
# job on it was said to have ended (job_list_ended=1): that job is asked
# about again, in case the answer was wrong.
sched="" sched_cmd="" sched_user="" job_ids="" job_cache="" job_query_failed=0 job_fail_why="" job_fail_hint="" job_not_sge=0
job_labels="" job_tasks=0 job_arrays=0 job_array_tasks=0 job_list_prev="" job_list_ok=0 job_list_ended=0
recent_minutes=60
# Processes: proc_state is ok, none (no /proc, as on macOS) or failed.
proc_root="${GIT_CLEANUP_PROC_ROOT:-/proc}" proc_state="" proc_fail_why=""

# With GIT_CLEANUP_DEBUG set, print $1 on standard error (the self-test counts
# these lines).
debug() { if [ -n "${GIT_CLEANUP_DEBUG:-}" ]; then echo "debug: $1" >&2; fi; }

detect_scheduler() {
    sched="${GIT_CLEANUP_SCHEDULER:-auto}"
    if [ "$sched" = auto ]; then
        if command -v squeue >/dev/null 2>&1; then sched=slurm
        elif command -v qstat >/dev/null 2>&1; then sched=sge
        else sched=none
        fi
    fi
    case "$sched" in
        slurm) sched_cmd="squeue" ;;
        sge) sched_cmd="qstat" ;;
        none) sched_cmd="" ;;
        *) echo "ERROR: GIT_CLEANUP_SCHEDULER must be auto, slurm, sge or none, got: $sched" >&2; return 1 ;;
    esac
    sched_user="${USER:-$(id -un)}"
}

# Print the readable regular text file $1, at most 1 MB of it. A binary, such
# as the program of a `qsub -b y` or interactive job, is skipped: it holds no
# `cd`, and its bytes would make grep treat the whole job text as binary.
cat_small() {
    if [ -f "$1" ] && [ -r "$1" ] && { [ ! -s "$1" ] || grep -Iq . "$1" 2>/dev/null; }; then
        head -c 1000000 "$1"
    fi
}

# Print the first line that is not blank of file $1, or of standard input
# without $1; nothing when there is none.
first_line() { grep -m 1 '[^[:space:]]' "$@" 2>/dev/null || true; }

# Mark the job list as unreadable, with the reason $1, so that no worktree is
# deleted blind. job_fail_hint says what to do about it on a KEEP line.
jobs_failed() { job_query_failed=1 job_fail_why="$1" job_fail_hint="rerun when it works" job_list_ok=0; }

# Read the job list again, and the details of any job not seen before. When
# the list is the same as last time, nothing else is read. On a failed or
# unexpected answer, set job_query_failed (with job_fail_why).
refresh_jobs() {
    local id ids raw f wd cmd bad line wdir n a arr key name k prev groups tot seen_arr why ended=0 err="$job_cache/sched.err"
    job_query_failed=0 job_fail_why="" job_fail_hint="" job_not_sge=0
    case "$sched" in
        slurm)
            # One call for every job: %A the job id (an array task's own id),
            # %F the array job's id (the job id for a job that is not an
            # array), %Z the working directory, %o the command (the batch
            # script's path). -r lists every task of an array job on its own
            # line; without it, squeue shows an array job's pending tasks on
            # one line, with the array job's own id, so they would count as
            # one job that is not an array. `scontrol show job` takes seconds
            # per job on a busy cluster, so it is not asked for each.
            if ! ids="$(squeue -u "$sched_user" -h -r -o $'%A\t%F\t%Z\t%o' 2>"$err")"; then
                jobs_failed "squeue failed: $(head -n 1 "$err")"; return 0
            fi
            bad="$(grep -vE $'^[0-9]+\t[0-9]+\t' <<<"$ids" | grep -v '^$' || true)"
            if [ -n "$bad" ]; then
                jobs_failed "squeue printed a line that is not a job: $(head -n 1 <<<"$bad")"; return 0
            fi
            raw="$ids"
            if [ "$job_list_ok" = 1 ] && [ "$raw" = "$job_list_prev" ]; then
                debug "job list unchanged since the last check; nothing read again"; return 0
            fi
            job_list_ok=0 job_ids="" job_labels="" job_tasks=0 job_arrays=0 job_array_tasks=0
            # One line per job: the tasks of an array job that share a
            # working directory and command are one job, with every
            # task's text the same. Each line is "<tasks>\t<first task's
            # id>\t<array>\t<array job id>\t<WorkDir>\t<command>", in the
            # order squeue listed them. <array> is how a KEEP line counts
            # the array job: its tasks on every line with the same %F, as
            # its tasks may be in several groups; or 0 for a job that is not
            # an array (one line, whose id is its %F).
            groups="$(LC_ALL=C awk '
                $0 != "" {
                    a = $0; sub(/\t.*/, "", a)
                    k = $0; sub(/^[^\t]*\t/, "", k)
                    f = k; sub(/\t.*/, "", f)
                    if (!(k in n)) { order[++m] = k; first[k] = a; fid[k] = f }
                    n[k]++; t[f]++
                    if (a != f) isarr[f] = 1
                }
                END {
                    for (i = 1; i <= m; i++) {
                        k = order[i]; f = fid[k]
                        print n[k] "\t" first[k] "\t" ((t[f] > 1 || f in isarr) ? t[f] : 0) "\t" k
                    }
                }
            ' <<<"$ids")" || { jobs_failed "could not group the squeue lines"; return 0; }
            seen_arr=" "
            while IFS= read -r line; do
                [ -n "$line" ] || continue
                n="${line%%$'\t'*}" line="${line#*$'\t'}"
                a="${line%%$'\t'*}" line="${line#*$'\t'}"
                tot="${line%%$'\t'*}" line="${line#*$'\t'}"
                arr="${line%%$'\t'*}" key="${line#*$'\t'}"
                # Split by hand: read with IFS=tab would merge an empty %Z.
                wd="${key%%$'\t'*}" cmd="${key#*$'\t'}"
                # The cache entry: the array job id, or <id>.<k> for tasks of
                # it with another working directory or command. A name with no
                # .key yet is new, unless this listing already took it (when
                # writing its .key failed).
                name="$arr" k=0
                while :; do
                    if [ -e "$job_cache/$name.key" ]; then
                        prev=""
                        IFS= read -r -d '' prev < "$job_cache/$name.key" || true
                        [ "$prev" = "$key" ] && break
                    else
                        case "$job_ids " in *" $name "*) ;; *) break ;; esac
                    fi
                    k=$((k + 1)) name="$arr.$k"
                done
                job_ids="$job_ids $name"
                job_tasks=$((job_tasks + n))
                if [ "$tot" -gt 0 ]; then
                    # Counted once per array job, however many groups it has.
                    case "$seen_arr" in
                        *" $arr "*) ;;
                        *) seen_arr="$seen_arr$arr "
                           job_arrays=$((job_arrays + 1)) job_array_tasks=$((job_array_tasks + tot)) ;;
                    esac
                    job_labels="$job_labels$name"$'\t'"array job $arr, $tot task(s)"$'\n'
                fi
                [ -e "$job_cache/$name.key" ] && continue
                debug "reading the job text of $arr ($n task(s))"
                f="$job_cache/$name"
                {
                    printf 'WorkDir=%s\nCommand=%s\n' "$wd" "$cmd"
                    # The script as it is on disk; when it cannot be read,
                    # the copy Slurm kept at submission.
                    if [ -f "$cmd" ] && [ -r "$cmd" ]; then
                        cat_small "$cmd"
                    else
                        scontrol write batch_script "$a" - 2>/dev/null || true
                    fi
                } > "$f.tmp" && mv "$f.tmp" "$f" && cache_job_dirs "$f" \
                    && printf '%s' "$key" > "$f.key"
            done <<<"$groups" ;;
        sge)
            if ! ids="$(qstat -u "$sched_user" 2>"$err")"; then
                jobs_failed "qstat failed: $(first_line "$err")"; return 0
            fi
            # With jobs, Grid Engine's list starts with a job-ID header line.
            # Anything else, such as the usage line of a site's qstat wrapper
            # or the "Job ID" list of PBS or Torque (whose first line is
            # blank), is not a Grid Engine job list. Rerunning will not help
            # there, so the note names the setting that turns the check off.
            if [ -n "$ids" ]; then
                case "$(head -n 1 <<<"$ids")" in
                    *job-ID*) ;;
                    *) jobs_failed "qstat -u printed something that is not a Grid Engine job list: $(first_line <<<"$ids")"
                       job_fail_hint="set GIT_CLEANUP_SCHEDULER=none if this qstat is not Grid Engine" job_not_sge=1
                       return 0 ;;
                esac
            fi
            raw="$ids"
            if [ "$job_list_ok" = 1 ] && [ "$raw" = "$job_list_prev" ]; then
                if [ "$job_list_ended" = 0 ]; then
                    debug "job list unchanged since the last check; nothing read again"; return 0
                fi
                # Fail closed: a job said to have ended while still listed may
                # be running after all, so it is asked about again. Jobs
                # already read come from the cache.
                debug "job list unchanged, but a job said to have ended is asked about again"
            fi
            job_list_ok=0 job_ids="" job_labels="" job_tasks=0 job_arrays=0 job_array_tasks=0
            # One line per job id: qstat -u lists an array job's running
            # tasks under the same id.
            ids="$(awk 'NR > 2 && $1 ~ /^[0-9]+$/ { print $1 }' <<<"$ids" | sort -u)"
            for id in $ids; do
                f="$job_cache/$id"
                if [ -e "$f" ]; then job_ids="$job_ids $id"; continue; fi
                debug "reading the job text of $id"
                # cwd:, script_file: and the script file.
                if ! qstat -j "$id" > "$f.tmp" 2>"$err"; then
                    # A job that ended since `qstat -u` is no longer in use.
                    # It is not cached, so the next check asks about it again.
                    # Grid Engine versions differ in which stream they say so
                    # on. Standard error is searched first; standard output
                    # only when standard error is empty, and only for a line
                    # that starts "Following jobs do not exist", so that job
                    # text printed before an error cannot pass for it. The
                    # reason for any other failure falls back to standard
                    # output.
                    if grep -qi 'do not exist' "$err" 2>/dev/null \
                        || { [ ! -s "$err" ] && grep -qi '^Following jobs do not exist' "$f.tmp" 2>/dev/null; }; then
                        rm -f "$f.tmp"; ended=1; continue
                    fi
                    why="$(first_line "$err")"
                    [ -n "$why" ] || why="$(first_line "$f.tmp")"
                    rm -f "$f.tmp"
                    jobs_failed "qstat -j $id failed: $why"; return 0
                fi
                cmd="$(awk -F': *' '$1 == "script_file" { print $2; exit }' "$f.tmp")"
                case "$cmd" in
                    /*|"") ;;
                    *)  # relative to the directory qsub ran in
                        wdir="$(awk -F': *' '$1 == "sge_o_workdir" { print $2; exit }' "$f.tmp")"
                        [ -n "$wdir" ] && cmd="$wdir/$cmd" ;;
                esac
                cat_small "$cmd" >> "$f.tmp" || true
                mv "$f.tmp" "$f" && cache_job_dirs "$f"
                job_ids="$job_ids $id"
            done
            job_tasks="$(wc -w <<<"$job_ids" | tr -d ' ')" ;;
        *) return 0 ;;
    esac
    build_job_table
    job_list_prev="$raw" job_list_ok=1 job_list_ended="$ended"
}

# Write the table job_using looks a worktree up in: job_cache/table.r has one
# line per path a job runs from, "d<physical path>", and job_cache/table.l the
# same line number "<entry>\t<path>". A job whose .dirs cannot be read has the
# line "x" there, which matches every worktree, so it is kept. Jobs are in
# job_ids order, and each job's paths in its .dirs order, so the first match
# is the one the loop over every job found before.
build_job_table() {
    local id tok r
    for id in $job_ids; do
        { while IFS=$'\t' read -r tok r; do
            printf 'd%s\n' "$r" >&3
            printf '%s\t%s\n' "$id" "$tok" >&4
        done < "$job_cache/$id.dirs"; } 2>/dev/null || { echo x >&3; printf '%s\t\n' "$id" >&4; }
    done 3> "$job_cache/table.r" 4> "$job_cache/table.l"
}

# How a KEEP line names cache entry $1: "array job 5000, 200 task(s)" for a
# Slurm array job, else "job <id>".
job_label() {
    local l
    while IFS= read -r l; do
        case "$l" in "$1"$'\t'*) echo "${l#*$'\t'}"; return 0 ;; esac
    done <<<"$job_labels"
    echo "job $1"
}

# The extended regex that matches the path $1 as a whole path: the next
# character must end the path or start a subdirectory, so /x/wt does not match
# /x/wt-2.
path_re() {
    local esc
    esc="$(sed 's/[][\.*^$+?(){}|]/\\&/g' <<<"$1")"
    printf '%s' "(^|[^A-Za-z0-9._/-])$esc([^A-Za-z0-9._-]|\$)"
}

# 0 when the file $2 names the path $1; also 0 when grep fails, so an error
# keeps the worktree.
path_in_file() {
    local rc=0
    grep -qaE "$(path_re "$1")" "$2" 2>/dev/null || rc=$?
    [ "$rc" != 1 ]
}

# Print the physical form of the absolute path $1, which need not exist: its
# longest existing directory prefix resolved with pwd -P, then the rest.
resolve_path() {
    local d="$1" tail="" l n=0
    # A symlink to a file, such as a batch script, is followed here; pwd -P
    # below resolves the directories.
    while [ -L "$d" ] && [ ! -d "$d" ] && [ "$n" -lt 40 ]; do
        l="$(readlink "$d")" || break
        case "$l" in /*) d="$l" ;; *) d="${d%/*}/$l" ;; esac
        n=$((n + 1))
    done
    while [ -n "$d" ] && [ ! -d "$d" ]; do tail="/${d##*/}$tail"; d="${d%/*}"; done
    d="$(cd "${d:-/}" 2>/dev/null && pwd -P)" || return 1
    printf '%s%s\n' "${d%/}" "$tail"
}

# Print the physical form of path $1 (resolve_path), for comparing worktree
# paths. The one fallback: $1 as given, when it is not absolute or cannot be
# resolved (a directory on the way that cannot be entered, say).
phys_path() {
    case "$1" in /*) resolve_path "$1" && return 0 ;; esac
    printf '%s\n' "$1"
}

# Print the paths a job runs from, one per line, from its text $1: Slurm's
# WorkDir= and Command=, Grid Engine's cwd: and script_file:, and the script's
# `#SBATCH --chdir` (or -D) and `#$ -wd` lines.
job_dirs() {
    # A directive's path: "quoted", 'quoted' (spaces allowed), or one word.
    local arg="(\"([^\"]*)\"|'([^']*)'|([^\"'[:space:]][^[:space:]]*))"
    {
        sed -n -e '1,2s/^WorkDir=//p' -e '1,2s/^Command=//p' "$1"
        awk -F': *' '$1 == "cwd" || $1 == "script_file" { print $2 }' "$1"
        sed -nE "s/^#SBATCH[[:space:]]+(--chdir=|--chdir[[:space:]]+|-D[[:space:]]*)$arg.*/\\3\\4\\5/p" "$1"
        sed -nE "s/^#\\\$[[:space:]]+-wd[[:space:]]+$arg.*/\\2\\3\\4/p" "$1"
    } 2>/dev/null | sort -u
}

# Write job_cache/<id>.dirs: "<path>\t<physical path>" for each absolute path
# job_dirs finds in job_cache/<id> ($1). Done once per job, so that job_using
# does not start a resolve for every job and worktree pair.
cache_job_dirs() {
    local tok r
    while IFS= read -r tok; do
        case "$tok" in /*) ;; *) continue ;; esac
        r="$(resolve_path "$tok")" || continue
        printf '%s\t%s\n' "$tok" "$r"
    done < <(job_dirs "$1") > "$1.dirs"
}

# Print "job <id> (<why>)", or "array job <id>, <n> task(s) (<why>)", for a
# job that uses worktree $1, and return 0.
#   - runs from it: a path job_dirs finds resolves into the worktree, through
#     any symlink (a "current" link to the worktree, say). One awk over the
#     table build_job_table wrote, not a loop over every job.
#   - names it: the job text names the worktree's path, or a path containing
#     its name resolves into it, as a `cd` in the script body would. A job may
#     name it through a symlink, such as a /tmp that is a link to another
#     disk, or a link in the home directory to project storage.
job_using() {
    local id phys tok r hits nr line rc=0
    [ -n "$job_ids" ] || return 1
    phys="$(phys_path "$1")"
    # The first line whose path is the worktree or under it, or an "x" line.
    # The path comes in through the environment: awk -v would expand
    # backslashes in it.
    nr="$(P="$phys" LC_ALL=C awk '
        BEGIN { p = ENVIRON["P"]; q = p "/" }
        $0 == "x" { print NR; exit }
        substr($0, 1, 1) == "d" {
            r = substr($0, 2)
            if (r == p || substr(r, 1, length(q)) == q) { print NR; exit }
        }
    ' "$job_cache/table.r")" || { echo "job ? (the job paths could not be read)"; return 0; }
    if [ -n "$nr" ]; then
        line="$(sed -n "${nr}p" "$job_cache/table.l")" || { echo "job ? (the job paths could not be read)"; return 0; }
        id="${line%%$'\t'*}" tok="${line#*$'\t'}"
        if [ -n "$tok" ]; then
            echo "$(job_label "$id") (runs from $tok)"
        else
            echo "$(job_label "$id") (its paths could not be read)"
        fi
        return 0
    fi
    # One grep over every job's text; the entries are numbers (with .<k>),
    # so the file names need no quoting. -a: a stray binary byte must not
    # hide a match.
    # shellcheck disable=SC2086
    hits="$(cd "$job_cache" && grep -laE -e "$(path_re "$1")" -e "$(path_re "$phys")" -- $job_ids 2>/dev/null)" || rc=$?
    case "$rc" in
        0) echo "$(job_label "${hits%%$'\n'*}") (its script names it)"; return 0 ;;
        1) ;;
        *) echo "? (the job texts could not be searched)"; return 0 ;;
    esac
    # Paths that contain the worktree's name, resolved: a `cd` through a
    # symlink. A link with another name is not followed, to keep this cheap;
    # docs/local-development.md lists it among what is not seen.
    # shellcheck disable=SC2086
    hits="$(cd "$job_cache" && grep -oaHE '/[A-Za-z0-9._/+@,~-]+' -- $job_ids 2>/dev/null | grep -F -- "/${phys##*/}" | sort -u)" || true
    while IFS= read -r tok; do
        [ -n "$tok" ] || continue
        id="${tok%%:*}" tok="${tok#*:}"
        r="$(resolve_path "$tok")" || continue
        case "$r" in
            "$phys"|"$phys"/*) echo "$(job_label "$id") (its script names it)"; return 0 ;;
        esac
    done <<<"$hits"
    return 1
}

# Read the user's processes on this host: "<pid>\t<cwd>\t<command line>" per
# line in job_cache/procs. Without /proc (macOS), proc_state is none. When the
# listing does not include this script's own process, it is not trusted and
# proc_state is failed.
#
# Every call scans all of them: --execute calls this right before each
# deletion, and a scan skipped could miss a process started since the last
# one. To keep a scan cheap, it starts no process per process listed: one
# find reads every working directory (-printf %l), and each command line is
# read with the shell's own read. A working directory find did not give, as
# with a find without -printf, is read with readlink, as before.
refresh_procs() {
    local p pids cwd cmd a n rec out="$job_cache/procs"
    local -a cwd_paths=() cwd_of=()
    proc_state=ok proc_fail_why=""
    : > "$out"
    if [ ! -d "$proc_root" ]; then proc_state=none; return 0; fi
    pids="$(find "$proc_root" -mindepth 1 -maxdepth 1 -user "$(id -u)" -name '[0-9]*' -print 2>/dev/null || true)"
    if ! contains_line "$pids" "$proc_root/$$"; then
        proc_state=failed proc_fail_why="listing $proc_root did not show this script's own process"
        return 0
    fi
    while IFS= read -r p; do cwd_paths+=("$p/cwd"); done <<<"$pids"
    # "<proc_root>/<pid>/cwd<TAB><target>", NUL-terminated, in any order;
    # find fails for a process that ended, and its line is missing.
    while IFS= read -r -d '' rec; do
        rec="${rec#"$proc_root"/}" n="${rec%%/*}"
        case "$n" in ''|0*|*[!0-9]*) continue ;; esac
        cwd_of[n]="${rec#*/cwd$'\t'}"
    done < <(find "${cwd_paths[@]}" -maxdepth 0 -printf '%p\t%l\0' 2>/dev/null || true)
    while IFS= read -r p; do
        [ "$p" = "$proc_root/$$" ] && continue
        n="${p##*/}"
        case "$n" in ''|0*|*[!0-9]*) cwd="" ;; *) cwd="${cwd_of[n]:-}" ;; esac
        # An unreadable cwd (a process that ended, or one such as ssh that
        # the kernel hides) still leaves its command line to check.
        if [ -z "$cwd" ]; then cwd="$(readlink "$p/cwd" 2>/dev/null)" || cwd=""; fi
        # The arguments, NUL-separated, joined with spaces; a tab or newline
        # in one becomes a space, so that each process stays on one line.
        cmd="" a=""
        { while IFS= read -r -d '' a; do cmd="$cmd${a//[$'\t\n']/ } "; done
          cmd="$cmd${a//[$'\t\n']/ }"; } 2>/dev/null < "$p/cmdline" || cmd=""
        [ -n "$cwd$cmd" ] || continue   # ended
        printf '%s\t%s\t%s\n' "$n" "$cwd" "$cmd" >> "$out"
    done <<<"$pids"
}

# Print "<pid> (<command>)" for a process of the user on this host whose
# working directory is in worktree $1, or whose command line names it. The
# command lines are searched with one grep over the whole list; a failing grep
# counts as a match, so an error keeps the worktree.
proc_using() {
    local phys pid cwd cmd line rc=0
    [ "$proc_state" = ok ] || return 1
    phys="$(phys_path "$1")"
    while IFS= read -r line; do
        # Split by hand: read with IFS=tab would merge an empty cwd field,
        # and the command line would take its place.
        pid="${line%%$'\t'*}" cwd="${line#*$'\t'}"
        cmd="${cwd#*$'\t'}" cwd="${cwd%%$'\t'*}"
        [ -n "$cwd" ] || continue
        case "$cwd" in
            "$phys"|"$phys"/*|"$1"|"$1"/*) echo "$pid (${cmd%% *}, working directory)"; return 0 ;;
        esac
    done < "$job_cache/procs"
    # Captured, not piped: grep -m 1 exits at the first match, the writer can
    # then die of SIGPIPE, and pipefail would turn the match into a failure.
    cmd="$(cut -f 1,3 "$job_cache/procs")" || { echo "? (the process list could not be read)"; return 0; }
    line="$(grep -m 1 -E -e "$(path_re "$1")" -e "$(path_re "$phys")" <<<"$cmd")" || rc=$?
    case "$rc" in
        0) pid="${line%%$'\t'*}" cmd="${line#*$'\t'}"; echo "$pid (${cmd%% *}, command line)" ;;
        1) return 1 ;;
        *) echo "? (the process list could not be searched)" ;;
    esac
}

# Modification time of $1 in seconds since the epoch (GNU, then BSD stat).
mtime_of() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }

# When worktree $1 was created or changed within recent_minutes, print how
# many minutes ago and return 0. Looks at the directory, and in its git dir the
# index, HEAD and HEAD reflog. With $2 = leftover, $1 is a directory that is no
# longer a worktree: look at it and everything in it instead, as git -C there
# would find the enclosing repository's git dir.
recent_age() {
    local gd f t newest=0 now
    [ "$recent_minutes" -gt 0 ] || return 1
    if [ "${2:-}" = leftover ]; then
        f="$(find "$1" -mmin "-$recent_minutes" -print -quit 2>/dev/null)"
        [ -n "$f" ] || return 1
        newest="$(mtime_of "$f")" || newest="$(date +%s)"
    else
        gd="$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null)" || gd="$1/.git"
        for f in "$1" "$gd/index" "$gd/HEAD" "$gd/logs/HEAD"; do
            [ -e "$f" ] || continue
            t="$(mtime_of "$f")" || continue
            if [ "$t" -gt "$newest" ]; then newest="$t"; fi
        done
    fi
    now="$(date +%s)"
    if [ $((now - newest)) -ge $((recent_minutes * 60)) ]; then return 1; fi
    t=$(( (now - newest) / 60 ))
    if [ "$t" -lt 0 ]; then t=0; fi
    echo "$t"
}

# Print why worktree $1 must be kept although it is clean and merged, or nothing.
# $2 = leftover for a directory that is no longer a worktree (see recent_age).
in_use_reason() {
    local why age
    if [ "$job_query_failed" = 1 ]; then
        echo "could not list your batch jobs ($job_fail_why); $job_fail_hint"
    elif [ "$proc_state" = failed ]; then
        echo "could not list your processes ($proc_fail_why)"
    elif why="$(job_using "$1")"; then
        echo "in use by $why"
    elif why="$(proc_using "$1")"; then
        echo "in use by process $why"
    elif age="$(recent_age "$1" "${2:-}")"; then
        echo "created or changed $age min ago (--recent-minutes $recent_minutes)"
    fi
}


# ---- leftover directories ----
# A leftover is a directory that is not, or no longer, a registered worktree:
# what `git worktree remove` leaves when it fails after unregistering the
# worktree, or a directory under <main worktree>/.claude/worktrees/ that git
# does not list.

# Parse the output of `git worktree list --porcelain` in $1 into the arrays
# wt_paths, wt_heads (empty when there is no HEAD line, as for a bare main
# repository), wt_branches (the name under refs/heads/, empty when detached)
# and wt_locked (1 or 0), one element per worktree, in git's order.
wt_paths=() wt_heads=() wt_branches=() wt_locked=()
wt_parse() {
    local line n=-1
    wt_paths=() wt_heads=() wt_branches=() wt_locked=()
    while IFS= read -r line; do
        case "$line" in
            "worktree "*) n=$((n + 1)); wt_paths[n]="${line#worktree }" wt_heads[n]="" wt_branches[n]="" wt_locked[n]=0 ;;
            "HEAD "*) if [ "$n" -ge 0 ]; then wt_heads[n]="${line#HEAD }"; fi ;;
            "branch "*) if [ "$n" -ge 0 ]; then wt_branches[n]="${line#branch refs/heads/}"; fi ;;
            locked*) if [ "$n" -ge 0 ]; then wt_locked[n]=1; fi ;;
        esac
    done <<<"$1"
}

# Print the physical path of every registered worktree, one per line.
registered_paths() {
    local list i=0
    list="$(git worktree list --porcelain)" || return 1
    wt_parse "$list"
    while [ "$i" -lt "${#wt_paths[@]}" ]; do
        phys_path "${wt_paths[i]}"
        i=$((i + 1))
    done
}

# Check whether deleting directory $1 would lose anything. Return 0 when
# nothing would be lost: every entry outside __pycache__/ directories is
#   - a regular file whose bytes are a blob git holds: one in this
#     repository's object store (git hash-object --no-filters, then git
#     cat-file --batch-check, one process each) that is in the history of a
#     ref or of a worktree's HEAD that the run does not delete or list for
#     deletion (see held_skip), or
#   - a regular file or symlink identical to the one at the same relative path
#     in the main worktree ($main_wt), such as the .env.local and _data link
#     that make worktree-setup puts in a worktree, or
#   - a symlink whose target text is a blob git holds (a tracked symlink), or
#   - a .git file at the top that only points to a git dir ("gitdir: ...").
# Anything else, including fifos, sockets and devices, is something git lacks.
# A blob that is only in the object store, such as what `git add` wrote, is
# not held: once the worktree's index is gone, nothing refers to it, and gc
# prunes it. Indexes do not count even while their worktree is registered, as
# an index is as short-lived as a reflog.
# Return 1 to keep the directory, with lo_reason set and up to 5 entries git
# lacks in lo_examples. The check fails closed: if find, hash-object, cat-file
# or rev-list fails, or prints a different number of lines than there are
# files, or a file name contains a newline, the directory is kept with the
# error as lo_reason. On 0, lo_summary describes what was checked.
lo_reason="" lo_examples="" lo_summary=""
leftover_check() {
    local w rc=0
    lo_reason="" lo_examples="" lo_summary=""
    # The main-checkout comparisons need its path; never fall back to /.
    if [ -z "${main_wt:-}" ] || [ ! -d "$main_wt" ]; then
        lo_reason="the content check failed: main checkout not known; review by hand"
        return 1
    fi
    if ! w="$(mktemp -d "${TMPDIR:-/tmp}/git_cleanup_check.XXXXXX")"; then
        lo_reason="the content check failed: could not create a scratch directory; review by hand"
        return 1
    fi
    leftover_check_in "$1" "$w" || rc=$?
    rm -rf "$w"
    return "$rc"
}

# ---- blobs git holds ----
# A blob is held when it is in the history of a ref or of a worktree's HEAD
# that this run does not delete or list for deletion: a tree of a commit
# reachable from a ref that `git for-each-ref` lists (tags and refs/stash,
# the latest stash, included) or from the HEAD of a worktree that
# `git worktree list` lists refers to it. held_skip names the refs and
# worktrees that do not count: the branches the run deletes, the remote
# branches it lists for `git push --delete`, and the worktrees it deletes,
# as the leftover checks run before the branches are deleted. Indexes, older
# stashes and other reflog entries do not count, as they are short-lived.
#
# held_read reads the refs and the worktree list once for all the checks of
# the listing, and --execute reads them again right before each of its
# checks (snap_ok=0 marks them to be read again), so another process that
# deletes a ref between two leftovers cannot leave the second one checked
# against that ref. Listing the objects walks the history, so the
# lists are kept for the run in the job cache: held.tips, the trees and
# blobs in the trees at the tips (--no-walk), and held.all, those of the
# whole history, made only when a blob is not in held.tips. Both are made
# from held.refs, the object names of the holders read, not from the refs as
# they are when rev-list runs, so a ref added after the read is not in them.
# They are made again when the holders read or the skip list differ from
# those they were made from (held_fp), as when --execute removes a worktree
# or keeps one it had planned to delete.
held_fp="" snap_ok=0 snap_refs="" snap_wts=""
# The plan, set by the listing: the branches to delete (plan_br), the remote
# branches listed for deletion (plan_remote), the worktrees to delete
# (plan_wt), and the branches and worktrees --execute has kept since
# (late_kept, late_kept_wt); one per line.
plan_br="" plan_remote="" plan_wt="" late_kept="" late_kept_wt=""

# Print the names that do not hold blobs, one per line, worked out from the
# plan: "refs/heads/<branch>", "refs/remotes/<remote>/<branch>" and
# "worktree <path>".
held_skip() {
    local b p
    while IFS= read -r b; do
        if [ -n "$b" ] && ! contains_line "$late_kept" "$b"; then echo "refs/heads/$b"; fi
    done <<<"$plan_br"
    while IFS= read -r b; do
        if [ -n "$b" ]; then echo "refs/remotes/$remote/$b"; fi
    done <<<"$plan_remote"
    while IFS= read -r p; do
        if [ -n "$p" ] && ! contains_line "$late_kept_wt" "$p"; then echo "worktree $p"; fi
    done <<<"$plan_wt"
}

# skip_filter <keep|drop> <names>: print the "<object> <name>" lines of
# standard input whose name is not (keep) or is (drop) one of the names, one
# per line.
skip_filter() {
    MODE="$1" SKIP="$2" LC_ALL=C awk '
        BEGIN { n = split(ENVIRON["SKIP"], a, "\n"); for (i = 1; i <= n; i++) if (a[i] != "") skip[a[i]] = 1 }
        { i = index($0, " "); if (!i) next; if (((ENVIRON["MODE"] == "drop") ? 1 : 0) == ((substr($0, i + 1) in skip) ? 1 : 0)) print }'
}

# Read the refs and the worktree list into snap_refs and snap_wts, unless
# they were read since snap_ok was last set to 0, with git's errors in file
# $1. Outside a run, read them every time.
held_read() {
    if [ "$snap_ok" = 1 ] && [ -n "${job_cache:-}" ]; then return 0; fi
    snap_ok=0
    debug "reading the refs and worktrees"
    snap_refs="$(git for-each-ref --format='%(objectname) %(refname)' 2> "$1")" || return 1
    snap_wts="$(git worktree list --porcelain 2> "$1")" || return 1
    snap_ok=1
}

# Print "<object> <refname>" for each ref and "<commit> worktree <path>" for
# each worktree HEAD in the snapshot.
held_candidates() {
    local i=0 h
    if [ -n "$snap_refs" ]; then printf '%s\n' "$snap_refs"; fi
    wt_parse "$snap_wts"
    while [ "$i" -lt "${#wt_paths[@]}" ]; do
        h="${wt_heads[i]}"
        # No HEAD line (a bare repository), or all zeros (no commit yet).
        if [ -n "$h" ] && [ -n "${h//0/}" ]; then echo "$h worktree ${wt_paths[i]}"; fi
        i=$((i + 1))
    done
}

# Make held.$1 (tips or all) in directory $2 from the tips in held.refs.
# Return 1 with lo_reason set when git fails.
held_make() {
    local f="$2/held.$1" opt="" what="the trees at the tips"
    [ -f "$f" ] && return 0
    if [ "$1" = tips ]; then opt=--no-walk; else what="the whole history"; fi
    debug "listing the objects in $what"
    # Lines with a path are trees and blobs; commits have none.
    # shellcheck disable=SC2086  # $opt is one word, or none
    if ! git rev-list --objects $opt --stdin < "$2/held.refs" 2> "$2/held.err" \
        | LC_ALL=C awk '{ i = index($0, " "); if (i) print substr($0, 1, i - 1) }' > "$f"; then
        rm -f "$f"
        lo_reason="the content check failed: git rev-list: $(head -n 1 "$2/held.err"); review by hand"
        return 1
    fi
}

# Make held.only in directory $1: "<object>\t<label>" for each tree and blob
# in the history of a ref or worktree in held.dropped (those held_skip names)
# and in no history of the holders in held.refs, such as "branch feat". The
# walk of each stops at the holders' history, so it covers only what is its
# own. Return 1 with lo_reason set when git fails.
held_make_only() {
    local d="$1" obj name label
    [ -f "$d/held.only" ] && return 0
    : > "$d/held.only.tmp"
    while IFS=' ' read -r obj name; do
        case "$name" in
            refs/heads/*) label="branch ${name#refs/heads/}" ;;
            refs/remotes/*) label="remote branch ${name#refs/remotes/}" ;;
            *) label="$name" ;;
        esac
        # ^<object> lines: rev-list --stdin takes no options in git before 2.42.
        if ! { echo "$obj"; sed 's/^/^/' "$d/held.refs"; } | git rev-list --objects --stdin 2> "$d/held.err" \
            | L="$label" LC_ALL=C awk '{ i = index($0, " "); if (i) { l = ENVIRON["L"]; gsub(/\t/, " ", l); print substr($0, 1, i - 1) "\t" l } }' >> "$d/held.only.tmp"; then
            lo_reason="the content check failed: git rev-list: $(head -n 1 "$d/held.err"); review by hand"
            return 1
        fi
    done < "$d/held.dropped"
    mv "$d/held.only.tmp" "$d/held.only"
}

# Print the "<blob>\t<path>" lines of file $1 whose blob held.$2 in directory
# $3 does not list. awk keeps only the blobs asked about in memory, and reads
# the whole list, so rev-list's output never meets a closed pipe.
held_filter() {
    LC_ALL=C awk '
        FILENAME == ARGV[1] {
            t = index($0, "\t"); h[NR] = substr($0, 1, t - 1); l[NR] = $0
            want[h[NR]] = 1; n = NR; next
        }
        $0 in want { got[$0] = 1 }
        END { for (i = 1; i <= n; i++) if (!(h[i] in got)) print l[i] }
    ' "$1" "$3/held.$2"
}

# For each "<blob>\t<path>" line of file $1 whose blob is not held, print
# "<note>\t<path>", where the note says what holds it: "held only by branch
# feat, which this run deletes" when only refs or worktrees held_skip names
# do, else "in no ref's history". $2 is a scratch directory. Return 1 with
# lo_reason set when git fails.
lo_unheld() {
    local w="$2" d="${job_cache:-}" fp skip
    # Without the job cache (not in a run), nothing is kept between calls.
    if [ -z "$d" ] || [ ! -d "$d" ]; then d="$w" held_fp=""; fi
    if ! held_read "$w/err"; then
        lo_reason="the content check failed: could not read the refs: $(head -n 1 "$w/err"); review by hand"
        return 1
    fi
    skip="$(held_skip)"
    held_candidates > "$w/cand" || return 1
    fp="$(cat "$w/cand"; echo '--'; printf '%s\n' "$skip")"
    if [ "$fp" != "$held_fp" ]; then
        if [ -n "$held_fp" ]; then debug "refs changed; the lists of objects git holds are made again"; fi
        rm -f "$d/held.tips" "$d/held.all" "$d/held.only"
        held_fp=""
        # Object names, not ref names, so that rev-list walks from the tips
        # read here even when a ref moves before it runs.
        skip_filter keep "$skip" < "$w/cand" | cut -d ' ' -f 1 | LC_ALL=C sort -u > "$d/held.refs" || return 1
        skip_filter drop "$skip" < "$w/cand" > "$d/held.dropped" || return 1
        held_fp="$fp"
    fi
    if [ ! -f "$d/held.all" ]; then
        held_make tips "$d" || { held_fp=""; return 1; }
        held_filter "$1" tips "$d" > "$w/unheld" || return 1
        [ -s "$w/unheld" ] || return 0
        held_make all "$d" || { held_fp=""; return 1; }
        held_filter "$w/unheld" all "$d" > "$w/unheld.all" || return 1
    else
        held_filter "$1" all "$d" > "$w/unheld.all" || return 1
    fi
    [ -s "$w/unheld.all" ] || return 0
    if [ -s "$d/held.dropped" ]; then
        held_make_only "$d" || { held_fp=""; return 1; }
    else
        : > "$d/held.only"
    fi
    # FILENAME, not NR == FNR, as held.only may be empty.
    LC_ALL=C awk -F '\t' '
        FILENAME == ARGV[1] {
            if (!(($1, $2) in seen)) {
                seen[$1, $2] = 1
                by[$1] = ($1 in by) ? by[$1] SUBSEP $2 : $2
            }
            next
        }
        {
            t = index($0, "\t"); h = substr($0, 1, t - 1); path = substr($0, t + 1)
            if (!(h in by)) { print "in no ref'\''s history\t" path; next }
            n = split(by[h], l, SUBSEP); s = ""; loc = 0; rem = 0
            for (i = 1; i <= n; i++) {
                s = s (i == 1 ? "" : (i == n ? " and " : ", ")) l[i]
                if (l[i] ~ /^remote branch /) rem = 1; else loc = 1
            }
            v = (loc && rem) ? "deletes or lists for deletion" : (rem ? "lists for deletion" : "deletes")
            print "held only by " s ", which this run " v "\t" path
        }
    ' "$d/held.only" "$w/unheld.all" > "$w/unheld.notes" || return 1
    # Fail closed if a line went missing.
    if [ "$(wc -l < "$w/unheld.notes" | tr -d " ")" != "$(wc -l < "$w/unheld.all" | tr -d " ")" ]; then
        lo_reason="the content check failed: could not name what holds the files; review by hand"
        return 1
    fi
    cat "$w/unheld.notes"
}

# leftover_check for directory $1, with scratch files in directory $2.
leftover_check_in() {
    local d="$1" w="$2" n n_nul n_hash n_check n_lack=0 rel f t h
    lack() {  # lack <relative path> [note]
        n_lack=$((n_lack + 1))
        if [ "$n_lack" -le 5 ]; then lo_examples="$lo_examples"$'\n'"$1${2:+ ($2)}"; fi
    }
    # A regular file git does not hold is still safe to lose when it is the
    # top .git pointer or a copy of the main checkout's file at that path.
    lack_file() {  # lack_file <path> [note]
        rel="${1#"$d"/}"
        if [ "$rel" = .git ] && [ "$(head -c 8 "$1" 2>/dev/null)" = "gitdir: " ]; then return 0; fi
        if [ -f "$main_wt/$rel" ] && [ ! -L "$main_wt/$rel" ] && cmp -s "$1" "$main_wt/$rel"; then return 0; fi
        lack "$rel" "${2:-}"
    }
    # Regular files outside __pycache__, NUL-separated so that a newline in a
    # name shows as a count mismatch rather than as two paths.
    if ! find "$d" -type d -name __pycache__ -prune -o -type f -print0 > "$w/files0" 2> "$w/err" \
        || ! find "$d" -type d -name __pycache__ -prune -o ! -type d ! -type f -print > "$w/other" 2>> "$w/err"; then
        lo_reason="the content check failed: find could not list $d ($(head -n 1 "$w/err")); review by hand"
        return 1
    fi
    if ! tr '\0' '\n' < "$w/files0" > "$w/files" \
        || ! n="$(wc -l < "$w/files" | tr -d ' ')" \
        || ! n_nul="$(tr -cd '\0' < "$w/files0" | wc -c | tr -d ' ')"; then
        lo_reason="the content check failed: could not count the files; review by hand"
        return 1
    fi
    if [ "$n" != "$n_nul" ]; then
        lo_reason="the content check failed: a file name contains a newline; review by hand"
        return 1
    fi
    if [ "$n" -gt 0 ]; then
        # --no-filters: hash the bytes on disk, not what .gitattributes filters
        # (eol, LFS) would make of them for this path.
        if ! git hash-object --stdin-paths --no-filters < "$w/files" > "$w/hashes" 2> "$w/err"; then
            lo_reason="the content check failed: git hash-object: $(head -n 1 "$w/err"); review by hand"
            return 1
        fi
        n_hash="$(wc -l < "$w/hashes" | tr -d ' ')"
        if [ "$n_hash" != "$n" ]; then
            lo_reason="the content check failed: git hash-object printed $n_hash hash(es) for $n file(s); review by hand"
            return 1
        fi
        if ! git cat-file --batch-check='%(objectname) %(objecttype)' < "$w/hashes" > "$w/checked" 2> "$w/err"; then
            lo_reason="the content check failed: git cat-file: $(head -n 1 "$w/err"); review by hand"
            return 1
        fi
        n_check="$(wc -l < "$w/checked" | tr -d ' ')"
        if [ "$n_check" != "$n" ]; then
            lo_reason="the content check failed: git cat-file checked $n_check of $n hash(es); review by hand"
            return 1
        fi
        # A file whose blob cat-file finds ("<its hash> blob") goes on to the
        # reachability check; anything else, including a line out of step,
        # is missing.
        # One awk writes both lists; the file names come in through the
        # environment, as awk -v would expand backslashes in them.
        : > "$w/missing"; : > "$w/present"
        if ! paste -d '\t' "$w/hashes" "$w/checked" "$w/files" \
            | M="$w/missing" P="$w/present" awk -F '\t' '
                {
                    h = $1; held = ($2 == $1 " blob"); sub(/^[^\t]*\t[^\t]*\t/, "")
                    if (held) print h "\t" $0 > ENVIRON["P"]; else print > ENVIRON["M"]
                }'; then
            lo_reason="the content check failed: could not compare the hashes; review by hand"
            return 1
        fi
        while IFS= read -r f; do lack_file "$f"; done < "$w/missing"
    else
        : > "$w/present"
    fi
    while IFS= read -r f; do
        rel="${f#"$d"/}"
        if [ -L "$f" ]; then
            t="$(readlink "$f")" || { lack "$rel" "symlink"; continue; }
            if [ -L "$main_wt/$rel" ] && [ "$(readlink "$main_wt/$rel")" = "$t" ]; then continue; fi
            if h="$(printf '%s' "$t" | git hash-object --stdin)" && git cat-file -e "$h^{blob}" 2>/dev/null; then
                printf '%s\t%s\n' "$h" "$f" >> "$w/present"
                continue
            fi
            lack "$rel" "symlink"
        else
            lack "$rel" "not a regular file or symlink"
        fi
    done < "$w/other"
    # Blobs in the object store that nothing reachable refers to.
    if [ -s "$w/present" ]; then
        if ! lo_unheld "$w/present" "$w" > "$w/unheld.paths"; then
            [ -n "$lo_reason" ] || lo_reason="the content check failed: could not check which blobs git holds; review by hand"
            return 1
        fi
        while IFS=$'\t' read -r t f; do
            if [ -L "$f" ]; then
                lack "${f#"$d"/}" "symlink, $t"
            else
                lack_file "$f" "$t"
            fi
        done < "$w/unheld.paths"
    fi
    if [ "$n_lack" -gt 0 ]; then
        lo_reason="$n_lack file(s) git does not hold, for example:"
        return 1
    fi
    lo_summary="$n file(s) outside __pycache__, all content in git"
}

# Print lo_examples, indented under a KEEP line.
print_lo_examples() { if [ -n "$lo_examples" ]; then sed '/^$/d; s/^/            /' <<<"$lo_examples"; fi; }

# rm -rf the leftover $1, once more if the first try fails (as git's own
# removal can fail with "Directory not empty").
remove_leftover() {
    rm -rf "$1" 2>/dev/null || true
    if [ -e "$1" ]; then sleep 2; rm -rf "$1" || true; fi
    [ ! -e "$1" ]
}

cleanup() {
    local repo="$1" execute="$2" include_unmerged="$3" use_gh="$4" want_base="$5"
    local top current open_prs="" gh_ok=0 fetch_remote=origin

    cd "$repo"
    top="$(git rev-parse --show-toplevel)"
    cd "$top"
    echo "repo: $top"
    # Fetch the remote that the requested base names (origin otherwise) before
    # resolving the base, so that a fresh origin/HEAD or origin/main is seen.
    local requested="${want_base:-${GIT_CLEANUP_BASE:-}}"
    if [ -n "$requested" ] && contains_line "$(git remote)" "${requested%%/*}"; then
        fetch_remote="${requested%%/*}"
    fi
    git fetch -q --prune "$fetch_remote"
    resolve_base "$want_base" "${GIT_CLEANUP_BASE:-}" || return 1
    current="$(git symbolic-ref -q --short HEAD || true)"

    if [ "$use_gh" = 1 ]; then
        if command -v gh >/dev/null 2>&1 && open_prs="$(gh pr list --state open --limit 500 --json headRefName -q '.[].headRefName' 2>/dev/null)"; then
            gh_ok=1
        else
            open_prs=""
            echo "note: could not list open PRs with gh (is gh on PATH, and is 'gh auth status' OK?)."
            echo "      Branches are still deleted only when all their commits are in $base."
        fi
    fi

    # ---- worktrees ----
    local -a wt_delete=() wt_delete_branch=()
    local kept_wt_branches="" path="" head="" branch="" locked=0 i line wt_list
    # Stop rather than miss a checked-out branch: git older than 2.17 cannot
    # list worktrees in the porcelain format this relies on.
    if ! wt_list="$(git worktree list --porcelain 2>&1)"; then
        echo "ERROR: 'git worktree list' failed with $(git --version):" >&2
        echo "$wt_list" >&2
        echo "Use git 2.17 or newer." >&2
        return 1
    fi
    detect_scheduler || return 1
    job_cache="$(mktemp -d "${TMPDIR:-/tmp}/git_cleanup_jobs.XXXXXX")"
    # shellcheck disable=SC2064  # expand job_cache now; it is local to this run
    trap "rm -rf '$job_cache'" EXIT
    refresh_jobs
    refresh_procs
    echo
    echo "== Worktrees"
    if [ "$sched" = none ]; then
        echo "  note: no batch scheduler command (squeue, or a Grid Engine qstat) found; worktrees were not checked for jobs using them."
    elif [ "$job_query_failed" = 1 ]; then
        echo "  note: listing your batch jobs failed ($job_fail_why); clean, merged worktrees are kept."
        if [ "$job_not_sge" = 1 ]; then
            echo "  note: this qstat does not look like Grid Engine. If the cluster runs another scheduler, such as PBS or Torque," \
                 "set GIT_CLEANUP_SCHEDULER=none, which turns the batch-job check off (\"Git Housekeeping\" in docs/local-development.md)."
        fi
    else
        line="  batch jobs: $job_tasks running or pending job(s) of $sched_user checked with $sched_cmd"
        if [ "$job_arrays" -gt 0 ]; then
            line="$line, $job_array_tasks of them tasks of $job_arrays array job(s)"
        fi
        echo "$line"
    fi
    case "$proc_state" in
        none) echo "  note: no $proc_root here; worktrees were not checked for processes using them." ;;
        failed) echo "  note: $proc_fail_why; clean, merged worktrees are kept." ;;
        *) echo "  processes: $(wc -l < "$job_cache/procs" | tr -d ' ') of your processes on $(hostname 2>/dev/null || echo this host) checked (other hosts are not seen)" ;;
    esac
    if [ "$recent_minutes" -gt 0 ]; then
        echo "  recent: worktrees created or changed in the last $recent_minutes min are kept (--recent-minutes)"
    fi
    local main_wt=""
    flush_wt() {
        [ -n "$path" ] || return 0
        # git lists the main working tree first. Keep it and the checkout this
        # runs from, with their branches, whichever worktree the script is run
        # from.
        [ -n "$main_wt" ] || main_wt="$path"
        if [ "$path" = "$main_wt" ] || [ "$path" = "$top" ]; then
            echo "  KEEP    $path  [${branch:-(detached)}] main checkout or the current one"
            kept_wt_branches="$kept_wt_branches"$'\n'"$branch"
        else
            local name="${branch:-(detached)}" dirty reason
            if [ ! -d "$path" ]; then
                echo "  DELETE  $path  [$name] directory is missing"
                wt_delete+=("$path")
                wt_delete_branch+=("$branch")
            elif [ "$locked" = 1 ]; then
                echo "  KEEP    $path  [$name] locked"
                kept_wt_branches="$kept_wt_branches"$'\n'"$branch"
            else
                # --no-optional-locks: do not rewrite the index, whose mtime
                # the recent check reads.
                dirty="$(git --no-optional-locks -C "$path" status --porcelain | wc -l | tr -d ' ')"
                if [ "$dirty" != 0 ]; then
                    echo "  KEEP    $path  [$name] $dirty uncommitted change(s); review by hand"
                    kept_wt_branches="$kept_wt_branches"$'\n'"$branch"
                elif [ -n "$branch" ] && contains_line "$open_prs" "$branch"; then
                    echo "  KEEP    $path  [$name] open PR"
                    kept_wt_branches="$kept_wt_branches"$'\n'"$branch"
                elif in_main "$head"; then
                    reason="$(in_use_reason "$path")"
                    if [ -n "$reason" ]; then
                        echo "  KEEP    $path  [$name] clean, all commits in $base, but $reason"
                        kept_wt_branches="$kept_wt_branches"$'\n'"$branch"
                    else
                        echo "  DELETE  $path  [$name] clean, all commits in $base"
                        wt_delete+=("$path")
                        wt_delete_branch+=("$branch")
                    fi
                else
                    echo "  KEEP    $path  [$name] clean, but has commits not in $base"
                    kept_wt_branches="$kept_wt_branches"$'\n'"$branch"
                fi
            fi
        fi
        path="" head="" branch="" locked=0
    }
    # Nothing flush_wt calls parses a worktree list again, so the arrays stay
    # as wt_parse left them.
    wt_parse "$wt_list"
    i=0
    while [ "$i" -lt "${#wt_paths[@]}" ]; do
        path="${wt_paths[i]}" head="${wt_heads[i]}" branch="${wt_branches[i]}" locked="${wt_locked[i]}"
        flush_wt
        i=$((i + 1))
    done

    # ---- local branches ----
    # Sorted out before the leftover directories, as a blob that only a
    # branch or worktree this run deletes holds does not count as held; the
    # lines are printed after the leftovers.
    local -a br_delete=() br_unmerged=()
    local b n
    while IFS= read -r b; do
        if [ "$b" = "$main_branch" ] || [ "$b" = "$current" ]; then
            echo "  KEEP    $b  $main_branch or the current branch"
        elif contains_line "$open_prs" "$b"; then
            echo "  KEEP    $b  open PR"
        elif contains_line "$kept_wt_branches" "$b"; then
            echo "  KEEP    $b  checked out in a kept worktree"
        elif in_main "refs/heads/$b"; then
            echo "  DELETE  $b  all commits in $base"
            br_delete+=("$b")
        else
            n="$(git cherry "$base" "refs/heads/$b" | grep -c '^+' || true)"
            echo "  KEEP    $b  $n commit(s) not in $base (unmerged):"
            git cherry -v "$base" "refs/heads/$b" | grep '^+' | cut -c3-100 | sed 's/^/            /'
            br_unmerged+=("$b")
        fi
        # Full ref names, as refname:short would print heads/v1 for a branch
        # v1 when a tag v1 exists too.
    done < <(git for-each-ref --format='%(refname)' refs/heads | sed 's#^refs/heads/##') > "$job_cache/branches.out"
    if [ "$include_unmerged" = 1 ] && [ "${#br_unmerged[@]}" -gt 0 ]; then
        br_delete+=("${br_unmerged[@]}")
    fi

    # ---- remote branches: listed only ----
    # Also sorted out before the leftover directories, as the remote branches
    # listed for deletion do not hold blobs either; printed below.
    local remote_merged=""
    while IFS= read -r b; do
        b="${b#refs/remotes/"$remote"/}"
        if [ "$b" = HEAD ] || [ "$b" = "$main_branch" ]; then continue; fi
        contains_line "$open_prs" "$b" && continue
        if in_main "refs/remotes/$remote/$b"; then remote_merged="$remote_merged $b"; fi
    done < <(git for-each-ref --format='%(refname)' "refs/remotes/$remote")

    # The plan the leftover checks leave out of the holders (held_skip).
    plan_br="" plan_remote="" plan_wt="" late_kept="" late_kept_wt=""
    if [ "${#br_delete[@]}" -gt 0 ]; then plan_br="$(printf '%s\n' "${br_delete[@]}")"; fi
    if [ "${#wt_delete[@]}" -gt 0 ]; then plan_wt="$(printf '%s\n' "${wt_delete[@]}")"; fi
    for b in $remote_merged; do plan_remote="$plan_remote$b"$'\n'; done

    # ---- leftover directories under <main worktree>/.claude/worktrees ----
    local -a lo_delete=()
    local lo_root="$main_wt/.claude/worktrees" regs="" d phys lo_any=0 reason
    echo
    echo "== Leftover directories in $lo_root (not registered worktrees)"
    if [ -z "$main_wt" ]; then
        echo "ERROR: 'git worktree list' named no main worktree; leftover directories not checked" >&2
        return 1
    fi
    if ! regs="$(registered_paths)"; then
        echo "ERROR: 'git worktree list' failed; leftover directories not checked" >&2
        return 1
    fi
    if [ -d "$lo_root" ]; then
        # -type d: a symlink here is not followed or listed.
        while IFS= read -r d; do
            phys="$(phys_path "$d")"
            if contains_line "$regs" "$phys"; then continue; fi
            lo_any=1
            reason="$(in_use_reason "$d" leftover)"
            if [ -n "$reason" ]; then
                echo "  KEEP    $d  not a registered worktree, but $reason"
            elif leftover_check "$d"; then
                echo "  DELETE  $d  not a registered worktree; nothing would be lost ($lo_summary)"
                lo_delete+=("$d")
            else
                echo "  KEEP    $d  not a registered worktree; $lo_reason"
                print_lo_examples
            fi
        done < <(find "$lo_root" -mindepth 1 -maxdepth 1 -type d -print | LC_ALL=C sort)
    fi
    if [ "$lo_any" = 0 ]; then echo "  none"; fi

    echo
    echo "== Local branches"
    cat "$job_cache/branches.out"

    echo
    echo "== Remote branches in $base (not deleted by this script)"
    if [ -n "$remote_merged" ]; then
        for b in $remote_merged; do echo "  $b"; done
        echo "  To delete them yourself:  git push $remote --delete$remote_merged"
    else
        echo "  none"
    fi

    echo
    echo "Summary: ${#wt_delete[@]} worktree(s), ${#lo_delete[@]} leftover director(ies) and ${#br_delete[@]} branch(es) to delete;" \
         "${#br_unmerged[@]} unmerged branch(es) $([ "$include_unmerged" = 1 ] && echo included || echo kept)."
    if [ "$gh_ok" != 1 ]; then echo "Open PRs were not checked."; fi
    if [ "$execute" != 1 ]; then
        echo "Dry run: nothing changed. Re-run with --execute to apply."
        return 0
    fi

    local backup_dir backup
    backup_dir="$(cd "$(git rev-parse --git-common-dir)" && pwd)/cleanup-backups"
    mkdir -p "$backup_dir"
    backup="$backup_dir/branches.$(date +%Y%m%d-%H%M%S).txt"
    git for-each-ref --format='%(refname:lstrip=2) %(objectname)' refs/heads > "$backup"
    echo "Branch tips saved to $backup"

    local p failed=0 removed
    if [ "${#wt_delete[@]}" -gt 0 ]; then
        for i in "${!wt_delete[@]}"; do
            p="${wt_delete[$i]}"
            if [ ! -d "$p" ]; then continue; fi
            # A job may have started, or a process begun using it, since the
            # listing above: check again right before deleting.
            refresh_jobs
            refresh_procs
            reason="$(in_use_reason "$p")"
            if [ -n "$reason" ]; then
                echo "kept worktree $p: $reason (checked again before deleting)"
                # The worktree and its branch stay, so they hold blobs again.
                late_kept="$late_kept"$'\n'"${wt_delete_branch[$i]}"
                late_kept_wt="$late_kept_wt"$'\n'"$p"
                continue
            fi
            # Clear Python bytecode caches first, which leaves git less to
            # delete. This does not prevent the failure handled below: on some
            # network file systems, `git worktree remove` can stop with
            # "Directory not empty" after it has unregistered the worktree and
            # deleted part of it, for a cause not known. What was left in the
            # cases seen was content git held, and __pycache__.
            if [ -n "$(find "$p" -type d -name __pycache__ -prune -print -quit 2>/dev/null)" ]; then
                find "$p" -type d -name __pycache__ -prune -exec rm -rf {} + 2>/dev/null || true
                echo "cleared __pycache__ in $p"
            fi
            removed=0
            if git worktree remove "$p"; then removed=1; fi
            # Each check --execute makes reads the refs and worktrees again.
            snap_ok=0
            if [ "$removed" = 1 ]; then
                echo "removed worktree $p"
            elif [ ! -d "$p" ]; then
                failed=1
            elif ! regs="$(registered_paths)"; then
                echo "  kept $p: 'git worktree list' failed, so it is not known whether git still has it" >&2
                failed=1
            elif contains_line "$regs" "$(phys_path "$p")"; then
                failed=1  # git kept the worktree; its error is above
            elif leftover_check "$p"; then
                if remove_leftover "$p"; then
                    echo "removed leftover files in $p (all content in git)"
                else
                    echo "  git unregistered $p and nothing in it is missing from git, but rm -rf failed too; rm -rf it later" >&2
                    failed=1
                fi
            else
                echo "  KEEP    $p  git unregistered it but left files; $lo_reason" >&2
                print_lo_examples >&2
                # git deleted part of it, and the branch may hold the only
                # other copy of what it deleted: keep the branch too.
                late_kept="$late_kept"$'\n'"${wt_delete_branch[$i]}"
                failed=1
            fi
        done
    fi
    if [ "${#lo_delete[@]}" -gt 0 ]; then
        for p in "${lo_delete[@]}"; do
            if [ ! -d "$p" ]; then continue; fi
            # Check again right before deleting: a job or process may use it,
            # a new worktree may have been registered there, or a file added,
            # since the listing.
            refresh_jobs
            refresh_procs
            reason="$(in_use_reason "$p" leftover)"
            if [ -n "$reason" ]; then
                echo "kept leftover $p: $reason (checked again before deleting)"
                continue
            fi
            if ! regs="$(registered_paths)"; then
                echo "kept leftover $p: 'git worktree list' failed" >&2
                failed=1
                continue
            fi
            if contains_line "$regs" "$(phys_path "$p")"; then
                echo "kept leftover $p: it is now a registered worktree (checked again before deleting)"
                continue
            fi
            # Read the refs and worktrees again: another process may have
            # moved or deleted one since the previous check.
            snap_ok=0
            if ! leftover_check "$p"; then
                echo "kept leftover $p: $lo_reason (checked again before deleting)"
                print_lo_examples
                continue
            fi
            if remove_leftover "$p"; then
                echo "removed leftover $p (all content in git)"
            else
                echo "  could not remove leftover $p" >&2
                failed=1
            fi
        done
    fi
    git worktree prune
    if [ "${#br_delete[@]}" -gt 0 ]; then
        for b in "${br_delete[@]}"; do
            if contains_line "$late_kept" "$b"; then
                echo "kept branch $b: its worktree was kept"
                continue
            fi
            if git branch -D -q "$b"; then echo "deleted branch $b"; else failed=1; fi
        done
    fi
    if [ "$failed" = 1 ]; then echo "Some deletions failed; see above." >&2; return 1; fi
    echo "Done."
}

self_test() {
    local script tmp out fails=0 ver
    # The fixture needs `git worktree` (git 2.17+). Skip on older git with the
    # fix rather than fail halfway through building the fixture, so `make test`
    # stays usable.
    ver="$(git --version | awk '{ print $3 }')"
    if ! printf '%s\n' "$ver" | awk -F. '{ exit !($1 > 2 || ($1 == 2 && $2 >= 17)) }'; then
        echo "SKIP: the git_cleanup.sh self-test needs git 2.17 or newer; $(command -v git) is $ver"
        return 0
    fi
    script="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/git_cleanup_test.XXXXXX")"
    trap 'rm -rf "$tmp"' RETURN
    export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
    export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
    export GIT_CONFIG_NOSYSTEM=1 HOME="$tmp"
    # Never ask the real scheduler about fixture paths; the in-use tests below
    # put stub squeue/scontrol/qstat commands first on PATH instead.
    export GIT_CLEANUP_SCHEDULER=none
    # Make the fixture look old, so that the recent rule keeps only the
    # worktrees a test creates afterwards. touch -h -t works with GNU and BSD
    # touch; -h dates a symlink itself rather than creating its missing target.
    backdate() { find "$@" -exec touch -h -t 202001010000 {} +; }
    unset GIT_CLEANUP_BASE

    expect() {  # expect <description> <pattern> (grep -E against $out)
        if grep -qE -- "$2" <<<"$out"; then echo "  ok    $1"
        else echo "  FAIL  $1 (no match for: $2)"; fails=$((fails + 1)); fi
    }
    expect_ref() {  # expect_ref <present|absent> <branch> [repo, default $tmp/work]
        if git -C "${3:-$tmp/work}" rev-parse -q --verify "refs/heads/$2" >/dev/null; then
            [ "$1" = present ] && echo "  ok    $2 kept" || { echo "  FAIL  $2 should be deleted"; fails=$((fails + 1)); }
        else
            [ "$1" = absent ] && echo "  ok    $2 deleted" || { echo "  FAIL  $2 should be kept"; fails=$((fails + 1)); }
        fi
    }

    (
        set -e
        cd "$tmp"
        git init -q --bare origin.git
        git init -q work && cd work
        git checkout -q -b main
        echo a > a.txt && git add a.txt && git commit -qm A
        git remote add origin ../origin.git && git push -q origin main
        # merged: merged with a merge commit
        git checkout -q -b merged && echo b > b.txt && git add b.txt && git commit -qm B
        git push -q origin merged
        git checkout -q main && git merge -q --no-ff --no-edit merged
        # rebased: the same change reached main as a different commit
        git checkout -q -b rebased main~0 && echo c > c.txt && git add c.txt && git commit -qm C
        git checkout -q main && echo e > e.txt && git add e.txt && git commit -qm E
        git cherry-pick rebased >/dev/null
        # wt-merged / wt-dirty: merged branches checked out in worktrees
        git branch wt-merged main && git branch wt-dirty main
        git push -q origin main
        # unmerged: a commit main does not have
        git checkout -q -b unmerged && echo d > d.txt && git add d.txt && git commit -qm D
        git checkout -q main
        git worktree add -q ../wt-clean wt-merged
        git worktree add -q ../wt-dirty wt-dirty
        echo edit >> ../wt-dirty/a.txt
        # An ignored bytecode cache in a worktree that will be removed.
        echo '__pycache__/' >> .git/info/exclude
        mkdir -p ../wt-clean/sub/__pycache__ && echo x > ../wt-clean/sub/__pycache__/m.cpython-39.pyc
        # Leftover directories under .claude/worktrees, next to a registered
        # worktree there. lo-clean holds only what git or the main checkout
        # has: committed files, __pycache__, a .git pointer, and an ignored
        # .env.local and _data link like those make worktree-setup puts in a
        # worktree. lo-new also holds a file git does not have.
        printf '.claude/\n.env.local\n_data\n' >> .git/info/exclude
        echo 'LOCAL=1' > .env.local && ln -s ../data-root _data
        git worktree add -q --detach .claude/worktrees/wt-reg main
        lo=.claude/worktrees
        mkdir -p $lo/lo-clean/pkg/__pycache__ $lo/lo-new
        cp a.txt b.txt .env.local $lo/lo-clean/ && ln -s ../data-root $lo/lo-clean/_data
        echo x > $lo/lo-clean/pkg/__pycache__/m.cpython-39.pyc
        echo "gitdir: $tmp/work/.git/worktrees/lo-clean" > $lo/lo-clean/.git
        cp a.txt $lo/lo-new/ && echo 'not committed' > $lo/lo-new/notes.txt
    ) || { echo "FAIL: could not build the fixture"; return 1; }
    backdate "$tmp"

    echo "dry run:"
    out="$(bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "merged branch is deleted" '^  DELETE  merged  '
    expect "rebased branch counts as merged" '^  DELETE  rebased  '
    expect "unmerged branch is kept and its commit shown" '^  KEEP    unmerged  1 commit'
    expect "clean worktree is removed" 'DELETE  .*/wt-clean  \[wt-merged\]'
    expect "dirty worktree is kept" 'KEEP    .*/wt-dirty  \[wt-dirty\] 1 uncommitted'
    expect "branch of a kept worktree is kept" '^  KEEP    wt-dirty  checked out in a kept worktree'
    expect "base is origin/main" '^base: origin/main \(default\)'
    expect "main is kept" '^  KEEP    main  main or the current branch'
    expect "merged remote branch is listed" 'git push origin --delete merged'
    expect "dry run says nothing changed" 'Dry run: nothing changed'
    expect "leftover with only content git has is deleted" 'DELETE  .*/\.claude/worktrees/lo-clean  not a registered worktree; nothing would be lost \(4 file'
    expect "leftover with a new file is kept" 'KEEP    .*/\.claude/worktrees/lo-new  not a registered worktree; 1 file\(s\) git does not hold'
    expect "the new file is named" '^            notes\.txt$'
    expect "leftovers are counted in the summary" '^Summary: .* 1 leftover director'
    if grep -qE 'wt-reg  not a registered' <<<"$out"; then
        echo "  FAIL  registered worktree under .claude/worktrees listed as a leftover"; fails=$((fails + 1))
    else
        echo "  ok    registered worktree under .claude/worktrees not listed as a leftover"
    fi
    expect_ref present merged

    echo "dry run from a linked worktree:"
    out="$(cd "$tmp/wt-clean" && bash "$script" --no-gh 2>&1)"
    expect "main checkout is kept" "KEEP    .*/work  \[main\] main checkout"
    expect "current worktree is kept" 'KEEP    .*/wt-clean  \[wt-merged\] main checkout or the current one'
    expect "branch of the current worktree is kept" '^  KEEP    wt-merged  '
    if grep -qE 'DELETE  .*/work  ' <<<"$out"; then
        echo "  FAIL  main checkout listed for DELETE"; fails=$((fails + 1))
    else
        echo "  ok    main checkout not listed for DELETE"
    fi
    expect "leftovers of the main checkout are listed" 'DELETE  .*/work/\.claude/worktrees/lo-clean  not a registered worktree'

    echo "--execute:"
    out="$(bash "$script" --no-gh "$tmp/work" --execute 2>&1)" || true
    expect "backup written" 'Branch tips saved to .*/cleanup-backups/branches\.'
    expect "__pycache__ cleared before removing a worktree" '^cleared __pycache__ in .*/wt-clean$'
    expect_ref absent merged
    expect_ref absent rebased
    expect_ref absent wt-merged
    expect_ref present unmerged
    expect_ref present wt-dirty
    expect_ref present main
    if [ -d "$tmp/wt-clean" ]; then echo "  FAIL  wt-clean should be removed"; fails=$((fails + 1)); else echo "  ok    wt-clean removed"; fi
    if [ -d "$tmp/wt-dirty" ]; then echo "  ok    wt-dirty kept"; else echo "  FAIL  wt-dirty should be kept"; fails=$((fails + 1)); fi
    expect "leftover is removed" '^removed leftover .*/lo-clean \(all content in git\)$'
    if [ -e "$tmp/work/.claude/worktrees/lo-clean" ]; then echo "  FAIL  lo-clean should be removed"; fails=$((fails + 1)); else echo "  ok    lo-clean removed"; fi
    if [ -f "$tmp/work/.claude/worktrees/lo-new/notes.txt" ]; then echo "  ok    lo-new kept"; else echo "  FAIL  lo-new should be kept"; fails=$((fails + 1)); fi

    echo "--execute --include-unmerged:"
    out="$(bash "$script" --no-gh "$tmp/work" --execute --include-unmerged 2>&1)" || true
    expect_ref absent unmerged
    expect_ref present wt-dirty
    # In-use checks. Every worktree below is clean and at main, so only
    # an in-use check keeps it. The stub squeue prints "id<TAB>array job id
    # <TAB>WorkDir<TAB>command" lines, as `squeue -o '%A\t%F\t%Z\t%o'` does
    # (for a job that is not an array, %F is its own id):
    #   4242: WorkDir wt-job-2; its command file on disk has `cd wt-cmdfile`.
    #   4343: its command file cannot be read, so the script comes from the
    #         stub `scontrol write batch_script`, which cds to wt-script
    #         through the symlink link/.
    #   4444: WorkDir is current/src, with current a symlink to wt-code; its
    #         job script, out/jobs/<id>/job.sbatch.sh, has --chdir=cur2/src
    #         (cur2 -> wt-ghc2). Neither path contains the worktree's name, so
    #         only the "runs from" check finds them.
    #   4545: listed from the second squeue call on, WorkDir wt-late.
    #   4646: WorkDir "my link/src", with a space, my link -> wt-sp.
    #   4747: its command is flink.sh, a symlink to a file in wt-flink.
    #   4848: its script has --chdir="q link/src", quoted, q link -> wt-qchd.
    #   4949: WorkDir cur3 (-> wt-bin), and its command is a binary, whose
    #         bytes must not hide the WorkDir.
    # Grid Engine job 777 has cwd: wt-sge; 778 ends before `qstat -j`; 779's
    # script_file is relative to its sge_o_workdir and cds to wt-sgerel. wt-job, a prefix of wt-job-2, is
    # named by no job. Where $tmp is itself behind a symlink, every stub path
    # is one too.
    (
        set -e
        cd "$tmp/work"
        for w in wt-old wt-job wt-job-2 wt-cmdfile wt-script wt-late wt-sge wt-code wt-ghc2 wt-proc wt-pcmd \
            wt-sp wt-flink wt-qchd wt-bin wt-sgerel; do
            git worktree add -q --detach "$tmp/$w" main
        done
        mkdir -p "$tmp/logs" "$tmp/out/jobs/20261202-000000-abc123" "$tmp/fakeproc" \
            "$tmp/bin-slurm" "$tmp/bin-sge" "$tmp/bin-fail" "$tmp/bin-bad" "$tmp/bin-wrap"
        ln -s . "$tmp/link"   # job 4343 names wt-script through this symlink
        ln -s wt-code "$tmp/current" && ln -s wt-ghc2 "$tmp/cur2"
        ln -s wt-sp "$tmp/my link" && ln -s wt-qchd "$tmp/q link" && ln -s wt-bin "$tmp/cur3"
        ln -s wt-flink/run.sh "$tmp/flink.sh"
        printf '#!/bin/bash\n#SBATCH --chdir="%s/q link/src"\n./run.sh\n' "$tmp" > "$tmp/logs/job4848.sh"
        cp "$(command -v true)" "$tmp/logs/prog" && chmod +x "$tmp/logs/prog"
        mkdir -p "$tmp/sgehome" && printf '#!/bin/sh\ncd %s/wt-sgerel\n' "$tmp" > "$tmp/sgehome/rel.sh"
        printf '#!/bin/bash\ncd %s/wt-cmdfile\n./run.sh\n' "$tmp" > "$tmp/logs/job4242.sbatch.sh"
        jd="$tmp/out/jobs/20261202-000000-abc123"
        printf '#!/bin/bash\n#SBATCH --job-name=job-1\n#SBATCH --chdir=%s/cur2/src\n#SBATCH --output=%s/logs/x.log\nset -euo pipefail\n./run.sh\n' \
            "$tmp" "$tmp" > "$jd/job.sbatch.sh"
        cat > "$tmp/bin-slurm/squeue" <<'EOF'
#!/bin/sh
T=@TMP@
d="$(dirname "$0")"
n=$(($(cat "$d/calls" 2>/dev/null || echo 0) + 1))
echo "$n" > "$d/calls"
printf '4242\t4242\t%s/wt-job-2\t%s/logs/job4242.sbatch.sh\n' "$T" "$T"
printf '4343\t4343\t/elsewhere\t/elsewhere/b.sh\n'
printf '4444\t4444\t%s/current/src\t%s/out/jobs/20261202-000000-abc123/job.sbatch.sh\n' "$T" "$T"
if [ "$n" -gt 1 ]; then printf '4545\t4545\t%s/wt-late\t/elsewhere/c.sh\n' "$T"; fi
printf '4646\t4646\t%s/my link/src\t/elsewhere/d.sh\n' "$T"
printf '4747\t4747\t/elsewhere\t%s/flink.sh\n' "$T"
printf '4848\t4848\t/elsewhere\t%s/logs/job4848.sh\n' "$T"
printf '4949\t4949\t%s/cur3\t%s/logs/prog\n' "$T" "$T"
EOF
        cat > "$tmp/bin-slurm/scontrol" <<'EOF'
#!/bin/sh
T=@TMP@
if [ "$1 $2 $3" = "write batch_script 4343" ]; then
    printf '#!/bin/bash\ncd "%s/link/wt-script" && ./run.sh\n' "$T"
else
    exit 1
fi
EOF
        cat > "$tmp/bin-sge/qstat" <<'EOF'
#!/bin/sh
T=@TMP@
if [ "$1" = -u ]; then
    printf 'job-ID  prior  name  user  state\n------------------------------\n    777 0.5 a u r\n    778 0.5 b u r\n    779 0.5 c u qw\n'
elif [ "$1" = -j ] && [ "$2" = 777 ]; then
    printf 'job_number:  777\ncwd:  %s/wt-sge\nscript_file:  /elsewhere/a.sh\n' "$T"
elif [ "$1" = -j ] && [ "$2" = 779 ]; then
    printf 'job_number:  779\nsge_o_workdir:  %s/sgehome\ncwd:  /elsewhere\nscript_file:  rel.sh\n' "$T"
else
    printf 'Following jobs do not exist: \n%s\n' "$2" >&2
    exit 1
fi
EOF
        printf '#!/bin/sh\necho "squeue: error: cannot reach slurmctld" >&2\nexit 1\n' > "$tmp/bin-fail/squeue"
        printf '#!/bin/sh\necho "slurm_load_jobs error: Socket timed out"\n' > "$tmp/bin-bad/squeue"
        # A qstat that is a site's wrapper, not Grid Engine: a usage line, exit 0.
        printf '#!/bin/sh\necho "usage: qstat [options]"\n' > "$tmp/bin-wrap/qstat"
        sed -i.orig "s|@TMP@|$tmp|" "$tmp/bin-slurm/squeue" "$tmp/bin-slurm/scontrol" "$tmp/bin-sge/qstat"
        chmod +x "$tmp"/bin-*/*
    ) || { echo "FAIL: could not build the in-use fixture"; return 1; }
    backdate "$tmp"
    git -C "$tmp/work" worktree add -q -b fresh "$tmp/wt-fresh" main   # new, like a subagent's
    mkdir "$tmp/work/.claude/worktrees/lo-fresh" && cp "$tmp/work/a.txt" "$tmp/work/.claude/worktrees/lo-fresh/"

    echo "in use: no scheduler, default --recent-minutes:"
    out="$(bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "no scheduler is noted" 'note: no batch scheduler command .* found'
    expect "fresh worktree is kept by the recent rule" 'KEEP    .*/wt-fresh  \[fresh\] clean, all commits in origin/main, but created or changed 0 min ago'
    expect "branch of the fresh worktree is kept" '^  KEEP    fresh  checked out in a kept worktree'
    expect "old worktree is deleted" 'DELETE  .*/wt-old  \[\(detached\)\] clean'
    expect "without a scheduler, a job's worktree is deleted" 'DELETE  .*/wt-job-2  '
    expect "fresh leftover is kept by the recent rule" 'KEEP    .*/lo-fresh  not a registered worktree, but created or changed 0 min ago'

    echo "in use: --recent-minutes 0:"
    out="$(bash "$script" --no-gh "$tmp/work" --recent-minutes 0 2>&1)"
    expect "fresh worktree is deleted" 'DELETE  .*/wt-fresh  \[fresh\] clean'
    expect "its branch is deleted" '^  DELETE  fresh  all commits'
    if grep -q '^  recent:' <<<"$out"; then echo "  FAIL  recent rule still announced"; fails=$((fails + 1)); else echo "  ok    recent rule off"; fi
    expect "fresh leftover is deleted" 'DELETE  .*/lo-fresh  not a registered worktree; nothing would be lost'

    echo "in use: stub Slurm (squeue, scontrol):"
    rm -f "$tmp/bin-slurm/calls"
    out="$(PATH="$tmp/bin-slurm:$PATH" GIT_CLEANUP_SCHEDULER=slurm bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "jobs are counted" 'batch jobs: 7 running or pending job\(s\) of .* checked with squeue'
    expect "worktree in a job's WorkDir is kept" 'KEEP    .*/wt-job-2  \[\(detached\)\] .*in use by job 4242 \(runs from .*/wt-job-2\)$'
    expect "worktree named in a job's command file is kept" 'KEEP    .*/wt-cmdfile  .*in use by job 4242 \(its script names it\)$'
    expect "worktree named in a job's batch script (scontrol) is kept" 'KEEP    .*/wt-script  .*in use by job 4343 \(its script names it\)$'
    expect "worktree its WorkDir resolves into is kept" 'KEEP    .*/wt-code  .*in use by job 4444 \(runs from .*/current/src\)$'
    expect "worktree its --chdir resolves into is kept" 'KEEP    .*/wt-ghc2  .*in use by job 4444 \(runs from .*/cur2/src\)$'
    expect "worktree a WorkDir with a space resolves into is kept" 'KEEP    .*/wt-sp  .*in use by job 4646 \(runs from .*/my link/src\)$'
    expect "worktree a command symlink points into is kept" 'KEEP    .*/wt-flink  .*in use by job 4747 \(runs from .*/flink.sh\)$'
    expect "worktree a quoted --chdir with a space resolves into is kept" 'KEEP    .*/wt-qchd  .*in use by job 4848 \(runs from .*/q link/src\)$'
    expect "worktree a binary job's WorkDir resolves into is kept" 'KEEP    .*/wt-bin  .*in use by job 4949 \(runs from .*/cur3\)$'
    expect "prefix of a job's worktree is deleted" 'DELETE  .*/wt-job  \[\(detached\)\]'
    expect "an unused worktree is deleted" 'DELETE  .*/wt-old  \[\(detached\)\] clean, all commits in origin/main$'
    expect "a job not yet listed does not keep its worktree" 'DELETE  .*/wt-late  '
    expect "fresh worktree is still kept" 'KEEP    .*/wt-fresh  .*created or changed'

    echo "in use: stub Grid Engine (qstat):"
    out="$(PATH="$tmp/bin-sge:$PATH" GIT_CLEANUP_SCHEDULER=sge bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "a job that ended before qstat -j is skipped" 'batch jobs: 2 running or pending job\(s\) of .* checked with qstat'
    expect "worktree in a job's cwd is kept" 'KEEP    .*/wt-sge  .*in use by job 777 \(runs from .*/wt-sge\)$'
    expect "worktree a relative script_file names is kept" 'KEEP    .*/wt-sgerel  .*in use by job 779 \(its script names it\)$'
    expect "other worktrees are deleted" 'DELETE  .*/wt-job-2  '

    echo "in use: squeue fails:"
    out="$(PATH="$tmp/bin-fail:$PATH" GIT_CLEANUP_SCHEDULER=slurm bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "failure is noted" 'note: listing your batch jobs failed \(squeue failed: squeue: error: cannot reach slurmctld\)'
    expect "clean, merged worktrees are kept" 'KEEP    .*/wt-old  .*could not list your batch jobs'
    expect "leftovers are kept" 'KEEP    .*/lo-new  not a registered worktree, but could not list your batch jobs'

    echo "in use: squeue prints something that is not a job:"
    out="$(PATH="$tmp/bin-bad:$PATH" GIT_CLEANUP_SCHEDULER=slurm bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "clean, merged worktrees are kept" 'KEEP    .*/wt-old  .*could not list your batch jobs \(squeue printed a line that is not a job: slurm_load_jobs error'

    echo "in use: qstat prints something that is not a job list:"
    out="$(PATH="$tmp/bin-wrap:$PATH" GIT_CLEANUP_SCHEDULER=sge bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "clean, merged worktrees are kept" 'KEEP    .*/wt-old  .*could not list your batch jobs \(qstat -u printed something that is not a Grid Engine job list: usage: qstat'

    # The process list as refresh_procs writes it, read by proc_using
    # directly, so this runs without /proc too: process 42's working
    # directory could not be read (an empty field) and its command line
    # names wt-pfield; process 43 works in wt-pfield2.
    echo "in use: process list with an empty working-directory field:"
    mkdir -p "$tmp/procfields" "$tmp/wt-pfield" "$tmp/wt-pfield2"
    printf '42\t\t%s/wt-pfield/run.sh --flag\n43\t%s/wt-pfield2\tsleep 60\n' "$tmp" "$tmp" > "$tmp/procfields/procs"
    out="$(job_cache="$tmp/procfields"; proc_state=ok; proc_using "$tmp/wt-pfield")" || true
    expect "an empty working directory does not take the command line's place" '^42 \(.*/wt-pfield/run\.sh, command line\)$'
    out="$(job_cache="$tmp/procfields"; proc_state=ok; proc_using "$tmp/wt-pfield2")" || true
    expect "a working directory is still found" '^43 \(sleep, working directory\)$'

    # phys_path, which every worktree-path comparison uses: the physical
    # path, or the path as given when it cannot be resolved.
    echo "physical paths:"
    out="$(phys_path "$tmp/link/work")" || true
    if [ "$out" = "$(cd "$tmp/work" && pwd -P)" ]; then echo "  ok    a path through a symlink is resolved"
    else echo "  FAIL  a path through a symlink is resolved (got: $out)"; fails=$((fails + 1)); fi
    out="$(phys_path "$tmp/link/no-such-dir/x")" || true
    if [ "$out" = "$(cd "$tmp" && pwd -P)/no-such-dir/x" ]; then echo "  ok    a missing path is resolved through its existing parent"
    else echo "  FAIL  a missing path is resolved through its existing parent (got: $out)"; fails=$((fails + 1)); fi
    out="$(phys_path "relative/dir")" || true
    if [ "$out" = relative/dir ]; then echo "  ok    a relative path is given back as it is"
    else echo "  FAIL  a relative path is given back as it is (got: $out)"; fails=$((fails + 1)); fi
    if [ "$(id -u)" != 0 ]; then
        mkdir -p "$tmp/noperm/sub" && chmod 000 "$tmp/noperm"
        out="$(phys_path "$tmp/link/noperm/sub")" || true
        chmod 755 "$tmp/noperm"
        if [ "$out" = "$tmp/link/noperm/sub" ]; then echo "  ok    a path that cannot be resolved is given back as it is"
        else echo "  FAIL  a path that cannot be resolved is given back as it is (got: $out)"; fails=$((fails + 1)); fi
    fi

    echo "in use: processes:"
    if [ -r "/proc/$$/cmdline" ]; then
        local p1 p2 _
        # Output to /dev/null: sh's sleep outlives the kill of p2 and would
        # hold the caller's pipe open until it ends.
        (cd "$tmp/wt-proc" && exec sleep 60) >/dev/null 2>&1 & p1=$!
        (cd "$tmp" && exec sh -c 'sleep 60; :' "$tmp/wt-pcmd/run.sh") >/dev/null 2>&1 & p2=$!
        for _ in $(seq 1 50); do
            if [ "$(readlink "/proc/$p1/cwd" 2>/dev/null)" = "$(cd "$tmp/wt-proc" && pwd -P)" ] \
                && grep -q wt-pcmd "/proc/$p2/cmdline" 2>/dev/null; then break; fi
            sleep 0.1
        done
        out="$(bash "$script" --no-gh "$tmp/work" 2>&1)"
        # The same with a find that has no -printf (as busybox find), so
        # each working directory is read with readlink instead.
        mkdir -p "$tmp/bin-find"
        {
            printf '#!/bin/sh\nreal='\''%s'\''\n' "$(command -v find)"
            cat <<'EOF'
for a in "$@"; do
    if [ "$a" = -printf ]; then echo "find: unknown predicate -printf" >&2; exit 1; fi
done
exec "$real" "$@"
EOF
        } > "$tmp/bin-find/find"
        chmod +x "$tmp/bin-find/find"
        local out_nofind
        out_nofind="$(PATH="$tmp/bin-find:$PATH" bash "$script" --no-gh "$tmp/work" 2>&1)"
        kill "$p1" "$p2" 2>/dev/null || true
        wait "$p1" "$p2" 2>/dev/null || true
        expect "processes are counted" '^  processes: [0-9]+ of your processes on '
        expect "worktree a process works in is kept" "KEEP    .*/wt-proc  .*in use by process $p1 \\(sleep, working directory\\)$"
        expect "worktree a command line names is kept" "KEEP    .*/wt-pcmd  .*in use by process $p2 \\(sh, command line\\)$"
        expect "an unused worktree is deleted" 'DELETE  .*/wt-old  \[\(detached\)\] clean, all commits in origin/main$'
        out="$out_nofind"
        expect "without find -printf, worktree a process works in is kept" "KEEP    .*/wt-proc  .*in use by process $p1 \\(sleep, working directory\\)$"
        expect "without find -printf, worktree a command line names is kept" "KEEP    .*/wt-pcmd  .*in use by process $p2 \\(sh, command line\\)$"
    else
        echo "  SKIP  no /proc here; the process check is not tested"
    fi
    out="$(GIT_CLEANUP_PROC_ROOT="$tmp/fakeproc" bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "a process list without this script is not trusted" 'note: listing .*/fakeproc did not show this script.s own process; clean, merged worktrees are kept'
    expect "clean, merged worktrees are kept" 'KEEP    .*/wt-old  .*could not list your processes'
    out="$(GIT_CLEANUP_PROC_ROOT="$tmp/no-such-proc" bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "without /proc the check is skipped and noted" 'note: no .*/no-such-proc here; worktrees were not checked for processes'

    echo "in use: stub Slurm, --execute:"
    rm -f "$tmp/bin-slurm/calls"
    out="$(PATH="$tmp/bin-slurm:$PATH" GIT_CLEANUP_SCHEDULER=slurm bash "$script" --no-gh "$tmp/work" --execute 2>&1)" || true
    expect "a job that appears before deletion keeps its worktree" 'kept worktree .*/wt-late: in use by job 4545 \(runs from .*/wt-late\) \(checked again before deleting\)'
    expect "old worktree is removed" 'removed worktree .*/wt-old$'
    expect "prefix worktree is removed" 'removed worktree .*/wt-job$'
    for w in wt-fresh wt-job-2 wt-cmdfile wt-script wt-late wt-code wt-ghc2 wt-sp wt-flink wt-qchd wt-bin; do
        if [ -d "$tmp/$w" ]; then echo "  ok    $w kept"; else echo "  FAIL  $w should be kept"; fails=$((fails + 1)); fi
    done
    for w in wt-old wt-job wt-sge wt-sgerel wt-proc wt-pcmd; do
        if [ -d "$tmp/$w" ]; then echo "  FAIL  $w should be removed"; fails=$((fails + 1)); else echo "  ok    $w removed"; fi
    done
    expect_ref present fresh

    # An array job: squeue lists tasks 5001-5200 of array job 5000 (%F),
    # with WorkDir wt-arr and a command that cannot be read, so its script
    # comes from the stub `scontrol write batch_script`, which logs each call
    # and cds to wt-arr-cd. Job 5300 is not an array; its WorkDir is
    # wt-arr-solo. From the second squeue call on, task 5201 of the same
    # array job is listed too. wt-arr is a prefix of the other names.
    (
        set -e
        for w in wt-arr wt-arr-cd wt-arr-solo wt-arr-free; do
            git -C "$tmp/work" worktree add -q --detach "$tmp/$w" main
        done
        mkdir -p "$tmp/bin-array"
        cat > "$tmp/bin-array/squeue" <<'EOF'
#!/bin/sh
T=@TMP@
d="$(dirname "$0")"
n=$(($(cat "$d/calls" 2>/dev/null || echo 0) + 1))
echo "$n" > "$d/calls"
i=5001
while [ "$i" -le 5200 ]; do
    printf '%s\t5000\t%s/wt-arr\t/elsewhere/arr.sh\n' "$i" "$T"
    i=$((i + 1))
done
printf '5300\t5300\t%s/wt-arr-solo\t/elsewhere/solo.sh\n' "$T"
if [ "$n" -gt 1 ]; then printf '5201\t5000\t%s/wt-arr\t/elsewhere/arr.sh\n' "$T"; fi
EOF
        cat > "$tmp/bin-array/scontrol" <<'EOF'
#!/bin/sh
T=@TMP@
echo "$*" >> "$(dirname "$0")/scontrol.log"
[ "$1 $2" = "write batch_script" ] || exit 1
if [ "$3" = 5300 ]; then printf '#!/bin/bash\n./run.sh\n'; else printf '#!/bin/bash\ncd %s/wt-arr-cd\n./run.sh\n' "$T"; fi
EOF
        sed -i.orig "s|@TMP@|$tmp|" "$tmp/bin-array/squeue" "$tmp/bin-array/scontrol"
        chmod +x "$tmp/bin-array/squeue" "$tmp/bin-array/scontrol"
        backdate "$tmp"/wt-arr* "$tmp"/work/.git/worktrees/wt-arr*
    ) || { echo "FAIL: could not build the array-job fixture"; return 1; }
    # expect_count <description> <expected> <file>: the file has that many lines.
    expect_count() {
        local got
        got="$(wc -l < "$3" 2>/dev/null | tr -d ' ')" || got=0
        if [ "${got:-0}" = "$2" ]; then echo "  ok    $1"
        else echo "  FAIL  $1 (expected $2 line(s) in ${3##*/}, got ${got:-0})"; fails=$((fails + 1)); fi
    }

    echo "in use: stub Slurm array job of 200 tasks:"
    rm -f "$tmp/bin-array/calls" "$tmp/bin-array/scontrol.log"
    out="$(PATH="$tmp/bin-array:$PATH" GIT_CLEANUP_SCHEDULER=slurm bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "tasks are counted, with the array job" 'batch jobs: 201 running or pending job\(s\) of .* checked with squeue, 200 of them tasks of 1 array job\(s\)'
    expect "worktree an array job runs from is kept, the array job named once" 'KEEP    .*/wt-arr  .*in use by array job 5000, 200 task\(s\) \(runs from .*/wt-arr\)$'
    expect "worktree an array job's script names is kept" 'KEEP    .*/wt-arr-cd  .*in use by array job 5000, 200 task\(s\) \(its script names it\)$'
    expect "a job that is not an array is named as before" 'KEEP    .*/wt-arr-solo  .*in use by job 5300 \(runs from .*/wt-arr-solo\)$'
    expect "an unused worktree is deleted" 'DELETE  .*/wt-arr-free  '
    if grep -qE 'job (500[1-9]|50[1-9][0-9]|51[0-9][0-9]|5200)' <<<"$out"; then
        echo "  FAIL  a task of the array job is named on its own"; fails=$((fails + 1))
    else
        echo "  ok    no task of the array job is named on its own"
    fi
    expect_count "the array job's script is read once (one scontrol call per job)" 2 "$tmp/bin-array/scontrol.log"

    echo "in use: stub Slurm array job, --execute:"
    rm -f "$tmp/bin-array/calls" "$tmp/bin-array/scontrol.log"
    out="$(PATH="$tmp/bin-array:$PATH" GIT_CLEANUP_SCHEDULER=slurm GIT_CLEANUP_DEBUG=1 bash "$script" --no-gh "$tmp/work" --execute 2>&1)" || true
    expect "unused worktree is removed" 'removed worktree .*/wt-arr-free$'
    expect "an unchanged job list is not read again" '^debug: job list unchanged since the last check; nothing read again$'
    expect_count "a new task of a known array job is not read again" 2 "$tmp/bin-array/scontrol.log"
    if [ "$(grep -c '^debug: reading the job text of ' <<<"$out")" = 2 ]; then
        echo "  ok    two job texts read in the whole run"
    else
        echo "  FAIL  expected two job texts read, got: $(grep -c '^debug: reading the job text of ' <<<"$out")"; fails=$((fails + 1))
    fi
    if [ "$(cat "$tmp/bin-array/calls" 2>/dev/null || echo 0)" -ge 3 ]; then
        echo "  ok    squeue asked again before each deletion"
    else
        echo "  FAIL  squeue was not asked again before each deletion"; fails=$((fails + 1))
    fi
    for w in wt-arr wt-arr-cd wt-arr-solo; do
        if [ -d "$tmp/$w" ]; then echo "  ok    $w kept"; else echo "  FAIL  $w should be kept"; fails=$((fails + 1)); fi
    done
    if [ -d "$tmp/wt-arr-free" ]; then echo "  FAIL  wt-arr-free should be removed"; fails=$((fails + 1)); else echo "  ok    wt-arr-free removed"; fi

    # Array job 5400 has three pending tasks, all in WorkDir wt-pend. Without
    # -r, squeue shows them on one line with the array job's own id, as
    # `5400_[1-3]`; with -r, one line per task. Array job 5500 has tasks
    # 5501 and 5502 in wt-split-a and task 5503 in wt-split-b, so its tasks
    # fall into two cache entries.
    (
        set -e
        for w in wt-pend wt-split-a wt-split-b; do
            git -C "$tmp/work" worktree add -q --detach "$tmp/$w" main
        done
        mkdir -p "$tmp/bin-array2"
        cat > "$tmp/bin-array2/squeue" <<'EOF'
#!/bin/sh
T=@TMP@
r=0
for o in "$@"; do case "$o" in -r|--array) r=1 ;; esac; done
if [ "$r" = 1 ]; then
    for i in 1 2 3; do printf '5400\t5400\t%s/wt-pend\t/elsewhere/pend.sh\n' "$T"; done
else
    printf '5400\t5400\t%s/wt-pend\t/elsewhere/pend.sh\n' "$T"
fi
printf '5501\t5500\t%s/wt-split-a\t/elsewhere/split.sh\n' "$T"
printf '5502\t5500\t%s/wt-split-a\t/elsewhere/split.sh\n' "$T"
printf '5503\t5500\t%s/wt-split-b\t/elsewhere/split.sh\n' "$T"
EOF
        printf '#!/bin/sh\nexit 1\n' > "$tmp/bin-array2/scontrol"
        sed -i.orig "s|@TMP@|$tmp|" "$tmp/bin-array2/squeue"
        chmod +x "$tmp/bin-array2/squeue" "$tmp/bin-array2/scontrol"
        backdate "$tmp"/wt-pend "$tmp"/wt-split-* "$tmp"/work/.git/worktrees/wt-pend "$tmp"/work/.git/worktrees/wt-split-*
    ) || { echo "FAIL: could not build the pending and split array-job fixture"; return 1; }

    echo "in use: stub Slurm, a pending array job and one split across directories:"
    out="$(PATH="$tmp/bin-array2:$PATH" GIT_CLEANUP_SCHEDULER=slurm bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "every task is counted, each array job once" 'batch jobs: 6 running or pending job\(s\) of .* checked with squeue, 6 of them tasks of 2 array job\(s\)$'
    expect "a pending array job is named as one, with its task count" 'KEEP    .*/wt-pend  .*in use by array job 5400, 3 task\(s\) \(runs from .*/wt-pend\)$'
    expect "an array job split across directories is named with all its tasks (1)" 'KEEP    .*/wt-split-a  .*in use by array job 5500, 3 task\(s\) \(runs from .*/wt-split-a\)$'
    expect "an array job split across directories is named with all its tasks (2)" 'KEEP    .*/wt-split-b  .*in use by array job 5500, 3 task\(s\) \(runs from .*/wt-split-b\)$'

    echo "in use: stub Grid Engine, --execute (the wt-arr worktrees are no longer in use):"
    out="$(PATH="$tmp/bin-sge:$PATH" GIT_CLEANUP_SCHEDULER=sge GIT_CLEANUP_DEBUG=1 bash "$script" --no-gh "$tmp/work" --execute 2>&1)" || true
    expect "worktrees are removed" 'removed worktree .*/wt-arr-solo$'
    expect "an unchanged qstat list with a job that ended is read again" '^debug: job list unchanged, but a job said to have ended is asked about again$'
    if [ "$(grep -c '^debug: reading the job text of 77[79]$' <<<"$out")" = 2 ]; then
        echo "  ok    qstat -j asked once for each running job"
    else
        echo "  FAIL  expected one qstat -j read each of 777 and 779, got: $(grep -c '^debug: reading the job text of 77[79]$' <<<"$out")"; fails=$((fails + 1))
    fi
    if [ "$(grep -c '^debug: reading the job text of 778$' <<<"$out")" -ge 2 ]; then
        echo "  ok    the job that ended is asked about at every check"
    else
        echo "  FAIL  the job that ended was not asked about again"; fails=$((fails + 1))
    fi

    # Grid Engine job 878 is listed by `qstat -u` every time, but the first
    # `qstat -j 878` says it does not exist, as a transient answer could;
    # from the second on, it gives cwd: wt-sge-again. The list never
    # changes, so only asking about 878 again keeps wt-sge-again.
    (
        set -e
        for w in wt-sge-again wt-sge-free1 wt-sge-free2; do
            git -C "$tmp/work" worktree add -q --detach "$tmp/$w" main
        done
        mkdir -p "$tmp/bin-sge2"
        cat > "$tmp/bin-sge2/qstat" <<'EOF'
#!/bin/sh
T=@TMP@
d="$(dirname "$0")"
if [ "$1" = -u ]; then
    printf 'job-ID  prior  name  user  state\n------------------------------\n    878 0.5 a u r\n'
elif [ "$1" = -j ] && [ "$2" = 878 ]; then
    n=$(($(cat "$d/calls" 2>/dev/null || echo 0) + 1))
    echo "$n" > "$d/calls"
    if [ "$n" -gt 1 ]; then
        printf 'job_number:  878\ncwd:  %s/wt-sge-again\nscript_file:  /elsewhere/a.sh\n' "$T"
    else
        printf 'Following jobs do not exist: \n%s\n' "$2" >&2
        exit 1
    fi
else
    printf 'Following jobs do not exist: \n%s\n' "$2" >&2
    exit 1
fi
EOF
        sed -i.orig "s|@TMP@|$tmp|" "$tmp/bin-sge2/qstat"
        chmod +x "$tmp/bin-sge2/qstat"
        backdate "$tmp"/wt-sge-* "$tmp"/work/.git/worktrees/wt-sge-*
    ) || { echo "FAIL: could not build the second Grid Engine fixture"; return 1; }

    echo "in use: stub Grid Engine, a job first said to have ended, --execute:"
    rm -f "$tmp/bin-sge2/calls"
    out="$(PATH="$tmp/bin-sge2:$PATH" GIT_CLEANUP_SCHEDULER=sge GIT_CLEANUP_DEBUG=1 bash "$script" --no-gh "$tmp/work" --execute 2>&1)" || true
    expect "unused worktrees are removed" 'removed worktree .*/wt-sge-free2$'
    expect "a job said to have ended is asked about again" '^debug: job list unchanged, but a job said to have ended is asked about again$'
    expect "once it is read, an unchanged list is not read again" '^debug: job list unchanged since the last check; nothing read again$'
    if [ -d "$tmp/wt-sge-again" ]; then echo "  ok    wt-sge-again kept"; else echo "  FAIL  wt-sge-again should be kept"; fails=$((fails + 1)); fi
    for w in wt-sge-free1 wt-sge-free2; do
        if [ -d "$tmp/$w" ]; then echo "  FAIL  $w should be removed"; fails=$((fails + 1)); else echo "  ok    $w removed"; fi
    done

    # bin-sge3: job 900 is listed, and `qstat -j 900` says on standard
    # output, not standard error, that it does not exist. With
    # STUB_QSTAT=fail, job 901 is listed too, and `qstat -j 901` fails with
    # its message on standard output. With STUB_QSTAT=noise, only job 902 is
    # listed, and `qstat -j 902` fails with an error on standard error after
    # printing job text that contains "do not exist". bin-pbs: a PBS/Torque
    # qstat, whose list starts with a blank line and has a "Job ID" header;
    # with STUB_QSTAT=empty, it lists no jobs and prints nothing, as PBS
    # does. wt-sge-out is a clean, merged worktree that no job uses.
    (
        set -e
        git -C "$tmp/work" worktree add -q --detach "$tmp/wt-sge-out" main
        mkdir -p "$tmp/bin-sge3" "$tmp/bin-pbs"
        cat > "$tmp/bin-sge3/qstat" <<'EOF'
#!/bin/sh
if [ "$1" = -u ] && [ "${STUB_QSTAT:-}" = noise ]; then
    printf 'job-ID  prior  name  user  state\n------------------------------\n    902 0.5 c u r\n'
elif [ "$1" = -u ]; then
    printf 'job-ID  prior  name  user  state\n------------------------------\n    900 0.5 a u r\n'
    if [ "${STUB_QSTAT:-}" = fail ]; then printf '    901 0.5 b u r\n'; fi
elif [ "$1" = -j ] && [ "$2" = 902 ]; then
    printf 'job_number:  902\njob_name:  files that do not exist\n'
    echo 'error: unable to contact qmaster' >&2
    exit 1
elif [ "$1" = -j ] && [ "$2" = 900 ]; then
    printf 'Following jobs do not exist: \n900\n'
    exit 1
else
    printf 'error: unable to contact qmaster\n'
    exit 1
fi
EOF
        cat > "$tmp/bin-pbs/qstat" <<'EOF'
#!/bin/sh
if [ "${STUB_QSTAT:-}" = empty ]; then exit 0; fi
printf '\nJob ID                    Name             User            Time Use S Queue\n'
printf '%s\n' '------------------------- ---------------- --------------- -------- - -----'
printf '1234.server               job1             u               00:00:01 R batch\n'
EOF
        chmod +x "$tmp/bin-sge3/qstat" "$tmp/bin-pbs/qstat"
        backdate "$tmp/wt-sge-out" "$tmp/work/.git/worktrees/wt-sge-out"
    ) || { echo "FAIL: could not build the qstat output fixture"; return 1; }

    echo "in use: stub Grid Engine, qstat -j reports an ended job on standard output:"
    out="$(PATH="$tmp/bin-sge3:$PATH" GIT_CLEANUP_SCHEDULER=sge bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "the job counts as ended" 'batch jobs: 0 running or pending job\(s\) of .* checked with qstat'
    expect "its worktree is deleted" 'DELETE  .*/wt-sge-out  \[\(detached\)\] clean, all commits in origin/main$'
    out="$(PATH="$tmp/bin-sge3:$PATH" GIT_CLEANUP_SCHEDULER=sge STUB_QSTAT=fail bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "a failing qstat -j is reported with its standard output" 'note: listing your batch jobs failed \(qstat -j 901 failed: error: unable to contact qmaster\)'
    expect "clean, merged worktrees are kept" 'KEEP    .*/wt-sge-out  .*could not list your batch jobs'
    out="$(PATH="$tmp/bin-sge3:$PATH" GIT_CLEANUP_SCHEDULER=sge STUB_QSTAT=noise bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "job text on standard output that says \"do not exist\" does not make a failed job count as ended" 'note: listing your batch jobs failed \(qstat -j 902 failed: error: unable to contact qmaster\)'

    echo "in use: a qstat that is not Grid Engine (PBS/Torque output):"
    out="$(PATH="$tmp/bin-pbs:$PATH" GIT_CLEANUP_SCHEDULER=sge bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "the reason is the first line that is not blank" 'note: listing your batch jobs failed \(qstat -u printed something that is not a Grid Engine job list: Job ID '
    expect "the note says qstat does not look like Grid Engine and names GIT_CLEANUP_SCHEDULER=none" '^  note: this qstat does not look like Grid Engine\. .*set GIT_CLEANUP_SCHEDULER=none'
    expect "clean, merged worktrees are kept, pointing at the setting" 'KEEP    .*/wt-sge-out  .*could not list your batch jobs \(.*\); set GIT_CLEANUP_SCHEDULER=none if this qstat is not Grid Engine$'
    if grep -qE 'wt-sge-out .*rerun when it works' <<<"$out"; then
        echo "  FAIL  the KEEP line still says to rerun"; fails=$((fails + 1))
    else
        echo "  ok    the KEEP line does not say to rerun"
    fi
    out="$(PATH="$tmp/bin-pbs:$PATH" GIT_CLEANUP_SCHEDULER=sge STUB_QSTAT=empty bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "with no jobs, its empty list passes as an empty Grid Engine list" 'batch jobs: 0 running or pending job\(s\) of .* checked with qstat'
    expect "and its worktree is deleted" 'DELETE  .*/wt-sge-out  \[\(detached\)\] clean, all commits in origin/main$'
    if grep -q 'does not look like Grid Engine' <<<"$out"; then
        echo "  FAIL  the note appears with no jobs"; fails=$((fails + 1))
    else
        echo "  ok    no note with no jobs"
    fi

    # A stub git in front of the real one. For a worktree named wt-fail-*,
    # `git worktree remove` unregisters and deletes it, puts its files and a
    # __pycache__ back, and fails with "Directory not empty", as a removal can
    # on some network file systems; in wt-fail-new it also leaves a file git
    # does not have, and in wt-fail-staged a file whose content is a blob in
    # the object store that nothing refers to, as `git add` leaves once the
    # worktree's index is gone. With STUB_GIT_HASH=short, `git hash-object
    # --stdin-paths` drops its last line, as a file vanishing during the
    # check would; with STUB_GIT_REVLIST=fail, `git rev-list --objects`
    # fails, and with STUB_GIT_REFS=fail, the `git for-each-ref` that lists
    # the refs holding blobs. With STUB_GIT_REFS=race, that for-each-ref
    # adds refs/test/race at $STUB_RACE_COMMIT right after its first run and
    # deletes it right before its next, marking each step with a file named
    # $STUB_RACE.added or $STUB_RACE.deleted.
    (
        set -e
        mkdir -p "$tmp/bin-git"
        {
            printf '#!/bin/sh\nreal='\''%s'\''\n' "$(command -v git)"
            cat <<'EOF'
case "$1 $2 ${3##*/}" in
    "worktree remove wt-fail-"*)
        p="$3"
        cp -R "$p" "$p.stub-copy" && "$real" worktree remove "$p" || exit 1
        mv "$p.stub-copy" "$p"
        mkdir -p "$p/pkg/__pycache__" && echo x > "$p/pkg/__pycache__/m.pyc"
        if [ "${p##*/}" = wt-fail-new ]; then echo new > "$p/appeared.txt"; fi
        if [ "${p##*/}" = wt-fail-staged ]; then
            echo 'staged, never committed' > "$p/a.txt" && "$real" hash-object -w "$p/a.txt" >/dev/null
        fi
        echo "error: failed to delete '$p': Directory not empty" >&2
        exit 128 ;;
esac
if [ "$1 $2" = "for-each-ref --format=%(objectname) %(refname)" ] && [ "${STUB_GIT_REFS:-}" = fail ]; then
    echo "fatal: stub: cannot read the refs" >&2
    exit 128
fi
if [ "$1 $2" = "for-each-ref --format=%(objectname) %(refname)" ] && [ "${STUB_GIT_REFS:-}" = race ]; then
    if [ -e "$STUB_RACE.added" ] && [ ! -e "$STUB_RACE.deleted" ]; then
        "$real" update-ref -d refs/test/race && : > "$STUB_RACE.deleted"
    fi
    "$real" "$@" || exit
    if [ ! -e "$STUB_RACE.added" ]; then
        "$real" update-ref refs/test/race "$STUB_RACE_COMMIT" && : > "$STUB_RACE.added"
    fi
    exit 0
fi
if [ "$1 $2" = "rev-list --objects" ] && [ "${STUB_GIT_REVLIST:-}" = fail ]; then
    echo "fatal: stub: rev-list failed" >&2
    exit 128
fi
if [ "$1 $2" = "hash-object --stdin-paths" ] && [ "${STUB_GIT_HASH:-}" = short ]; then
    "$real" "$@" | sed '$d'
    exit 0
fi
exec "$real" "$@"
EOF
        } > "$tmp/bin-git/git"
        chmod +x "$tmp/bin-git/git"
        git -C "$tmp/work" worktree add -q --detach "$tmp/wt-fail-ok" main
        git -C "$tmp/work" worktree add -q --detach "$tmp/wt-fail-new" main
        git -C "$tmp/work" worktree add -q --detach "$tmp/wt-fail-staged" main
        mkdir "$tmp/work/.claude/worktrees/lo-short"
        cp "$tmp/work/a.txt" "$tmp/work/b.txt" "$tmp/work/.claude/worktrees/lo-short/"
    ) || { echo "FAIL: could not build the stub git fixture"; return 1; }
    backdate "$tmp"

    echo "leftover check fails closed (hash-object prints too few lines, rev-list fails):"
    out="$(PATH="$tmp/bin-git:$PATH" STUB_GIT_HASH=short bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "a short hash list keeps the leftover" 'KEEP    .*/lo-short  not a registered worktree; the content check failed: git hash-object printed 1 hash\(es\) for 2 file\(s\)'
    out="$(PATH="$tmp/bin-git:$PATH" STUB_GIT_REVLIST=fail bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "a failing rev-list keeps the leftover" 'KEEP    .*/lo-short  not a registered worktree; the content check failed: git rev-list: fatal: stub: rev-list failed'
    out="$(PATH="$tmp/bin-git:$PATH" STUB_GIT_REFS=fail bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "refs that cannot be read keep the leftover" 'KEEP    .*/lo-short  not a registered worktree; the content check failed: could not read the refs: fatal: stub: cannot read the refs'
    out="$(PATH="$tmp/bin-git:$PATH" bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "the same leftover is deleted when the check works" 'DELETE  .*/lo-short  not a registered worktree; nothing would be lost'

    echo "git worktree remove fails after unregistering (stub git, --execute):"
    out="$(PATH="$tmp/bin-git:$PATH" bash "$script" --no-gh "$tmp/work" --execute 2>&1)" || true
    expect "git's error is shown" "failed to delete '.*/wt-fail-ok': Directory not empty"
    expect "what git left is removed" '^removed leftover files in .*/wt-fail-ok \(all content in git\)$'
    expect "a leftover with a new file is kept" 'KEEP    .*/wt-fail-new  git unregistered it but left files; 1 file\(s\) git does not hold'
    expect "the new file is named" '^            appeared\.txt$'
    expect "a leftover whose file is a blob nothing refers to is kept" 'KEEP    .*/wt-fail-staged  git unregistered it but left files; 1 file\(s\) git does not hold'
    expect "the file is named as in no ref's history" "^            a\\.txt \\(in no ref's history\\)$"
    expect "the kept leftover counts as a failure" 'Some deletions failed'
    expect "listed leftover is removed" '^removed leftover .*/lo-short \(all content in git\)$'
    if [ -e "$tmp/wt-fail-ok" ]; then echo "  FAIL  wt-fail-ok should be removed"; fails=$((fails + 1)); else echo "  ok    wt-fail-ok removed"; fi
    if [ -f "$tmp/wt-fail-new/appeared.txt" ]; then echo "  ok    wt-fail-new kept"; else echo "  FAIL  wt-fail-new should be kept"; fails=$((fails + 1)); fi
    if [ -f "$tmp/wt-fail-staged/a.txt" ]; then echo "  ok    wt-fail-staged kept"; else echo "  FAIL  wt-fail-staged should be kept"; fails=$((fails + 1)); fi
    if [ -e "$tmp/work/.claude/worktrees/lo-short" ]; then echo "  FAIL  lo-short should be removed"; fails=$((fails + 1)); else echo "  ok    lo-short removed"; fi
    if [ -f "$tmp/work/.claude/worktrees/lo-new/notes.txt" ]; then echo "  ok    lo-new survives every --execute"; else echo "  FAIL  lo-new should be kept"; fails=$((fails + 1)); fi

    # A blob counts as held only when something reachable refers to it.
    #   lo-staged: was a worktree on branch staged-wt whose a.txt was changed
    #     and staged (git add) but never committed, then unregistered, so its
    #     index is gone. The staged blob is still in the object store. It also
    #     holds a symlink whose target text is a blob nothing refers to.
    #   lo-hist: h.txt as it was in the parent of the commit tag hist-tag
    #     points to: in history only, at no tip.
    #   lo-idx: a file whose content is staged, not committed, in the
    #     registered worktree wt-idx. An index is as short-lived as a reflog,
    #     so it does not count.
    #   lo-stash-new and lo-stash-old: a.txt as stashed in the latest stash
    #     and in the one before it. refs/stash holds only the latest; the
    #     older ones are in its reflog, which does not count.
    (
        set -e
        cd "$tmp/work"
        lo=.claude/worktrees
        git worktree add -q -b staged-wt $lo/lo-staged main
        echo 'staged, never committed' > $lo/lo-staged/a.txt
        ln -s staged-link-target $lo/lo-staged/link
        git -C $lo/lo-staged add a.txt link
        rm -rf .git/worktrees/lo-staged
        git worktree prune
        b1="$(echo 'h v1' | git hash-object -w --stdin)"
        b2="$(echo 'h v2' | git hash-object -w --stdin)"
        c1="$(git commit-tree -p main -m h1 "$(printf '100644 blob %s\th.txt\n' "$b1" | git mktree)")"
        git tag hist-tag "$(git commit-tree -p "$c1" -m h2 "$(printf '100644 blob %s\th.txt\n' "$b2" | git mktree)")"
        mkdir $lo/lo-hist && echo 'h v1' > $lo/lo-hist/h.txt
        git worktree add -q --detach "$tmp/wt-idx" main
        echo 'staged in a registered worktree' > "$tmp/wt-idx/i.txt"
        git -C "$tmp/wt-idx" add i.txt
        mkdir $lo/lo-idx && cp "$tmp/wt-idx/i.txt" $lo/lo-idx/
        git worktree add -q --detach "$tmp/wt-stash" main
        echo 'stash one' > "$tmp/wt-stash/a.txt" && git -C "$tmp/wt-stash" stash -q
        echo 'stash two' > "$tmp/wt-stash/a.txt" && git -C "$tmp/wt-stash" stash -q
        git worktree remove "$tmp/wt-stash"
        mkdir $lo/lo-stash-old $lo/lo-stash-new
        echo 'stash one' > $lo/lo-stash-old/a.txt && echo 'stash two' > $lo/lo-stash-new/a.txt
        backdate $lo/lo-staged $lo/lo-hist $lo/lo-idx $lo/lo-stash-old $lo/lo-stash-new
    ) || { echo "FAIL: could not build the staged-content fixture"; return 1; }

    # count_lines <description> <expected> <pattern>: $out has that many
    # lines matching the pattern (grep -E).
    count_lines() {
        local got
        got="$(grep -cE -- "$3" <<<"$out" || true)"
        if [ "$got" = "$2" ]; then echo "  ok    $1"
        else echo "  FAIL  $1 (expected $2 line(s) matching $3, got $got)"; fails=$((fails + 1)); fi
    }

    echo "leftover whose content is only staged:"
    out="$(GIT_CLEANUP_DEBUG=1 bash "$script" --no-gh "$tmp/work" 2>&1)"
    count_lines "the history is walked once for every leftover" 1 '^debug: listing the objects in the whole history$'
    count_lines "the refs are read once for every leftover" 1 '^debug: reading the refs and worktrees$'
    expect "a leftover with a change only staged is kept" 'KEEP    .*/lo-staged  not a registered worktree; 2 file\(s\) git does not hold'
    expect "the staged file is named" "^            a\\.txt \\(in no ref's history\\)$"
    expect "the staged symlink is named" "^            link \\(symlink, in no ref's history\\)$"
    expect "a leftover with content in history only is deleted" 'DELETE  .*/lo-hist  not a registered worktree; nothing would be lost \(1 file'
    expect "a leftover with content only a registered index holds is kept" 'KEEP    .*/lo-idx  not a registered worktree; 1 file\(s\) git does not hold'
    expect "its file is named" "^            i\\.txt \\(in no ref's history\\)$"
    expect "a leftover with content in the latest stash is deleted" 'DELETE  .*/lo-stash-new  not a registered worktree; nothing would be lost \(1 file'
    expect "a leftover with content only in an older stash is kept" 'KEEP    .*/lo-stash-old  not a registered worktree; 1 file\(s\) git does not hold'
    out="$(GIT_CLEANUP_DEBUG=1 bash "$script" --no-gh "$tmp/work" --execute 2>&1)" || true
    count_lines "with refs unchanged, the checks again before deleting walk no history" 1 '^debug: listing the objects in the whole history$'
    if [ -f "$tmp/work/.claude/worktrees/lo-staged/a.txt" ]; then echo "  ok    lo-staged kept by --execute"; else echo "  FAIL  lo-staged should be kept"; fails=$((fails + 1)); fi
    if [ -e "$tmp/work/.claude/worktrees/lo-hist" ]; then echo "  FAIL  lo-hist should be removed"; fails=$((fails + 1)); else echo "  ok    lo-hist removed"; fi
    if [ -f "$tmp/work/.claude/worktrees/lo-idx/i.txt" ]; then echo "  ok    lo-idx kept by --execute"; else echo "  FAIL  lo-idx should be kept"; fails=$((fails + 1)); fi
    if [ -f "$tmp/work/.claude/worktrees/lo-stash-old/a.txt" ]; then echo "  ok    lo-stash-old kept by --execute"; else echo "  FAIL  lo-stash-old should be kept"; fails=$((fails + 1)); fi
    if [ -e "$tmp/work/.claude/worktrees/lo-stash-new" ]; then echo "  FAIL  lo-stash-new should be removed"; fails=$((fails + 1)); else echo "  ok    lo-stash-new removed"; fi

    # The lists of objects git holds last the run only while the refs stay
    # the same. lo-tagged holds t.txt as it was in the parent of the commit
    # tag keep-tag points to. A stub git deletes keep-tag when --execute
    # removes wt-drop-tag, which comes before the leftovers, so the check
    # again before deleting lo-tagged must list the objects again and keep
    # it.
    (
        set -e
        cd "$tmp/work"
        lo=.claude/worktrees
        t1="$(echo 't v1' | git hash-object -w --stdin)"
        t2="$(echo 't v2' | git hash-object -w --stdin)"
        c1="$(git commit-tree -p main -m t1 "$(printf '100644 blob %s\tt.txt\n' "$t1" | git mktree)")"
        git tag keep-tag "$(git commit-tree -p "$c1" -m t2 "$(printf '100644 blob %s\tt.txt\n' "$t2" | git mktree)")"
        mkdir $lo/lo-tagged && echo 't v1' > $lo/lo-tagged/t.txt
        git worktree add -q --detach "$tmp/wt-drop-tag" main
        mkdir -p "$tmp/bin-git3"
        {
            printf '#!/bin/sh\nreal='\''%s'\''\n' "$(command -v git)"
            cat <<'EOF'
if [ "$1 $2 ${3##*/}" = "worktree remove wt-drop-tag" ]; then
    "$real" worktree remove "$3" || exit 1
    exec "$real" tag -d keep-tag >/dev/null
fi
exec "$real" "$@"
EOF
        } > "$tmp/bin-git3/git"
        chmod +x "$tmp/bin-git3/git"
        backdate $lo/lo-tagged "$tmp/wt-drop-tag" .git/worktrees/wt-drop-tag
    ) || { echo "FAIL: could not build the changed-refs fixture"; return 1; }

    echo "refs change between the listing and the check again before deleting (stub git, --execute):"
    out="$(PATH="$tmp/bin-git3:$PATH" GIT_CLEANUP_DEBUG=1 bash "$script" --no-gh "$tmp/work" --execute 2>&1)" || true
    expect "the leftover is listed for deletion while the tag holds its content" 'DELETE  .*/lo-tagged  not a registered worktree; nothing would be lost'
    expect "the worktree whose removal deletes the tag is removed" 'removed worktree .*/wt-drop-tag$'
    expect "the changed refs are noticed" '^debug: refs changed; the lists of objects git holds are made again$'
    expect "the leftover is kept once the tag is gone" "kept leftover .*/lo-tagged: 1 file\\(s\\) git does not hold, for example: \\(checked again before deleting\\)"
    if [ -f "$tmp/work/.claude/worktrees/lo-tagged/t.txt" ]; then echo "  ok    lo-tagged kept"; else echo "  FAIL  lo-tagged should be kept"; fails=$((fails + 1)); fi

    # A blob counts as held only when a ref or worktree HEAD that the run
    # does not delete, or list for deletion, holds it. In cp-work, feat
    # changed line 1 of a.txt and was pushed, and main changed line 10 and
    # then cherry-picked feat, so feat and origin/feat count as merged, but
    # feat's a.txt is in no history of main. The leftover lo holds feat's
    # a.txt, and the worktree cp-wt has feat checked out. unm has a commit
    # main lacks, which adds u.txt; the leftover lo-unm holds u.txt.
    (
        set -e
        cd "$tmp"
        git init -q --bare cp-origin.git
        git init -q cp-work && cd cp-work
        git checkout -q -b main
        printf '%s\n' 1 2 3 4 5 6 7 8 9 10 > a.txt && git add a.txt && git commit -qm A
        git remote add origin ../cp-origin.git && git push -q origin main
        git checkout -q -b feat
        printf '%s\n' one 2 3 4 5 6 7 8 9 10 > a.txt && git commit -qam F
        git push -q origin feat
        git checkout -q main
        printf '%s\n' 1 2 3 4 5 6 7 8 9 ten > a.txt && git commit -qam M
        git cherry-pick feat >/dev/null
        git push -q origin main
        git checkout -q -b unm && echo u > u.txt && git add u.txt && git commit -qm U
        git checkout -q main
        printf '.claude/\n' >> .git/info/exclude
        lo=.claude/worktrees
        mkdir -p $lo/lo $lo/lo-unm
        git show feat:a.txt > $lo/lo/a.txt && git show unm:u.txt > $lo/lo-unm/u.txt
        git worktree add -q "$tmp/cp-wt" feat
        git worktree lock "$tmp/cp-wt"
    ) || { echo "FAIL: could not build the cherry-pick fixture"; return 1; }

    echo "leftover held by a branch the run keeps (dry run):"
    out="$(bash "$script" --no-gh --recent-minutes 0 "$tmp/cp-work" 2>&1)"
    expect "feat is kept with its locked worktree" '^  KEEP    feat  checked out in a kept worktree'
    expect "origin/feat is listed for deletion" 'git push origin --delete feat$'
    expect "a leftover held by the kept feat is deleted" 'DELETE  .*/\.claude/worktrees/lo  not a registered worktree; nothing would be lost'
    expect "a leftover held by the kept unmerged unm is deleted" 'DELETE  .*/\.claude/worktrees/lo-unm  not a registered worktree; nothing would be lost'

    echo "leftover held only by a branch, remote branch and worktree the run deletes or lists (dry run):"
    git -C "$tmp/cp-work" worktree unlock "$tmp/cp-wt"
    out="$(bash "$script" --no-gh --recent-minutes 0 "$tmp/cp-work" 2>&1)"
    expect "the worktree on feat is deleted" 'DELETE  .*/cp-wt  \[feat\] clean, all commits in origin/main'
    expect "feat counts as merged" '^  DELETE  feat  all commits in origin/main'
    expect "a leftover held only by them is kept" 'KEEP    .*/\.claude/worktrees/lo  not a registered worktree; 1 file\(s\) git does not hold'
    expect "its file is named with what holds it" "^            a\\.txt \\(held only by branch feat, remote branch origin/feat and worktree .*/cp-wt, which this run deletes or lists for deletion\\)$"
    expect "a leftover held by the kept unmerged unm is still deleted" 'DELETE  .*/\.claude/worktrees/lo-unm  not a registered worktree; nothing would be lost'
    out="$(bash "$script" --no-gh --recent-minutes 0 "$tmp/cp-work" --include-unmerged 2>&1)"
    expect "with --include-unmerged, a leftover held only by unm is kept" 'KEEP    .*/\.claude/worktrees/lo-unm  not a registered worktree; 1 file\(s\) git does not hold'
    expect "its file is named as held only by unm" "^            u\\.txt \\(held only by branch unm, which this run deletes\\)$"

    echo "leftover held only by a branch the run deletes (--execute):"
    out="$(bash "$script" --no-gh --recent-minutes 0 "$tmp/cp-work" --execute 2>&1)" || true
    expect "feat is deleted" '^deleted branch feat$'
    if grep -qE 'removed leftover .*/\.claude/worktrees/lo ' <<<"$out"; then
        echo "  FAIL  the leftover held only by feat was removed"; fails=$((fails + 1))
    else
        echo "  ok    the leftover held only by feat was not removed"
    fi
    if [ -f "$tmp/cp-work/.claude/worktrees/lo/a.txt" ]; then echo "  ok    lo kept"; else echo "  FAIL  lo should be kept"; fails=$((fails + 1)); fi
    out="$(bash "$script" --no-gh --recent-minutes 0 "$tmp/cp-work" 2>&1)"
    expect "afterwards, only the listed origin/feat holds it" "^            a\\.txt \\(held only by remote branch origin/feat, which this run lists for deletion\\)$"

    # A branch and a tag both named v1. Branch v1 changed line 2 of a.txt,
    # and main changed line 9 and then cherry-picked v1 (lines far enough
    # apart that the change's context, and so git cherry's patch ID, stays
    # the same); tag v1 points to a
    # commit that holds t.txt. lo-v1b holds branch v1's a.txt and lo-v1t
    # holds t.txt.
    (
        set -e
        cd "$tmp/cp-work"
        git checkout -q -b v1
        printf '%s\n' one two 3 4 5 6 7 8 9 ten > a.txt && git commit -qam V2
        git checkout -q main
        printf '%s\n' one 2 3 4 5 6 7 8 nine ten > a.txt && git commit -qam N9
        git cherry-pick v1 >/dev/null
        git push -q origin main
        t="$(echo 'tag v1' | git hash-object -w --stdin)"
        git tag v1 "$(git commit-tree -p main -m t "$(printf '100644 blob %s\tt.txt\n' "$t" | git mktree)")"
        lo=.claude/worktrees
        mkdir -p $lo/lo-v1b $lo/lo-v1t
        git show refs/heads/v1:a.txt > $lo/lo-v1b/a.txt && echo 'tag v1' > $lo/lo-v1t/t.txt
    ) || { echo "FAIL: could not build the v1 fixture"; return 1; }

    echo "a branch and a tag with the same name (--execute):"
    out="$(bash "$script" --no-gh --recent-minutes 0 "$tmp/cp-work" --execute 2>&1)" || true
    expect "branch v1 is listed by its name" '^  DELETE  v1  all commits in origin/main'
    expect "a leftover held only by branch v1 is kept" 'KEEP    .*/\.claude/worktrees/lo-v1b  not a registered worktree; 1 file\(s\) git does not hold'
    expect "its file is named as held only by branch v1" "^            a\\.txt \\(held only by branch v1, which this run deletes\\)$"
    expect "a leftover held by tag v1 is deleted" 'DELETE  .*/\.claude/worktrees/lo-v1t  not a registered worktree; nothing would be lost'
    expect "branch v1 is deleted" '^deleted branch v1$'
    expect_ref absent v1 "$tmp/cp-work"
    if git -C "$tmp/cp-work" rev-parse -q --verify refs/tags/v1 >/dev/null; then echo "  ok    tag v1 kept"; else echo "  FAIL  tag v1 should be kept"; fails=$((fails + 1)); fi
    if [ -f "$tmp/cp-work/.claude/worktrees/lo-v1b/a.txt" ]; then echo "  ok    lo-v1b kept"; else echo "  FAIL  lo-v1b should be kept"; fails=$((fails + 1)); fi

    # A copy of a committed file with CRLF line endings, under * text=auto:
    # git's filters would turn it into the committed blob, but its bytes are
    # not in git.
    (
        set -e
        cd "$tmp/cp-work"
        echo '* text=auto' > .git/info/attributes
        mkdir .claude/worktrees/lo-crlf
        awk '{ printf "%s\r\n", $0 }' a.txt > .claude/worktrees/lo-crlf/a.txt
    ) || { echo "FAIL: could not build the CRLF fixture"; return 1; }

    echo "a CRLF copy of a committed file under * text=auto:"
    out="$(bash "$script" --no-gh --recent-minutes 0 "$tmp/cp-work" 2>&1)"
    expect "the leftover is kept" 'KEEP    .*/\.claude/worktrees/lo-crlf  not a registered worktree; 1 file\(s\) git does not hold'
    rm -rf "$tmp/cp-work/.claude/worktrees/lo-crlf" "$tmp/cp-work/.git/info/attributes"

    # A worktree whose removal fails halfway (the stub git above) when its
    # content is held only by its own branch. hr changed line 5 of a.txt,
    # and main changed line 10 and then cherry-picked hr.
    (
        set -e
        cd "$tmp/cp-work"
        git checkout -q -b hr
        printf '%s\n' one two 3 4 five 6 7 8 nine ten > a.txt && git commit -qam H5
        git checkout -q main
        printf '%s\n' one two 3 4 5 6 7 8 nine TEN > a.txt && git commit -qam T10
        git cherry-pick hr >/dev/null
        git push -q origin main
        git worktree add -q "$tmp/wt-fail-hr" hr
    ) || { echo "FAIL: could not build the half-removed fixture"; return 1; }

    echo "half-removed worktree held only by its own branch (stub git, --execute):"
    out="$(PATH="$tmp/bin-git:$PATH" bash "$script" --no-gh --recent-minutes 0 "$tmp/cp-work" --execute 2>&1)" || true
    expect "hr is listed for deletion" '^  DELETE  hr  all commits in origin/main'
    expect "what git left is kept" 'KEEP    .*/wt-fail-hr  git unregistered it but left files; 1 file\(s\) git does not hold'
    expect "its file is named as held only by hr" "^            a\\.txt \\(held only by branch hr, which this run deletes\\)$"
    expect "hr is kept with it" '^kept branch hr: its worktree was kept$'
    expect_ref present hr "$tmp/cp-work"
    if [ -f "$tmp/wt-fail-hr/a.txt" ]; then echo "  ok    wt-fail-hr kept"; else echo "  FAIL  wt-fail-hr should be kept"; fails=$((fails + 1)); fi

    # The lists of objects git holds must be those of the refs the run read.
    # With STUB_GIT_REFS=race, the stub git adds refs/test/race, whose commit
    # holds r.txt, right after the first read of the refs, and deletes it
    # right before the next read, so the refs then match what the first read
    # saw. lo-race holds r.txt, which nothing else holds; lo-ok holds a.txt
    # as on main, so --execute checks it again and reads the refs again.
    (
        set -e
        cd "$tmp/cp-work"
        r="$(echo race | git hash-object -w --stdin)"
        git commit-tree -p main -m race "$(printf '100644 blob %s\tr.txt\n' "$r" | git mktree)" > "$tmp/race-commit"
        mkdir .claude/worktrees/lo-race .claude/worktrees/lo-ok
        echo race > .claude/worktrees/lo-race/r.txt && cp a.txt .claude/worktrees/lo-ok/
    ) || { echo "FAIL: could not build the race fixture"; return 1; }

    echo "a ref added after the refs are read and deleted before the next read (stub git, --execute):"
    out="$(PATH="$tmp/bin-git:$PATH" STUB_GIT_REFS=race STUB_RACE="$tmp/race" STUB_RACE_COMMIT="$(cat "$tmp/race-commit")" \
        bash "$script" --no-gh --recent-minutes 0 "$tmp/cp-work" --execute 2>&1)" || true
    if [ -e "$tmp/race.added" ] && [ -e "$tmp/race.deleted" ]; then
        echo "  ok    the stub added and deleted the ref during the run"
    else
        echo "  FAIL  the stub did not add and delete the ref"; fails=$((fails + 1))
    fi
    expect "the leftover is kept" 'KEEP    .*/\.claude/worktrees/lo-race  not a registered worktree; 1 file\(s\) git does not hold'
    expect "the leftover held by main is removed" '^removed leftover .*/\.claude/worktrees/lo-ok \(all content in git\)$'
    if [ -f "$tmp/cp-work/.claude/worktrees/lo-race/r.txt" ]; then echo "  ok    lo-race kept"; else echo "  FAIL  lo-race should be kept"; fails=$((fails + 1)); fi

    # --execute reads the refs again right before each leftover's check.
    # In td-work, tag t is the only ref that holds t.txt, which b-lo holds;
    # a-lo holds a.txt as on main. A stub squeue, which --execute runs right
    # before it checks each leftover again, deletes tag t once a-lo is gone,
    # so b-lo's check must see that t no longer holds t.txt.
    (
        set -e
        cd "$tmp"
        git init -q --bare td-origin.git
        git init -q td-work && cd td-work
        git checkout -q -b main
        echo a > a.txt && git add a.txt && git commit -qm A
        git remote add origin ../td-origin.git && git push -q origin main
        t="$(echo 'only in tag t' | git hash-object -w --stdin)"
        git tag t "$(git commit-tree -p main -m t "$(printf '100644 blob %s\tt.txt\n' "$t" | git mktree)")"
        printf '.claude/\n' >> .git/info/exclude
        mkdir -p .claude/worktrees/a-lo .claude/worktrees/b-lo
        cp a.txt .claude/worktrees/a-lo/ && echo 'only in tag t' > .claude/worktrees/b-lo/t.txt
        mkdir -p "$tmp/bin-tagdel"
        printf '#!/bin/sh\nif [ ! -d "%s" ]; then git -C "%s" tag -d t >/dev/null 2>&1; fi\nexit 0\n' \
            "$tmp/td-work/.claude/worktrees/a-lo" "$tmp/td-work" > "$tmp/bin-tagdel/squeue"
        chmod +x "$tmp/bin-tagdel/squeue"
    ) || { echo "FAIL: could not build the tag-deleted fixture"; return 1; }

    echo "a ref deleted between two leftovers' checks again before deleting (stub squeue, --execute):"
    out="$(PATH="$tmp/bin-tagdel:$PATH" GIT_CLEANUP_SCHEDULER=slurm bash "$script" --no-gh --recent-minutes 0 "$tmp/td-work" --execute 2>&1)" || true
    expect "the leftover held by tag t is listed for deletion" 'DELETE  .*/\.claude/worktrees/b-lo  not a registered worktree; nothing would be lost'
    expect "the first leftover is removed" '^removed leftover .*/\.claude/worktrees/a-lo \(all content in git\)$'
    if git -C "$tmp/td-work" rev-parse -q --verify refs/tags/t >/dev/null; then
        echo "  FAIL  the stub did not delete tag t"; fails=$((fails + 1))
    else
        echo "  ok    the stub deleted tag t"
    fi
    expect "the leftover is kept once tag t is gone" "kept leftover .*/b-lo: 1 file\\(s\\) git does not hold, for example: \\(checked again before deleting\\)"
    if [ -f "$tmp/td-work/.claude/worktrees/b-lo/t.txt" ]; then echo "  ok    b-lo kept"; else echo "  FAIL  b-lo should be kept"; fails=$((fails + 1)); fi

    # A branch with far more unmerged commits than two pipe buffers (64 KiB
    # each) hold in `git cherry` output, built with git fast-import. A
    # `git cherry | grep -q` under pipefail failed on it every time and read
    # that as "merged".
    (
        set -e
        cd "$tmp/work"
        {
            echo 'commit refs/heads/many-unmerged'
            echo 'committer test <test@example.invalid> 1700000000 +0000'
            echo 'data 3'; echo 'm0'
            echo "from $(git rev-parse main)"
            n=0
            while [ "$n" -lt 6000 ]; do
                n=$((n + 1))
                if [ "$n" -gt 1 ]; then
                    echo 'commit refs/heads/many-unmerged'
                    echo "committer test <test@example.invalid> $((1700000000 + n)) +0000"
                    echo 'data 3'; echo "m$((n % 10))"
                fi
                echo 'M 100644 inline many.txt'
                echo "data $((${#n} + 1))"; echo "$n"
            done
        } | git fast-import --quiet
    ) || { echo "FAIL: could not build the many-commits fixture"; return 1; }
    # A stub git whose `git cherry` fails, as it does on a bad ref.
    mkdir -p "$tmp/bin-cherry"
    {
        printf '#!/bin/sh\nreal='\''%s'\''\n' "$(command -v git)"
        cat <<'EOF'
if [ "$1" = cherry ]; then echo "fatal: stub: git cherry failed" >&2; exit 128; fi
exec "$real" "$@"
EOF
    } > "$tmp/bin-cherry/git"
    chmod +x "$tmp/bin-cherry/git"

    echo "unmerged branch with many commits (git cherry output beyond a pipe buffer):"
    out="$(bash "$script" --no-gh "$tmp/work" 2>&1)"
    expect "many-unmerged is kept" '^  KEEP    many-unmerged  '
    if grep -qE 'DELETE  many-unmerged' <<<"$out"; then
        echo "  FAIL  many-unmerged listed for DELETE"; fails=$((fails + 1))
    else
        echo "  ok    many-unmerged not listed for DELETE"
    fi
    out="$(bash "$script" --no-gh "$tmp/work" --execute 2>&1)" || true
    expect_ref present many-unmerged

    # A fresh branch with one commit main lacks, for the stub run: an earlier
    # --execute may have deleted the others if the fix were missing.
    (
        set -e
        cd "$tmp/work"
        blob="$(echo x | git hash-object -w --stdin)"
        tree="$(printf '100644 blob %s\tbad.txt\n' "$blob" | git mktree)"
        git branch -f bad-cherry "$(git commit-tree -p main -m bad-cherry "$tree")"
    ) || { echo "FAIL: could not build the bad-cherry fixture"; return 1; }

    echo "git cherry fails (stub git):"
    out="$(PATH="$tmp/bin-cherry:$PATH" bash "$script" --no-gh "$tmp/work" 2>&1)" || true
    if grep -qE 'DELETE  bad-cherry' <<<"$out"; then
        echo "  FAIL  a branch was listed for DELETE although git cherry failed"; fails=$((fails + 1))
    else
        echo "  ok    no branch listed for DELETE when git cherry fails"
    fi
    out="$(PATH="$tmp/bin-cherry:$PATH" bash "$script" --no-gh "$tmp/work" --execute 2>&1)" || true
    expect_ref present bad-cherry

    # A repository whose default branch is master, with no origin/main. Its
    # main checkout is on a detached HEAD, so master is kept only because it is
    # the base branch.
    (
        set -e
        cd "$tmp"
        git init -q --bare m-origin.git
        git --git-dir=m-origin.git symbolic-ref HEAD refs/heads/master
        git init -q m-work && cd m-work
        git symbolic-ref HEAD refs/heads/master
        echo a > a.txt && git add a.txt && git commit -qm A
        git remote add origin ../m-origin.git && git push -q origin master
        # git 2.48 and newer create origin/HEAD on fetch; keep it unset until the
        # fallback check sets it. Older git ignores this setting.
        git config remote.origin.followRemoteHEAD never
        git checkout -q -b merged && echo b > b.txt && git add b.txt && git commit -qm B
        git push -q origin merged
        git checkout -q master && git merge -q --no-ff --no-edit merged
        git push -q origin master
        git checkout -q -b unmerged && echo d > d.txt && git add d.txt && git commit -qm D
        git checkout -q --detach master
    ) || { echo "FAIL: could not build the master fixture"; return 1; }
    expect_fail() {  # expect_fail <description> <args...>: the run must exit non-zero
        local what="$1"; shift
        if out="$(bash "$script" --no-gh "$tmp/m-work" "$@" 2>&1)"; then
            echo "  FAIL  $what (exited 0)"; fails=$((fails + 1))
        else
            echo "  ok    $what"
        fi
    }

    echo "master default, no --base and no origin/HEAD:"
    expect_fail "stops when neither origin/main nor origin/HEAD exists"
    expect "says to name the base with --base" 'Name the default branch with --base'

    echo "master default, --base origin/master (dry run):"
    out="$(bash "$script" --no-gh "$tmp/m-work" --base origin/master 2>&1)"
    expect "base is origin/master" '^base: origin/master \(from --base\)'
    expect "merged branch is deleted" '^  DELETE  merged  all commits in origin/master'
    expect "local master is kept as the base branch" '^  KEEP    master  master or the current branch'
    expect "unmerged branch is listed" '^  KEEP    unmerged  1 commit\(s\) not in origin/master'
    expect "merged remote branch is listed" 'git push origin --delete merged$'
    if grep -qE 'DELETE  master|--delete.* master' <<<"$out"; then
        echo "  FAIL  master listed for deletion"; fails=$((fails + 1))
    else
        echo "  ok    master not listed for deletion"
    fi

    echo "master default, GIT_CLEANUP_BASE=origin/master:"
    out="$(GIT_CLEANUP_BASE=origin/master bash "$script" --no-gh "$tmp/m-work" 2>&1)"
    expect "base taken from GIT_CLEANUP_BASE" '^base: origin/master \(from GIT_CLEANUP_BASE\)'
    expect "merged branch is deleted" '^  DELETE  merged  all commits in origin/master'

    echo "master default, --base wins over GIT_CLEANUP_BASE:"
    out="$(GIT_CLEANUP_BASE=origin/no-such-branch bash "$script" --no-gh "$tmp/m-work" --base=origin/master 2>&1)"
    expect "base is origin/master" '^base: origin/master \(from --base\)'

    echo "master default, refused bases:"
    expect_fail "a local branch as --base is refused" --base master
    expect "says it is not remote-tracking" 'base master \(from --base\) is not a remote-tracking branch'
    expect_fail "a commit SHA as --base is refused" --base "$(git -C "$tmp/m-work" rev-parse master)"
    expect "says it is not remote-tracking" 'is not a remote-tracking branch'
    expect_fail "a missing remote branch as --base is refused" --base origin/main
    expect "says the base is not found" 'base origin/main \(from --base\) not found'
    if out="$(GIT_CLEANUP_BASE=master bash "$script" --no-gh "$tmp/m-work" 2>&1)"; then
        echo "  FAIL  a local branch in GIT_CLEANUP_BASE should be refused"; fails=$((fails + 1))
    else
        echo "  ok    a local branch in GIT_CLEANUP_BASE is refused"
    fi
    expect "names GIT_CLEANUP_BASE in the error" 'base master \(from GIT_CLEANUP_BASE\) is not a remote-tracking branch'
    if out="$(bash "$script" --no-gh "$tmp/m-work" --base 2>&1)"; then
        echo "  FAIL  --base without a value should be refused"; fails=$((fails + 1))
    else
        echo "  ok    --base without a value is refused"
    fi

    echo "master default, origin/HEAD fallback:"
    git -C "$tmp/m-work" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/master
    out="$(bash "$script" --no-gh "$tmp/m-work" 2>&1)"
    expect "base taken from origin/HEAD" '^base: origin/master \(origin/main not found; from origin/HEAD\)'
    expect "merged branch is deleted" '^  DELETE  merged  all commits in origin/master'

    echo "master default, --execute --base origin/master:"
    git -C "$tmp/m-work" symbolic-ref -d refs/remotes/origin/HEAD
    out="$(bash "$script" --no-gh "$tmp/m-work" --execute --base origin/master 2>&1)" || true
    expect_ref absent merged "$tmp/m-work"
    expect_ref present master "$tmp/m-work"
    expect_ref present unmerged "$tmp/m-work"

    if [ "$fails" -gt 0 ]; then echo "RESULT: FAIL - $fails check(s) failed."; return 1; fi
    echo "RESULT: OK - git_cleanup.sh self-test passed."
}

repo=.
execute=0
include_unmerged=0
use_gh=1
want_base=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --execute) execute=1 ;;
        --include-unmerged) include_unmerged=1 ;;
        --no-gh) use_gh=0 ;;
        --recent-minutes|--recent-minutes=*)
            if [ "$1" = --recent-minutes ]; then
                if [ "$#" -lt 2 ]; then echo "--recent-minutes needs a number of minutes" >&2; exit 2; fi
                recent_minutes="$2"; shift
            else
                recent_minutes="${1#--recent-minutes=}"
            fi
            case "$recent_minutes" in
                ''|*[!0-9]*) echo "--recent-minutes takes a whole number of minutes (0 turns it off), got: $recent_minutes" >&2; exit 2 ;;
            esac
            recent_minutes=$((10#$recent_minutes)) ;;
        --base)
            if [ "$#" -lt 2 ] || [ -z "$2" ]; then echo "--base needs a ref, such as origin/master" >&2; exit 2; fi
            want_base="$2"; shift ;;
        --base=*)
            want_base="${1#--base=}"
            if [ -z "$want_base" ]; then echo "--base needs a ref, such as origin/master" >&2; exit 2; fi ;;
        --self-test) self_test; exit $? ;;
        -h|--help) usage; exit 0 ;;
        -*) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
        *) repo="$1" ;;
    esac
    shift
done
cleanup "$repo" "$execute" "$include_unmerged" "$use_gh" "$want_base"

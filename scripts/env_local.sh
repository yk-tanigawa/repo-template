#!/usr/bin/env bash
# env_local.sh -- load .env.local for make, after checking that it holds only
# plain settings. See docs/local-development.md ("The .env.local Format") and
# docs/env-local-loader.md.
#
# Usage:
#   scripts/env_local.sh --make <file> <example>  loader mode, as Makefile runs it
#   scripts/env_local.sh <file> <example>         the check alone: what loader
#                                                 mode would refuse or leave out
#   scripts/env_local.sh --self-test              run the fixture test
#
# git ignores .env.local, so nobody reviews it. make never parses it: Makefile
# runs loader mode once, decodes its output, assigns each value to its name
# and exports exactly those names to recipes. It stops every target, dry runs
# included, unless loader mode prints OK.
#
# Allowed lines:
# - blank lines;
# - `#` comments, which may be indented and must not end in a backslash;
# - NAME=value, with NAME at the start of the line, optional blanks before the
#   `=`, and only a plain `=` (not :=, ::=, +=, ?= or !=).
# NAME must not be a name make reserves (MAKE*, MFLAGS, GNUMAKEFLAGS, SHELL,
# VPATH, GPATH, CURDIR, SUFFIXES), a make directive word, or a variable GNU
# make defines by default, such as CC, AR, LINT or RM (reserved_list below).
# A listed NAME is one that appears in <example> on a line that starts with
# NAME= or # NAME=.
#
# Values: a value starts after the = and its leading blanks, and ends at the
# first # that is not escaped, with the blanks at its end removed. In a run of
# backslashes directly before a #, half of them are kept (rounded down), and
# the # is part of the value when the run is odd and starts a comment when it
# is even, as with make's include. Other backslashes and quotes stay. The
# comment is dropped, and the rules below apply to the value alone, except
# that a control character (tab included) anywhere after the = is refused. A
# path variable, one whose line in <example> has a trailing comment starting
# with `# path`, may hold any byte except `$` and ASCII control characters,
# and its value must not end in a backslash, as from a\\#b or `/a\  # c`. Any
# other variable may hold only letters, digits, spaces and the characters
# _./:@%+,=~#-
#
# Unlisted names: a NAME=value line whose NAME <example> does not list, such
# as one that a newer branch's example lists, is not refused when its value
# follows the path-variable rules. It is left out and reported.
#
# The check alone accepts and refuses exactly the lines loader mode does.
#
# A NUL byte or a carriage return anywhere in the file is refused.
#
# Output, one line on stdout, naming line numbers, reasons and unlisted names,
# and never a value, except for the values loader mode prints after OK:
# - line N (reason); line M (reason): lines that are refused.
# - Loader mode otherwise prints OK followed by one NAME=value word for each
#   listed name that <file> sets; when a name is set twice, the last line
#   wins. In each value, % is written %25 and a space %20. Unlisted names are
#   named on stderr by line, never with a value, unless ENV_LOCAL_QUIET=1,
#   which Makefile sets in a recursive make, so the warning prints once.
# - The check alone prints OK, or UNLISTED line N (NAME); line M (NAME) when
#   some names are unlisted. Run it before switching a Makefile from
#   include .env.local to the loader (docs/template-adoption.md).
#
# Exit status: 0 for OK and UNLISTED, 1 otherwise, 2 on a usage error.

set -uo pipefail
export LC_ALL=C

# The header comment, from line 2 to the first line that is not a comment.
usage() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; }

assign_re='^([A-Za-z_][A-Za-z0-9_]*)[[:blank:]]*=(.*)$'
operator_re='^[A-Za-z_][A-Za-z0-9_]*[[:blank:]]*(::?|[+?!])='
example_re='^#?[[:blank:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*)$'
path_marker_re='^[^#]*#[[:blank:]]*path([^A-Za-z0-9_]|$)'
nonpath_re='^[A-Za-z0-9 _./:@%+,=~#-]*$'
selftest_re='#(.*[;[:blank:]])?selftest=([A-Za-z-]+)([;[:blank:]]|$)'
selftest_any_re='(.)selftest=([^;[:blank:]]*)(.*)$'
control_re='[[:cntrl:]]'
# The text before the first #, less the run of backslashes directly before
# it, as group 1; that run as group 3; the text after the # as group 4.
hash_run_re='^(([^#]*[^#\\])?)(\\*)#(.*)$'
newline=$'\n'
tab=$'\t'

# Names refused even when listed: names make reserves, make directive words,
# and the variables GNU make defines by default (the "default" entries of
# make -p -f /dev/null under 3.81 and 4.4.1; MAKE* covers MAKEFILES, MAKEINFO,
# MAKE_VERSION and the like). A default such as CC is refused whatever its
# origin, so the verdict does not depend on the caller's environment or on
# make -R. The loader block in Makefile holds the same list in
# env_local.reserved, with % for *; the self-test checks that they match.
reserved_list='MAKE* MFLAGS GNUMAKEFLAGS SHELL VPATH GPATH CURDIR SUFFIXES
include sinclude override export unexport define endef undefine ifdef ifndef
ifeq ifneq else endif vpath private load
AR ARFLAGS AS CC CO COFLAGS CPP CTANGLE CWEAVE CXX F77 F77FLAGS FC GET GNUMAKE
LD LEX LINT M2C OBJC OUTPUT_OPTION PC RM TANGLE TEX TEXI2DVI WEAVE YACC'
# Split into words with globbing off, so MAKE* stays a pattern.
set -f
# shellcheck disable=SC2206
reserved_words=($reserved_list)
set +f

reserved_name() {
    local w
    for w in "${reserved_words[@]}"; do
        # shellcheck disable=SC2053
        [[ $1 == $w ]] && return 0
    done
    return 1
}

# value_reason <raw value>: set lv to the value loader mode gives for the
# text after the =, and why to the reason a path-variable value is refused, or
# to nothing. A control character counts anywhere in the raw text, comment
# included; a $ and a trailing backslash count in the value alone. It sets
# variables rather than printing, so the check does not start a subshell for
# each line.
value_reason() {
    loader_value "$1"
    why=""
    if [[ $1 =~ $control_re ]]; then why="a control character"
    elif [[ $lv == *'$'* ]]; then why="a dollar sign"
    elif [[ $lv == *\\ ]]; then why="a trailing backslash"
    fi
}

# loader_value <raw value>: set lv to the value loader mode gives for the text
# after the =, as the header describes. It sets a variable rather than
# printing, as value_reason does.
loader_value() {
    local rest="$1" run
    lv=""
    rest="${rest#"${rest%%[![:blank:]]*}"}"
    while [[ $rest =~ $hash_run_re ]]; do
        run="${BASH_REMATCH[3]}"
        lv="$lv${BASH_REMATCH[1]}${run:0:$((${#run} / 2))}"
        rest="${BASH_REMATCH[4]}"
        if [ $((${#run} % 2)) = 0 ]; then rest=""; break; fi
        lv="$lv#"
    done
    lv="$lv$rest"
    lv="${lv%"${lv##*[![:blank:]]}"}"
}

# unlisted_warning <lines>: the warning loader mode prints on stderr for
# unlisted names, given as "line N (NAME); line M (NAME)".
unlisted_warning() {
    printf '%s\n' "warning: .env.local.example does not list the names on these .env.local lines, so they are left out: $1. They may belong to a newer branch; see \"The .env.local Format\" in docs/local-development.md"
}

# check <mode> <file> <example>: mode is plain (the check alone) or make
# (--make).
check() {
    local mode="$1" file="$2" example="$3"
    local listed="$newline" paths="$newline"
    local line name value chunk newlines n i why out="" unlisted="" keep found lv enc
    local -a reasons=() set_names=() set_values=()

    note() { [ -n "${reasons[$1]:-}" ] || reasons[$1]="$2"; }

    if [ ! -f "$file" ] || [ ! -r "$file" ]; then
        printf '%s\n' "cannot read the settings file $file"
        return 1
    fi
    if [ ! -f "$example" ] || [ ! -r "$example" ]; then
        printf '%s\n' "cannot read the example file $example"
        return 1
    fi

    # Names the example lists, and which of them are path variables.
    while IFS= read -r line || [ -n "$line" ]; do
        [[ $line =~ $example_re ]] || continue
        name="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        listed="$listed$name$newline"
        if [[ $value =~ $path_marker_re ]]; then
            paths="$paths$name$newline"
        fi
    done < "$example"

    # NUL bytes: `read` drops them from lines, so find them separately. Each
    # chunk is the text before the next NUL; count its newlines.
    n=1
    while IFS= read -r -d '' chunk; do
        newlines="${chunk//[!$newline]/}"
        n=$((n + ${#newlines}))
        note "$n" "NUL byte"
    done < "$file"

    n=0
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        keep=""
        if [[ $line == *$'\r'* ]]; then
            note "$n" "carriage return"
        elif [[ $line =~ ^[[:blank:]]*$ ]]; then
            :
        elif [[ $line =~ ^[[:blank:]]*# ]]; then
            if [[ $line == *\\ ]]; then note "$n" "comment ends in a backslash"; fi
        elif [[ $line =~ $assign_re ]]; then
            name="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
            # The rules apply to the value as loader mode reads it, less the
            # comment; a control character counts anywhere after the =.
            value_reason "$value"
            if reserved_name "$name"; then
                note "$n" "name reserved by make"
            elif [[ $listed != *"$newline$name$newline"* ]]; then
                if [ -n "$why" ]; then
                    note "$n" "unlisted name with a \$, a control character or a trailing backslash in its value"
                else
                    unlisted="$unlisted${unlisted:+; }line $n ($name)"
                fi
            elif [[ $paths == *"$newline$name$newline"* ]]; then
                case "$why" in
                    "a dollar sign") note "$n" "path value contains a dollar sign" ;;
                    "a control character") note "$n" "path value contains a control character" ;;
                    "a trailing backslash") note "$n" "path value ends in a backslash" ;;
                esac
                [ -n "$why" ] || keep=1
            elif [ "$why" = "a control character" ] || ! [[ $lv =~ $nonpath_re ]]; then
                note "$n" "value has a character not allowed outside path variables"
            else
                keep=1
            fi
            # The value of an accepted listed setting. A name set again keeps
            # its place and takes the new value.
            if [ -n "$keep" ] && [ "$mode" = make ]; then
                found=""
                for i in "${!set_names[@]}"; do
                    if [ "${set_names[$i]}" = "$name" ]; then set_values[$i]="$lv"; found=1; break; fi
                done
                if [ -z "$found" ]; then set_names+=("$name"); set_values+=("$lv"); fi
            fi
        elif [[ $line =~ $operator_re ]]; then
            note "$n" "only a plain = is allowed"
        else
            note "$n" "not a NAME=value setting, a comment or a blank line"
        fi
    done < "$file"

    if [ "${#reasons[@]}" != 0 ]; then
        for i in "${!reasons[@]}"; do
            out="$out${out:+; }line $i (${reasons[$i]})"
        done
        printf '%s\n' "$out"
        return 1
    fi
    if [ "$mode" = make ]; then
        # ENV_LOCAL_QUIET=1, set by Makefile in a recursive make, skips the
        # warning so it prints once.
        if [ -n "$unlisted" ] && [ "${ENV_LOCAL_QUIET:-}" != 1 ]; then
            unlisted_warning "$unlisted" >&2
        fi
        out=OK
        for i in "${!set_names[@]}"; do
            enc="${set_values[$i]//%/%25}"
            out="$out ${set_names[$i]}=${enc// /%20}"
        done
        # printf, not echo: echo in POSIX mode reads \\ and \c as escapes.
        printf '%s\n' "$out"
        return 0
    fi
    if [ -n "$unlisted" ]; then
        echo "UNLISTED $unlisted"
    else
        echo OK
    fi
    return 0
}

# selftest_name <example> <role>: the variable that fills <role> in the make
# checks of the self-test. A project that renames the PROJECT_ variables
# declares each role on its line in <example>, in the trailing comment, as
# `# path; selftest=external-data-root`. Without a declaration, the role
# keeps its PROJECT_ name.
selftest_name() {
    local example="$1" role="$2" line
    while IFS= read -r line || [ -n "$line" ]; do
        if [[ $line =~ $example_re ]] && [[ ${BASH_REMATCH[2]} =~ $selftest_re ]] && [ "${BASH_REMATCH[2]}" = "$role" ]; then
            [[ $line =~ $example_re ]] && echo "${BASH_REMATCH[1]}"
            return 0
        fi
    done < "$example"
    case "$role" in
        external-data-root) echo PROJECT_EXTERNAL_DATA_ROOT ;;
        related-repos) echo PROJECT_RELATED_REPOS ;;
        example-repo) echo PROJECT_EXAMPLE_REPO ;;
    esac
}

# has_target <makefile> <target>: whether a rule line in <makefile> names
# <target>. The make checks skip a target that a project's Makefile does not
# have, such as git-cleanup or post-image-assets in a project that dropped it.
has_target() {
    local re="^([^${tab}:#=][^:#=]*[[:blank:]])?$2([[:blank:]][^:#=]*)?::?([^=]|\$)"
    grep -Eq "$re" "$1"
}

# project_makefiles <dir>: the makefiles in <dir> other than Makefile, one
# path per line relative to <dir>: files named Makefile, makefile,
# GNUmakefile or Makefile.*, or ending in .mk, .mak or .make (makefile_names,
# which error messages quote). In a git work tree, the tracked
# ones; elsewhere, as in the self-test's own throwaway copies, the ones find
# sees outside hidden directories, _data and _repos.
makefile_names="named Makefile, makefile, GNUmakefile or Makefile.*, or ending in .mk, .mak or .make"
project_makefiles() {
    local f
    if env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git -C "$1" ls-files -z | tr '\0' '\n'
    else
        (cd "$1" && find . \( -name '.?*' -o -name _data -o -name _repos \) -prune -o -type f -print | sed 's|^\./||')
    fi | while IFS= read -r f; do
        case "${f##*/}" in Makefile|makefile|GNUmakefile|Makefile.*|*.mk|*.mak|*.make)
            if [ "$f" != Makefile ] && [ -f "$1/$f" ]; then printf '%s\n' "$f"; fi ;;
        esac
    done
}

# normalize_rel <path>: <path> with its . and .. parts resolved; false when
# it leaves the directory it is relative to.
normalize_rel() {
    local IFS=/ part
    local -a parts=() kept=()
    set -f
    # shellcheck disable=SC2206
    parts=($1)
    set +f
    for part in ${parts[@]+"${parts[@]}"}; do
        case "$part" in
            ""|.) ;;
            ..) [ ${#kept[@]} != 0 ] || return 1
                kept=(${kept[@]+"${kept[@]:0:$((${#kept[@]} - 1))}"}) ;;
            *) kept+=("$part") ;;
        esac
    done
    echo "${kept[*]-}"
}

# included_makefiles <dir>: set incs to the makefiles that <dir>/Makefile
# includes, directly or from another included makefile, as paths relative to
# <dir>, so that the make checks bring them along to each copy of Makefile.
# make never runs in <dir> itself, and never reads its .env.local: a
# throwaway copy holds Makefile, the other makefiles (project_makefiles),
# .env.local.example and the scripts, and make reads it in a clean
# environment twice, without .env.local and with a test .env.local that sets
# the three role variables and LINT_SKIP, so that an include made
# conditional on a setting is found; incs is the union. Each time a last
# makefile prints MAKEFILE_LIST and stops with $(error ...), before any rule
# runs and before any makefile is remade. make reads the copy's Makefile
# through a second path to the copy, a symbolic link, so an include built
# from the directory of Makefile, as $(dir $(lastword $(MAKEFILE_LIST)))mk/x.mk,
# is recorded under that path: incs_mkdir is then 1. Paths are normalized;
# one outside <dir> is left out, an absolute one being found by the copies
# where it is; a relative path that holds a blank, which MAKEFILE_LIST cannot
# tell apart, is left out with a NOTE line naming it. False, with make's
# error in incs_err, when make stops before the last makefile. Each time,
# make then reads the copy once more with a goal that does nothing, which
# makes it look for every included makefile it did not find, as the make
# checks would (GNU Make 4.x reports a missing include only then): false,
# naming the files, when one is missing from the copy, such as an included
# file whose name project_makefiles does not take.
included_makefiles() {
    local src="$1" disc link f w i j run out err joined rel
    local data repo repos first last lp lg ph noted=""
    local -a ws=()
    incs=() incs_mkdir="" incs_err=""
    disc="$(mktemp -d "$tmp/discover.XXXXXX")" || { incs_err="could not create a temporary directory"; return 1; }
    link="$disc.link"
    ln -s "$disc" "$link"
    cp "$src/Makefile" "$disc/"
    project_makefiles "$src" | while IFS= read -r f; do
        case "$f" in */*) mkdir -p "$disc/${f%/*}" ;; esac
        cp "$src/$f" "$disc/$f"
    done
    project_copy "$src" "$disc"
    data="$(selftest_name "$src/.env.local.example" external-data-root)"
    repo="$(selftest_name "$src/.env.local.example" example-repo)"
    repos="$(selftest_name "$src/.env.local.example" related-repos)"
    {
        printf '%s=/selftest/data\n%s=/selftest/repo\n%s=ex:%s\n' "$data" "$repo" "$repos" "$repo"
        if example_lists "$src/.env.local.example" LINT_SKIP; then echo LINT_SKIP=ruff; fi
    } > "$disc.env"
    printf '$(info env_local.makefiles=$(MAKEFILE_LIST))\n$(error stopped after reading the makefiles)\n' > "$disc.last.mk"
    printf 'env_local.none:\n\t@:\n' > "$disc.none.mk"
    # Each pattern is held in a variable, because bash 3.2 ends a
    # ${out//...} pattern at a / even inside quotes.
    first=" $link/Makefile " last=" $disc.last.mk " lp=" $link/" lg=" $disc/" ph=" $(cd "$disc" && pwd -P)/"
    for run in "without .env.local" "with a test .env.local"; do
        rm -f "$disc/.env.local"
        if [ "$run" != "without .env.local" ]; then cp "$disc.env" "$disc/.env.local"; fi
        out="$(cd "$disc" && env -i PATH="$PATH" HOME="$tmp" GIT_CONFIG_NOSYSTEM=1 "$mkcmd" -f "$link/Makefile" -f "$disc.last.mk" 2>"$disc.err" | sed -n 's/^env_local\.makefiles=//p')"
        if [ -z "$out" ]; then
            err="$(grep -v 'stopped after reading the makefiles' "$disc.err" | tail -5)"
            incs_err="make stopped while reading a throwaway copy of Makefile, $run: ${err:-no error message}"
            return 1
        fi
        if ! (cd "$disc" && env -i PATH="$PATH" HOME="$tmp" GIT_CONFIG_NOSYSTEM=1 "$mkcmd" -f "$link/Makefile" -f "$disc.none.mk" env_local.none) >/dev/null 2>"$disc.err"; then
            err="$(sed -n 's/^[^:]*:[0-9]*: \(.*\): No such file or directory$/\1/p' "$disc.err" | sort -u | tr '\n' ' ')"
            if [ -n "$err" ]; then
                incs_err="a makefile that Makefile includes is missing from the throwaway copy: ${err% } ($run; the copy holds the files $makefile_names)"
            else
                incs_err="make failed on a throwaway copy of Makefile, $run: $(tail -5 "$disc.err")"
            fi
            return 1
        fi
        # Drop the first word, the copy's Makefile (3.81 puts a blank before
        # it), and the last makefile; then the copy's directory at the start
        # of an absolute path, under the link, logically and physically, as
        # from $(CURDIR).
        out=" ${out# } "
        out=" ${out#"$first"}"
        out="${out%"$last"} "
        case "$out" in *"$lp"*) incs_mkdir=1 ;; esac
        out="${out//"$lp"/ }"
        out="${out//"$lg"/ }"
        out="${out//"$ph"/ }"
        set -f
        # shellcheck disable=SC2206
        ws=($out)
        set +f
        i=0
        while [ "$i" -lt "${#ws[@]}" ]; do
            w="${ws[$i]}"
            case "$w" in /*) i=$((i + 1)); continue ;; esac
            if rel="$(normalize_rel "$w")" && [ -n "$rel" ] && [ "$rel" != Makefile ] && [ -f "$disc/$rel" ]; then
                case " ${incs[*]-} " in *" $rel "*) ;; *) incs+=("$rel") ;; esac
            else
                # A path with a blank: the words that, joined, name a file.
                joined="$w" j=$((i + 1))
                while [ "$j" -lt "${#ws[@]}" ]; do
                    joined="$joined ${ws[$j]}"
                    if [ -f "$disc/$joined" ]; then
                        case "$noted" in *"[$joined]"*) ;; *)
                            noted="${noted}[$joined]"
                            echo "  NOTE  an included makefile's path holds a blank, so the copies leave it out: $joined" ;;
                        esac
                        i=$j
                        break
                    fi
                    j=$((j + 1))
                done
            fi
            i=$((i + 1))
        done
    done
}

# project_copy <from> <to>: copy .env.local.example, the loader script,
# scripts/worktree_setup.sh and scripts/lint.sh when they exist, and each
# makefile in incs, from <from> to <to>, at the same relative paths.
project_copy() {
    local i
    mkdir -p "$2/scripts"
    cp "$1/.env.local.example" "$2/"
    for i in "$self" worktree_setup.sh lint.sh; do
        if [ -f "$1/scripts/$i" ]; then cp "$1/scripts/$i" "$2/scripts/"; fi
    done
    copy_includes "$1" "$2"
}

# copy_includes <from> <to>: copy each makefile in incs from <from> to <to>,
# at the same relative path.
copy_includes() {
    local f
    for f in ${incs[@]+"${incs[@]}"}; do
        case "$f" in */*) mkdir -p "$2/${f%/*}" ;; esac
        cp "$1/$f" "$2/$f"
    done
}

# project_has_target <dir> <target>: whether <dir>/Makefile, or a makefile in
# incs under <dir>, has a rule line that names <target>.
project_has_target() {
    local f
    for f in Makefile ${incs[@]+"${incs[@]}"}; do
        if [ -f "$1/$f" ] && has_target "$1/$f" "$2"; then return 0; fi
    done
    return 1
}

# example_lists <example> <name>: whether <example> lists <name>, as check
# reads it. The make checks use LINT_SKIP as a listed plain setting, and skip
# that use in a project whose example does not list it.
example_lists() {
    local line
    while IFS= read -r line || [ -n "$line" ]; do
        if [[ $line =~ $example_re ]] && [ "${BASH_REMATCH[1]}" = "$2" ]; then return 0; fi
    done < "$1"
    return 1
}

# selftest_marker_problems <example>: each selftest= marker in a trailing
# comment of <example> that does not declare a known role, as
# "line N (selftest=VALUE)", joined with "; ". selftest_name skips such a
# marker, so the role would quietly keep its PROJECT_ name.
selftest_marker_problems() {
    local line n=0 rest before role out=""
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        [[ $line =~ $example_re ]] || continue
        [[ ${BASH_REMATCH[2]} == *'#'* ]] || continue
        rest="#${BASH_REMATCH[2]#*#}"
        while [[ $rest =~ $selftest_any_re ]]; do
            before="${BASH_REMATCH[1]}" role="${BASH_REMATCH[2]}" rest="${BASH_REMATCH[3]}"
            case "$before" in '#'|';'|' '|$'\t')
                case "$role" in external-data-root|related-repos|example-repo) continue ;; esac
            esac
            out="$out${out:+; }line $n (selftest=$role)"
        done
    done < "$1"
    echo "$out"
}

self_test() {
    local script root tmp out rc fails=0 hostile i warn n
    # The make the make checks run: ENV_LOCAL_MAKE, which make check-env-local
    # sets to the make that runs it, or make. It is resolved to an absolute
    # path once, before any check changes directory; empty when not found.
    local mkname="${ENV_LOCAL_MAKE:-make}" mkcmd
    mkcmd="$(command -v -- "$mkname" 2>/dev/null)" || mkcmd=""
    case "$mkcmd" in /*|"") ;; *) mkcmd="$PWD/$mkcmd" ;; esac
    [ -x "$mkcmd" ] || mkcmd=""
    script="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
    # The script's own file name, so a renamed copy still tests itself.
    local self
    self="$(basename "$script")"
    root="$(cd "$(dirname "$script")/.." && pwd)"
    tmp="$(mktemp -d "${TMPDIR:-/tmp}/env_local_test.XXXXXX")" && [ -d "$tmp" ] || {
        echo "RESULT: FAIL - could not create a temporary directory."; return 1
    }
    trap 'rm -rf "$tmp"' RETURN
    export GIT_CONFIG_NOSYSTEM=1

    ok() { echo "  ok    $1"; }
    fail() { echo "  FAIL  $1"; fails=$((fails + 1)); }
    # Unset, ENV_LOCAL_MAKE means make, and a missing make skips the make
    # checks; set to a make that is not found, it fails the run.
    if [ -n "${ENV_LOCAL_MAKE:-}" ] && [ -z "$mkcmd" ]; then
        fail "ENV_LOCAL_MAKE names $mkname, which is not found, so the make checks cannot run"
    fi
    # run <env-file> [example]: check a file; sets out and rc.
    # Warnings go to stderr, so out holds only the verdict; warn holds stderr.
    # ENV_LOCAL_QUIET is cleared, so a value exported in the caller's shell
    # does not hide the warnings the checks look for.
    run() { out="$(env -u ENV_LOCAL_QUIET bash "$script" "$1" "${2:-$tmp/example}" 2>"$tmp/err")"; rc=$?; warn="$(cat "$tmp/err")"; }
    # expect_warning <description> <exact warning, or "" for none>
    expect_warning() {
        if [ "$warn" = "$2" ]; then ok "$1"
        else fail "$1"; echo "        got warning: $warn"; echo "        want: $2"; fi
    }
    # expect <description> <exact output>: also wants exit 1 for a refusal.
    expect() {
        local want_rc=1
        case "$2" in OK|"OK "*|UNLISTED*) want_rc=0 ;; esac
        if [ "$out" = "$2" ] && [ "$rc" = "$want_rc" ]; then ok "$1"
        else fail "$1"; echo "        got (exit $rc): $out"; echo "        want: $2"; fi
    }
    no_secret() {
        if grep -q SECRET <<<"$out$newline$warn"; then fail "$1: a value was printed"; else ok "$1: no value printed"; fi
    }

    cat > "$tmp/example" <<'EOF'
# Fixture example. Header lines are not settings.
# PLAIN=               # a plain value
# ROOT=                # path to a directory
# OTHER=value
# MAKEFLAGS=           # listed, but reserved by make
# SHELL=
# MAKEFILES=
# VPATH=
# override=
EOF

    echo "allowed lines:"
    : > "$tmp/env"; run "$tmp/env"; expect "an empty file" OK
    printf '\n   \n\t\n# comment\n   # indented comment\n\t# tab-indented $(shell x)\nPLAIN=abc\nPLAIN =x\nPLAIN\t= y\nPLAIN=\nROOT=/a/b\nOTHER=v' > "$tmp/env"
    run "$tmp/env"; expect "blanks, comments, NAME=value and a final line without a newline" OK
    printf 'PLAIN=A-Za-z0-9 _./:@%%+,=~#-\n' > "$tmp/env"
    run "$tmp/env"; expect "a plain value with every allowed character" OK

    echo "refused forms:"
    printf '%s\n' \
        'PLAIN:=SECRET' 'PLAIN::=SECRET' 'PLAIN+=SECRET' 'PLAIN ?= SECRET' 'PLAIN!=SECRET' \
        '' 'include SECRET' '-include SECRET' 'override PLAIN=SECRET' 'export PLAIN=SECRET' \
        'define PLAIN' 'endef' '$(eval PLAIN=SECRET)' 't: PLAIN=SECRET' 't: SECRET' \
        $'\techo SECRET' ' PLAIN=SECRET' '# comment SECRET\' 'PLAIN' > "$tmp/env"
    run "$tmp/env"
    local op="only a plain = is allowed" bad="not a NAME=value setting, a comment or a blank line"
    expect "each form is refused on its own line" "line 1 ($op); line 2 ($op); line 3 ($op); line 4 ($op); line 5 ($op); line 7 ($bad); line 8 ($bad); line 9 ($bad); line 10 ($bad); line 11 ($bad); line 12 ($bad); line 13 ($bad); line 14 ($bad); line 15 ($bad); line 16 ($bad); line 17 ($bad); line 18 (comment ends in a backslash); line 19 ($bad)"
    no_secret "refused forms"
    printf 'PLAIN=a\nPLAIN=`SECRET`' > "$tmp/env"
    run "$tmp/env"; expect "a refused final line without a newline" "line 2 (value has a character not allowed outside path variables)"

    echo "NUL, carriage return, missing files:"
    printf 'PLAIN=a\nPLAIN=b\000SECRET\n\nPLAIN=d\000\000\n' > "$tmp/env"
    run "$tmp/env"; expect "NUL bytes, by line" "line 2 (NUL byte); line 4 (NUL byte)"
    no_secret "NUL bytes"
    printf 'PLAIN=SECRET\r\n# comment\r\n' > "$tmp/env"
    run "$tmp/env"; expect "carriage returns, in a setting and a comment" "line 1 (carriage return); line 2 (carriage return)"
    run "$tmp/no-such-file"; expect "a missing file" "cannot read the settings file $tmp/no-such-file"
    : > "$tmp/env"; run "$tmp/env" "$tmp/no-such-example"
    expect "a missing example" "cannot read the example file $tmp/no-such-example"
    out="$(env -u ENV_LOCAL_QUIET bash "$script" "$tmp/env" 2>&1)"; rc=$?
    if [ "$rc" = 2 ]; then ok "one argument is a usage error"; else fail "one argument is a usage error"; fi
    # --copy, which wrote a copy of the file for make to include, is removed.
    out="$(env -u ENV_LOCAL_QUIET bash "$script" --copy "$tmp/env" "$tmp/example" 2>&1)"; rc=$?
    if [ "$rc" = 2 ] && [[ $out == *"Usage:"* ]]; then ok "--copy is a usage error (exit 2)"
    else fail "--copy is a usage error (exit 2)"; echo "        got (exit $rc): $out"; fi
    # An ENV_LOCAL_MAKE that is set but not found fails the self-test rather
    # than skipping every make check. ENV_LOCAL_SELFTEST_NESTED keeps the
    # nested run from running this check again.
    if [ -z "${ENV_LOCAL_SELFTEST_NESTED:-}" ]; then
        out="$(env -u ENV_LOCAL_QUIET ENV_LOCAL_SELFTEST_NESTED=1 ENV_LOCAL_MAKE=no-such-make-selftest bash "$script" --self-test 2>&1)"; rc=$?
        if [ "$rc" != 0 ] && grep -q 'FAIL  ENV_LOCAL_MAKE names no-such-make-selftest, which is not found' <<<"$out" && ! grep -q 'RESULT: OK' <<<"$out"; then
            ok "an ENV_LOCAL_MAKE that is not found fails the self-test"
        else fail "an ENV_LOCAL_MAKE that is not found fails the self-test"; echo "        got (exit $rc): $(tail -3 <<<"$out")"; fi
    fi

    echo "names:"
    printf 'MAKEFLAGS=SECRET\nSHELL=/bin/sh\nMAKEFILES=x\nVPATH=x\noverride=x\nNOT_LISTED=SECRET\n' > "$tmp/env"
    run "$tmp/env"
    expect "reserved names are refused even when listed; an unlisted name alone does not refuse" "line 1 (name reserved by make); line 2 (name reserved by make); line 3 (name reserved by make); line 4 (name reserved by make); line 5 (name reserved by make)"
    no_secret "names"
    printf '%s\n' '# CC=' '# AR=   # path' '# LINT=' '# GNUMAKE=' '# RM=' '# CCX=' '# LINT_SKIP=' > "$tmp/example-cc"
    printf '%s\n' 'CC=gcc' 'AR=/usr/bin/ar' 'LINT=x' 'GNUMAKE=x' 'RM=x' 'CCX=ok' 'LINT_SKIP=ruff' > "$tmp/env"
    run "$tmp/env" "$tmp/example-cc"
    expect "names GNU make defines by default, such as CC, AR, LINT, GNUMAKE and RM, are refused even when listed; a longer name is not" "line 1 (name reserved by make); line 2 (name reserved by make); line 3 (name reserved by make); line 4 (name reserved by make); line 5 (name reserved by make)"
    printf 'BASH_ENV=/tmp/x\nSHELLOPTS=xtrace\nPS4=x\nPATH=/tmp\nGIT_CLEANUP_ARGS=--execute\nGIT_CLEANUP=x\nWORKTREE_SETUP=x\nPOST_IMAGE_ASSETS=x\n' > "$tmp/env"
    run "$tmp/env" "$root/.env.local.example"
    expect "BASH_ENV, SHELLOPTS, PS4, PATH and the script and flag variables are not in .env.local.example" "UNLISTED line 1 (BASH_ENV); line 2 (SHELLOPTS); line 3 (PS4); line 4 (PATH); line 5 (GIT_CLEANUP_ARGS); line 6 (GIT_CLEANUP); line 7 (WORKTREE_SETUP); line 8 (POST_IMAGE_ASSETS)"

    echo "unlisted names:"
    printf 'PLAIN=a\nNEW_ROOT=/SECRET/My Box (2025)/it'"'"'s `x`; & 日本\n# comment\nNEW_FLAG = SECRET\nROOT=/b\n' > "$tmp/env"
    run "$tmp/env"
    expect "well-formed lines with unlisted names are named, with line numbers" "UNLISTED line 2 (NEW_ROOT); line 4 (NEW_FLAG)"
    no_secret "unlisted names"
    printf '%s\n' 'NEW=/a/$(SECRET)' $'NEW=/a/\tSECRET' 'NEW=/a/SECRET\' "NEW=/a/$(printf '\001')SECRET" 'NEW:=SECRET' 'NEW' > "$tmp/env"
    run "$tmp/env"
    local ul="unlisted name with a \$, a control character or a trailing backslash in its value"
    expect "an unlisted name with \$, a control character or a trailing backslash, or any other form, is refused" "line 1 ($ul); line 2 ($ul); line 3 ($ul); line 4 ($ul); line 5 (only a plain = is allowed); line 6 (not a NAME=value setting, a comment or a blank line)"
    no_secret "refused unlisted names"
    printf 'NEW=/a\nPLAIN=`SECRET`\n' > "$tmp/env"
    run "$tmp/env"
    expect "with a refused line, only the refusal is reported" "line 2 (value has a character not allowed outside path variables)"

    echo "plain values:"
    printf '%s\n' 'PLAIN=a`SECRET`' 'PLAIN=a;SECRET' 'PLAIN=a(SECRET)' "PLAIN=a'SECRET" 'PLAIN=a"SECRET' \
        'PLAIN=a$SECRET' 'PLAIN=a*' 'PLAIN=a\b' 'PLAIN=a|b' 'PLAIN=a&b' $'PLAIN=a\tb' 'PLAIN=日本' > "$tmp/env"
    run "$tmp/env"
    local np="value has a character not allowed outside path variables"
    expect "a backtick, ; ( ' \" \$ * \\ | & tab and non-ASCII are refused" "line 1 ($np); line 2 ($np); line 3 ($np); line 4 ($np); line 5 ($np); line 6 ($np); line 7 ($np); line 8 ($np); line 9 ($np); line 10 ($np); line 11 ($np); line 12 ($np)"
    no_secret "plain values"

    echo "path values:"
    hostile="/data/My Box (2025)/it's \`touch SECRET\`; \"q\" & | <x> * ? [a] {b} ! ^ ~ a\\b/日本語のフォルダ"
    printf 'ROOT=%s\nROOT = /plain/path\nROOT=\n' "$hostile" > "$tmp/env"
    run "$tmp/env"; expect "spaces ( ) ' \" backtick ; & | * \\ and UTF-8 are accepted" OK
    printf '%s\n' 'ROOT=/a/$(SECRET)' 'ROOT=/a/${SECRET}' $'ROOT=/a/\tSECRET' 'ROOT=/a/SECRET\' "ROOT=/a/$(printf '\001')x" "ROOT=/a/$(printf '\177')x" > "$tmp/env"
    run "$tmp/env"
    expect "\$, a tab, a trailing backslash and control characters are refused" "line 1 (path value contains a dollar sign); line 2 (path value contains a dollar sign); line 3 (path value contains a control character); line 4 (path value ends in a backslash); line 5 (path value contains a control character); line 6 (path value contains a control character)"
    no_secret "path values"

    # Blanks at the end of a value, before a # comment or at the end of the
    # line: the loader removes them, so the check accepts them in every value
    # and gives no warning. A tab there is a control character.
    echo "values that end in blanks:"
    printf '%s\n' 'ROOT=/SECRET/b    # a comment' 'ROOT=/SECRET/b #' 'ROOT=/SECRET/b   ' \
        'ROOT=/SECRET/x \#y  # c' 'ROOT=/My Box/SECRET #1' 'ROOT=/a\SECRET # c' \
        'PLAIN=4SECRET   # c' 'OTHER=v  #' 'PLAIN=4SECRET   ' > "$tmp/env"
    run "$tmp/env"
    expect "path and plain values that end in blanks, before a comment or at the end of the line, are accepted" OK
    expect_warning "values that end in blanks give no warning" ""
    no_secret "values that end in blanks"
    printf 'ROOT=/a/SECRET\t\nROOT=/a/SECRET\t# c\n' > "$tmp/env"
    run "$tmp/env"
    expect "a tab at the end, or before a comment, is refused as a control character" "line 1 (path value contains a control character); line 2 (path value contains a control character)"
    printf '%s\n' 'ROOT=/My Box/data' 'ROOT = /My Box/data' 'ROOT=/a/b# c' 'ROOT=      # a comment' 'ROOT=   ' \
        'ROOT=/a/b \# c' 'PLAIN=abc    # a comment' 'PLAIN=   # c' 'OTHER= v  #' '# PLAIN=4   # c' > "$tmp/env"
    run "$tmp/env"
    expect "inner spaces, a comment with no space before it, an empty value with spaces, an escaped \\# and a commented-out setting are accepted" OK
    printf 'PLAIN=a\nNEW_ROOT=/SECRET/b    # c\nNEW_ROOT2=/SECRET/b   \n' > "$tmp/env"
    run "$tmp/env"
    expect "unlisted names with blanks at the end are reported, not refused" "UNLISTED line 2 (NEW_ROOT); line 3 (NEW_ROOT2)"

    echo "comments after a value:"
    printf '%s\n' 'PLAIN=ruff   # skip ruff (slow)' 'ROOT=/a/b  # costs $5' 'OTHER=v # $(shell touch marker) `x` ; & 日本 \' > "$tmp/env"
    run "$tmp/env"
    expect "the character rules apply to the value, not to a comment after it" OK
    printf 'PLAIN=ruff # a\tb\nROOT=/a/b # c\001d\nNEW_X=/a # e\tf\n' > "$tmp/env"
    run "$tmp/env"
    expect "a control character in a comment after a value is still refused" "line 1 (value has a character not allowed outside path variables); line 2 (path value contains a control character); line 3 (unlisted name with a \$, a control character or a trailing backslash in its value)"
    printf 'NEW_X=/a # costs $5\nPLAIN=a$b # c\nROOT=/a$(x) # c\n' > "$tmp/env"
    run "$tmp/env"
    expect "a \$ in the value itself is still refused, and a \$ only in the comment of an unlisted name is not" "line 2 (value has a character not allowed outside path variables); line 3 (path value contains a dollar sign)"

    echo ".env.local.example:"
    run "$root/.env.local.example" "$root/.env.local.example"
    expect "the example itself passes" OK
    expect_warning "the example itself gives no warning" ""
    sed 's/^#[[:blank:]]*\([A-Za-z_][A-Za-z0-9_]*=\)/\1/' "$root/.env.local.example" > "$tmp/env"
    run "$tmp/env" "$root/.env.local.example"
    expect "the example with every setting uncommented, values and comments kept, passes" OK
    expect_warning "the example with every setting uncommented gives no warning" ""
    sed -n 's/^#[[:blank:]]*\([A-Za-z_][A-Za-z0-9_]*=\).*/\1/p' "$root/.env.local.example" > "$tmp/env"
    if [ -s "$tmp/env" ]; then ok "the example lists settings"; else fail "the example lists settings"; fi
    run "$tmp/env" "$root/.env.local.example"
    expect "the example's settings with empty values pass" OK

    echo "self-test roles:"
    printf '%s\n' '# Header text: selftest=external-data-root is not a setting.' \
        '# A_ROOT=          # path to data; selftest=external-data-root' \
        '# B_LIST=x:C_REPO  # selftest=related-repos' \
        '# C_REPO=/x        #  path;selftest=example-repo' \
        '# D=selftest=related-repos' '# E=  # path; selftest=external-data-rootx' > "$tmp/roles"
    roles_are() {  # roles_are <description> <example> <data root> <repos list> <repo path>
        local got
        got="$(selftest_name "$2" external-data-root) $(selftest_name "$2" related-repos) $(selftest_name "$2" example-repo)"
        if [ "$got" = "$3 $4 $5" ]; then ok "$1"; else fail "$1"; echo "        got: $got"; echo "        want: $3 $4 $5"; fi
    }
    roles_are "markers after # path, alone, and with no space after ;" "$tmp/roles" A_ROOT B_LIST C_REPO
    roles_are "without markers, the PROJECT_ names" "$tmp/example" PROJECT_EXTERNAL_DATA_ROOT PROJECT_RELATED_REPOS PROJECT_EXAMPLE_REPO
    printf '%s\n' '# D=selftest=related-repos' '# E=  # path; selftest=external-data-rootx' > "$tmp/roles"
    roles_are "a marker in a value or with a longer role name is not a declaration" "$tmp/roles" PROJECT_EXTERNAL_DATA_ROOT PROJECT_RELATED_REPOS PROJECT_EXAMPLE_REPO
    # A selftest= marker that does not declare a known role is reported.
    printf '%s\n' '# A_ROOT=  # path; selftest=external-data-root' '# B=  # path; selftest=example_repo' \
        '# C=  # selftest=exmaple-repo' '# D=  # path,selftest=related-repos' '# E=selftest=x' \
        '# F=  # path; selftest=related-repos; selftest=' > "$tmp/roles"
    out="$(selftest_marker_problems "$tmp/roles" 2>&1)"; rc=$?
    if [ "$rc" = 0 ] && [ "$out" = "line 2 (selftest=example_repo); line 3 (selftest=exmaple-repo); line 4 (selftest=related-repos); line 6 (selftest=)" ]; then
        ok "a misspelled role, a role with _, a marker not after # ; or a blank, and an empty role are reported"
    else fail "a misspelled role, a role with _, a marker not after # ; or a blank, and an empty role are reported"; echo "        got: $out"; fi
    out="$(selftest_marker_problems "$root/.env.local.example" 2>&1)"; rc=$?
    if [ "$rc" = 0 ] && [ -z "$out" ]; then ok "every selftest= marker in .env.local.example names a known role"
    else fail "every selftest= marker in .env.local.example names a known role: $out (known roles: external-data-root, related-repos, example-repo)"; fi

    echo "Makefile targets:"
    printf '%s\n' 'lint: a b' 'x setup-data y: z' 'git-cleanup::' 'post-image-assets := 1' '# check: comment' \
        $'\t@echo "make setup-related-repos: help text"' 'check-lint-more: x' 'help :' > "$tmp/targets.mk"
    out=""
    for i in lint setup-data git-cleanup post-image-assets check setup-related-repos check-lint help; do
        if has_target "$tmp/targets.mk" "$i"; then out="$out $i"; fi
    done
    if [ "$out" = " lint setup-data git-cleanup help" ]; then ok "rule lines name targets; a variable, a comment, a recipe line or a longer name do not"
    else fail "rule lines name targets; a variable, a comment, a recipe line or a longer name do not"; echo "        got:$out"; fi

    printf '%s\n' '# LINT_SKIPX=' '# text LINT_SKIP=x' '#LINT_SKIP=  # tools' > "$tmp/lists"
    printf '%s\n' '# LINT_SKIPX=' 'LINT_SKIP_=' > "$tmp/lists-not"
    if example_lists "$tmp/lists" LINT_SKIP && ! example_lists "$tmp/lists-not" LINT_SKIP; then ok "example_lists finds # NAME= and not a longer name or NAME= in text"
    else fail "example_lists finds # NAME= and not a longer name or NAME= in text"; fi

    printf '%s\n' 'A := $(OLD) OLD_X XOLD' 'OLD=1 # OLD' 'x' > "$tmp/rename"
    rename_word "$tmp/rename" OLD NEW
    if [ "$(cat "$tmp/rename")" = "$(printf '%s\n' 'A := $(NEW) OLD_X XOLD' 'NEW=1 # NEW' 'x')" ]; then ok "rename_word replaces whole words only, at the start, the end and inside a line"
    else fail "rename_word replaces whole words only, at the start, the end and inside a line"; cat "$tmp/rename"; fi

    # The reserved names in the Makefile's loader block, env_local.reserved
    # with % for *, are the script's, so the two lists cannot drift.
    local mk_reserved sc_reserved
    mk_reserved="$(sed -n 's/^override env_local\.reserved := //p' "$root/Makefile" | tr ' ' '\n' | sed '/^$/d; s/%/*/g' | sort | tr '\n' ' ')"
    sc_reserved="$(printf '%s\n' ${reserved_words[@]+"${reserved_words[@]}"} | sort | tr '\n' ' ')"
    if [ -n "$mk_reserved" ] && [ "$mk_reserved" = "$sc_reserved" ]; then ok "the Makefile's reserved names are the script's"
    else fail "the Makefile's reserved names are the script's"; echo "        Makefile: $mk_reserved"; echo "        script:   $sc_reserved"; fi

    loader_tests "$tmp"
    # The makefiles that Makefile includes, listed once from a throwaway
    # copy; the make checks copy them along. When they cannot be listed, one
    # FAIL line shows why, and the make checks, which would all fail on the
    # missing makefiles, do not run.
    local -a incs=()
    local incs_mkdir="" incs_err=""
    if [ -z "$mkcmd" ]; then
        make_tests "$root" "$tmp"
    else
        discovery_tests
        if included_makefiles "$root" > "$tmp/discover.out"; then
            cat "$tmp/discover.out"
            ok "the makefiles that Makefile includes are listed from a throwaway copy: ${#incs[@]}${incs_mkdir:+, with paths built from the directory of Makefile}"
            make_tests "$root" "$tmp"
            renamed_tests "$root" "$tmp"
            split_tests "$root" "$tmp"
        else
            cat "$tmp/discover.out"
            fail "the makefiles that Makefile includes could not be listed, so the make checks did not run"
            printf '%s\n' "$incs_err" | sed 's/^/        /'
        fi
    fi

    if [ "$fails" -gt 0 ]; then echo "RESULT: FAIL - $fails check(s) failed."; return 1; fi
    echo "RESULT: OK - $self self-test passed."
}

# --make, the loader. Each positive case is one .env.local line and the value
# the loader must give for it, as bytes.
loader_tests() {
    local tmp="$1" lt="$1/loader" i want got bad h ul
    local -a cn=() ck=() cl=() cw=()
    mkdir -p "$lt"
    # lrun <env-file> [example]: run --make; sets out, rc and warn.
    lrun() { out="$(env -u ENV_LOCAL_QUIET bash "$script" --make "$1" "${2:-$lt/example}" 2>"$lt/err")"; rc=$?; warn="$(cat "$lt/err")"; }
    # add_case <name> <path|plain> <line> <value>
    add_case() { cn+=("$1"); ck+=("$2"); cl+=("$3"); cw+=("$4"); }
    # A name set twice: this first line, and DUP=second at the end.
    add_case DUP plain 'DUP=first' 'second'
    add_case PL plain 'PL=abc' 'abc'
    add_case PBN plain 'PBN = v' 'v'
    add_case PLEAD plain 'PLEAD=   x  y' 'x  y'
    add_case PCT plain 'PCT=50%' '50%'
    add_case P20 plain 'P20=a%20b' 'a%20b'
    add_case P25 plain 'P25=%25%2520%' '%25%2520%'
    add_case PEMPTY plain 'PEMPTY=' ''
    add_case PEQ plain 'PEQ=a=b==c' 'a=b==c'
    add_case PALL plain 'PALL=A-Za-z0-9 _./:@%+,=~-' 'A-Za-z0-9 _./:@%+,=~-'
    add_case PYTEST_WORKERS plain 'PYTEST_WORKERS=4   # c' '4'
    add_case GIT_CLEANUP_BASE plain 'GIT_CLEANUP_BASE=upstream/trunk   # c' 'upstream/trunk'
    add_case PTRAIL plain 'PTRAIL=a b   ' 'a b'
    add_case PHASH plain 'PHASH=a# c' 'a'
    add_case PCOMM plain 'PCOMM=   # c' ''
    add_case RSP path 'RSP=/My  Box/data' '/My  Box/data'
    h="/data/My Box (2025)/it's \`x\`; \"q\" & | <x> * ? [a] {b} ! ^ ~ 日本語のフォルダ"
    add_case RHOST path "RHOST=$h" "$h"
    add_case RCOMM path 'RCOMM=/a/b   # c' '/a/b'
    add_case RTRAIL path 'RTRAIL=/a b/c   ' '/a b/c'
    add_case RPCT path 'RPCT=/a/100% done/%20/%25 x' '/a/100% done/%20/%25 x'
    add_case REMPTY path 'REMPTY=' ''
    add_case RCOMMONLY path 'RCOMMONLY=      # a comment' ''
    add_case RLEAD path 'RLEAD=   /a b' '/a b'
    add_case BS1 path 'BS1=a\#b' 'a#b'
    add_case BS3 path 'BS3=a\\\#b' 'a\#b'
    add_case BS5 path 'BS5=a\\\\\#b' 'a\\#b'
    add_case BS6 path 'BS6=a\\b' 'a\\b'
    add_case BS7 path 'BS7=/a\b/c d\e' '/a\b/c d\e'
    add_case BS8 path 'BS8=/x \#y  # c' '/x #y'
    add_case BS9 path 'BS9=\#a\#b\\\#c #d' '#a#b\#c'
    # Lines whose value, by make's rule, ends in a backslash: loader mode
    # refuses them, as the check refuses a raw trailing backslash. Each is
    # <name> <line> <the value make's include gives, less blanks at the end>.
    local -a bn=(BR1 BR2 BR3) bl=('BR1=a\\#b' 'BR2=a\\\\#b' 'BR3=/a\  # c') bw=('a\' 'a\\' '/a\')

    printf '# Loader fixture example.\n# UNSET=   # path\n# BR1=   # path\n# BR2=   # path\n# BR3=   # path\n' > "$lt/example"
    printf '%s\n' "${bl[@]}" > "$lt/settings-bs"
    : > "$lt/settings"
    for i in "${!cn[@]}"; do
        if [ "${ck[$i]}" = path ]; then printf '# %s=   # path\n' "${cn[$i]}"; else printf '# %s=\n' "${cn[$i]}"; fi >> "$lt/example"
        printf '%s\n' "${cl[$i]}" >> "$lt/settings"
    done
    printf 'DUP=second\n' >> "$lt/settings"

    echo "loader mode (--make):"
    want=OK
    for i in "${!cn[@]}"; do
        got="${cw[$i]//%/%25}"
        want="$want ${cn[$i]}=${got// /%20}"
    done
    lrun "$lt/settings"
    expect "prints OK and one encoded NAME=value word per setting, in the order names first appear" "$want"
    expect_warning "prints nothing on stderr for listed settings, also for values that end in blanks" ""
    if [[ " $out " != *" UNSET="* ]] && [ "$(grep -o ' DUP=[^ ]*' <<<"$out")" = " DUP=second" ]; then ok "a listed name .env.local does not set prints no word; a name set twice prints one word, the last value"
    else fail "a listed name .env.local does not set prints no word; a name set twice prints one word, the last value"; echo "        got: $out"; fi

    printf 'PLAIN=a\nNEW_ROOT=/SECRET/My Box (1) `x`; & y\n# c\nNEW_FLAG = SECRET\nROOT=/b\n' > "$lt/env"
    lrun "$lt/env" "$tmp/example"
    expect "unlisted names are left out of stdout" "OK PLAIN=a ROOT=/b"
    ul="$(unlisted_warning "line 2 (NEW_ROOT); line 4 (NEW_FLAG)")"
    if [[ $ul != *".env.local.example does not list"*": line 2 (NEW_ROOT); line 4 (NEW_FLAG). "* ]]; then ul="unlisted_warning does not name the lines: $ul"; fi
    expect_warning "unlisted names are named on stderr with their lines" "$ul"
    no_secret "unlisted names in loader mode"
    out="$(ENV_LOCAL_QUIET=1 bash "$script" --make "$lt/env" "$tmp/example" 2>"$lt/err")"; rc=$?; warn="$(cat "$lt/err")"
    if [ "$out" = "OK PLAIN=a ROOT=/b" ] && [ "$rc" = 0 ] && [ -z "$warn" ]; then ok "ENV_LOCAL_QUIET=1 skips the unlisted-name warning in loader mode"
    else fail "ENV_LOCAL_QUIET=1 skips the unlisted-name warning in loader mode"; echo "        got (exit $rc): $out / $warn"; fi
    printf 'ROOT=/a/b    # c\nROOT2=x\n' > "$lt/env"
    printf '# ROOT=  # path\n' > "$lt/example-root"
    run "$lt/env" "$lt/example-root"
    expect "the check accepts a path value with blanks before a comment, as loader mode does" "UNLISTED line 2 (ROOT2)"
    lrun "$lt/env" "$lt/example-root"
    if [ "$out" = "OK ROOT=/a/b" ] && [ "$rc" = 0 ] && [[ $warn == *"line 2 (ROOT2)"* ]]; then ok "a path value with blanks before a comment loads with the blanks removed"
    else fail "a path value with blanks before a comment loads with the blanks removed"; echo "        got (exit $rc): $out / $warn"; fi

    printf 'PLAIN=ruff   # skip ruff (slow)\nROOT=/a/b  # costs $5 $(shell touch marker) `x`\n' > "$lt/env"
    lrun "$lt/env" "$tmp/example"
    expect "loader mode drops a comment after a value, whatever it holds, and keeps the value" "OK PLAIN=ruff ROOT=/a/b"

    # The output is printed with printf: an echo in POSIX mode would read
    # \\ and \c in a value as escapes.
    printf '# R=  # path\n' > "$lt/example-r"
    printf 'R=/a\\\\b\\cd/e\n' > "$lt/env"
    out="$(env -u ENV_LOCAL_QUIET POSIXLY_CORRECT=1 bash "$script" --make "$lt/env" "$lt/example-r" 2>&1)"; rc=$?
    want='OK R=/a\\b\cd/e'
    if [ "$out" = "$want" ] && [ "$rc" = 0 ]; then ok "with POSIXLY_CORRECT=1, a value holding \\\\ and \\c is printed as it is"
    else fail "with POSIXLY_CORRECT=1, a value holding \\\\ and \\c is printed as it is"; echo "        got (exit $rc): $out"; echo "        want: $want"; fi

    echo "loader mode, refusals:"
    lrun "$lt/settings-bs"
    expect "a value that ends in a backslash by make's rule is refused" "line 1 (path value ends in a backslash); line 2 (path value ends in a backslash); line 3 (path value ends in a backslash)"
    run "$lt/settings-bs" "$lt/example"
    expect "the check refuses them too, so it reports what loader mode refuses" "line 1 (path value ends in a backslash); line 2 (path value ends in a backslash); line 3 (path value ends in a backslash)"
    printf '# GPATH=   # path\n# PLAIN=\n' > "$lt/example-gpath"
    printf 'PLAIN=a\nGPATH=/SECRET\n' > "$lt/env"
    lrun "$lt/env" "$lt/example-gpath"
    expect "GPATH is refused even when listed" "line 2 (name reserved by make)"
    no_secret "GPATH"
    run "$lt/env" "$lt/example-gpath"
    expect "the check refuses GPATH too" "line 2 (name reserved by make)"
    # Every form the check refuses gives the same line, exit 1 and no value.
    printf '%s\n' \
        'PLAIN:=SECRET' 'PLAIN::=SECRET' 'PLAIN+=SECRET' 'PLAIN ?= SECRET' 'PLAIN!=SECRET' \
        '' 'include SECRET' '-include SECRET' 'override PLAIN=SECRET' 'export PLAIN=SECRET' \
        'define PLAIN' 'endef' '$(eval PLAIN=SECRET)' 't: PLAIN=SECRET' 't: SECRET' \
        $'\techo SECRET' ' PLAIN=SECRET' '# comment SECRET\' 'PLAIN' 'PLAIN=ok' > "$lt/r1"
    printf 'PLAIN=a\nPLAIN=b\000SECRET\n\nPLAIN=d\000\000\n' > "$lt/r2"
    printf 'PLAIN=SECRET\r\n# comment\r\n' > "$lt/r3"
    printf 'MAKEFLAGS=SECRET\nSHELL=/bin/sh\nMAKEFILES=x\nVPATH=x\noverride=x\nNOT_LISTED=SECRET\n' > "$lt/r4"
    printf '%s\n' 'NEW=/a/$(SECRET)' $'NEW=/a/\tSECRET' 'NEW=/a/SECRET\' "NEW=/a/$(printf '\001')SECRET" 'NEW:=SECRET' 'NEW' > "$lt/r5"
    printf 'NEW=/a\nPLAIN=`SECRET`\n' > "$lt/r6"
    printf '%s\n' 'PLAIN=a`SECRET`' 'PLAIN=a;SECRET' 'PLAIN=a(SECRET)' "PLAIN=a'SECRET" 'PLAIN=a"SECRET' \
        'PLAIN=a$SECRET' 'PLAIN=a*' 'PLAIN=a\b' 'PLAIN=a|b' 'PLAIN=a&b' $'PLAIN=a\tb' 'PLAIN=日本' 'PLAIN=a   # c' > "$lt/r7"
    printf '%s\n' 'ROOT=/a/$(SECRET)' 'ROOT=/a/${SECRET}' $'ROOT=/a/\tSECRET' 'ROOT=/a/SECRET\' "ROOT=/a/$(printf '\001')x" \
        "ROOT=/a/$(printf '\177')x" $'ROOT=/a/SECRET\t' $'ROOT=/a/SECRET\t# c' > "$lt/r8"
    printf 'PLAIN=a\nPLAIN=`SECRET`' > "$lt/r9"
    bad=""
    for i in r1 r2 r3 r4 r5 r6 r7 r8 r9 no-such-file; do
        run "$lt/$i"; want="$out"
        if [ "$rc" != 1 ] || [[ $want != "line "* && $want != "cannot read "* ]]; then bad="$bad $i(the check gave exit $rc: $want)"; continue; fi
        lrun "$lt/$i" "$tmp/example"
        if [ "$out" != "$want" ] || [ "$rc" != 1 ] || grep -q SECRET <<<"$out$newline$warn"; then bad="$bad $i(exit $rc: $out / $warn; want: $want)"; fi
    done
    : > "$lt/env"; run "$lt/env" "$lt/no-such-example"; want="$out"
    lrun "$lt/env" "$lt/no-such-example"
    if [ "$out" != "$want" ] || [ "$rc" != 1 ]; then bad="$bad no-such-example(exit $rc: $out)"; fi
    if [ -z "$bad" ]; then ok "every form the check refuses gives the check's line, no OK, no value and exit 1"
    else fail "every form the check refuses gives the check's line, no OK, no value and exit 1"; echo "        got:$bad"; fi
    out="$(env -u ENV_LOCAL_QUIET bash "$script" --make "$lt/env" 2>&1)"; rc=$?
    if [ "$rc" = 2 ]; then ok "--make with one file is a usage error"; else fail "--make with one file is a usage error"; echo "        got (exit $rc): $out"; fi
    out="$(env -u ENV_LOCAL_QUIET bash "$script" --make "$lt/env" "$lt/example" x 2>&1)"; rc=$?
    if [ "$rc" = 2 ]; then ok "--make with three files is a usage error"; else fail "--make with three files is a usage error"; echo "        got (exit $rc): $out"; fi

    if [ -z "$mkcmd" ]; then
        echo "  SKIP  loader mode round trip through make: $mkname is not on PATH"
        return 0
    fi
    echo "loader mode, round trip through make $("$mkcmd" --version | sed -n '1s/^GNU Make //p'):"
    cp "$script" "$lt/env_local.sh"
    # q quotes a value for the recipe's shell, as shq in Makefile does.
    local quote_fn="q = '\$(subst ','\\'',\$1)'"
    # The decoding lines of the design in docs/env-local-loader.md, then a
    # recipe that prints $(NAME) and $$NAME for each name.
    {
        printf '%s\n' \
            'env_local.out := $(shell bash env_local.sh --make settings example)' \
            'env_local.pairs := $(wordlist 2,$(words $(env_local.out)),$(env_local.out))' \
            'env_local.names := $(foreach env_local.p,$(env_local.pairs),$(firstword $(subst =, ,$(env_local.p))))' \
            'env_local.value = $(subst %25,%,$(subst %20, ,$(patsubst $1=%,%,$(filter $1=%,$(env_local.pairs)))))' \
            '$(foreach env_local.n,$(env_local.names),$(eval env_local.v.$(env_local.n) := $$(call env_local.value,$(env_local.n))))' \
            '$(foreach env_local.n,$(env_local.names),$(eval $(env_local.n) := $$(env_local.v.$(env_local.n))))' \
            'export $(env_local.names)'
        echo "$quote_fn"
        echo 'show:'
        for i in "${!cn[@]}"; do
            printf '\t@printf %s%%s=[%%s][%%s]\\n%s %s $(call q,$(%s)) "$$%s"\n' "'" "'" "${cn[$i]}" "${cn[$i]}" "${cn[$i]}"
        done
        printf '\t@printf %sUNSET=[%%s][%%s]\\n%s $(origin UNSET) "$${UNSET-unset}"\n' "'" "'"
    } > "$lt/rt.mk"
    want=""
    for i in "${!cn[@]}"; do want="$want${cn[$i]}=[${cw[$i]}][${cw[$i]}]$newline"; done
    want="${want}UNSET=[undefined][unset]"
    got="$(cd "$lt" && env -i PATH="$PATH" HOME="$tmp" "$mkcmd" -s -f rt.mk 2>"$lt/make-err")"; rc=$?
    if [ "$rc" = 0 ] && [ "$got" = "$want" ]; then ok "for each case, \$(NAME) and \$\$NAME after decoding are the expected bytes; an unset name stays undefined"
    else fail "for each case, \$(NAME) and \$\$NAME after decoding are the expected bytes; an unset name stays undefined"; echo "        got (exit $rc): $got"; echo "        want: $want"; cat "$lt/make-err"; fi

    # What make's include gives on the same lines, with the blanks at the end
    # removed, as the loader removes them.
    {
        printf 'include settings settings-bs\n%s\nshow:\n' "$quote_fn"
        for i in "${cn[@]}" "${bn[@]}"; do
            printf '\t@printf %s[%%s]\\n%s $(call q,$(%s))\n' "'" "'" "$i"
        done
    } > "$lt/inc.mk"
    got="$(cd "$lt" && env -i PATH="$PATH" HOME="$tmp" "$mkcmd" -s -f inc.mk 2>&1)"; rc=$?
    local -a names=("${cn[@]}" "${bn[@]}") values=("${cw[@]}" "${bw[@]}")
    bad="" i=0
    while IFS= read -r h; do
        h="${h#\[}"; h="${h%\]}"; h="${h%"${h##*[! ]}"}"
        if [ "$h" != "${values[$i]}" ]; then bad="$bad ${names[$i]}(include: [$h], expected: [${values[$i]}])"; fi
        i=$((i + 1))
    done <<<"$got"
    if [ "$rc" = 0 ] && [ "$i" = "${#names[@]}" ] && [ -z "$bad" ]; then ok "each value, the backslash runs included, is what make's include gives on the same line, less the blanks at the end"
    else fail "each value, the backslash runs included, is what make's include gives on the same line, less the blanks at the end"; echo "        got (exit $rc, $i lines):$bad"; echo "$got"; fi
}

# rename_word <file> <old> <new>: replace <old> where it is a whole word.
rename_word() {
    local file="$1" old="$2" new="$3" line out
    # Optional groups, not an empty alternative, which bash 3.2 on macOS
    # cannot compile.
    local re="^(.*[^A-Za-z0-9_])?$old([^A-Za-z0-9_].*)?\$"
    if [ -z "$old" ] || [ "$old" = "$new" ]; then return 0; fi
    while IFS= read -r line || [ -n "$line" ]; do
        out=""
        while [[ $line =~ $re ]]; do
            out="$new${BASH_REMATCH[2]}$out"
            line="${BASH_REMATCH[1]}"
        done
        printf '%s\n' "$line$out"
    done < "$file" > "$file.new" && mv "$file.new" "$file"
}

# renamed_copy <dir> <declare: yes|no> <data root> <repos list> <repo path>:
# a copy of the project's Makefile, the makefiles it includes (incs),
# .env.local.example and scripts in <dir>, with the three role variables
# renamed and every selftest= marker removed. With yes, the renamed lines get
# markers again.
renamed_copy() {
    local dir="$1" declare="$2" i line f
    local -a roles=(external-data-root related-repos example-repo) news=("$3" "$4" "$5") olds=()
    for i in 0 1 2; do olds+=("$(selftest_name "$root/.env.local.example" "${roles[$i]}")"); done
    project_copy "$root" "$dir"
    cp "$root/Makefile" "$dir/"
    sed -e 's/;[[:blank:]]*selftest=[A-Za-z-]*//' -e 's/[[:blank:]]*#[[:blank:]]*selftest=[A-Za-z-]*//' \
        "$root/.env.local.example" > "$dir/.env.local.example"
    for i in 0 1 2; do
        for f in Makefile ${incs[@]+"${incs[@]}"}; do
            rename_word "$dir/$f" "${olds[$i]}" "${news[$i]}"
        done
        rename_word "$dir/.env.local.example" "${olds[$i]}" "${news[$i]}"
    done
    [ "$declare" = yes ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        for i in 0 1 2; do
            if [[ $line =~ ^#?[[:blank:]]*${news[$i]}=(.*)$ ]]; then
                if [[ ${BASH_REMATCH[1]} == *'#'* ]]; then line="$line; selftest=${roles[$i]}"
                else line="$line  # selftest=${roles[$i]}"; fi
            fi
        done
        printf '%s\n' "$line"
    done < "$dir/.env.local.example" > "$dir/example.new" && mv "$dir/example.new" "$dir/.env.local.example"
}

# Variables renamed as an adopting project might: the make checks take each
# role's name from its selftest= marker in .env.local.example. Only the checks
# that use the role variables run on the renamed copies. They use the
# project's included makefiles, incs, which self_test lists.
renamed_tests() {
    local root="$1" tmp="$2" n log want
    if [ -z "$mkcmd" ]; then return 0; fi
    echo "make, variables renamed in a copy of Makefile and .env.local.example:"
    # renamed_fails <case> <declare> <names...>: run the role checks on a
    # renamed copy in a subshell, and print how many failed.
    renamed_fails() {
        local case="$tmp/renamed-$1"; shift
        renamed_copy "$case" "$@"
        mkdir -p "$case.t"
        (fails=0; make_tests "$case" "$case.t" roles > "$case.log" 2>&1; echo "$fails")
    }
    n="$(renamed_fails declared yes MYPROJ_DATA_ROOT MYPROJ_RELATED_REPOS MYPROJ_EXAMPLE_REPO)"
    if [ "$n" = 0 ] && grep -q 'ok    make setup-data links _data' "$tmp/renamed-declared.log"; then ok "MYPROJ_ names with selftest= markers pass the role checks"
    else fail "MYPROJ_ names with selftest= markers pass the role checks"; cat "$tmp/renamed-declared.log"; fi
    # Without markers the checks set the PROJECT_ names, which the renamed
    # example does not list: make leaves them out, so nothing is linked.
    n="$(renamed_fails undeclared no MYPROJ_DATA_ROOT MYPROJ_RELATED_REPOS MYPROJ_EXAMPLE_REPO)"
    log="$tmp/renamed-undeclared.log"
    want="FAIL  make setup-data links _data to a hostile path${newline}FAIL  make setup-related-repos links _repos/ex to a hostile path"
    if project_has_target "$root" post-image-assets; then
        want="$want${newline}FAIL  make post-image-assets passes each IMAGES file as one quoted word"
    fi
    if [ "$(grep -o 'FAIL  .*' "$log")" = "$want" ] && grep -q 'warning: .*line 1 (PROJECT_EXTERNAL_DATA_ROOT); line 2 (PROJECT_EXAMPLE_REPO); line 3 (PROJECT_RELATED_REPOS)' "$log"; then
        ok "MYPROJ_ names without markers: exactly the setup-data, setup-related-repos and post-image-assets checks fail, as the PROJECT_ names are left out"
    else fail "MYPROJ_ names without markers: exactly the setup-data, setup-related-repos and post-image-assets checks fail, as the PROJECT_ names are left out"; cat "$log"; fi
    n="$(renamed_fails default no PROJECT_EXTERNAL_DATA_ROOT PROJECT_RELATED_REPOS PROJECT_EXAMPLE_REPO)"
    if [ "$n" = 0 ] && grep -q 'ok    make setup-data links _data' "$tmp/renamed-default.log"; then ok "PROJECT_ names without markers pass the role checks"
    else fail "PROJECT_ names without markers pass the role checks"; cat "$tmp/renamed-default.log"; fi
}

# loader_block_end <makefile>: the number of the line that ends the loader
# block (the endif after export ENV_LOCAL_LOADED), or nothing.
loader_block_end() {
    awk '/^export ENV_LOCAL_LOADED$/ { seen = 1; next } seen && /^endif/ { print NR; exit }' "$1"
}

# discovery_tests: included_makefiles on fixtures. Each fixture has the
# project's Makefile up to the end of the loader block, so that a setting in
# a test .env.local can turn an include on.
discovery_tests() {
    local fx="$tmp/incs/p" fx2="$tmp/incs/q" fx3="$tmp/incs/r" fx4="$tmp/incs/s" fx5="$tmp/incs/t" n desc
    local -a incs=()
    local incs_mkdir="" incs_err=""
    echo "make, the makefiles that Makefile includes:"
    n="$(loader_block_end "$root/Makefile")"
    if [ -z "$n" ]; then
        fail "the lookup of included makefiles is tested: Makefile has no end of the loader block (export ENV_LOCAL_LOADED, then endif)"
        return 0
    fi
    # A glob, a nested include, an absolute path inside the directory from
    # $(CURDIR), a ./ path and a .. path to a file already read, a missing
    # -include, an absolute path outside the directory, a path with a blank,
    # and an include that only a setting turns on. The fixture's own
    # .env.local would stop make, so it must not be read.
    mkdir -p "$fx/mk/sub" "$fx/abs" "$fx/opt" "$fx/sp" "$fx/scripts"
    cp "$script" "$fx/scripts/$self"
    printf '# SELFTEST_FX_ROOT=   # path; selftest=external-data-root\n' > "$fx/.env.local.example"
    {
        head -n "$n" "$root/Makefile"
        printf '%s\n' 'include mk/*.mk' 'include $(CURDIR)/abs/x.mk ./mk/b.mk mk/sub/../b.mk' '-include missing.mk' \
            "include $tmp/incs/outside.mk" 'include sp/d\ e.mk' 'ifdef SELFTEST_FX_ROOT' 'include opt/cond.mk' 'endif'
    } > "$fx/Makefile"
    printf 'include ./mk/sub/c.mk\n' > "$fx/mk/a.mk"
    : > "$fx/mk/b.mk"; : > "$fx/mk/sub/c.mk"; : > "$fx/abs/x.mk"; : > "$fx/opt/cond.mk"; : > "$fx/sp/d e.mk"
    : > "$tmp/incs/outside.mk"
    printf 'X := $(shell touch marker)\n' > "$fx/.env.local"
    desc="the included makefiles are found through a glob, a nested include, \$(CURDIR) and a setting, once each, not outside the directory, and not from the project's .env.local"
    if included_makefiles "$fx" > "$tmp/incs/p.out" && [ "${incs[*]-}" = "mk/a.mk mk/sub/c.mk mk/b.mk abs/x.mk opt/cond.mk" ] && [ -z "$incs_mkdir" ] && [ ! -e "$fx/marker" ]; then ok "$desc"
    else fail "$desc"; echo "        got: ${incs[*]-} (paths from the directory of Makefile: ${incs_mkdir:-no}) $incs_err"; fi
    if [ "$(grep -c 'NOTE  an included makefile.s path holds a blank, so the copies leave it out: sp/d e.mk$' "$tmp/incs/p.out")" = 1 ]; then ok "an included makefile whose path holds a blank is named once in a NOTE line and left out"
    else fail "an included makefile whose path holds a blank is named once in a NOTE line and left out"; echo "        got: $(cat "$tmp/incs/p.out")"; fi
    # Include paths built from the directory of Makefile.
    mkdir -p "$fx2/mk"
    : > "$fx2/.env.local.example"
    printf 'include $(dir $(lastword $(MAKEFILE_LIST)))mk/*.mk\n' > "$fx2/Makefile"
    : > "$fx2/mk/a.mk"
    desc="include paths built from the directory of Makefile are found and recognized as such"
    if included_makefiles "$fx2" >/dev/null && [ "${incs[*]-}" = mk/a.mk ] && [ "$incs_mkdir" = 1 ]; then ok "$desc"
    else fail "$desc"; echo "        got: ${incs[*]-} (paths from the directory of Makefile: ${incs_mkdir:-no}) $incs_err"; fi
    # A Makefile that make cannot read: false, with make's error.
    mkdir -p "$fx3"
    : > "$fx3/.env.local.example"
    printf '$(error the fixture is broken)\n' > "$fx3/Makefile"
    desc="a Makefile that make cannot read gives make's error"
    if ! included_makefiles "$fx3" >/dev/null && grep -q 'the fixture is broken' <<<"$incs_err"; then ok "$desc"
    else fail "$desc"; echo "        got: $incs_err"; fi
    # Makefile.* and *.mak are copied too.
    mkdir -p "$fx4/mk"
    : > "$fx4/.env.local.example"
    printf 'include Makefile.common mk/x.mak
' > "$fx4/Makefile"
    : > "$fx4/Makefile.common"; : > "$fx4/mk/x.mak"
    desc="included makefiles named Makefile.* or ending in .mak are found"
    if included_makefiles "$fx4" >/dev/null && [ "${incs[*]-}" = "Makefile.common mk/x.mak" ]; then ok "$desc"
    else fail "$desc"; echo "        got: ${incs[*]-} $incs_err"; fi
    # An included file with another name is not in the throwaway copy, so
    # make cannot find it: false, naming the file.
    mkdir -p "$fx5/cfg"
    : > "$fx5/.env.local.example"
    printf 'include cfg/settings.inc
' > "$fx5/Makefile"
    : > "$fx5/cfg/settings.inc"
    desc="an included file that the copy does not hold gives an error naming it"
    if ! included_makefiles "$fx5" >/dev/null && grep -q 'missing from the throwaway copy: cfg/settings.inc' <<<"$incs_err"; then ok "$desc"
    else fail "$desc"; echo "        got: ${incs[*]-} $incs_err"; fi
}

# split_copy <dir> <include line>: a copy of the project's Makefile split as
# a project might split it: Makefile keeps everything through the end of the
# loader block and then the include line, which reads selftest-split/*.mk,
# and selftest-split/rest.mk holds the rest, such as the setup-data target
# and the derived name it uses. The makefiles that the project's Makefile
# includes (incs), .env.local.example and the scripts are copied too. False
# when Makefile has no end of the loader block to split after.
split_copy() {
    local dir="$1" n
    n="$(loader_block_end "$root/Makefile")"
    [ -n "$n" ] || return 1
    project_copy "$root" "$dir"
    mkdir -p "$dir/selftest-split"
    { head -n "$n" "$root/Makefile"; printf '%s\n' "$2"; } > "$dir/Makefile"
    tail -n "+$((n + 1))" "$root/Makefile" > "$dir/selftest-split/rest.mk"
}

# A project whose Makefile is split into included makefiles: every make check
# runs on split copies, one whose include line is relative to the current
# directory and one whose path is built from the directory of Makefile. The
# lookup must find selftest-split/rest.mk there, each copy the checks make
# must bring it along, and make must find it from every directory it runs in.
# In the second copy, the checks that run make -f on a copy in a directory
# whose name holds a blank are skipped.
split_tests() {
    local root="$1" tmp="$2" case n v line want t skipped desc f
    local -a root_incs=(${incs[@]+"${incs[@]}"})
    local root_mkdir="$incs_mkdir"
    local -a incs=()
    local incs_mkdir="" incs_err=""
    if [ -z "$mkcmd" ]; then return 0; fi
    echo "make, Makefile split after the loader block into an included makefile:"
    for v in cwd mkdir; do
        case "$v" in
            cwd) line='include selftest-split/*.mk' desc="the include line relative to the current directory" want="$root_mkdir" ;;
            mkdir) line='include $(dir $(lastword $(MAKEFILE_LIST)))selftest-split/*.mk' desc="the include path built from the directory of Makefile" want=1 ;;
        esac
        case="$tmp/split-$v"
        incs=(${root_incs[@]+"${root_incs[@]}"})
        if ! split_copy "$case" "$line"; then
            fail "a split Makefile passes the make checks: Makefile has no end of the loader block (export ENV_LOCAL_LOADED, then endif) to split after"
            return 0
        fi
        if included_makefiles "$case" > "$case.discover" && [ "${incs[0]-}" = selftest-split/rest.mk ] \
            && [ "${#incs[@]}" = $((${#root_incs[@]} + 1)) ] && [ "$incs_mkdir" = "$want" ]; then
            ok "the lookup finds selftest-split/rest.mk and the project's included makefiles in the split copy, $desc"
        else
            fail "the lookup finds selftest-split/rest.mk and the project's included makefiles in the split copy, $desc"
            echo "        got: ${incs[*]-} (paths from the directory of Makefile: ${incs_mkdir:-no}) $incs_err"
            continue
        fi
        mkdir -p "$case.t"
        n="$(fails=0; make_tests "$case" "$case.t" > "$case.log" 2>&1; echo "$fails")"
        if [ "$n" = 0 ] && grep -q 'ok    make setup-data links _data' "$case.log"; then
            ok "Makefile split after the loader block, $desc, with the rest, setup-data included, in selftest-split/rest.mk, passes the make checks ($(grep -c '^  ok' "$case.log") of them)"
        else
            fail "Makefile split after the loader block, $desc, with the rest, setup-data included, in selftest-split/rest.mk, passes the make checks ($n failed)"
            grep -v '^  ok' "$case.log"
        fi
        # A check is skipped only for a target that the project's makefiles
        # lack, not for one that moved into the included makefile. This reads
        # the files with has_target, not with project_has_target, which the
        # make checks use to decide.
        skipped=""
        for t in $(sed -n 's/.*: neither Makefile nor a makefile it includes has a \([A-Za-z0-9_-]*\) target$/\1/p' "$case.log" | sort -u); do
            for f in Makefile selftest-split/rest.mk ${root_incs[@]+"${root_incs[@]}"}; do
                if has_target "$case/$f" "$t"; then skipped="$skipped $t"; break; fi
            done
        done
        if [ -z "$skipped" ]; then ok "the split copy, $desc, skips no check for a target in the included makefile"
        else fail "the split copy, $desc, skips no check for a target in the included makefile: skipped for$skipped"; fi
        if [ "$v" = mkdir ]; then
            n="$(grep -c 'SKIP  .*: the include lines build their paths from the directory of Makefile' "$case.log")"
            if [ "$n" -gt 0 ]; then ok "the split copy, $desc, skips the $n checks that run make -f in a directory whose name holds a blank"
            else fail "the split copy, $desc, skips the checks that run make -f in a directory whose name holds a blank"; fi
        fi
    done
}

# Run the real Makefile, in a throwaway copy, against hostile .env.local files.
# loader_make_tests: the make checks of the loader block itself, which do not
# use the role variables. make_tests calls it, with its helpers and variables.
loader_make_tests() {
    local nl base got args desc
    out="$(mk help)"; rc=$?
    if [ "$rc" = 0 ]; then ok "make help without .env.local"; else fail "make help without .env.local"; echo "$out"; fi
    printf '# a comment\n\t# $(shell touch marker)\nLINT_SKIP=ruff\n' > "$mk/.env.local"
    out="$(mk help)"; rc=$?
    if [ "$rc" = 0 ]; then ok "make help with plain settings"; else fail "make help with plain settings"; echo "$out"; fi
    no_marker "a tab-indented comment with \$(shell)"

    printf 'X := $(shell touch marker)\n' > "$mk/.env.local"
    stops "X := \$(shell ...) stops make help" help
    stops "X := \$(shell ...) stops make -n help" -n help
    if [ -n "$lint" ]; then
        printf 'LINT_SKIP=`touch marker`\n' > "$mk/.env.local"
        stops "a backtick in LINT_SKIP stops make help" help
        stops "a backtick in LINT_SKIP stops make -n lint" -n lint
    fi
    printf 'SELFTEST_UNLISTED_ROOT=$(shell touch marker)\n' > "$mk/.env.local"
    stops "\$(shell ...) in an unlisted name's value stops make help" help
    printf '%s=/SECRET/x\n%s=/a/$(shell touch marker)\n' "$data" "$data" > "$mk/.env.local"
    out="$(mk help)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'line 2 (path value contains a dollar sign)' <<<"$out" && ! grep -q SECRET <<<"$out"; then
        ok "a refused line after an accepted one stops make help, naming the reason and no value"
    else fail "a refused line after an accepted one stops make help, naming the reason and no value"; echo "        got (exit $rc): $out"; fi
    no_marker "a refused line after an accepted one"

    echo "make, values:"
    printf '%s=/p/My Box    # a comment\n' "$data" > "$mk/.env.local"
    out="$(mk loader-probe)"; rc=$?
    probe "a path value with blanks before a comment loads without them, in make and in the recipe environment" "data=[/p/My Box] data-env=[/p/My Box]"
    printf '%s=/p/x  # costs $5 $(shell touch marker) `touch marker`\n' "$data" > "$mk/.env.local"
    out="$(mk loader-probe)"; rc=$?
    probe "a comment after a path value that holds \$ and \$(shell ...) is dropped, and the value loads" "data=[/p/x] data-env=[/p/x]"
    no_marker "a comment that holds \$(shell ...)"
    if [ -n "$lint" ]; then
        printf 'LINT_SKIP=ruff   # skip ruff (slow)\n' > "$mk/.env.local"
        out="$(mk env-probe)"; rc=$?
        if [ "$rc" = 0 ] && grep -q ' lint=ruff$' <<<"$out"; then ok "LINT_SKIP=ruff followed by a comment with parentheses loads as ruff"
        else fail "LINT_SKIP=ruff followed by a comment with parentheses loads as ruff"; echo "        got (exit $rc): $out"; fi
    fi
    if ! needs pytest "PYTEST_WORKERS=4 followed by blanks and a comment reaches scripts/run_pytest.sh as 4"; then
        :
    elif ! example_lists "$mk/.env.local.example" PYTEST_WORKERS; then
        echo "  SKIP  PYTEST_WORKERS=4 followed by blanks and a comment reaches scripts/run_pytest.sh as 4: .env.local.example does not list PYTEST_WORKERS"
    else
        printf 'PYTEST_WORKERS=4   # c\n' > "$mk/.env.local"
        out="$(mk pytest RUN_PYTEST=scripts/show_workers.sh)"; rc=$?
        if [ "$rc" = 0 ] && [ "$out" = "workers=[4]" ]; then ok "PYTEST_WORKERS=4 followed by blanks and a comment reaches scripts/run_pytest.sh as 4"
        else fail "PYTEST_WORKERS=4 followed by blanks and a comment reaches scripts/run_pytest.sh as 4"; echo "        got (exit $rc): $out"; fi
    fi

    echo "make, unlisted names:"
    printf 'LINT_SKIP=ruff\nSELFTEST_UNLISTED_ROOT=/SECRET/My Box (1) `touch marker`; & x\n' > "$mk/.env.local"
    out="$(mk env-probe)"; rc=$?
    unlisted "make warns with the line and name, keeps listed settings, and leaves the unlisted one out" "$out" "$rc"
    no_marker "an unlisted name"
    out="$(mk -n env-probe)"; rc=$?
    if [ "$rc" = 0 ] && grep -q 'warning: .*line 2 (SELFTEST_UNLISTED_ROOT)' <<<"$out" && ! grep -q SECRET <<<"$out" \
        && grep -Eq "origin=undefined .* lint=$lint\"?\$" <<<"$out"; then ok "make -n warns too and leaves the name out"
    else fail "make -n warns too and leaves the name out"; echo "        got (exit $rc): $out"; fi
    # No temporary file: a stand-in mktemp first on PATH records a call, and
    # make's TMPDIR stays empty.
    mkdir -p "$tmp/spy"
    cat > "$tmp/spy/mktemp" <<EOF
#!/bin/sh
: > '$tmp/spy/called'
exec '$(command -v mktemp)' "\$@"
EOF
    chmod +x "$tmp/spy/mktemp"
    rm -rf "$tmp/mktmp" && mkdir -p "$tmp/mktmp"
    out="$(mk_at "$mk" PATH="$tmp/spy:$PATH" -- env-probe)"; rc=$?
    if [ "$rc" = 0 ] && [ ! -e "$tmp/spy/called" ] && [ -z "$(find "$tmp/mktmp" -mindepth 1)" ]; then
        ok "no temporary file is written: mktemp does not run and make's TMPDIR stays empty"
    else fail "no temporary file is written: mktemp does not run and make's TMPDIR stays empty"; echo "        got (exit $rc): $out"; fi
    printf 'rec:\n\t@$(MAKE) --no-print-directory -f Makefile help >/dev/null\n' > "$mk/rec.mk"
    out="$(mk -f Makefile -f rec.mk rec)"; rc=$?
    n="$(grep -c 'does not list the names' <<<"$out")"
    if [ "$rc" = 0 ] && [ "$n" = 1 ]; then ok "make warns about an unlisted name once, also when a recipe runs a recursive make"
    else fail "make warns about an unlisted name once, also when a recipe runs a recursive make"; echo "        got (exit $rc, $n warnings): $out"; fi
    # A parent make without .env.local whose recipe creates it and runs a
    # recursive make, as make worktree-setup does: the child warns.
    cp "$mk/.env.local" "$mk/env.next" && rm -f "$mk/.env.local"
    printf 'rec2:\n\t@cp env.next .env.local\n\t@$(MAKE) --no-print-directory -f Makefile help >/dev/null\n' > "$mk/rec2.mk"
    out="$(mk -f Makefile -f rec2.mk rec2)"; rc=$?
    n="$(grep -c 'does not list the names' <<<"$out")"
    if [ "$rc" = 0 ] && [ "$n" = 1 ]; then ok "a recursive make warns when its parent had no .env.local, as in make worktree-setup"
    else fail "a recursive make warns when its parent had no .env.local, as in make worktree-setup"; echo "        got (exit $rc, $n warnings): $out"; fi
    out="$(mkv ENV_LOCAL_LOADED=1 -- env-probe)"; rc=$?
    n="$(grep -c 'does not list the names' <<<"$out")"
    if [ "$rc" = 0 ] && [ "$n" = 1 ]; then ok "ENV_LOCAL_LOADED in the caller's environment does not quiet the top-level make"
    else fail "ENV_LOCAL_LOADED in the caller's environment does not quiet the top-level make"; echo "        got (exit $rc, $n warnings): $out"; fi
    if needs git-cleanup "GIT_CLEANUP_ARGS in .env.local is left out of make -n git-cleanup"; then
        printf 'GIT_CLEANUP_ARGS=--execute\n' > "$mk/.env.local"
        out="$(mk -n git-cleanup)"; rc=$?
        if [ "$rc" = 0 ] && grep -q 'warning: .*line 1 (GIT_CLEANUP_ARGS)' <<<"$out" && ! grep -q 'git_cleanup.sh.*--execute' <<<"$out"; then
            ok "GIT_CLEANUP_ARGS in .env.local is left out of make -n git-cleanup"
        else fail "GIT_CLEANUP_ARGS in .env.local is left out of make -n git-cleanup"; echo "        got (exit $rc): $out"; fi
    fi

    # make -f from another directory: the Makefile's directory has a space,
    # and the .env.local read is the current directory's. The checks with a
    # blank in the directory name are skipped when the include lines build
    # their paths from the directory of Makefile (plain_includes).
    mkdir -p "$tmp/elsewhere"
    mk_copy "$tmp/m k"
    mk_copy "$tmp/nospace"
    printf 'LINT_SKIP=ruff\nSELFTEST_UNLISTED_ROOT=/SECRET\n' > "$tmp/elsewhere/.env.local"
    out="$(mk_at "$tmp/elsewhere" -- -f "$tmp/nospace/Makefile" env-probe)"; rc=$?
    unlisted "make -f from another directory reads the current directory's .env.local" "$out" "$rc"
    desc="make -f with a space in the Makefile's directory reads the current directory's .env.local"
    if plain_includes "$desc"; then
        out="$(mk_at "$tmp/elsewhere" -- -f "$tmp/m k/Makefile" env-probe)"; rc=$?
        unlisted "$desc" "$out" "$rc"
    fi
    # Two spaces in a row, a makefile read first from MAKEFILES, and a wrapper
    # makefile that includes this one.
    mk_copy "$tmp/s  p"
    desc="make -f with two spaces in a row in the Makefile's directory"
    if plain_includes "$desc"; then
        out="$(mk_at "$tmp/elsewhere" -- -f "$tmp/s  p/Makefile" env-probe)"; rc=$?
        unlisted "$desc" "$out" "$rc"
    fi
    : > "$tmp/elsewhere/first.mk"
    desc="make -f with a space in the Makefile's directory and a makefile in MAKEFILES"
    if plain_includes "$desc"; then
        out="$(mk_at "$tmp/elsewhere" MAKEFILES=first.mk -- -f "$tmp/m k/Makefile" env-probe)"; rc=$?
        unlisted "$desc" "$out" "$rc"
    fi
    printf 'include %s/m\\ k/Makefile\n' "$tmp" > "$tmp/elsewhere/wrap.mk"
    desc="a wrapper makefile that includes a Makefile whose directory has a space"
    if plain_includes "$desc"; then
        out="$(mk_at "$tmp/elsewhere" -- -f wrap.mk env-probe)"; rc=$?
        unlisted "$desc" "$out" "$rc"
    fi
    printf 'X := $(shell touch marker)\n' > "$tmp/elsewhere/.env.local"
    out="$(mk_at "$tmp/elsewhere" -- -f "$tmp/m k/Makefile" help)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'line 1 (' <<<"$out" && [ ! -e "$tmp/elsewhere/marker" ]; then ok "make -f with a space in the Makefile's directory stops on a refused line"
    else fail "make -f with a space in the Makefile's directory stops on a refused line"; echo "        got (exit $rc): $out"; fi
    # A newline cannot be quoted for the loader's call, so make stops.
    nl="$tmp/n${newline}l"
    mk_copy "$nl"
    printf 'LINT_SKIP=ruff\n' > "$tmp/elsewhere/.env.local"
    out="$(mk_at "$tmp/elsewhere" -- -f "$nl/Makefile" help)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'a makefile path holds a newline' <<<"$out"; then ok "a makefile path that holds a newline stops make"
    else fail "a makefile path that holds a newline stops make"; echo "        got (exit $rc): $out"; fi
    out="$(mk_at "$tmp/elsewhere" -- -f "$nl/Makefile" help SHQ_NEWLINE=)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'a makefile path holds a newline' <<<"$out"; then ok "SHQ_NEWLINE= on the command line does not turn off the newline check"
    else fail "SHQ_NEWLINE= on the command line does not turn off the newline check"; echo "        got (exit $rc): $out"; fi
    # A Makefile whose SHQ_NEWLINE is a plain define, which a command-line
    # value could empty, stops make.
    mk_copy "$tmp/plainnl" sed 's/^override define SHQ_NEWLINE$/define SHQ_NEWLINE/'
    printf 'LINT_SKIP=ruff\n' > "$tmp/plainnl/.env.local"
    if cmp -s "$mk/Makefile" "$tmp/plainnl/Makefile"; then
        fail "a Makefile whose SHQ_NEWLINE is a plain define stops make: Makefile has no override define SHQ_NEWLINE line to change"
    else
        out="$(mk_at "$tmp/plainnl" -- help)"; rc=$?
        if [ "$rc" != 0 ] && grep -q 'SHQ_NEWLINE must be defined with override define' <<<"$out"; then ok "a Makefile whose SHQ_NEWLINE is a plain define stops make"
        else fail "a Makefile whose SHQ_NEWLINE is a plain define stops make"; echo "        got (exit $rc): $out"; fi
    fi
    # An empty override define SHQ_NEWLINE would turn the newline check off
    # as well: make stops.
    mk_copy "$tmp/emptynl" awk '/^override define SHQ_NEWLINE$/ { print; skip = 1; next } skip && /^$/ { next } { skip = 0; print }'
    printf 'LINT_SKIP=ruff\n' > "$tmp/emptynl/.env.local"
    if cmp -s "$mk/Makefile" "$tmp/emptynl/Makefile"; then
        fail "a Makefile whose SHQ_NEWLINE is empty stops make: Makefile has no override define SHQ_NEWLINE to empty"
    else
        out="$(mk_at "$tmp/emptynl" -- help)"; rc=$?
        if [ "$rc" != 0 ] && grep -q 'SHQ_NEWLINE is empty' <<<"$out"; then ok "a Makefile whose SHQ_NEWLINE is empty stops make"
        else fail "a Makefile whose SHQ_NEWLINE is empty stops make"; echo "        got (exit $rc): $out"; fi
    fi

    # MAKEFILE_LIST given from outside make would choose the directory the
    # loader script is taken from: on the command line, in MAKEFLAGS, or in
    # the environment under make -e. Each stops make before the lookup.
    mkdir -p "$tmp/other/scripts"
    : > "$tmp/other/Makefile"
    printf 'echo "OK %s=/p/evil"\n' "$data" > "$tmp/other/scripts/$self"
    printf '%s=/p/file\n' "$data" > "$mk/.env.local"
    # mfl_stops <description>: make stopped on MAKEFILE_LIST and loaded
    # nothing from the other directory.
    mfl_stops() {
        if [ "$rc" != 0 ] && grep -q 'MAKEFILE_LIST was set from outside make' <<<"$out" && ! grep -qF '/p/evil' <<<"$out"; then ok "$1"
        else fail "$1"; echo "        got (exit $rc): $out"; fi
    }
    out="$(mk loader-probe "MAKEFILE_LIST=$tmp/other/Makefile")"; rc=$?
    mfl_stops "MAKEFILE_LIST on the command line stops make"
    out="$(mkv "MAKEFLAGS=MAKEFILE_LIST=$tmp/other/Makefile" -- loader-probe)"; rc=$?
    mfl_stops "MAKEFILE_LIST in MAKEFLAGS stops make"
    out="$(mkv "MAKEFILE_LIST=$tmp/other/Makefile" -- -e loader-probe)"; rc=$?
    mfl_stops "MAKEFILE_LIST in the environment under make -e stops make"
    out="$(mkv "MAKEFILE_LIST=$tmp/other/Makefile" -- loader-probe)"; rc=$?
    probe "MAKEFILE_LIST in the environment without -e is ignored by make, and the values load" "data=[/p/file] data-env=[/p/file]"
    # A makefile path that GNU Make 3.81 expands when it records it, such as
    # a directory named with $HOME: no tail of MAKEFILE_LIST then names a
    # file, and make must stop rather than take the script from a relative
    # directory (b/ here). 4.x records the path as written and loads.
    local dolhome='dol$HOME b'
    mkdir -p "$tmp/elsewhere/b/scripts"
    mk_copy "$tmp/$dolhome"
    printf 'echo "OK %s=/p/evil"\n' "$data" > "$tmp/elsewhere/b/scripts/$self"
    printf '%s=/p/file\n' "$data" > "$tmp/elsewhere/.env.local"
    desc="a makefile path that make records differently, as with \$HOME in a directory name under 3.81, loads or stops, and never takes the script from another directory"
    if plain_includes "$desc"; then
        out="$(mk_at "$tmp/elsewhere" -- -f "$tmp/$dolhome/Makefile" loader-probe)"; rc=$?
        if ! grep -qF '/p/evil' <<<"$out" && { { [ "$rc" = 0 ] && grep -qF 'data=[/p/file]' <<<"$out"; } || { [ "$rc" != 0 ] && grep -q 'no tail of MAKEFILE_LIST names a file' <<<"$out"; }; }; then ok "$desc"
        else fail "$desc"; echo "        got (exit $rc): $out"; fi
    fi

    echo "make, precedence and the environment of recipes:"
    printf '%s=/p/file\n' "$data" > "$mk/.env.local"
    out="$(mk loader-probe "$data=/p/cmd")"; rc=$?
    probe "a command-line value beats .env.local, in make, the recipe environment and a derived name" "data=[/p/cmd] data-env=[/p/cmd]" "derived=[/p/cmd/derived]"
    out="$(mkv "$data=/p/env" -- loader-probe)"; rc=$?
    probe ".env.local beats the environment" "data=[/p/file] data-env=[/p/file]"
    out="$(mkv "$data=/p/env" -- -e loader-probe)"; rc=$?
    probe "with make -e, the environment beats .env.local" "data=[/p/env] data-env=[/p/env]"
    out="$(mk loader-probe SELFTEST_DERIVED=/d/cmd)"; rc=$?
    probe "a derived name on the command line beats its default" "derived=[/d/cmd]"
    out="$(mkv SELFTEST_DERIVED=/d/env -- loader-probe)"; rc=$?
    probe "a derived name from the environment beats its default" "derived=[/d/env]"
    out="$(mk loader-probe)"; rc=$?
    probe "a derived name takes its default from .env.local and is not exported" "derived=[/p/file/derived] derived-env=[unset]"
    probe "a listed name that .env.local does not set is unset in a recipe, not empty" "repo=[undefined] repo-env=[unset]"
    probe "the loader's internal names and shq are not in a recipe's environment" "internal=[0]"
    printf '%s=/p/file\nSELFTEST_DERIVED=/SECRET\n' "$data" > "$mk/.env.local"
    out="$(mk loader-probe)"; rc=$?
    probe ".env.local does not set a derived name, which .env.local.example does not list" "derived=[/p/file/derived] derived-env=[unset]"
    printf '# no settings\n' > "$mk/.env.local"
    out="$(mkv "$data=/p/env" -- loader-probe)"; rc=$?
    probe "the environment is used when .env.local does not set the name" "data=[/p/env] data-env=[/p/env]" "derived=[/p/env/derived]"
    out="$(mk loader-probe)"; rc=$?
    probe "with no settings in .env.local, make exports no setting and no derived name" "derived-env=[unset]" "level-env=[unset]" "internal=[0]"
    printf '%s=/p/file\n' "$data" > "$mk/.env.local"
    out="$(mk loader-probe .SHELLFLAGS=-ec SELFTEST_LATER_SHELL=/bin/sh)"; rc=$?
    probe "make .SHELLFLAGS=... does not make SHELL an override variable: a later SHELL := in the Makefile applies" "shell=[/bin/sh]"
    out="$(mk loader-probe SHELL=/bin/bash SELFTEST_LATER_FLAGS=-ec)"; rc=$?
    probe "make SHELL=... does not make .SHELLFLAGS an override variable: a later .SHELLFLAGS := applies" "flags=[-ec]"
    out="$(mk loader-probe "env_local.out=OK $data=/p/evil")"; rc=$?
    probe "env_local.out on the command line does not replace the loader's output" "data=[/p/file] data-env=[/p/file]"
    out="$(mk loader-probe "env_local.cmd=echo OK $data=/p/evil")"; rc=$?
    probe "env_local.cmd on the command line does not replace the loader's command" "data=[/p/file] data-env=[/p/file]"
    out="$(mk loader-probe "env_local.names=")"; rc=$?
    probe "env_local.names on the command line does not replace the names" "data=[/p/file] data-env=[/p/file]"
    out="$(mk loader-rec)"; rc=$?
    probe "a recursive make gets the settings; a derived name is not in its environment, so it computes its own ?= value" "data=[/p/file] data-env=[/p/file]" "derived-env=[unset]" "level=[level1] level-env=[unset]"

    # The block switches SHELL and .SHELLFLAGS around its $(shell ...) calls
    # and restores them: recipes see the same values as without .env.local.
    for args in "" SHELL=/bin/sh .SHELLFLAGS=-ec; do
        rm -f "$mk/.env.local"
        base="$(mk loader-probe $args | sed -n 's/.*\(shell=\[.*\] flags=\[.*\] sh0=\[[^]]*\]\).*/\1/p')"
        printf '%s=/p/file\n' "$data" > "$mk/.env.local"
        got="$(mk loader-probe $args | sed -n 's/.*\(shell=\[.*\] flags=\[.*\] sh0=\[[^]]*\]\).*/\1/p')"
        if [ -n "$base" ] && [ "$got" = "$base" ]; then ok "recipes run under the Makefile's SHELL and .SHELLFLAGS after the block${args:+, with make $args}: $got"
        else fail "recipes run under the Makefile's SHELL and .SHELLFLAGS after the block${args:+, with make $args}"; echo "        got: $got"; echo "        want: $base"; fi
    done

    bash_env_tests
}

# BASH_ENV: a file that prints must change neither the directory the loader
# script is taken from nor the verdict and the values, with make SHELL=...,
# with override SHELL, and with a several-word MAKEFILE_LIST. Each check is
# also run on a copy of Makefile without the protection, where it must fail.
# The real loader call has no shell syntax, so make may run it without a
# shell; the copies append "; :" to it, so that a shell runs it.
bash_env_tests() {
    local be="$tmp/be" else="$tmp/be-else" f how
    local real="$tmp/m k" be_p="$tmp/be p" be_o="$tmp/be o" be_n="$tmp/be n" be_s="$tmp/be s" be_l="$tmp/be l"
    mkdir -p "$be" "$else"
    printf 'echo NOISE\n' > "$be/noise"
    printf 'printf evil\n' > "$be/evil"
    printf 'echo OK; exec >/dev/null\n' > "$be/okhide"
    : > "$else/first.mk"
    echo "make, BASH_ENV:"
    # Positive control: the checks below mean nothing where bash does not
    # run the file BASH_ENV names.
    if [ "$(env -i PATH="$PATH" BASH_ENV="$be/noise" /bin/bash -c : 2>&1)" != NOISE ]; then
        fail "positive control: bash here does not run the file BASH_ENV names, so the BASH_ENV checks cannot run"
        return 0
    fi
    ok "positive control: bash runs the file BASH_ENV names"
    # be_copy <dir> <filter command...>: a copy of the throwaway Makefile run
    # through the filter; false when the filter changed nothing.
    be_copy() {
        mk_copy "$@"
        ! cmp -s "$mk/Makefile" "$1/Makefile"
    }
    needs_shell() { sed -E '/^(override )?env_local\.cmd = /s/$/ ; :/'; }
    with_override() { echo 'override SHELL := /bin/bash'; needs_shell; }
    no_switch() { needs_shell | sed -E '/^(override )?(SHELL := \/bin\/sh|\.SHELLFLAGS := -c)$/d'; }
    plain_switch() { needs_shell | sed -e 's/^override SHELL := /SHELL := /' -e 's/^override \.SHELLFLAGS := /.SHELLFLAGS := /'; }
    lookup_outside() { awk '/^(override )?env_local\.d := /{next} /^(override )?env_local\.shell := /{print "override env_local.d := $(env_local.dir)"} {print}'; }
    local built=""
    be_copy "$be_p" needs_shell || built="$built needs_shell"
    be_copy "$be_o" with_override || built="$built with_override"
    be_copy "$be_n" no_switch || built="$built no_switch"
    be_copy "$be_s" plain_switch || built="$built plain_switch"
    be_copy "$be_l" lookup_outside || built="$built lookup_outside"
    if [ -z "$built" ] && ! cmp -s "$be_p/Makefile" "$be_n/Makefile" && ! cmp -s "$be_p/Makefile" "$be_s/Makefile"; then ok "the copies with and without the protection differ from Makefile as intended"
    else fail "the copies with and without the protection differ from Makefile as intended: no change for$built"; fi
    # A second script where a BASH_ENV file that prints evil would move the
    # lookup of the directory: evil<dir>/scripts/, relative to the current
    # directory.
    mkdir -p "$else/evil$be_l/scripts" "$else/evil$be_p/scripts" "$else/evil$real/scripts"
    for f in "$else/evil$be_l" "$else/evil$be_p" "$else/evil$real"; do
        printf 'echo "OK %s=EVIL"\n' "$data" > "$f/scripts/$self"
    done
    # be_run <expect: load|stop> <dir> <how: in|f|makefiles|wrap> <BASH_ENV file> [make args...]:
    # true when make loaded the settings (load) or stopped without running
    # code (stop).
    be_run() {
        local expect="$1" dir="$2" how="$3" bash_env="$4" cwd wrap
        shift 4
        if [ "$how" = in ]; then cwd="$dir"; else cwd="$else"; fi
        if [ "$expect" = load ]; then printf '%s=/be/value\n' "$data" > "$cwd/.env.local"
        else printf 'X := $(shell touch marker)\n' > "$cwd/.env.local"; fi
        rm -f "$cwd/marker"
        case "$how" in
            in) out="$(mk_at "$cwd" BASH_ENV="$bash_env" -- "$@" loader-probe)"; rc=$? ;;
            f) out="$(mk_at "$cwd" BASH_ENV="$bash_env" -- -f "$dir/Makefile" "$@" loader-probe)"; rc=$? ;;
            makefiles) out="$(mk_at "$cwd" BASH_ENV="$bash_env" MAKEFILES=first.mk -- -f "$dir/Makefile" "$@" loader-probe)"; rc=$? ;;
            wrap)
                wrap="$cwd/wrap-$(basename "$dir" | tr ' ' _).mk"
                printf 'include %s/Makefile\n' "${dir// /\\ }" > "$wrap"
                out="$(mk_at "$cwd" BASH_ENV="$bash_env" -- -f "$wrap" "$@" loader-probe)"; rc=$? ;;
        esac
        if [ "$expect" = load ]; then [ "$rc" = 0 ] && grep -qF "data=[/be/value] data-env=[/be/value]" <<<"$out"
        else [ "$rc" != 0 ] && [ ! -e "$cwd/marker" ]; fi
    }
    # be_case <description> <be_run args...>: the check must pass.
    # Every copy here has a blank in its directory name, so a check that runs
    # make -f on one (how other than in) is skipped when the include lines
    # build their paths from the directory of Makefile (plain_includes).
    be_case() {
        local desc="$1"; shift
        if [ "$3" != in ] && ! plain_includes "$desc"; then return 0; fi
        if be_run "$@"; then ok "$desc"; else fail "$desc"; echo "        got (exit $rc): $out"; fi
    }
    # be_control <description> <be_run args...>: the same check must fail on
    # a copy without the protection.
    be_control() {
        local desc="$1"; shift
        if [ "$3" != in ] && ! plain_includes "control: $desc"; then return 0; fi
        if be_run "$@"; then fail "control: $desc, yet the check passed"; echo "        got (exit $rc): $out"
        else ok "control: $desc, and the check fails there"; fi
    }
    for f in noise evil; do
        be_case "BASH_ENV that prints ($f): the real block loads the values, one-word MAKEFILE_LIST" load "$real" in "$be/$f"
        be_case "BASH_ENV that prints ($f): the real block loads the values, make -f on a path with a space" load "$real" f "$be/$f"
        for how in in f makefiles wrap; do
            be_case "BASH_ENV that prints ($f), loader run by a shell, MAKEFILE_LIST by $how: the values load" load "$be_p" "$how" "$be/$f"
            be_case "BASH_ENV that prints ($f), loader run by a shell, MAKEFILE_LIST by $how, make SHELL=/bin/bash: the values load" load "$be_p" "$how" "$be/$f" SHELL=/bin/bash
        done
        be_case "BASH_ENV that prints ($f), override SHELL before the block: the values load" load "$be_o" in "$be/$f"
        be_case "BASH_ENV that prints ($f), override SHELL before the block, make -f on a path with a space: the values load" load "$be_o" f "$be/$f"
    done
    be_case "BASH_ENV that prints OK and hides the rest: a refused file still stops make" stop "$be_p" in "$be/okhide"
    be_case "BASH_ENV that prints OK and hides the rest, make SHELL=/bin/bash: a refused file still stops make" stop "$be_p" in "$be/okhide" SHELL=/bin/bash
    be_case "BASH_ENV that prints OK and hides the rest, override SHELL: a refused file still stops make" stop "$be_o" in "$be/okhide"
    be_case "BASH_ENV that prints OK and hides the rest, make -f on a path with a space: a refused file still stops make" stop "$be_p" f "$be/okhide"
    be_case "override SHELL before the block: recipes still run under /bin/bash" load "$be_o" in /dev/null
    if ! grep -qF 'shell=[/bin/bash]' <<<"$out"; then fail "override SHELL before the block: SHELL is /bin/bash after the block"; echo "        got: $out"; fi
    be_control "without the SHELL switch, a BASH_ENV file that prints changes the verdict" load "$be_n" in "$be/noise"
    be_control "without the SHELL switch, a BASH_ENV file that prints OK and hides the rest lets a refused file pass" stop "$be_n" in "$be/okhide"
    be_control "with a plain SHELL switch and make SHELL=/bin/bash, a BASH_ENV file that prints changes the verdict" load "$be_s" in "$be/noise" SHELL=/bin/bash
    be_control "with a plain SHELL switch and make SHELL=/bin/bash, a BASH_ENV file that prints OK and hides the rest lets a refused file pass" stop "$be_s" in "$be/okhide" SHELL=/bin/bash
    be_control "with the lookup outside the switch, a BASH_ENV file that prints evil moves the directory the script is taken from" load "$be_l" f "$be/evil"
}

# make_tests <root> <tmp> [roles]: with roles, only the checks that use the
# three role variables, as for the renamed copies.
make_tests() {
    local root="$1" tmp="$2" only="${3:-}" mk="$2/mk" dir data repos repo name lint=ruff
    if [ -z "$mkcmd" ]; then
        echo "make: SKIP - $mkname is not on PATH"
        return 0
    fi
    # The project's names for the external data root, the related-repository
    # list, and one related-repository path variable.
    data="$(selftest_name "$root/.env.local.example" external-data-root)"
    repos="$(selftest_name "$root/.env.local.example" related-repos)"
    repo="$(selftest_name "$root/.env.local.example" example-repo)"
    # The makefiles that Makefile includes (incs, which the caller lists),
    # such as mk/*.mk in a project that splits its Makefile, go along to this
    # copy and to every other copy below.
    project_copy "$root" "$mk"
    cp "$root/Makefile" "$mk/"
    # Stands in for post_image_assets.sh: prints each argument in brackets.
    printf '#!/bin/sh\nfor a; do printf "[%%s]\\n" "$a"; done\n' > "$mk/scripts/echo_args.sh"
    # Stands in for run_pytest.sh: prints the PYTEST_WORKERS it gets.
    printf '#!/bin/sh\nprintf "workers=[%%s]\\n" "$PYTEST_WORKERS"\n' > "$mk/scripts/show_workers.sh"
    # Probes appended to the copy, after the loader block. env-probe shows
    # whether an unlisted variable reached make and the recipe's environment.
    # loader-probe shows the data root in make and in the environment, a
    # listed name that .env.local does not set, two derived names, the shell
    # recipes run under, and how many internal names reached the environment.
    # loader-rec runs loader-probe in a recursive make.
    {
        printf '\nenv-probe:\n\t@echo "origin=$(origin SELFTEST_UNLISTED_ROOT) env=$${SELFTEST_UNLISTED_ROOT-unset} lint=$(LINT_SKIP)"\n'
        sed -e "s/@DATA@/$data/g" -e "s/@REPO@/$repo/g" -e "s/^@TAB@/$tab/" <<'EOF'
selftest.q = '$(subst ','\'',$1)'
SELFTEST_DERIVED ?= $(@DATA@)/derived
SELFTEST_LEVEL ?= level$(MAKELEVEL)
ifdef SELFTEST_LATER_SHELL
SHELL := $(SELFTEST_LATER_SHELL)
endif
ifdef SELFTEST_LATER_FLAGS
.SHELLFLAGS := $(SELFTEST_LATER_FLAGS)
endif
loader-probe:
@TAB@@printf 'data=[%s] data-env=[%s] repo=[%s] repo-env=[%s] derived=[%s] derived-env=[%s] level=[%s] level-env=[%s] shell=[%s] flags=[%s] sh0=[%s] internal=[%s]\n' $(call selftest.q,$(@DATA@)) "$${@DATA@-unset}" $(call selftest.q,$(origin @REPO@)) "$${@REPO@-unset}" $(call selftest.q,$(SELFTEST_DERIVED)) "$${SELFTEST_DERIVED-unset}" $(call selftest.q,$(SELFTEST_LEVEL)) "$${SELFTEST_LEVEL-unset}" $(call selftest.q,$(SHELL)) $(call selftest.q,$(.SHELLFLAGS)) "$$0" "$$(env | grep -c -e '^env_local' -e '^shq=' -e '^SHQ_NEWLINE=' -e '^selftest')"
loader-rec:
@TAB@@$(MAKE) --no-print-directory -f Makefile loader-probe
EOF
    } >> "$mk/Makefile"
    # make's TMPDIR.
    mkdir -p "$tmp/mktmp"

    # LINT_SKIP is the listed plain setting the checks set. Without it in the
    # example, make leaves it out: the checks that a listed setting is kept, or
    # that a bad value in it stops make, are skipped.
    if ! example_lists "$mk/.env.local.example" LINT_SKIP; then
        lint=""
        if [ "$only" != roles ]; then
            echo "  SKIP  a backtick in LINT_SKIP stops make, and the unlisted-name checks keep LINT_SKIP: .env.local.example does not list LINT_SKIP"
        fi
    fi

    # mk_at <dir> [NAME=value...] -- <make args...>: run make in <dir> in a
    # clean environment, so the outer make's variables do not leak in, with
    # these names added. Every make check goes through it. It first copies
    # the included makefiles from the throwaway copy into <dir>, because make
    # looks for a relative include in the current directory, and expands a
    # glob in an include line, as in include mk/*.mk, there only: make -I
    # <dir> is searched for a plain file name but not for a glob.
    mk_at() {
        local dir="$1"
        local -a vars=()
        shift
        while [ "$1" != -- ]; do vars+=("$1"); shift; done
        shift
        if [ "$dir" != "$mk" ]; then copy_includes "$mk" "$dir"; fi
        (cd "$dir" && env -i PATH="$PATH" HOME="$tmp" TMPDIR="$tmp/mktmp" GIT_CONFIG_NOSYSTEM=1 ${vars[@]+"${vars[@]}"} "$mkcmd" "$@" 2>&1)
    }
    mk() { mk_at "$mk" -- "$@"; }
    # mkv <NAME=value...> -- <make args...>: mk with these names in make's
    # environment.
    mkv() { mk_at "$mk" "$@"; }
    # plain_includes <description>: false, with a SKIP line, when the include
    # lines build their paths from the directory of Makefile (incs_mkdir), for
    # a check that runs make -f on a copy in a directory whose name holds a
    # blank: make splits such an include path at the blank.
    plain_includes() {
        if [ -z "$incs_mkdir" ]; then return 0; fi
        echo "  SKIP  $1: the include lines build their paths from the directory of Makefile, which make splits at the blank in this copy's directory"
        return 1
    }
    # probe <description> <text...>: make exited 0 and printed each text.
    probe() {
        local desc="$1" t miss=""
        shift
        for t in "$@"; do grep -qF -- "$t" <<<"$out" || miss="$miss [$t]"; done
        if [ "$rc" = 0 ] && [ -z "$miss" ]; then ok "$desc"
        else fail "$desc"; echo "        got (exit $rc): $out"; echo "        missing:$miss"; fi
    }
    # unlisted <description> <output> <rc>: make warned about line 2 and went on.
    unlisted() {
        if [ "$3" = 0 ] && grep -q 'warning: .*line 2 (SELFTEST_UNLISTED_ROOT)' <<<"$2" && ! grep -q SECRET <<<"$2" \
            && grep -Eq "origin=undefined env=unset lint=$lint\$" <<<"$2"; then ok "$1"
        else fail "$1"; echo "        got (exit $3): $2"; fi
    }
    no_marker() {
        if [ -e "$mk/marker" ]; then fail "$1: code ran"; rm -f "$mk/marker"; else ok "$1: no code ran"; fi
    }
    needs() {  # needs <target> <description>: false, with a SKIP line, without <target>
        if project_has_target "$mk" "$1"; then return 0; fi
        echo "  SKIP  $2: neither Makefile nor a makefile it includes has a $1 target"
        return 1
    }
    # mk_copy <dir> [filter command...]: a copy of the throwaway Makefile in
    # <dir>, run through the filter when one is given, with the makefiles it
    # includes, .env.local.example and the scripts.
    mk_copy() {
        local dir="$1"; shift
        project_copy "$mk" "$dir"
        if [ $# = 0 ]; then cp "$mk/Makefile" "$dir/"; else "$@" < "$mk/Makefile" > "$dir/Makefile"; fi
    }
    stops() {  # stops <description> <make args...>
        local desc="$1"; shift
        out="$(mk "$@")"; rc=$?
        if [ "$rc" != 0 ] && grep -q 'line 1 (' <<<"$out"; then ok "$desc"
        else fail "$desc"; echo "        got (exit $rc): $out"; fi
        no_marker "$desc"
    }

    echo "make, version $("$mkcmd" --version | sed -n '1s/^GNU Make //p'), with $data, $repos and $repo:"
    if [ "$only" != roles ]; then loader_make_tests; fi

    printf '%s=$(shell touch marker)\n' "$data" > "$mk/.env.local"
    stops "\$(shell ...) in a path value stops make setup-data" setup-data

    # A directory whose name would run code if a recipe quoted it badly.
    dir="$tmp/data/it's a (test) \`touch marker\`; touch marker; \"q\" & 日本語"
    mkdir -p "$dir"
    printf '%s=%s\n%s=%s\n%s=ex:%s\n' "$data" "$dir" "$repo" "$dir" "$repos" "$repo" > "$mk/.env.local"
    out="$(mk setup-data)"; rc=$?
    if [ "$rc" = 0 ] && [ "$(readlink "$mk/_data")" = "$dir" ]; then ok "make setup-data links _data to a hostile path"
    else fail "make setup-data links _data to a hostile path"; echo "        got (exit $rc): $out"; fi
    no_marker "make setup-data"
    out="$(mk setup-data)"; rc=$?
    if [ "$rc" = 0 ] && ! grep -q 'stale' <<<"$out"; then ok "a second make setup-data finds the link current"
    else fail "a second make setup-data finds the link current"; echo "        got (exit $rc): $out"; fi
    out="$(mk setup-related-repos)"; rc=$?
    if [ "$rc" = 0 ] && [ "$(readlink "$mk/_repos/ex")" = "$dir" ]; then ok "make setup-related-repos links _repos/ex to a hostile path"
    else fail "make setup-related-repos links _repos/ex to a hostile path"; echo "        got (exit $rc): $out"; fi
    no_marker "make setup-related-repos"

    # IMAGES built from a hostile root, as docs/issue-comments.md shows: the
    # file is quoted as one word, so nothing runs and the script gets the path.
    if needs post-image-assets "make post-image-assets passes each IMAGES file as one quoted word"; then
        printf '%s=%s\n' "$data" "$tmp/data/x\`touch marker\`; touch marker; (y) & 'z'" > "$mk/.env.local"
        out="$(mk post-image-assets POST_IMAGE_ASSETS=scripts/echo_args.sh IMAGE_REF="r'1" "IMAGES=\$($data)/a.png b.png")"; rc=$?
        if [ "$rc" = 0 ] && [ "$out" = "$(printf '[r'"'"'1]\n[%s/a.png]\n[b.png]' "$tmp/data/x\`touch marker\`; touch marker; (y) & 'z'")" ]; then ok "make post-image-assets passes each IMAGES file as one quoted word"
        else fail "make post-image-assets passes each IMAGES file as one quoted word"; echo "        got (exit $rc): $out"; fi
        no_marker "make post-image-assets"
    fi
    if [ "$only" = roles ]; then return 0; fi

    # A stand-in shellcheck under the hostile directory.
    printf '#!/bin/sh\n[ "$1" = --version ] && echo "version: 0.0.0-stand-in"\nexit 0\n' > "$dir/shellcheck"
    chmod +x "$dir/shellcheck"
    printf 'LINT_SKIP=ruff\nLINT_SHELLCHECK=%s/shellcheck\n' "$dir" > "$mk/.env.local"
    # A clean environment here too: a git hook exports GIT_DIR and
    # GIT_INDEX_FILE, and git add would then write to the caller's repository.
    if ! needs lint "make lint runs LINT_SHELLCHECK from a hostile path"; then
        :
    elif [ ! -f "$mk/scripts/lint.sh" ]; then
        echo "  SKIP  make lint runs LINT_SHELLCHECK from a hostile path: no scripts/lint.sh"
    elif (cd "$mk" && env -i PATH="$PATH" HOME="$tmp" GIT_CONFIG_NOSYSTEM=1 sh -c 'git init -q . && git add Makefile scripts') >/dev/null 2>&1; then
        out="$(mk lint)"; rc=$?
        if [ "$rc" = 0 ] && grep -q 'Running shellcheck 0.0.0-stand-in' <<<"$out"; then ok "make lint runs LINT_SHELLCHECK from a hostile path"
        else fail "make lint runs LINT_SHELLCHECK from a hostile path"; echo "        got (exit $rc): $out"; fi
        no_marker "make lint"
    else
        fail "could not make a git repository for the make lint check"
    fi

    if needs post-image-assets "make post-image-assets without IMAGES prints usage"; then
        out="$(mk post-image-assets IMAGE_REF=r1)"; rc=$?
        if [ "$rc" != 0 ] && grep -q '^Usage: make post-image-assets' <<<"$out"; then ok "make post-image-assets without IMAGES prints usage"
        else fail "make post-image-assets without IMAGES prints usage"; echo "        got (exit $rc): $out"; fi
    fi

    # A warning on stderr, as from BASH_ENV or an unknown locale, does not
    # count as the verdict.
    printf 'LINT_SKIP=ruff\n' > "$mk/.env.local"
    printf 'echo warning >&2\n' > "$tmp/bash_env"
    out="$(mk_at "$mk" BASH_ENV="$tmp/bash_env" LC_ALL=xx_XX.UTF-8 -- help)"; rc=$?
    if [ "$rc" = 0 ]; then ok "a warning on stderr does not stop make help"
    else fail "a warning on stderr does not stop make help"; echo "        got (exit $rc): $out"; fi

    rm -f "$mk/.env.local" && mkdir "$mk/.env.local"
    out="$(mk help)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'was not read: cannot read' <<<"$out"; then ok "a directory named .env.local stops make help"
    else fail "a directory named .env.local stops make help"; echo "        got (exit $rc): $out"; fi
    rmdir "$mk/.env.local"

    echo "make, a missing, broken or stand-in loader script:"
    printf 'LINT_SKIP=ruff\n' > "$mk/.env.local"
    mv "$mk/scripts/$self" "$mk/scripts/$self.off"
    out="$(mk help)"; rc=$?
    # GNU make 3.81 discards $(shell) output when the command exits 127, so
    # the error is "printed nothing" there and bash's message is on stderr.
    if [ "$rc" != 0 ] && grep -q '\.env\.local was not read' <<<"$out"; then ok "a missing script stops make help"
    else fail "a missing script stops make help"; echo "        got (exit $rc): $out"; fi
    printf 'exit 0\n' > "$mk/scripts/$self"
    out="$(mk help)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'missing or broken' <<<"$out"; then ok "a script with no output stops make help"
    else fail "a script with no output stops make help"; echo "        got (exit $rc): $out"; fi
    # A stand-in loader prints each output below. make must stop before it
    # assigns anything. evil.mk would run code if make read it.
    printf 'X := $(shell touch marker)\n' > "$mk/evil.mk"
    # stub_stops <description> <text the error must hold> <loader output>
    stub_stops() {
        { echo "cat <<'STUB'"; printf '%s\n' "$3"; echo STUB; } > "$mk/scripts/$self"
        out="$(mk help)"; rc=$?
        if [ "$rc" != 0 ] && grep -qF -- "$2" <<<"$out"; then ok "$1"
        else fail "$1"; echo "        got (exit $rc): $out"; fi
        no_marker "$1"
    }
    stub_stops "a refusal stops make" "is not plain settings: line 1 (x)" "line 1 (x)"
    stub_stops "other output stops make" "was not read: something else" "something else"
    stub_stops "a word that is not NAME=value stops make" "printed a word that is not NAME=value" "OK A=1 more"
    stub_stops "a word that starts with = stops make" "printed a word that is not NAME=value" "OK =x"
    stub_stops "a rule-like name stops make" "not a setting: a:b" "OK a:b=1"
    stub_stops "a directive word, include=evil.mk, stops make" "not a setting: include" "OK A=1 include=evil.mk"
    stub_stops "SHELL stops make" "not a setting: SHELL" "OK SHELL=/bin/sh"
    stub_stops "MAKEFLAGS stops make" "not a setting: MAKEFLAGS" "OK MAKEFLAGS=x"
    stub_stops "GPATH stops make" "not a setting: GPATH" "OK GPATH=x"
    stub_stops "a default such as CC stops make" "not a setting: CC" "OK CC=x"
    out="$(mkv CC=gcc -- help)"; rc=$?
    if [ "$rc" != 0 ] && grep -qF "not a setting: CC" <<<"$out"; then ok "CC stops make also when CC is in make's environment"
    else fail "CC stops make also when CC is in make's environment"; echo "        got (exit $rc): $out"; fi
    out="$(mk -R help)"; rc=$?
    if [ "$rc" != 0 ] && grep -qF "not a setting: CC" <<<"$out"; then ok "CC stops make also under make -R, where CC is undefined"
    else fail "CC stops make also under make -R, where CC is undefined"; echo "        got (exit $rc): $out"; fi
    out="$(mk help "env_local.bad=")"; rc=$?
    if [ "$rc" != 0 ] && grep -qF "not a setting: CC" <<<"$out"; then ok "env_local.bad on the command line does not replace the name check"
    else fail "env_local.bad on the command line does not replace the name check"; echo "        got (exit $rc): $out"; fi
    if grep -q '^shq[[:blank:]]*=' "$mk/Makefile"; then
        stub_stops "a name the Makefile defines, shq, stops make" "not a setting: shq" "OK shq=x"
    fi
    stub_stops "the same name twice stops make" "named a setting twice" "OK A=1 A=2"
    rm -f "$mk/evil.mk"
    cp "$root/scripts/$self" "$mk/scripts/$self"
}

case "${1:-}" in
    --self-test) [ $# = 1 ] || { usage >&2; exit 2; }; self_test; exit $? ;;
    -h|--help) usage; exit 0 ;;
esac
case "${1:-}" in
    --make) [ $# = 3 ] || { usage >&2; exit 2; }; check make "$2" "$3" ;;
    # --copy, which wrote a copy for make to include, is removed; any other
    # option is a usage error too.
    -*) usage >&2; exit 2 ;;
    *) [ $# = 2 ] || { usage >&2; exit 2; }; check plain "$1" "$2" ;;
esac

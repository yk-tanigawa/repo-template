#!/usr/bin/env bash
# env_local.sh -- check that .env.local holds only plain settings, before
# Makefile includes it, or load its settings for make. See
# docs/local-development.md ("Environment Files") and docs/env-local-loader.md.
#
# Usage:
#   scripts/env_local.sh <file> <example>         check <file> against <example>
#   scripts/env_local.sh --copy <file> <example>  the same, as Makefile runs it
#   scripts/env_local.sh --make <file> <example>  loader mode (see below)
#   scripts/env_local.sh --self-test              run the fixture test
#
# Makefile includes .env.local as make code and exports its variables to every
# recipe, and git ignores the file, so nobody reviews it. Makefile runs this
# check first and stops every target, dry runs included, unless it prints OK
# or UNLISTED.
#
# Allowed lines:
# - blank lines;
# - `#` comments, which may be indented and must not end in a backslash;
# - NAME=value, with NAME at the start of the line, optional blanks before the
#   `=`, and only a plain `=` (not :=, ::=, +=, ?= or !=).
# NAME must not be a name make reserves (MAKE*, MFLAGS, GNUMAKEFLAGS, SHELL,
# VPATH, GPATH, CURDIR, SUFFIXES) or a make directive word. A listed NAME is one that
# appears in <example> on a line that starts with NAME= or # NAME=.
#
# Values: a path variable, one whose line in <example> has a trailing comment
# starting with `# path`, may hold any byte except `$` and ASCII control
# characters (tab included), and must not end in a backslash. make keeps the
# spaces at the end of a value, before a `#` comment or not, so a path value
# must not end in spaces. Any other variable may hold only letters, digits,
# spaces and the characters _./:@%+,=~#-
#
# Unlisted names: a NAME=value line whose NAME <example> does not list, such
# as one that a newer branch's example lists, is not refused when its value
# follows the path-variable rules. It is reported, and make leaves it out.
#
# A NUL byte or a carriage return anywhere in the file is refused.
#
# Output, one line, naming line numbers, reasons and unlisted names, and never
# a value:
# - OK: every line is allowed and every name listed.
# - UNLISTED line N (NAME); line M (NAME): every line is allowed, and these
#   lines have unlisted names. With --copy, a copy of <file> with those lines
#   blanked is written to a new file only its owner can read, in $TMPDIR (or
#   /tmp when the $TMPDIR path has a character other than A-Za-z0-9_./-), and
#   its path follows UNLISTED: `UNLISTED /path line N (NAME)`. Makefile
#   includes that copy and deletes it.
# - line N (reason); line M (reason): lines that are refused.
#
# Warnings go to stderr, apart from that line: a non-path value that ends in
# spaces, before a # comment or at the end of the line, is accepted, and
# reported as `warning: ... line N (NAME)`, because make keeps those spaces in
# the value. Comments belong on their own line. ENV_LOCAL_QUIET=1 skips the
# warning; Makefile sets it in a recursive make, so it prints once.
#
# Loader mode, --make: the same check, except that a path value may end in
# blanks. It prints one line to stdout: the refusal line above when a line is
# refused, or OK followed by one NAME=value word for each listed name that
# <file> sets. The value is the one make's include gives, with the blanks at
# its end, before a comment or at the end of the line, removed: it starts
# after the = and its leading blanks, and ends at the first # that is not
# escaped. In a run of backslashes directly before a #, half of them are kept
# (rounded down), and the # is part of the value when the run is odd and
# starts a comment when it is even. Other backslashes and quotes stay. A value
# that then ends in a backslash, as from a\\#b or `/a\  # c`, is refused as
# "path value ends in a backslash". When a name is set twice, the last line
# wins. In each value, % is written %25 and a space %20. Unlisted names are
# left out and named on stderr by line, never with a value, unless
# ENV_LOCAL_QUIET=1. The warning about trailing spaces is not given, as the
# loader removes them.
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
copy_path_re='^/[A-Za-z0-9_./-]+$'
selftest_re='#(.*[;[:blank:]])?selftest=([A-Za-z-]+)([;[:blank:]]|$)'
selftest_any_re='(.)selftest=([^;[:blank:]]*)(.*)$'
control_re='[[:cntrl:]]'
# The value make reads, before its first # that no backslash escapes, as group
# 1; group 3 is that # or nothing.
make_value_re='^(([^#\\]|\\.)*)(#|$)'
# The text before the first #, less the run of backslashes directly before
# it, as group 1; that run as group 3; the text after the # as group 4.
hash_run_re='^(([^#]*[^#\\])?)(\\*)#(.*)$'
newline=$'\n'
tab=$'\t'

reserved_name() {
    case "$1" in
        MAKE*|MFLAGS|GNUMAKEFLAGS|SHELL|VPATH|GPATH|CURDIR|SUFFIXES) return 0 ;;
        include|sinclude|override|export|unexport|define|endef|undefine) return 0 ;;
        ifdef|ifndef|ifeq|ifneq|else|endif|vpath|private|load) return 0 ;;
    esac
    return 1
}

# path_value_reason <value>: set why to the reason a path-variable value is
# refused, or to nothing. It sets a variable rather than printing, so the check
# does not start a subshell for each line.
path_value_reason() {
    why=""
    if [[ $1 == *'$'* ]]; then why="a dollar sign"
    elif [[ $1 =~ $control_re ]]; then why="a control character"
    elif [[ $1 == *\\ ]]; then why="a trailing backslash"
    fi
}

# loader_value <raw value>: set lv to the value loader mode gives for the text
# after the =, as the header describes. It sets a variable rather than
# printing, as path_value_reason does.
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

# write_copy <text>: write <text> to a new owner-only file; print its path.
# The text is the lines the check read, so a change to the file after the
# check does not reach the copy.
write_copy() {
    local dir copy=""
    for dir in "${TMPDIR:-/tmp}" /tmp; do
        copy="$(umask 077 && mktemp "$dir/env_local.XXXXXX" 2>/dev/null)" || { copy=""; continue; }
        [[ $copy =~ $copy_path_re ]] && break
        rm -f -- "$copy"; copy=""
    done
    [ -n "$copy" ] || return 1
    printf '%s' "$1" > "$copy" || { rm -f -- "$copy"; return 1; }
    echo "$copy"
}

# check <mode> <file> <example>: mode is plain, copy (--copy) or make (--make).
check() {
    local copy_mode="$1" file="$2" example="$3"
    local listed="$newline" paths="$newline" kept=""
    local line name value chunk newlines n i why copy out="" unlisted="" drop warned="" keep found lv enc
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
        drop="" keep=""
        if [[ $line == *$'\r'* ]]; then
            note "$n" "carriage return"
        elif [[ $line =~ ^[[:blank:]]*$ ]]; then
            :
        elif [[ $line =~ ^[[:blank:]]*# ]]; then
            if [[ $line == *\\ ]]; then note "$n" "comment ends in a backslash"; fi
        elif [[ $line =~ $assign_re ]]; then
            name="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
            if reserved_name "$name"; then
                note "$n" "name reserved by make"
            elif [[ $listed != *"$newline$name$newline"* ]]; then
                path_value_reason "$value"
                if [ -n "$why" ]; then
                    note "$n" "unlisted name with a \$, a control character or a trailing backslash in its value"
                else
                    unlisted="$unlisted${unlisted:+; }line $n ($name)"
                    drop=1
                fi
            elif [[ $paths == *"$newline$name$newline"* ]]; then
                path_value_reason "$value"
                case "$why" in
                    "a dollar sign") note "$n" "path value contains a dollar sign" ;;
                    "a control character") note "$n" "path value contains a control character" ;;
                    "a trailing backslash") note "$n" "path value ends in a backslash" ;;
                esac
                # make keeps the blanks at the end of a value, before a
                # comment or not. Blanks alone make an empty value. Loader
                # mode removes them instead.
                if [ -z "$why" ] && [ "$copy_mode" != make ] && [[ $value =~ $make_value_re ]] && [[ ${BASH_REMATCH[1]} == *[^[:blank:]]*[[:blank:]] ]]; then
                    if [ -n "${BASH_REMATCH[3]}" ]; then note "$n" "path value ends in spaces before a comment"
                    else note "$n" "path value ends in spaces"; fi
                fi
                [ -n "$why" ] || keep=1
            elif ! [[ $value =~ $nonpath_re ]]; then
                note "$n" "value has a character not allowed outside path variables"
            else
                keep=1
                if [ "$copy_mode" != make ] && [[ $value =~ $make_value_re ]] && [[ ${BASH_REMATCH[1]} == *[^[:blank:]]*[[:blank:]] ]]; then
                    # Not refused, as such files work today; make keeps the
                    # blanks, before a comment or at the end of the line.
                    warned="$warned${warned:+; }line $n ($name)"
                fi
            fi
            # Loader mode: the value of an accepted listed setting. A value
            # that ends in a backslash by make's rule, as from a\\#b, is
            # refused as the check refuses a raw one; only a path value can
            # hold a backslash. A name set again keeps its place and takes
            # the new value.
            if [ -n "$keep" ] && [ "$copy_mode" = make ]; then
                loader_value "$value"
                if [[ $lv == *\\ ]]; then
                    note "$n" "path value ends in a backslash"
                else
                    found=""
                    for i in "${!set_names[@]}"; do
                        if [ "${set_names[$i]}" = "$name" ]; then set_values[$i]="$lv"; found=1; break; fi
                    done
                    if [ -z "$found" ]; then set_names+=("$name"); set_values+=("$lv"); fi
                fi
            fi
        elif [[ $line =~ $operator_re ]]; then
            note "$n" "only a plain = is allowed"
        else
            note "$n" "not a NAME=value setting, a comment or a blank line"
        fi
        # The copy make includes with --copy: these lines, with unlisted ones
        # blanked.
        if [ "$copy_mode" = copy ]; then
            if [ -n "$drop" ]; then kept="$kept$newline"; else kept="$kept$line$newline"; fi
        fi
    done < "$file"

    # ENV_LOCAL_QUIET=1, set by Makefile in a recursive make, skips the
    # warning so it prints once.
    if [ -n "$warned" ] && [ "${ENV_LOCAL_QUIET:-}" != 1 ]; then
        echo "warning: .env.local has values that end in spaces, which make keeps as part of the value, so a number or name can fail in a recipe. Delete the spaces, and put each comment on its own line, not after the value; see \"The .env.local Format\" in docs/local-development.md: $warned" >&2
    fi
    if [ "${#reasons[@]}" = 0 ] && [ "$copy_mode" = make ]; then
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
    if [ "${#reasons[@]}" = 0 ] && [ -z "$unlisted" ]; then
        echo OK
        return 0
    fi
    if [ "${#reasons[@]}" = 0 ]; then
        if [ "$copy_mode" = copy ]; then
            copy="$(write_copy "$kept")" || {
                echo "cannot write a copy of the settings file without its unlisted lines"
                return 1
            }
            echo "UNLISTED $copy $unlisted"
        else
            echo "UNLISTED $unlisted"
        fi
        return 0
    fi
    for i in "${!reasons[@]}"; do
        out="$out${out:+; }line $i (${reasons[$i]})"
    done
    printf '%s\n' "$out"
    return 1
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

    echo "names:"
    printf 'MAKEFLAGS=SECRET\nSHELL=/bin/sh\nMAKEFILES=x\nVPATH=x\noverride=x\nNOT_LISTED=SECRET\n' > "$tmp/env"
    run "$tmp/env"
    expect "reserved names are refused even when listed; an unlisted name alone does not refuse" "line 1 (name reserved by make); line 2 (name reserved by make); line 3 (name reserved by make); line 4 (name reserved by make); line 5 (name reserved by make)"
    no_secret "names"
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

    echo "unlisted names, --copy:"
    copy_tests "$tmp"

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

    # make keeps the blanks before a # comment, and at the end of a line, as
    # part of the value; \# is not a comment.
    echo "path values, spaces at the end:"
    printf '%s\n' 'ROOT=/SECRET/b    # a comment' 'ROOT=/SECRET/b #' 'ROOT=/SECRET/b   ' \
        'ROOT=/SECRET/x \#y  # c' 'ROOT=/My Box/SECRET #1' 'ROOT=/a\SECRET # c' > "$tmp/env"
    run "$tmp/env"
    local sp="path value ends in spaces" spc="path value ends in spaces before a comment"
    expect "spaces before a comment, after an escaped \\# or a backslash, and at the end of the line are refused" "line 1 ($spc); line 2 ($spc); line 3 ($sp); line 4 ($spc); line 5 ($spc); line 6 ($spc)"
    no_secret "path values with spaces at the end"
    printf 'ROOT=/a/SECRET\t\nROOT=/a/SECRET\t# c\n' > "$tmp/env"
    run "$tmp/env"
    expect "a tab at the end, or before a comment, is refused as a control character" "line 1 (path value contains a control character); line 2 (path value contains a control character)"
    printf '%s\n' 'ROOT=/My Box/data' 'ROOT = /My Box/data' 'ROOT=/a/b# c' 'ROOT=      # a comment' 'ROOT=   ' \
        'ROOT=/a/b \# c' 'PLAIN=abc    # a comment' 'PLAIN=abc   ' 'OTHER= v  #' > "$tmp/env"
    run "$tmp/env"
    expect "inner spaces, a comment with no space before it, an empty value with spaces, an escaped \\#, and plain values with spaces at the end are accepted" OK
    printf 'PLAIN=4SECRET   # c\n' > "$tmp/env"
    run "$tmp/env"
    expect "a non-path value with spaces before a comment is accepted" OK
    local wprefix="warning: .env.local has values that end in spaces, which make keeps as part of the value, so a number or name can fail in a recipe. Delete the spaces, and put each comment on its own line, not after the value; see \"The .env.local Format\" in docs/local-development.md:"
    expect_warning "a non-path value with spaces before a comment is warned about, by line and name" "$wprefix line 1 (PLAIN)"
    if grep -q SECRET <<<"$warn"; then fail "the warning printed a value"; else ok "the warning printed no value"; fi
    printf 'PLAIN=4 # c\nOTHER=v  #\nPLAIN=4   # c\n' > "$tmp/env"
    run "$tmp/env"
    expect_warning "each such line is listed" "$wprefix line 1 (PLAIN); line 2 (OTHER); line 3 (PLAIN)"
    printf '%s\n' 'PLAIN=4# c' 'PLAIN=   # c' 'PLAIN=' 'PLAIN=   ' 'PLAIN=a# c' 'ROOT=/a/b \# c' 'ROOT=/a/b# c' \
        '# PLAIN=4   # c' 'NEW_X=4   # c' > "$tmp/env"
    run "$tmp/env"
    expect "no-warning fixtures are accepted" "UNLISTED line 9 (NEW_X)"
    expect_warning "no warning for no blanks, an empty value, an escaped \\#, a comment line or an unlisted name" ""
    printf 'PLAIN=4SECRET   \nOTHER=v  \n' > "$tmp/env"
    run "$tmp/env"
    expect "non-path values with spaces at the end of the line are accepted" OK
    expect_warning "spaces at the end of the line are warned about, by line and name" "$wprefix line 1 (PLAIN); line 2 (OTHER)"
    no_secret "spaces at the end of a line"
    out="$(ENV_LOCAL_QUIET=1 bash "$script" "$tmp/env" "$tmp/example" 2>&1)"
    if [ "$out" = OK ]; then ok "ENV_LOCAL_QUIET=1 skips the warning"; else fail "ENV_LOCAL_QUIET=1 skips the warning"; echo "        got: $out"; fi
    printf 'ROOT=/SECRET/b   # c\nPLAIN=4   # c\n' > "$tmp/env"
    run "$tmp/env"
    expect "a path value with spaces before a comment is still refused, and the warning is not given for it" "line 1 ($spc)"
    expect_warning "the refusal comes with the warning for the other line only" "$wprefix line 2 (PLAIN)"
    no_secret "path value with spaces before a comment, next to a warning"
    printf 'PLAIN=a\nNEW_ROOT=/SECRET/b    # c\nNEW_ROOT2=/SECRET/b   \n' > "$tmp/env"
    run "$tmp/env"
    expect "unlisted names with spaces at the end are reported, not refused, as make leaves them out" "UNLISTED line 2 (NEW_ROOT); line 3 (NEW_ROOT2)"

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

    loader_tests "$tmp"
    make_tests "$root" "$tmp"
    renamed_tests "$root" "$tmp"

    if [ "$fails" -gt 0 ]; then echo "RESULT: FAIL - $fails check(s) failed."; return 1; fi
    echo "RESULT: OK - $self self-test passed."
}

# --copy: the copy make includes when some names are unlisted.
copy_tests() {
    local tmp="$1" copy re='^UNLISTED (/[^ ]+) line 2 \(NEW_ROOT\); line 4 \(NEW_FLAG\)$'
    mkdir -p "$tmp/td" "$tmp/t d"
    # copy_run <TMPDIR>: check $tmp/env with --copy; sets out, rc and copy.
    copy_run() {
        out="$(env -u ENV_LOCAL_QUIET TMPDIR="$1" bash "$script" --copy "$tmp/env" "$tmp/example" 2>&1)"; rc=$?; copy=""
        [[ $out =~ $re ]] && copy="${BASH_REMATCH[1]}"
    }
    printf 'PLAIN=a\nNEW_ROOT=/SECRET y\n# c\nNEW_FLAG=SECRET\nROOT=/b' > "$tmp/env"
    copy_run "$tmp/td"
    if [ "$rc" = 0 ] && [ -n "$copy" ] && [ "${copy%/*}" = "$tmp/td" ]; then ok "prints UNLISTED, a copy in TMPDIR, and the lines"
    else fail "prints UNLISTED, a copy in TMPDIR, and the lines"; echo "        got (exit $rc): $out"; fi
    no_secret "--copy"
    if [ -n "$copy" ] && [ "$(cat "$copy")" = "$(printf 'PLAIN=a\n\n# c\n\nROOT=/b')" ]; then ok "the copy has each unlisted line blanked"
    else fail "the copy has each unlisted line blanked"; fi
    if [ -n "$copy" ] && [ -z "$(find "$copy" -perm -g=r)" ] && [ -z "$(find "$copy" -perm -o=r)" ]; then ok "only the owner can read the copy"
    else fail "only the owner can read the copy"; fi
    [ -n "$copy" ] && rm -f "$copy"
    copy_run "$tmp/t d"
    if [ "$rc" = 0 ] && [ -n "$copy" ] && [[ $copy != "$tmp/t d/"* ]]; then ok "a TMPDIR with a space is not used for the copy"
    else fail "a TMPDIR with a space is not used for the copy"; echo "        got (exit $rc): $out"; fi
    [ -n "$copy" ] && rm -f "$copy"
    printf 'PLAIN=a\nROOT=/b\n' > "$tmp/env"
    copy_run "$tmp/td"
    expect "with every name listed, prints OK" OK
    printf 'NEW=a\nPLAIN=`SECRET`\n' > "$tmp/env"
    copy_run "$tmp/td"
    expect "with a refused line, prints the refusal" "line 2 (value has a character not allowed outside path variables)"
    # The copy holds the lines the check read, not a second read of the file:
    # a stand-in mktemp, which runs after the check, appends a line to it.
    mkdir -p "$tmp/stub"
    cat > "$tmp/stub/mktemp" <<EOF
#!/bin/sh
echo 'PLAIN=\$(shell SECRET)' >> '$tmp/env'
exec '$(command -v mktemp)' "\$@"
EOF
    chmod +x "$tmp/stub/mktemp"
    printf 'PLAIN=a\nNEW_ROOT=/SECRET y\n# c\nNEW_FLAG=SECRET\nROOT=/b\n' > "$tmp/env"
    out="$(env -u ENV_LOCAL_QUIET PATH="$tmp/stub:$PATH" TMPDIR="$tmp/td" bash "$script" --copy "$tmp/env" "$tmp/example" 2>&1)"; rc=$?; copy=""
    [[ $out =~ $re ]] && copy="${BASH_REMATCH[1]}"
    if [ "$rc" = 0 ] && [ -n "$copy" ] && [ "$(cat "$copy")" = "$(printf 'PLAIN=a\n\n# c\n\nROOT=/b')" ]; then ok "a line added to the file after the check does not reach the copy"
    else fail "a line added to the file after the check does not reach the copy"; echo "        got (exit $rc): $out"; fi
    [ -n "$copy" ] && rm -f "$copy"
    if [ -z "$(find "$tmp/td" "$tmp/t d" -mindepth 1)" ]; then ok "no copy is left in TMPDIR"
    else fail "no copy is left in TMPDIR"; find "$tmp/td" "$tmp/t d" -mindepth 1; fi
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
    expect "the check refuses that path value" "line 1 (path value ends in spaces before a comment)"
    lrun "$lt/env" "$lt/example-root"
    if [ "$out" = "OK ROOT=/a/b" ] && [ "$rc" = 0 ] && [[ $warn == *"line 2 (ROOT2)"* ]]; then ok "a path value with blanks before a comment, refused by the check, loads with the blanks removed"
    else fail "a path value with blanks before a comment, refused by the check, loads with the blanks removed"; echo "        got (exit $rc): $out / $warn"; fi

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
    local re="^(.*[^A-Za-z0-9_]|)$old([^A-Za-z0-9_].*|)\$"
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
# a copy of the project's Makefile, .env.local.example and scripts in <dir>,
# with the three role variables renamed and every selftest= marker removed.
# With yes, the renamed lines get markers again.
renamed_copy() {
    local dir="$1" declare="$2" i line
    local -a roles=(external-data-root related-repos example-repo) news=("$3" "$4" "$5") olds=()
    for i in 0 1 2; do olds+=("$(selftest_name "$root/.env.local.example" "${roles[$i]}")"); done
    mkdir -p "$dir/scripts"
    cp "$root/Makefile" "$dir/"
    for i in "$self" worktree_setup.sh lint.sh; do
        if [ -f "$root/scripts/$i" ]; then cp "$root/scripts/$i" "$dir/scripts/"; fi
    done
    sed -e 's/;[[:blank:]]*selftest=[A-Za-z-]*//' -e 's/[[:blank:]]*#[[:blank:]]*selftest=[A-Za-z-]*//' \
        "$root/.env.local.example" > "$dir/.env.local.example"
    for i in 0 1 2; do
        rename_word "$dir/Makefile" "${olds[$i]}" "${news[$i]}"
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
# that use the role variables run on the renamed copies.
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
    if has_target "$root/Makefile" post-image-assets; then
        want="$want${newline}FAIL  make post-image-assets passes each IMAGES file as one quoted word"
    fi
    if [ "$(grep -o 'FAIL  .*' "$log")" = "$want" ] && grep -q 'warning: .*line 1 (PROJECT_EXTERNAL_DATA_ROOT); line 2 (PROJECT_EXAMPLE_REPO); line 3 (PROJECT_RELATED_REPOS)' "$log"; then
        ok "MYPROJ_ names without markers: exactly the setup-data, setup-related-repos and post-image-assets checks fail, as the PROJECT_ names are left out"
    else fail "MYPROJ_ names without markers: exactly the setup-data, setup-related-repos and post-image-assets checks fail, as the PROJECT_ names are left out"; cat "$log"; fi
    n="$(renamed_fails default no PROJECT_EXTERNAL_DATA_ROOT PROJECT_RELATED_REPOS PROJECT_EXAMPLE_REPO)"
    if [ "$n" = 0 ] && grep -q 'ok    make setup-data links _data' "$tmp/renamed-default.log"; then ok "PROJECT_ names without markers pass the role checks"
    else fail "PROJECT_ names without markers pass the role checks"; cat "$tmp/renamed-default.log"; fi
}

# Run the real Makefile, in a throwaway copy, against hostile .env.local files.
# guard_make_tests: the make checks of the guard itself, which do not use the
# role variables. make_tests calls it, with its helpers and variables.
guard_make_tests() {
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
    printf '%s=/SECRET/x    # a comment\n' "$data" > "$mk/.env.local"
    stops "spaces before a comment in a path value stop make help" help
    if grep -q 'line 1 (path value ends in spaces before a comment)' <<<"$out" && ! grep -q SECRET <<<"$out"; then
        ok "make names the reason and prints no value"
    else fail "make names the reason and prints no value"; echo "        got (exit $rc): $out"; fi

    echo "make, unlisted names:"
    printf 'LINT_SKIP=ruff\nSELFTEST_UNLISTED_ROOT=/SECRET/My Box (1) `touch marker`; & x\n' > "$mk/.env.local"
    out="$(mk env-probe)"; rc=$?
    unlisted "make warns with the line and name, keeps listed settings, and leaves the unlisted one out" "$out" "$rc"
    no_marker "an unlisted name"
    out="$(mk -n env-probe)"; rc=$?
    if [ "$rc" = 0 ] && grep -q 'warning: .*line 2 (SELFTEST_UNLISTED_ROOT)' <<<"$out" && ! grep -q SECRET <<<"$out" \
        && grep -Eq "origin=undefined .* lint=$lint\"?\$" <<<"$out"; then ok "make -n warns too and leaves the name out"
    else fail "make -n warns too and leaves the name out"; echo "        got (exit $rc): $out"; fi
    if [ -z "$(find "$tmp/mktmp" -name 'env_local.*')" ]; then ok "no copy is left in make's TMPDIR"
    else fail "no copy is left in make's TMPDIR"; fi
    printf 'LINT_SKIP=ruff   # c\n' > "$mk/.env.local"
    printf 'rec:\n\t@$(MAKE) --no-print-directory -f Makefile help >/dev/null\n' > "$mk/rec.mk"
    out="$(mk -f Makefile -f rec.mk rec)"; rc=$?
    n="$(grep -c 'warning: .env.local has values that end in spaces' <<<"$out")"
    if [ "$rc" = 0 ] && [ "$n" = 1 ] && ! grep -q 'line 1 (LINT_SKIP)' <<<"$(grep -v 'warning: .env.local has values' <<<"$out")"; then
        ok "make warns about spaces before a comment once, also when a recipe runs a recursive make"
    else fail "make warns about spaces before a comment once, also when a recipe runs a recursive make"; echo "        got (exit $rc, $n warnings): $out"; fi
    if needs git-cleanup "GIT_CLEANUP_ARGS in .env.local is left out of make -n git-cleanup"; then
        printf 'GIT_CLEANUP_ARGS=--execute\n' > "$mk/.env.local"
        out="$(mk -n git-cleanup)"; rc=$?
        if [ "$rc" = 0 ] && grep -q 'warning: .*line 1 (GIT_CLEANUP_ARGS)' <<<"$out" && ! grep -q 'git_cleanup.sh.*--execute' <<<"$out"; then
            ok "GIT_CLEANUP_ARGS in .env.local is left out of make -n git-cleanup"
        else fail "GIT_CLEANUP_ARGS in .env.local is left out of make -n git-cleanup"; echo "        got (exit $rc): $out"; fi
    fi

    # make -f from another directory: the Makefile's directory has a space,
    # and the .env.local checked is the current directory's.
    mkdir -p "$tmp/m k/scripts" "$tmp/elsewhere"
    cp "$mk/Makefile" "$mk/.env.local.example" "$tmp/m k/"
    cp "$mk/scripts/$self" "$tmp/m k/scripts/"
    printf 'LINT_SKIP=ruff\nSELFTEST_UNLISTED_ROOT=/SECRET\n' > "$tmp/elsewhere/.env.local"
    out="$(cd "$tmp/elsewhere" && env -i PATH="$PATH" HOME="$tmp" TMPDIR="$tmp/mktmp" "$mkcmd" -f "$tmp/m k/Makefile" env-probe 2>&1)"; rc=$?
    unlisted "make -f with a space in the Makefile's directory checks the current directory's .env.local" "$out" "$rc"
    # Two spaces in a row, a makefile read first from MAKEFILES, and a wrapper
    # makefile that includes this one.
    mkdir -p "$tmp/s  p/scripts"
    cp "$mk/Makefile" "$mk/.env.local.example" "$tmp/s  p/"
    cp "$mk/scripts/$self" "$tmp/s  p/scripts/"
    out="$(cd "$tmp/elsewhere" && env -i PATH="$PATH" HOME="$tmp" TMPDIR="$tmp/mktmp" "$mkcmd" -f "$tmp/s  p/Makefile" env-probe 2>&1)"; rc=$?
    unlisted "make -f with two spaces in a row in the Makefile's directory" "$out" "$rc"
    : > "$tmp/elsewhere/first.mk"
    out="$(cd "$tmp/elsewhere" && env -i PATH="$PATH" HOME="$tmp" TMPDIR="$tmp/mktmp" MAKEFILES=first.mk "$mkcmd" -f "$tmp/m k/Makefile" env-probe 2>&1)"; rc=$?
    unlisted "make -f with a space in the Makefile's directory and a makefile in MAKEFILES" "$out" "$rc"
    printf 'include %s/m\\ k/Makefile\n' "$tmp" > "$tmp/elsewhere/wrap.mk"
    out="$(cd "$tmp/elsewhere" && env -i PATH="$PATH" HOME="$tmp" TMPDIR="$tmp/mktmp" "$mkcmd" -f wrap.mk env-probe 2>&1)"; rc=$?
    unlisted "a wrapper makefile that includes a Makefile whose directory has a space" "$out" "$rc"
    printf 'X := $(shell touch marker)\n' > "$tmp/elsewhere/.env.local"
    out="$(cd "$tmp/elsewhere" && env -i PATH="$PATH" HOME="$tmp" TMPDIR="$tmp/mktmp" "$mkcmd" -f "$tmp/m k/Makefile" help 2>&1)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'line 1 (' <<<"$out" && [ ! -e "$tmp/elsewhere/marker" ]; then ok "make -f with a space in the Makefile's directory stops on a refused line"
    else fail "make -f with a space in the Makefile's directory stops on a refused line"; echo "        got (exit $rc): $out"; fi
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
    mkdir -p "$mk/scripts"
    cp "$root/Makefile" "$root/.env.local.example" "$mk/"
    for name in "$self" worktree_setup.sh lint.sh; do
        if [ -f "$root/scripts/$name" ]; then cp "$root/scripts/$name" "$mk/scripts/"; fi
    done
    # Stands in for post_image_assets.sh: prints each argument in brackets.
    printf '#!/bin/sh\nfor a; do printf "[%%s]\\n" "$a"; done\n' > "$mk/scripts/echo_args.sh"
    # Shows whether a variable reached make and the recipe's environment.
    printf '\nenv-probe:\n\t@echo "origin=$(origin SELFTEST_UNLISTED_ROOT) env=$${SELFTEST_UNLISTED_ROOT-unset} lint=$(LINT_SKIP)"\n' >> "$mk/Makefile"
    # make's TMPDIR, where the copy without unlisted lines is written.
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

    # A clean environment, so the outer make's variables do not leak in.
    mk() { (cd "$mk" && env -i PATH="$PATH" HOME="$tmp" TMPDIR="$tmp/mktmp" GIT_CONFIG_NOSYSTEM=1 "$mkcmd" "$@" 2>&1); }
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
        if has_target "$mk/Makefile" "$1"; then return 0; fi
        echo "  SKIP  $2: Makefile has no $1 target"
        return 1
    }
    stops() {  # stops <description> <make args...>
        local desc="$1"; shift
        out="$(mk "$@")"; rc=$?
        if [ "$rc" != 0 ] && grep -q 'line 1 (' <<<"$out"; then ok "$desc"
        else fail "$desc"; echo "        got (exit $rc): $out"; fi
        no_marker "$desc"
    }

    echo "make, version $("$mkcmd" --version | sed -n '1s/^GNU Make //p'), with $data, $repos and $repo:"
    if [ "$only" != roles ]; then guard_make_tests; fi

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
    out="$(cd "$mk" && env -i PATH="$PATH" HOME="$tmp" BASH_ENV="$tmp/bash_env" LC_ALL=xx_XX.UTF-8 "$mkcmd" help 2>&1)"; rc=$?
    if [ "$rc" = 0 ]; then ok "a warning on stderr does not stop make help"
    else fail "a warning on stderr does not stop make help"; echo "        got (exit $rc): $out"; fi

    rm -f "$mk/.env.local" && mkdir "$mk/.env.local"
    out="$(mk help)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'was not checked: cannot read' <<<"$out"; then ok "a directory named .env.local stops make help"
    else fail "a directory named .env.local stops make help"; echo "        got (exit $rc): $out"; fi
    rmdir "$mk/.env.local"

    echo "make, a missing or broken check script:"
    printf 'LINT_SKIP=ruff\n' > "$mk/.env.local"
    mv "$mk/scripts/$self" "$mk/scripts/$self.off"
    out="$(mk help)"; rc=$?
    # GNU make 3.81 discards $(shell) output when the command exits 127, so
    # the error is "printed nothing" there and bash's message is on stderr.
    if [ "$rc" != 0 ] && grep -q '\.env\.local was not checked' <<<"$out"; then ok "a missing script stops make help"
    else fail "a missing script stops make help"; echo "        got (exit $rc): $out"; fi
    printf 'exit 0\n' > "$mk/scripts/$self"
    out="$(mk help)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'missing or broken' <<<"$out"; then ok "a script with no output stops make help"
    else fail "a script with no output stops make help"; echo "        got (exit $rc): $out"; fi
    printf 'echo OK; echo more\n' > "$mk/scripts/$self"
    out="$(mk help)"; rc=$?
    if [ "$rc" != 0 ]; then ok "output other than exactly OK stops make help"
    else fail "output other than exactly OK stops make help"; echo "        got (exit $rc): $out"; fi
    printf 'echo "UNLISTED %s/no-such-copy line 1 (X)"\n' "$tmp" > "$mk/scripts/$self"
    out="$(mk help)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'was not checked' <<<"$out"; then ok "UNLISTED with a missing copy stops make help"
    else fail "UNLISTED with a missing copy stops make help"; echo "        got (exit $rc): $out"; fi
    printf 'echo "UNLISTED line 1 (X)"\n' > "$mk/scripts/$self"
    out="$(mk help)"; rc=$?
    if [ "$rc" != 0 ] && grep -q 'was not checked' <<<"$out"; then ok "UNLISTED without a copy stops make help"
    else fail "UNLISTED without a copy stops make help"; echo "        got (exit $rc): $out"; fi
    # A copy path that is not a file write_copy makes: make neither includes
    # nor deletes it. Each file would run code if make included it.
    mkdir -p "$tmp/notmp"
    printf 'X := $(shell touch marker)\n' > "$tmp/victim"
    cp "$tmp/victim" "$tmp/notmp/env_local.abc123"
    cp "$tmp/victim" "$tmp/mktmp/settings.abc123"
    cp "$tmp/victim" "$tmp/mktmp/env_local.abc"
    ln -s "$tmp/victim" "$tmp/mktmp/env_local.lnk123"
    local named
    for named in "$tmp/victim" "$tmp/notmp/env_local.abc123" "$tmp/mktmp/settings.abc123" "$tmp/mktmp/env_local.abc" "$tmp/mktmp/env_local.lnk123"; do
        printf 'echo "UNLISTED %s line 1 (X)"\n' "$named" > "$mk/scripts/$self"
        out="$(mk help)"; rc=$?
        if [ "$rc" != 0 ] && grep -q 'was not checked' <<<"$out" && [ -e "$named" ]; then ok "UNLISTED naming ${named#"$tmp"/} stops make and keeps the file"
        else fail "UNLISTED naming ${named#"$tmp"/} stops make and keeps the file"; echo "        got (exit $rc): $out"; fi
        no_marker "UNLISTED naming ${named#"$tmp"/}"
    done
    rm -f "$tmp/mktmp/settings.abc123" "$tmp/mktmp/env_local.abc" "$tmp/mktmp/env_local.lnk123"
}

case "${1:-}" in
    --self-test) [ $# = 1 ] || { usage >&2; exit 2; }; self_test; exit $? ;;
    -h|--help) usage; exit 0 ;;
esac
if [ "${1:-}" = --copy ]; then
    [ $# = 3 ] || { usage >&2; exit 2; }
    check copy "$2" "$3"
elif [ "${1:-}" = --make ]; then
    [ $# = 3 ] || { usage >&2; exit 2; }
    check make "$2" "$3"
else
    [ $# = 2 ] || { usage >&2; exit 2; }
    check plain "$1" "$2"
fi

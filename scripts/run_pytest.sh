#!/usr/bin/env bash
# run_pytest.sh -- run the project's pytest suite for `make pytest` and
# `make pytest-all`.
#
# Usage: scripts/run_pytest.sh [--all] [pytest args...]
#        scripts/run_pytest.sh --self-test | -h
#
# The routine run passes -m "not slow", so tests marked @pytest.mark.slow are
# deselected. --all runs every test. Extra arguments go to pytest after these,
# so a later -m replaces the routine one.
#
# - Python: $PROJECT_PYTHON when set, else python3. pytest runs as
#   `<python> -m pytest`, so it uses the packages of that interpreter.
# - Workers: when pytest-xdist is importable, the run adds
#   -n $PYTEST_WORKERS --dist loadfile (default 4 workers). PYTEST_WORKERS may
#   be a whole number, auto or logical; 0 runs in one process, as does
#   -p no:xdist in the arguments or PYTEST_ADDOPTS. Without pytest-xdist, the
#   run uses one process and says so.
# - Threads: OPENBLAS_NUM_THREADS, OMP_NUM_THREADS and MKL_NUM_THREADS are
#   exported as 1 before Python starts, unless already set.
# - Skip: when tests/ under the current directory has no test_*.py or
#   *_test.py file, the run prints a SKIP line and exits 0, so `make test`
#   passes in a project with no tests yet, with or without pytest. When it has
#   test files, a missing python3 or pytest is an error, and pytest's exit
#   code 5 (no tests ran) is a failure. A PROJECT_PYTHON that is set but not
#   found is always an error.
#
#   --self-test  run the fixture test with stub interpreters, plus a run of
#                the real tests/conftest.py when python3 has pytest
#
# Exit status: pytest's own, 0 for the skip above, 1 for a missing python3,
# PROJECT_PYTHON or pytest, and 2 on a usage error.

set -euo pipefail

usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; }

# Test file names, as pytest's default python_files. If pytest.ini sets
# python_files, list the same patterns here.
TEST_FILE_PATTERNS=("test_*.py" "*_test.py")

# has_test_files: true when tests/ under the current directory holds a file
# that matches TEST_FILE_PATTERNS, in any subdirectory.
has_test_files() {
    local expr=() p
    [ -d tests ] || return 1
    for p in "${TEST_FILE_PATTERNS[@]}"; do
        [ "${#expr[@]}" = 0 ] || expr+=(-o)
        expr+=(-name "$p")
    done
    [ -n "$(find tests \( "${expr[@]}" \) ! -type d -print -quit 2>/dev/null)" ]
}

# xdist_disabled ARGS...: true when the arguments, or PYTEST_ADDOPTS, turn
# pytest-xdist off with -p no:xdist or -pno:xdist.
xdist_disabled() {
    local prev="" a
    local -a addopts=()
    # Split PYTEST_ADDOPTS on whitespace, as pytest does for simple values.
    read -r -a addopts <<<"${PYTEST_ADDOPTS:-}" || true
    for a in ${addopts[@]+"${addopts[@]}"} "$@"; do
        if [ "$a" = "-pno:xdist" ] || { [ "$prev" = "-p" ] && [ "$a" = "no:xdist" ]; }; then
            return 0
        fi
        prev="$a"
    done
    return 1
}

run() {
    local all=0 python workers status
    if [ "${1:-}" = "--all" ]; then
        all=1
        shift
    fi

    workers="${PYTEST_WORKERS:-4}"
    case "$workers" in
        auto|logical) ;;
        ''|*[!0-9]*)
            echo "ERROR: PYTEST_WORKERS must be a whole number, auto or logical" >&2
            return 2
            ;;
    esac

    if [ -n "${PROJECT_PYTHON:-}" ]; then
        python="$PROJECT_PYTHON"
        if ! command -v "$python" >/dev/null 2>&1; then
            echo "ERROR: PROJECT_PYTHON is set but not found: $python" >&2
            return 1
        fi
    fi

    if ! has_test_files; then
        echo "SKIP: pytest (no test files in tests/ match ${TEST_FILE_PATTERNS[*]})"
        return 0
    fi

    if [ -z "${PROJECT_PYTHON:-}" ]; then
        python=python3
        if ! command -v "$python" >/dev/null 2>&1; then
            echo "ERROR: python3 is not found, and tests/ has test files; set PROJECT_PYTHON in .env.local" >&2
            return 1
        fi
    fi

    if ! "$python" -c 'import pytest' >/dev/null 2>&1; then
        echo "ERROR: pytest is not installed for $python, and tests/ has test files (install pytest and pytest-xdist, or set PROJECT_PYTHON in .env.local)" >&2
        return 1
    fi

    # Set before Python starts, so a library that a pytest plugin imports
    # before tests/conftest.py also sees them. A value already set is kept.
    : "${OPENBLAS_NUM_THREADS:=1}" "${OMP_NUM_THREADS:=1}" "${MKL_NUM_THREADS:=1}"
    export OPENBLAS_NUM_THREADS OMP_NUM_THREADS MKL_NUM_THREADS

    local args=()
    [ "$all" = 1 ] || args+=(-m "not slow")
    if [ "$workers" = 0 ] || xdist_disabled "$@"; then
        :
    elif "$python" -c 'import xdist' >/dev/null 2>&1; then
        args+=(-n "$workers" --dist loadfile)
    else
        echo "NOTE: pytest-xdist is not installed; running in one process"
    fi

    status=0
    "$python" -m pytest ${args[@]+"${args[@]}"} "$@" || status=$?
    if [ "$status" = 5 ]; then
        echo "ERROR: pytest ran no tests, although tests/ has test files. Check -k, -m and paths in PYTEST_ARGS, and the test file names; a routine run of a suite whose tests are all marked slow selects none (use make pytest-all)." >&2
    fi
    return "$status"
}

self_test() {
    local tmp stubs failures=0 out status self cwd find_cmd
    tmp="$(mktemp -d)"
    # shellcheck disable=SC2064  # expand $tmp now, while it is set
    trap "rm -rf '$tmp'" EXIT
    self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
    stubs="$tmp/bin"
    # Stub runs start in one of these projects: tests/ with a test file, tests/
    # with only a conftest.py (as in the template), and no tests/ at all.
    mkdir -p "$stubs" "$tmp/nopython" "$tmp/withtests/tests" "$tmp/conftestonly/tests" "$tmp/notests"
    touch "$tmp/withtests/tests/conftest.py" "$tmp/withtests/tests/test_a.py" \
        "$tmp/conftestonly/tests/conftest.py"
    cwd="$tmp/withtests"
    # A PATH without python3 that still has find.
    find_cmd="$(command -v find)"
    ln -s "$find_cmd" "$tmp/nopython/find"

    # A stub interpreter: `-c 'import X'` succeeds when X is in STUB_MODULES;
    # `-m pytest ...` records its arguments, one per line, and the thread
    # variables it was started with, and exits with STUB_EXIT (default 0).
    cat > "$stubs/stubpy" <<'EOF'
#!/bin/bash
if [ "$1" = -c ]; then
    mod="${2#import }"
    case " $STUB_MODULES " in *" $mod "*) exit 0 ;; esac
    exit 1
fi
shift 2
printf '%s\n' "$@" > "$STUB_LOG"
echo "${OPENBLAS_NUM_THREADS-unset} ${OMP_NUM_THREADS-unset} ${MKL_NUM_THREADS-unset}" > "$STUB_LOG.env"
exit "${STUB_EXIT:-0}"
EOF
    chmod +x "$stubs/stubpy"

    check() {  # check NAME CONDITION...
        local name="$1"
        shift
        if "$@"; then
            echo "  ok: $name"
        else
            echo "  FAIL: $name"
            failures=$((failures + 1))
        fi
    }
    # stub [ENV=value ...] -- [run args...]: run with the stub interpreter,
    # in the project $cwd.
    stub() {
        local envs=()
        while [ "$1" != -- ]; do envs+=("$1"); shift; done
        shift
        rm -f "$tmp/log"
        status=0
        out="$(cd "$cwd" && env -u OPENBLAS_NUM_THREADS -u OMP_NUM_THREADS -u MKL_NUM_THREADS -u PYTEST_ADDOPTS \
            PROJECT_PYTHON="$stubs/stubpy" STUB_LOG="$tmp/log" ${envs[@]+"${envs[@]}"} \
            bash "$self" "$@" 2>&1)" || status=$?
    }
    logged() { [ -f "$tmp/log" ] && [ "$(paste -sd' ' "$tmp/log")" = "$1" ]; }

    echo "Stub interpreter:"
    stub STUB_MODULES="pytest xdist" --
    check "routine run with xdist" logged "-m not slow -n 4 --dist loadfile"
    check "routine run exits 0" [ "$status" = 0 ]

    check "thread variables default to 1" [ "$(cat "$tmp/log.env")" = "1 1 1" ]

    stub STUB_MODULES="pytest xdist" OMP_NUM_THREADS=3 --
    check "a thread variable already set is kept" [ "$(cat "$tmp/log.env")" = "1 3 1" ]

    stub STUB_MODULES="pytest xdist" -- --all
    check "full run has no -m" logged "-n 4 --dist loadfile"

    stub STUB_MODULES="pytest" --
    check "no xdist: one process" logged "-m not slow"
    check "no xdist: says so" grep -q "NOTE: pytest-xdist is not installed" <<<"$out"

    stub STUB_MODULES="pytest" -- --all
    check "no xdist, full run: no arguments" logged ""

    stub STUB_MODULES="pytest xdist" PYTEST_WORKERS=2 --
    check "PYTEST_WORKERS=2" logged "-m not slow -n 2 --dist loadfile"
    stub STUB_MODULES="pytest xdist" PYTEST_WORKERS=auto --
    check "PYTEST_WORKERS=auto" logged "-m not slow -n auto --dist loadfile"
    stub STUB_MODULES="pytest xdist" PYTEST_WORKERS=0 --
    check "PYTEST_WORKERS=0: one process, no note" logged "-m not slow"
    check "PYTEST_WORKERS=0: no note" eval '! grep -q NOTE <<<"$out"'
    stub STUB_MODULES="pytest xdist" PYTEST_WORKERS=4x --
    check "bad PYTEST_WORKERS exits 2" [ "$status" = 2 ]
    check "bad PYTEST_WORKERS runs nothing" [ ! -f "$tmp/log" ]

    stub STUB_MODULES="pytest xdist" -- -k "a b" -m slow
    check "extra arguments come last" logged "-m not slow -n 4 --dist loadfile -k a b -m slow"

    stub STUB_MODULES="pytest xdist" -- -p no:xdist -x
    check "-p no:xdist: no xdist arguments" logged "-m not slow -p no:xdist -x"
    check "-p no:xdist: no note" eval '! grep -q NOTE <<<"$out"'
    stub STUB_MODULES="pytest xdist" -- --all -pno:xdist
    check "-pno:xdist: no xdist arguments" logged "-pno:xdist"
    stub STUB_MODULES="pytest xdist" PYTEST_ADDOPTS="-q -p no:xdist" --
    check "PYTEST_ADDOPTS -p no:xdist: no xdist arguments" logged "-m not slow"
    stub STUB_MODULES="pytest xdist" -- -p no:randomly
    check "-p no:other keeps xdist" logged "-m not slow -n 4 --dist loadfile -p no:randomly"

    stub STUB_MODULES="" --
    check "no pytest, test files: exit 1" [ "$status" = 1 ]
    check "no pytest, test files: ERROR line" grep -q "^ERROR: pytest is not installed" <<<"$out"
    check "no pytest, test files: pytest not run" [ ! -f "$tmp/log" ]

    stub STUB_MODULES="pytest" STUB_EXIT=5 --
    check "no tests collected, test files: exit 5" [ "$status" = 5 ]
    check "no tests collected, test files: ERROR line" grep -q "^ERROR: pytest ran no tests" <<<"$out"
    check "no tests collected, test files: no SKIP line" eval '! grep -q SKIP <<<"$out"'

    for cwd in "$tmp/conftestonly" "$tmp/notests"; do
        stub STUB_MODULES="" --
        check "no test files ($(basename "$cwd")), no pytest: exits 0" [ "$status" = 0 ]
        check "no test files ($(basename "$cwd")): SKIP line" grep -q "^SKIP: pytest (no test files in tests/" <<<"$out"
        stub STUB_MODULES="pytest xdist" --
        check "no test files ($(basename "$cwd")), pytest installed: SKIP, pytest not run" \
            eval '[ "$status" = 0 ] && [ ! -f "$tmp/log" ]'
    done
    cwd="$tmp/withtests"

    mkdir -p "$tmp/nested/tests/unit"
    touch "$tmp/nested/tests/unit/parser_test.py"
    cwd="$tmp/nested"
    stub STUB_MODULES="" --
    check "a nested *_test.py counts as a test file" [ "$status" = 1 ]
    cwd="$tmp/withtests"

    stub STUB_MODULES="pytest" STUB_EXIT=1 --
    check "failing tests: exit 1" [ "$status" = 1 ]
    stub STUB_MODULES="pytest" STUB_EXIT=2 --
    check "interrupted run: exit 2" [ "$status" = 2 ]

    stub PROJECT_PYTHON="$tmp/missing-python" --
    check "missing PROJECT_PYTHON: exit 1" [ "$status" = 1 ]
    check "missing PROJECT_PYTHON: ERROR line" grep -q "^ERROR: PROJECT_PYTHON is set but not found" <<<"$out"

    status=0
    out="$(cd "$tmp/withtests" && env -u PROJECT_PYTHON PATH="$tmp/nopython" "$BASH" "$self" 2>&1)" || status=$?
    check "no python3 on PATH, test files: exit 1" [ "$status" = 1 ]
    check "no python3 on PATH, test files: ERROR line" grep -q "^ERROR: python3 is not found" <<<"$out"
    status=0
    out="$(cd "$tmp/conftestonly" && env -u PROJECT_PYTHON PATH="$tmp/nopython" "$BASH" "$self" 2>&1)" || status=$?
    check "no python3 on PATH, no test files: exits 0" [ "$status" = 0 ]
    check "no python3 on PATH, no test files: SKIP line" grep -q "^SKIP: pytest (no test files" <<<"$out"

    # A real run of tests/conftest.py and pytest.ini, when python3 has pytest.
    local repo py=python3 conftest ini
    repo="$(cd "$(dirname "$0")/.." && pwd)"
    conftest="$repo/tests/conftest.py"
    ini="$repo/pytest.ini"
    [ -n "${PROJECT_PYTHON:-}" ] && py="$PROJECT_PYTHON"
    echo "Real pytest:"
    if ! command -v "$py" >/dev/null 2>&1 || ! "$py" -c 'import pytest' >/dev/null 2>&1; then
        echo "  SKIP: real pytest run ($py has no pytest)"
    elif [ ! -f "$conftest" ] || [ ! -f "$ini" ]; then
        echo "  FAIL: tests/conftest.py or pytest.ini is missing"
        failures=$((failures + 1))
    else
        local proj="$tmp/proj"
        mkdir -p "$proj/tests"
        cp "$conftest" "$proj/tests/conftest.py"
        cp "$ini" "$proj/pytest.ini"
        # A plugin that -p loads before tests/conftest.py records the thread
        # variables, as a library imported by such a plugin would see them.
        cat > "$proj/early_plugin.py" <<'EOF'
import os

NAMES = ("OPENBLAS_NUM_THREADS", "OMP_NUM_THREADS", "MKL_NUM_THREADS")
EARLY = {name: os.environ.get(name) for name in NAMES}
EOF
        cat > "$proj/tests/test_fixture.py" <<'EOF'
import os

import pytest
from early_plugin import EARLY, NAMES


def test_threads():
    for name in NAMES:
        assert os.environ[name] == os.environ.get("EXPECT_" + name, "1")


def test_threads_before_conftest():
    for name in NAMES:
        assert EARLY[name] == os.environ.get("EXPECT_" + name, "1")


@pytest.mark.slow
def test_slow():
    pass
EOF
        real() {  # real [ENV=value ...] -- [run args...]
            local envs=()
            while [ "$1" != -- ]; do envs+=("$1"); shift; done
            shift
            status=0
            out="$(cd "$proj" && env -u OPENBLAS_NUM_THREADS -u OMP_NUM_THREADS -u MKL_NUM_THREADS \
                -u PYTEST_ADDOPTS PYTHONPATH="$proj" \
                PROJECT_PYTHON="$py" PYTEST_WORKERS=0 ${envs[@]+"${envs[@]}"} \
                bash "$repo/scripts/run_pytest.sh" "$@" -p early_plugin -p no:cacheprovider -W error::pytest.PytestUnknownMarkWarning 2>&1)" || status=$?
        }
        real --
        check "routine run passes" [ "$status" = 0 ]
        check "routine run deselects the slow test" grep -q "2 passed, 1 deselected" <<<"$out"
        real -- --all
        check "full run runs all tests" grep -q "3 passed" <<<"$out"
        real OMP_NUM_THREADS=3 EXPECT_OMP_NUM_THREADS=3 -- --all
        check "a thread variable already set is kept" [ "$status" = 0 ]
        real OMP_NUM_THREADS=3 -- --all
        check "negative control: a wrong expectation fails" [ "$status" = 1 ]
        if "$py" -c 'import xdist' >/dev/null 2>&1; then
            real PYTEST_WORKERS=2 --
            # xdist does not report deselected tests in its summary line.
            check "two xdist workers, routine run" grep -q "= 2 passed in" <<<"$out"
            real PYTEST_WORKERS=2 -- --all
            check "two xdist workers, full run" grep -q "3 passed" <<<"$out"
            real PYTEST_WORKERS=2 -- --all -p no:xdist
            check "-p no:xdist with PYTEST_WORKERS=2 runs in one process" \
                eval '[ "$status" = 0 ] && grep -q "3 passed" <<<"$out"'
        else
            echo "  SKIP: xdist runs ($py has no pytest-xdist)"
        fi
        real -- -k no_such_test
        check "a -k that selects nothing: exit 5" eval '[ "$status" = 5 ] && grep -q "^ERROR: pytest ran no tests" <<<"$out"'
        rm "$proj/tests/test_fixture.py"
        real --
        check "no test files: SKIP and exit 0" eval '[ "$status" = 0 ] && grep -q "^SKIP: pytest (no test files" <<<"$out"'
    fi

    if [ "$failures" = 0 ]; then
        echo "OK: run_pytest.sh self-test passed"
    else
        echo "FAIL: $failures run_pytest.sh self-test check(s) failed"
        return 1
    fi
}

case "${1:-}" in
    -h|--help) usage ;;
    --self-test) self_test ;;
    *) run "$@" ;;
esac

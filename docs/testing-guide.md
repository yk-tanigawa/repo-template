# Testing Guide

Use this document for coding projects, websites, rendered documents, scripts, data-processing workflows, and other projects where changes can be checked by executable commands.

## Core Principle

Prefer test-driven or test-aware development. Before changing behavior, identify what should work, what should fail, and how the repository can verify the difference.

When practical, write or update tests before implementation. For existing code without tests, first add a characterization test that captures current expected behavior, then make the smallest code change that satisfies the new expectation.

## Testing Scenarios

Work with the human maintainer to identify meaningful scenarios. Useful categories include:

- Positive controls: ordinary inputs that should succeed.
- Negative controls: invalid inputs that should fail clearly.
- Edge cases: empty inputs, missing fields, boundary values, unusual but valid inputs, and duplicated records.
- Regression cases: examples that previously failed or are easy to break.
- Integration paths: behavior that crosses files, modules, services, or rendering steps.
- User-facing checks: pages, commands, outputs, or files that a user is expected to inspect.

Avoid testing only the implementation detail. Test the behavior that matters to the project.

## Makefile Expectations

Expose testing through `make` whenever practical.

Recommended targets:

- `make test` for the primary automated test suite.
- `make lint` for static checks. The template's `make lint` runs shellcheck and ruff and skips a tool that is not installed; see "Lint" in `docs/local-development.md`.
- `make build` for build, render, or packaging checks.
- `make dev` for local preview when visual inspection is needed.

Even small coding projects benefit from a `make test` target. If there is no test suite yet, the target can run the smallest meaningful check or explain what still needs to be configured.

For Python projects, the template ships a pytest starter: `make pytest` for the routine run, `make pytest-all` for the full run, and `tests/conftest.py`. `make test` runs `make pytest`. See "Keeping the Test Suite Fast" below.

## Keeping the Test Suite Fast

A test suite that takes minutes gets run less often, and then it catches problems later. Suites grow slow through tests that run data generators, render documents, or read many data files. The patterns below keep the routine run short while keeping a full run available. In one adopting project, they brought the routine run from minutes to well under a minute.

Patterns 1, 3, and 4 are built into the template's pytest starter. Patterns 2 and 5 are documented here as designs only, because each project has to declare which inputs every test file reads, and that map is specific to the project. Build them when a project's suite is slow enough to need them.

### The Starter

| Command | What it runs |
| --- | --- |
| `make pytest` | The routine run: `pytest -m "not slow"`, in parallel when `pytest-xdist` is installed |
| `make pytest-all` | The full run: every test, including those marked slow |
| `make check-pytest` | The self-test of `scripts/run_pytest.sh` |

Both runs go through `scripts/run_pytest.sh`, which runs `<python> -m pytest` with `PROJECT_PYTHON` from `.env.local`, or `python3` when it is unset. Add `pytest` and `pytest-xdist` to the project's dependencies (see "Software and Package Setup" in `docs/local-development.md`). `pytest-xdist` is optional. Without it, the runs use one process and print a `NOTE` line.

The script skips with a `SKIP` line and exits 0 only when `tests/` holds no test file, that is no file named `test_*.py` or `*_test.py`, pytest's default patterns, in `tests/` or a subdirectory. This lets `make test` call `make pytest` on any machine in a project with no tests yet, such as the template itself, whose `tests/` holds only `conftest.py`. Once `tests/` has a test file, a missing `python3` or pytest is an error, and so is a run in which pytest ran no tests (its exit code 5), for example after a `-k` that matches nothing, a routine run of a suite whose tests are all marked slow, or test files that pytest no longer collects. If the project sets `python_files` in `pytest.ini`, list the same patterns in `TEST_FILE_PATTERNS` in `scripts/run_pytest.sh`.

`pytest.ini` sets `testpaths = tests`, so pytest collects from `tests/` and a bare `pytest` at the repository root does not walk the `_data/` and `_repos/` links. Extra arguments go through `PYTEST_ARGS`, such as `make pytest PYTEST_ARGS='-k parser -x'`. They come after the starter's own arguments, so a `-m` there replaces the routine `-m "not slow"`.

### 1. A Routine Run and a Full Run

Mark tests that are slow and rarely break with `@pytest.mark.slow`, for example a determinism check that reruns a slow generator. `make pytest`, the run to use while editing, passes `-m "not slow"`, which deselects them. `make pytest-all` runs everything with no shortcuts. Run it before a merge or a release.

`tests/conftest.py` registers the `slow` marker with `config.addinivalue_line("markers", ...)` in `pytest_configure`, so pytest does not warn about an unregistered mark and `pytest --markers` lists it.

The trade-off is that a slow test can break unnoticed between full runs. Keep the slow set small, and say in the project's testing doc when `make pytest-all` must run.

### 2. Skip Test Files Whose Inputs Have Not Changed

This pattern is a design, not template code. A small pytest plugin skips a test file during the routine run when everything the file depends on is unchanged since it last passed.

- **Input map.** Each test file declares the paths it depends on as globs in a small map, such as `tests/test_inputs.toml`. The map lists shared inputs (the conftest, the map itself, `scripts/**`, the `Makefile`, the dependency file), the file's own inputs, and the test file itself.
- **Cache key.** The plugin hashes the content of every tracked or untracked-but-not-ignored file that matches, plus the interpreter path, a hash of the installed packages, the versions of outside tools the tests call, the project's environment variables, and the `-m` expression. If the same test file passed with the same key recently, for example within 24 hours, the routine run does not collect it.
- **When to record a pass.** Record a pass only when every test in the file passed. Never record one after an interrupted run, after a run with `-x`, `-k`, `--lf`, or `--deselect`, or when the file's inputs changed during the run.
- **Unlisted files run.** A test file with no entry in the map always runs. Listing too many inputs only costs a rerun. Listing too few can skip a test that should run, so err on the side of more.
- **Where the cache lives.** Keep it under the git common directory (`git rev-parse --git-common-dir`), so all worktrees share it and it is never tracked. Expire old entries.
- **Forcing a run.** Offer a selector that runs a group regardless of the cache, such as `make pytest GROUP=a,b`.
- **Summary.** At the end, print which files were skipped as unchanged, and how many ran and were recorded.

The trade-off is the map's upkeep: a missing input can hide a failure until the next full run. `make pytest-all` should never use the cache.

A tool such as `pytest-testmon` selects tests by the Python code they executed. That misses tests whose real inputs are data or Markdown files, or code run in subprocesses. Declared globs are also easier to read and review.

### 3. Run in Parallel, One File per Worker

With `pytest-xdist` installed, the starter adds `-n $(PYTEST_WORKERS) --dist loadfile`. `PYTEST_WORKERS` defaults to 4 and can be set in `.env.local` or on the command line. It takes a whole number, `auto` (one worker per physical CPU core), or `logical` (one per logical core). `PYTEST_WORKERS=0` runs in one process, which is the plain way to run without xdist, for example to debug with `--pdb`: `make pytest PYTEST_WORKERS=0 PYTEST_ARGS='--pdb'`. When the arguments or `PYTEST_ADDOPTS` turn xdist off with `-p no:xdist`, the starter also leaves out `-n` and `--dist`.

`--dist loadfile` guarantees that all tests in a file run in the same worker. A module-scoped fixture is then built once per file. With the default `--dist load`, xdist sends each test to any free worker, so an expensive module-scoped fixture can be built again on several workers. `--dist loadscope` groups tests by module for test functions and by class for test methods. In one adopting project, an uncached routine run took 18 s with `loadfile`, 21 s with `loadscope`, and 44 s with `load`.

The trade-offs: each worker is a separate process that collects and runs its own share of the tests, so a session-scoped fixture runs once in every worker that needs it. A file with many slow tests cannot be split across workers. Tests that write to a shared path must use `tmp_path` or another per-test location.

### 4. One Math-Library Thread per Process

OpenBLAS, MKL, and OpenMP code can each start many threads. With four xdist workers, or a test that starts several subprocesses, each process starts its own threads and they compete for the cores. `scripts/run_pytest.sh` exports `OPENBLAS_NUM_THREADS`, `OMP_NUM_THREADS`, and `MKL_NUM_THREADS` as `1` before it starts Python, and `tests/conftest.py` sets them the same way for a bare `pytest`. Both keep a value the environment already sets.

- OpenBLAS reads `OPENBLAS_NUM_THREADS`, or `OMP_NUM_THREADS` when it is built with OpenMP, at startup.
- MKL reads `MKL_NUM_THREADS` and `OMP_NUM_THREADS` at its first call, and its own variable takes precedence.
- `OMP_NUM_THREADS` sets the thread count for OpenMP parallel regions in any OpenMP code.

Because the libraries read the variables when they start, the variables must be set before the library loads. pytest loads installed plugins before `tests/conftest.py`, and some plugins import a math library when they load: pytest-randomly, for example, imports numpy if it is installed, and numpy loads OpenBLAS. That is why `make pytest` sets the variables before Python starts. A bare `pytest` relies on the conftest, which pytest loads before it collects the test modules, so a library that a test module imports sees the setting, and subprocesses inherit it, but a library a plugin loaded earlier does not. For a bare `pytest`, set the variables in the shell. In one adopting project, two concurrent runs of a numerical generator took 43 s with default threads and 9 s with one thread each, and the full suite went from 53 s to 31 s.

The trade-off: a single test that does heavy linear algebra runs slower with one thread. To give it more, set the variable in the environment, such as `OMP_NUM_THREADS=4 make pytest`, or use `threadpoolctl` inside that test.

### 5. A Test-Pass Stamp for Release Steps

This pattern is a design, not template code. It lets a publish or deploy step skip a full run that just passed on the same tree.

Run pytest through a small wrapper. When a run passes from a clean working tree, the wrapper records a stamp in the git common directory: the tree hash, the interpreter, a hash of the installed packages, the outside tool versions, and whether it was a full or routine run. A publish or deploy target skips its own full run only for a recent full pass of the same tree, for example within 24 hours. A routine pass never counts, and the test targets themselves always run the tests.

The trade-off: the stamp trusts that nothing outside the recorded fields changed, such as external data. Keep the window short, and run the full suite when in doubt.

### References

- pytest: [How to mark test functions](https://docs.pytest.org/en/stable/how-to/mark.html), [Working with custom markers](https://docs.pytest.org/en/stable/example/markers.html), [Plugin discovery order](https://docs.pytest.org/en/stable/how-to/writing_plugins.html), [Exit codes](https://docs.pytest.org/en/stable/reference/exit-codes.html), [Configuration](https://docs.pytest.org/en/stable/reference/customize.html).
- pytest-xdist: [Running tests across multiple CPUs](https://pytest-xdist.readthedocs.io/en/stable/distribution.html), [How-tos](https://pytest-xdist.readthedocs.io/en/stable/how-to.html).
- OpenBLAS: [Runtime variables](http://www.openmathlib.org/OpenBLAS/docs/runtime_variables/).
- oneMKL: [Techniques to Set the Number of Threads](https://www.intel.com/content/www/us/en/docs/onemkl/developer-guide-linux/2025-0/techniques-to-set-the-number-of-threads.html).
- OpenMP: [OMP_NUM_THREADS](https://www.openmp.org/spec-html/5.0/openmpse50.html).

## Website and Documentation Projects

For websites, the minimum validation is a successful build with `make build`. When practical, add checks for broken links, missing assets, route generation, or rendered page smoke tests.

For Markdown-only documentation changes, automated tests may be unnecessary. Still check relative paths, links, headings, placeholders, and consistency with `README.md`, `AGENTS.md`, and `docs/`.

For rendered documents, notebooks, or reports, run the relevant render command through `make build` or a project-specific target.

## Project-Specific Testing Docs

Create `docs/testing.md` or another focused project-specific doc when testing has durable conventions.

Document:

- what `make test`, `make lint`, and `make build` run
- required local setup or fixtures
- positive and negative control examples
- slow tests and how to skip or run them
- external services, data roots, or credentials
- expected artifacts and where they appear
- what must pass before a pull request or release

If a testing scenario is unclear, ask the human maintainer before inventing requirements.

## Handoff Checklist

When finishing coding work, report:

- tests added or updated
- positive, negative, and edge cases covered
- `make` targets run
- any skipped validation and why
- remaining test gaps or scenarios needing human judgment

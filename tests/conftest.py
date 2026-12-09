"""Shared pytest setup for tests/. See "Keeping the Test Suite Fast" in docs/testing-guide.md."""

import os

# Math libraries such as OpenBLAS, OpenMP code and MKL read these variables
# when they start, and may otherwise start one thread per core in every
# pytest-xdist worker and every subprocess a test runs. One thread each keeps
# them from competing for the cores. A value already in the environment wins.
# This module is imported before the test modules, so the setting applies to
# libraries the tests import, and subprocesses inherit it. It comes too late
# for a library that a plugin imports first, such as numpy from pytest-randomly,
# so scripts/run_pytest.sh also sets them before Python starts; this copy
# covers a bare `pytest`.
for _name in ("OPENBLAS_NUM_THREADS", "OMP_NUM_THREADS", "MKL_NUM_THREADS"):
    os.environ.setdefault(_name, "1")


def pytest_configure(config):
    config.addinivalue_line(
        "markers",
        "slow: a slow test, skipped by `make pytest` and run by `make pytest-all`",
    )

"""Shared podman/psql runner for knowledge-db tests and probes.

Stdlib only. Every subprocess call carries an explicit timeout; the container
readiness wait is bounded (<= 6 tries, 5 s apart).
"""

from __future__ import annotations

import subprocess
import time
from pathlib import Path

CONTAINER = "kb115-test"
IMAGE = "docker.io/pgvector/pgvector:pg17"
HOST_PORT = "127.0.0.1:55432"
DB = "kb"
USER = "postgres"

TESTS_DIR = Path(__file__).resolve().parent
ROOT = TESTS_DIR.parent


def run(cmd: list[str], *, input_text: str | None = None, timeout: int = 60) -> subprocess.CompletedProcess:
    return subprocess.run(
        cmd,
        input=input_text,
        text=True,
        capture_output=True,
        timeout=timeout,
    )


def ensure_container(log=print) -> None:
    """Start the kb115-test container if needed and wait until ready."""
    exists = run(["podman", "container", "exists", CONTAINER], timeout=20)
    if exists.returncode == 0:
        insp = run(["podman", "inspect", "-f", "{{.State.Running}}", CONTAINER], timeout=20)
        if insp.stdout.strip() != "true":
            log(f"[podman] starting existing container {CONTAINER}")
            r = run(["podman", "start", CONTAINER], timeout=60)
            if r.returncode != 0:
                raise RuntimeError(f"podman start failed: {r.stderr.strip()}")
    else:
        log(f"[podman] creating container {CONTAINER} ({IMAGE}) on {HOST_PORT}")
        r = run(
            [
                "podman", "run", "-d", "--name", CONTAINER,
                "-e", "POSTGRES_PASSWORD=test",
                "-p", f"{HOST_PORT}:5432",
                IMAGE,
            ],
            timeout=120,
        )
        if r.returncode != 0:
            raise RuntimeError(f"podman run failed: {r.stderr.strip()}")

    ready = False
    for attempt in range(1, 7):  # bounded: <= 6 tries, 5 s apart
        r = run(["podman", "exec", CONTAINER, "pg_isready", "-U", USER], timeout=15)
        if r.returncode == 0:
            ready = True
            log(f"[podman] pg_isready OK on attempt {attempt}: {r.stdout.strip()}")
            break
        log(f"[podman] not ready (attempt {attempt}/6): {r.stdout.strip()} {r.stderr.strip()}".strip())
        time.sleep(5)
    if not ready:
        raise RuntimeError("kb115-test never became ready (bounded wait exhausted)")

    # create the test database if missing
    r = psql("SELECT 1 FROM pg_database WHERE datname='%s'" % DB, db="postgres", timeout=30)
    if "1" not in r.splitlines():
        psql(f"CREATE DATABASE {DB}", db="postgres", timeout=30)
        log(f"[psql] database {DB} created")


def psql(sql: str, *, db: str = DB, timeout: int = 60, tuples_only: bool = False) -> str:
    """Run SQL through psql inside the container, fail loudly on error."""
    flags = ["-tA", "-F", "|"] if tuples_only else ["-q"]
    r = run(
        [
            "podman", "exec", "-i", CONTAINER,
            "psql", "-U", USER, "-d", db,
            "-X", *flags, "-v", "ON_ERROR_STOP=1", "-P", "pager=off",
            "-f", "-",
        ],
        input_text=sql,
        timeout=timeout,
    )
    if r.returncode != 0:
        raise RuntimeError(f"psql failed (rc={r.returncode}):\n{r.stderr}\n--- sql ---\n{sql[:2000]}")
    return r.stdout


def psql_file(path: Path, *, db: str = DB, timeout: int = 120) -> str:
    return psql(path.read_text(), db=db, timeout=timeout)


def apply_fixture_and_migration() -> list[str]:
    """Apply fixture schema, seed corpus and migration SQL. Returns log lines."""
    logs = []
    for rel in ("tests/fixture-schema.sql", "tests/seed.sql"):
        p = ROOT / rel
        psql_file(p)
        logs.append(f"applied {rel}")
    mig = ROOT / "migrations" / "001_kb_search_kb_related.sql"
    if mig.exists():
        psql_file(mig)
        logs.append(f"applied {mig.relative_to(ROOT)}")
    return logs

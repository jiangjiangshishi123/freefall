"""Inspect the CLI's unfinished queue without running a task or creating a store."""

from __future__ import annotations

import sqlite3
import stat
import time
from contextlib import closing
from pathlib import Path

from ..safety.acting import acting


def _existing(path: Path, *, update: bool = False) -> sqlite3.Connection | None:
    try:
        info = path.stat()
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode):
        raise OSError("not a task database")
    # TaskStore's normal constructor initializes the schema. A list or close
    # must never create a database, even if it disappears after stat().
    mode = "rw" if update else "ro"
    return sqlite3.connect(f"{path.absolute().as_uri()}?mode={mode}", uri=True, timeout=0.25)


def unfinished(path: Path, *, titles: bool = False) -> list[str]:
    db = _existing(path)
    if db is None:
        return []
    with closing(db):
        # The title is a user request, possibly multiline. Do not even read it
        # by default. repr escapes line breaks, terminal controls and bidi marks.
        fields = "id, status, title" if titles else "id, status"
        rows = db.execute(f"SELECT {fields} FROM tasks WHERE status IN ('active','queued') ORDER BY id")
        return [f"#{r[0]} [{r[1]}]" + (f" {r[2]!r}" if titles else "") for r in rows]


def close_queued(path: Path, task_id: int) -> bool:
    db = _existing(path, update=True)
    if db is None:
        return False
    with closing(db), acting(), db:
        # Checking the status in the UPDATE protects a task that was resumed
        # after the user listed the queue. The history record commits with it.
        now = time.time()
        result = db.execute("UPDATE tasks SET status='done', updated=? WHERE id=? AND status='queued'", (now, task_id))
        if result.rowcount != 1:
            return False
        db.execute(
            "INSERT INTO history (task_id, session, kind, text, created) VALUES (?, '', 'task_closed', ?, ?)",
            (task_id, "closed by user", now),
        )
    return True

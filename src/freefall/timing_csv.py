"""A read-only CSV of the per-action clocks, with no free-text fields."""

from __future__ import annotations

import csv
import io
import stat
from collections.abc import Iterable
from pathlib import Path
from typing import Any

from .clock import ActionTiming
from .telemetry import RunRecordError, iter_run

METRICS = ("observation", "transport", "inference", "line", "dispatch", "app_response", "feedback", "total")
MARKS = (
    "frame_t",
    "request_t",
    "headers_t",
    "line_start_t",
    "line_done_t",
    "dispatched_t",
    "app_response_t",
    "feedback_t",
)
MODES = {"dry-run", "guide", "background", "drive", "live"}
OUTCOMES = {
    "done",
    "asked",
    "stopped",
    "timeout",
    "error",
    "stuck",
    "max_turns",
    "unverified",
    "unchecked",
    "no_change",
}
SKIPPED = {"[skipped repeat]": "repeat_skipped", "[denied]": "denied", "[interrupted]": "interrupted"}
MAX_ROWS = 100_000
MAX_BYTES = 64 * 1024 * 1024


class TimingExportError(ValueError):
    """An export error with a constant, user-facing message."""


def _label(value, allowed: set[str]) -> str:
    return value if isinstance(value, str) and value in allowed else "unknown"


def _counter(value, *, minimum=0) -> int:
    if not (type(value) is int and minimum <= value < 2**63):
        raise TimingExportError("Invalid task, turn or command number.")
    return value


def _kind(event: dict) -> str:
    extra = event.get("extra")
    if isinstance(extra, dict):
        if extra.get("repeat_skipped") is True:
            return "repeat_skipped"
        if extra.get("verdict") == "deny":
            return "denied"
        if extra.get("skipped") == "interrupted":
            return "interrupted"
    # Timing-only logs replace command text with one of these fixed labels.
    command = event.get("command")
    if isinstance(command, str) and command in SKIPPED:
        return SKIPPED[command]
    return "recorded"


def _timing(event: dict) -> tuple:
    turn = _counter(event.get("turn"))
    index = _counter(event.get("index"))
    kind = _kind(event)
    marks = {key: event.get(key) for key in MARKS}
    for value in marks.values():
        if value is not None and not (type(value) in (int, float) and -1e12 <= value <= 1e12):
            raise TimingExportError("Invalid clock mark in a timing record.")
    # A refusal can have its own timestamp. It measures no dispatch.
    if kind != "recorded":
        marks.update(dispatched_t=None, app_response_t=None, feedback_t=None)
    # Recompute from the actual marks. Never copy an arbitrary clocks object.
    clocks = ActionTiming(turn, index, "", **marks).clocks()
    return turn, index, kind, *("" if clocks[k] is None else f"{clocks[k]:.1f}" for k in METRICS)


def _rows(events: Iterable[dict[str, Any]]) -> str:
    # Buffer fixed columns so a corrupt later record cannot leave a successful-looking
    # prefix on stdout. Keep only numeric fields and fixed labels for the open segment.
    output = io.StringIO(newline="")
    writer = csv.writer(output, lineterminator="\n")
    writer.writerow(
        ("row", "segment", "task_index", "mode", "outcome", "turn", "index", "kind", *(f"{m}_ms" for m in METRICS))
    )
    pending: list[tuple] = []
    row = segment = starts = 0
    marker = task_id = None
    mode = "unknown"

    def finish(outcome: str) -> None:
        nonlocal segment, row
        if pending:
            segment += 1
            for timing in pending:
                row += 1
                writer.writerow((row, segment, marker, mode, outcome, *timing))
            pending.clear()

    for event in events:
        kind = event["type"]
        if kind in ("session", "task_start"):
            finish("no_end")
            marker = task_id = None
            mode = "unknown"
            if kind == "session":
                continue
            starts += 1
            marker = starts
            mode = _label(event.get("mode"), MODES)
        if kind not in ("task_start", "timing", "run_done"):
            continue
        if "task_id" in event:
            identity = _counter(event["task_id"], minimum=1)
            if task_id is not None and task_id != identity:
                raise TimingExportError("Conflicting task IDs in one timing segment.")
            task_id = identity
        if kind == "timing":
            if row + len(pending) >= MAX_ROWS:
                raise TimingExportError("Too many timing rows for one export.")
            pending.append(_timing(event))
        elif kind == "run_done":
            finish(_label(event.get("status"), OUTCOMES))
            marker = task_id = None
            mode = "unknown"
    finish("no_end")
    if not row:
        raise TimingExportError("No timing records in this log.")
    return output.getvalue()


def export(path: Path) -> str:
    """Export one existing recording. A partial final write invalidates the whole CSV."""
    try:
        before = path.lstat()
        if not stat.S_ISREG(before.st_mode):
            raise TimingExportError("Choose a regular JSONL file.")
        if before.st_size > MAX_BYTES:
            raise TimingExportError("Log exceeds the 64 MiB export limit.")
        result = _rows(iter_run(path))
        after = path.lstat()
        if (before.st_ino, before.st_size, before.st_mtime_ns) != (after.st_ino, after.st_size, after.st_mtime_ns):
            raise TimingExportError("The log changed during export. Retry after recording stops.")
        return result
    except TimingExportError:
        raise
    except RunRecordError as exc:
        raise TimingExportError(f"Invalid or incomplete JSONL record ({exc}).") from None
    except (ValueError, RecursionError, OSError):
        raise TimingExportError("Cannot read the timing log.") from None

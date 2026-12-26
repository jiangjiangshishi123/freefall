"""Select explicitly marked tasks from one local session log."""

from __future__ import annotations

from collections.abc import Iterable
from dataclasses import dataclass, field
from typing import Any

from .clock import ActionTiming, timing_header

MODES = {"dry-run", "guide", "background", "drive", "live"}
OUTCOMES = {"done", "asked", "stopped", "error", "timeout", "max_turns", "stuck", "unverified"}


class TaskSelectionError(ValueError):
    pass


def _id(value: Any) -> int | None:
    # bool and float can compare equal to a real task ID.
    return value if type(value) is int and 0 < value < 2**63 else None


def _known(value: Any, choices: set[str]) -> str:
    return value if isinstance(value, str) and value in choices else "?"


@dataclass
class ReplayRows:
    """Keep printable rows only. A bad later record must still suppress all output."""

    lines: list[str] = field(default_factory=list)
    timings: list[str] = field(default_factory=list)

    def add(self, event: dict[str, Any]) -> None:
        kind = event["type"]
        if kind == "session":
            self.lines.append(
                f"session: provider={event.get('provider')} decider={event.get('decider')} live={event.get('live')}"
            )
        elif kind == "turn":
            self.lines.append(f"[{event['t']:7.3f}] turn {event['turn']} frame #{event['frame_seq']}")
        elif kind == "turn_done":
            self.lines.extend(f"           | {line}" for line in (event.get("text") or "").splitlines() if line.strip())
        elif kind == "timing":
            self.timings.append(
                ActionTiming(**{k: event.get(k) for k in ActionTiming.__dataclass_fields__}).table_row()
            )
        elif kind == "run_done":
            self.lines.append(f"[{event['t']:7.3f}] {event['status']}: {event.get('summary', '')}")

    def flush_timings(self) -> None:
        if self.timings:
            self.lines.append("\n" + timing_header())
            self.lines.extend(self.timings)
            self.timings.clear()


@dataclass
class RecordedTask:
    index: int
    task_id: int | None
    mode: str
    status: str = "incomplete"
    output: ReplayRows = field(default_factory=ReplayRows)

    @classmethod
    def start(cls, index: int, event: dict[str, Any]) -> RecordedTask:
        return cls(index, _id(event.get("task_id")), _known(event.get("mode"), MODES))

    def heading(self) -> str:
        return f"index={self.index} task_id={self.task_id or '?'} mode={self.mode}"


def select_tasks(events: Iterable[dict[str, Any]], task_id: int | None, task_index: int | None) -> list[RecordedTask]:
    """With no selector, list metadata only. Keep details for one attempt at most.

    Re-activating a task repeats its ID, so an ID lookup must read through
    the end before printing anything. An index can stop at its first boundary.
    """
    listing = task_id is None and task_index is None
    matches: list[RecordedTask] = []
    current = None
    index = 0
    for event in events:
        kind = event["type"]
        if kind in ("session", "task_start"):
            # A crash or cancellation can leave a task without run_done.
            # Even a task_start missing its ID ends the previous attempt.
            if current is not None and task_index is not None:
                break
            current = None
            if kind == "session":
                continue
            index += 1
            if task_index is not None and index != task_index:
                continue
            task = RecordedTask.start(index, event)
            if task_id is not None:
                if task_id != task.task_id:
                    continue
                if matches:
                    raise TaskSelectionError("task ID occurs more than once. Use --list-tasks and --task-index.")
            current = task
            matches.append(current)
        elif current is not None:
            if "task_id" in event and (current.task_id is None or _id(event["task_id"]) != current.task_id):
                continue
            if not listing and kind in {"turn", "turn_done", "timing", "run_done"}:
                current.output.add(event)
            if kind == "run_done":
                current.status = _known(event.get("status"), OUTCOMES)
                current = None
                if task_index is not None:
                    break
    if not index:
        raise TaskSelectionError("no task_start markers in this log. Replay without a task option to see the full log.")
    if not matches:
        raise TaskSelectionError("task not found in this log. Use --list-tasks to see the recorded attempts.")
    return matches

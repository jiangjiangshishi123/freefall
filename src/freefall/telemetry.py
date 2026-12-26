"""Local-only JSONL log of timings and events. Nothing ever leaves the machine.

One file per session under `runs/`. Each line is a JSON object with `t`
(session seconds), `type` and fields. Frames are not stored, only their
sizes and timestamps. Typed text is never stored: every string goes through
typed_text.scrub, which keeps only its length and a kind
(`[typed 12 chars: password]`). Normal logs still hold what you asked, what
the model said and the names of what it acted on. Timing-only session logs
keep fixed labels and measurements instead. Both kinds stay owner-only.
"""

from __future__ import annotations

import json
import os
import time
import uuid
from codecs import BOM_UTF8
from collections.abc import Iterator
from pathlib import Path
from typing import Any

from .clock import SessionClock
from .redact import redact_value
from .typed_text import scrub, scrub_obj
from .private_dir import make_private_dir


class Telemetry:
    def __init__(
        self,
        runs_dir: str | Path,
        clock: SessionClock,
        session_id: str | None = None,
        enabled: bool = True,
        *,
        timings_only: bool = False,
    ):
        self.clock = clock
        self.timings_only = timings_only
        self.session_id = session_id or time.strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:6]
        self.enabled = enabled
        self.path: Path | None = None
        self._fh = None
        if enabled:
            d = Path(runs_dir)
            # Requests and model replies land here: a new runs dir and every log are owner-only.
            # An existing dir keeps the mode its owner gave it.
            make_private_dir(d)
            # Never append reduced records to an existing full transcript.
            name = "timing-" + uuid.uuid4().hex if timings_only else self.session_id
            self.path = d / f"{name}.jsonl"
            mode = os.O_EXCL if timings_only else os.O_APPEND
            fd = os.open(self.path, os.O_CREAT | mode | os.O_WRONLY, 0o600)
            self._fh = os.fdopen(fd, "a", encoding="utf-8")

    def event(self, type_: str, **fields: Any) -> None:
        if not self._fh:
            return
        if self.timings_only:
            from .timing_log import timing_fields

            selected = timing_fields(type_, fields)
            if selected is None:
                return
        else:
            selected = scrub_obj(fields)
        rec = {"t": round(self.clock.now(), 4), "type": type_, **selected}
        # default: an object (a parsed line) is written as its scrubbed str().
        # Backstop: no key reaches runs/, whatever a caller put in any field.
        # Each string is scrubbed (round-tripped through JSON first, so objects
        # are covered), and the line stays valid JSON.
        rec = redact_value(json.loads(json.dumps(rec, default=lambda o: scrub(str(o)))))
        self._fh.write(json.dumps(rec) + "\n")
        self._fh.flush()

    def close(self) -> None:
        if self._fh:
            self._fh.close()
            self._fh = None


class RunRecordError(ValueError):
    def __init__(self, line: int, message: str, *, unterminated: bool = False) -> None:
        super().__init__(f"line {line}: {message}")
        self.unterminated = unterminated


def iter_run(path: str | Path) -> Iterator[dict[str, Any]]:
    """Read events in order, identifying a possibly interrupted final write."""
    path = Path(path)
    if path.exists() and not path.is_file():
        # A device such as /dev/zero, or a FIFO: reading it never ends, so it
        # is not a run log. Reported like any other unreadable record.
        raise RunRecordError(0, "not a regular file")
    with path.open("rb") as fh:
        for lineno, row in enumerate(fh, 1):
            # Windows PowerShell may prepend a BOM to the file, never to each record.
            if lineno == 1:
                row = row.removeprefix(BOM_UTF8)
            if not row.strip():
                continue
            unterminated = not row.endswith(b"\n")
            # Decode each record separately so a partial UTF-8 sequence at EOF
            # does not prevent earlier records from being read.
            try:
                line = row.decode("utf-8")
            except UnicodeDecodeError as exc:
                raise RunRecordError(
                    lineno,
                    "invalid UTF-8",
                    unterminated=unterminated and exc.reason == "unexpected end of data",
                ) from None
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                raise RunRecordError(lineno, "invalid JSON record", unterminated=unterminated) from None
            if not isinstance(record, dict) or not isinstance(record.get("type"), str):
                raise RunRecordError(lineno, "expected an event object with a string type")
            yield record


def read_run(path: str | Path) -> list[dict[str, Any]]:
    return list(iter_run(path))

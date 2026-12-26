"""Bounded UTF-8 input for one explicitly named CLI request."""

from __future__ import annotations

import os
import stat
from pathlib import Path

MAX_BYTES = 1024 * 1024


def _check(info: os.stat_result) -> None:
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("choose a regular UTF-8 file")
    if info.st_size > MAX_BYTES:
        raise ValueError("the file exceeds 1 MiB")


def read_request(name: str) -> str:
    """Read once, retaining spaces and internal line breaks just like a single --text."""
    if not name.strip() or name == "-":
        raise ValueError("provide a file path, not standard input")
    try:
        path = Path(name).expanduser()
        _check(path.stat())
        # A writer could replace a regular file between stat and open. Avoid
        # blocking on a substituted pipe and check the actual descriptor too.
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_BINARY", 0))
        with os.fdopen(fd, "rb") as stream:
            before = os.fstat(stream.fileno())
            _check(before)
            raw = stream.read(MAX_BYTES + 1)
            after = os.fstat(stream.fileno())
    except (OSError, RuntimeError) as exc:
        raise ValueError("cannot read the file. Check the path and permissions") from exc
    if len(raw) > MAX_BYTES:
        raise ValueError("the file exceeds 1 MiB")
    if len(raw) != before.st_size or after.st_size != before.st_size or after.st_mtime_ns != before.st_mtime_ns:
        raise ValueError("the file changed during the read. Save it and try again")
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        raise ValueError("save the request as UTF-8 text") from None
    if "\0" in text or not text.strip():
        raise ValueError("provide nonblank text without NUL characters")
    if text.endswith("\r\n"):
        return text[:-2]
    return text[:-1] if text.endswith(("\r", "\n")) else text

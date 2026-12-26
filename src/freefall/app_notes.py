"""Per-app notes: short instructions the user wants followed in one app only.

"In Mail, sign emails with 'Best, Sam'" reaches the model only while Mail is
the session's target app or the frontmost app the client reports, and never
in any other app. Notes are the user's own words, kept in one owner-only JSON
file in the data folder (~/.freefall/app-notes.json). They are capped so they
cannot crowd the prompt, and they never change the safety rules: the prompt
says so, and the gate, confirmations and modes do not read them at all.
"""

from __future__ import annotations

import json
import ntpath
import os
import tempfile
import time
from contextlib import contextmanager
from pathlib import Path

from .private_dir import make_private_dir

try:
    import fcntl
except ImportError:  # Windows: msvcrt.locking below instead
    fcntl = None
try:
    import msvcrt
except ImportError:  # macOS and Linux: fcntl.flock above
    msvcrt = None

LOCK_WAIT_S = 10.0  # how long a writer waits for another one on Windows
# Windows: another program can hold the notes file open for a moment (a
# reader, a virus scan); renaming over it or deleting it is retried then.
SHARING_RETRY_S = (0.001, 0.004, 0.016, 0.032, 0.064)

FILE_NAME = "app-notes.json"
MAX_APPS = 10
MAX_LINES = 5  # per app
MAX_CHARS = 200  # per line
MAX_APP_NAME = 256


def _lock_windows(fd: int) -> None:
    """The Windows equivalent of flock here: lock the first byte of the lock
    file. LK_NBLCK fails at once while another writer (a process, or another
    handle in this one) holds it, so wait with short sleeps, up to
    LOCK_WAIT_S."""
    deadline = time.monotonic() + LOCK_WAIT_S
    while True:
        os.lseek(fd, 0, os.SEEK_SET)
        try:
            msvcrt.locking(fd, msvcrt.LK_NBLCK, 1)
            return
        except OSError:
            if time.monotonic() >= deadline:
                raise AppNotesError("another program kept the per-app notes locked; try again") from None
            time.sleep(0.01)


def _while_shared(op):
    """Run `op`, retrying when Windows says another program has the file open
    (winerror 5 or 32); any other error is raised at once."""
    for delay in SHARING_RETRY_S:
        try:
            return op()
        except PermissionError as exc:
            if getattr(exc, "winerror", None) not in (5, 32):
                raise
            time.sleep(delay)
    return op()


class AppNotesError(ValueError):
    """A note or app name the store refuses, or a file it will not overwrite."""


def app_key(name: str) -> str:
    """How app names are compared: case, spaces and a trailing .app or .exe
    do not matter ("Mail", "mail.app"). Matching is exact otherwise, so notes
    for "Mail" never reach "Mailspring"."""
    key = name.strip().lower()
    for suffix in (".app", ".exe"):
        key = key.removesuffix(suffix)
    return key.strip()


def shown_name_hint(app: str, running) -> str | None:
    """The name macOS shows for a running app that `app` names only by its
    bundle ("Mail" typed, "Mail.app" running, shown as "Courrier" on a
    French Mac), or None. Notes match the name the client reports, which is
    the shown one, so notes under the bundle name would never be used.
    `running`: (bundle file name, shown name) pairs."""
    key = app_key(app)
    for bundle, shown in running:
        if key and app_key(bundle) == key and app_key(shown) != key:
            return shown
    return None


def _check_app(name: str) -> str:
    if not isinstance(name, str) or not app_key(name):
        raise AppNotesError("app name is empty")
    name = name.strip()
    if len(name) > MAX_APP_NAME or not name.isprintable():
        raise AppNotesError(f"app name must be printable and at most {MAX_APP_NAME} characters")
    return name


def _check_line(line: str) -> str:
    if not isinstance(line, str) or not line.strip():
        raise AppNotesError("note is empty")
    line = line.strip()
    if not line.isprintable():
        raise AppNotesError("a note is one line of plain text")
    if len(line) > MAX_CHARS:
        raise AppNotesError(f"a note is at most {MAX_CHARS} characters")
    return line


def _distinct_fields(pairs: list[tuple[str, object]]) -> dict[str, object]:
    """A dict alone would silently keep only the last value of a repeated key."""
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("duplicate field in app-notes.json")
    return fields


def change_lines_from_json(raw: str | None, *, edit: bool) -> tuple[str, ...]:
    """Decode the settings client's explicit single-note change. Two
    fully escaped 200-character notes fit in 8 KiB, including JSON syntax."""
    names = ("old", "new") if edit else ("old",)
    try:
        if not raw or len(raw.encode("utf-8")) > 8 * 1024:
            raise ValueError
        data = json.loads(raw, object_pairs_hook=_distinct_fields)
        if not isinstance(data, dict) or data.keys() != set(names):
            raise ValueError
        lines = tuple(data[name] for name in names)
        if any(not isinstance(s, str) or len(s) > MAX_CHARS or not s.isprintable() for s in lines):
            raise ValueError
        return lines
    except (ValueError, RecursionError):
        raise AppNotesError("Missing or invalid FREEFALL_NOTE_CHANGE_JSON for this command.") from None


class AppNotes:
    def __init__(self, path: str | Path):
        self.path = Path(path).expanduser()

    @classmethod
    def in_data_dir(cls, data_dir: str | Path) -> AppNotes:
        return cls(Path(data_dir).expanduser() / FILE_NAME)

    # ------------------------------------------------------------------ read
    def _read(self, *, exact: bool = False) -> dict[str, list[str]]:
        """The stored notes; raises AppNotesError when the file is unreadable."""
        try:
            # Windows PowerShell 5.1 writes a leading BOM with -Encoding UTF8.
            raw = json.loads(
                self.path.read_text(encoding="utf-8-sig"), object_pairs_hook=_distinct_fields if exact else None
            )
        except FileNotFoundError:
            return {}
        except (OSError, ValueError, RecursionError) as exc:
            raise AppNotesError(f"cannot read {self.path}: {exc}") from exc
        apps = raw.get("apps") if isinstance(raw, dict) else None
        if not isinstance(apps, dict):
            raise AppNotesError(f"cannot read {self.path}: no apps table")
        version = raw.get("version", 1)
        if type(version) is not int or version != 1:
            raise AppNotesError(f"cannot read {self.path}: unsupported app-notes version")
        # The file can be edited by hand: keep only what the caps allow.
        out: dict[str, list[str]] = {}
        for name, lines in apps.items():
            if len(out) >= MAX_APPS or not isinstance(lines, list):
                continue
            try:
                name = _check_app(name)
            except AppNotesError:
                continue
            kept = []
            for line in lines:
                try:
                    kept.append(_check_line(line))
                except AppNotesError:
                    continue
            if kept:
                out[name] = kept[:MAX_LINES]
        # A single-line change must leave every other entry alone. Refuse
        # if writing this view back would drop or normalize anything, or
        # if either the app name or the old line could match twice.
        if exact and (
            raw.keys() - {"version", "apps"}
            or apps != out
            or len({app_key(name) for name in out}) != len(out)
            or any(len(set(lines)) != len(lines) for lines in out.values())
        ):
            raise AppNotesError("ambiguous or hidden entries in app-notes.json")
        return out

    def all(self) -> dict[str, list[str]]:
        return self._read()

    def for_app(self, name: str | None, *, windows: bool = False) -> tuple[str, list[str]] | None:
        """(stored app name, its notes) for `name`, or None. Never raises: a
        broken file means no notes, not a failed task."""
        if not name or not app_key(name):
            return None
        try:
            notes = self._read()
        except AppNotesError:
            return None
        keys = [app_key(name)]
        # Windows Private mode also accepts a full executable path. Prefer
        # notes saved for that path, then try the same name as --private.
        if windows and name.lower().endswith(".exe") and ntpath.isabs(name):
            keys.append(app_key(ntpath.basename(name)))
        for key in keys:
            for app, lines in notes.items():
                if app_key(app) == key:
                    return app, lines
        return None

    # ----------------------------------------------------------------- write
    @contextmanager
    def _locked(self):
        """One writer at a time (the app and a terminal can both change notes):
        an exclusive lock on a lock file next to the notes for the whole
        read-modify-write, flock on macOS and Linux and msvcrt.locking on
        Windows. Writes go through a unique temp file and an atomic replace,
        so a reader never sees half a file."""
        # Private like the rest of the data folder (tasks, control endpoint).
        make_private_dir(self.path.parent)
        fd = os.open(self.path.with_name(self.path.name + ".lock"), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            if fcntl is not None:
                fcntl.flock(fd, fcntl.LOCK_EX)
                yield
            elif msvcrt is not None:
                _lock_windows(fd)
                try:
                    yield
                finally:
                    os.lseek(fd, 0, os.SEEK_SET)
                    msvcrt.locking(fd, msvcrt.LK_UNLCK, 1)
            else:  # no lock call on this system: the atomic replace still keeps the file whole
                yield
        finally:
            os.close(fd)  # closing releases a flock

    def _write(self, notes: dict[str, list[str]]) -> None:
        """Replace the file atomically. Call with the lock held."""
        if not notes:
            self._unlink()
            return
        # A unique temp name in the same folder: two writers never share one.
        fd, tmp = tempfile.mkstemp(dir=self.path.parent, prefix=self.path.name + ".", suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:  # mkstemp makes it 0600
                json.dump({"version": 1, "apps": notes}, fh, ensure_ascii=False, indent=2)
            _while_shared(lambda: os.replace(tmp, self.path))
        except BaseException:
            Path(tmp).unlink(missing_ok=True)
            raise

    def _unlink(self) -> None:
        try:
            _while_shared(self.path.unlink)
        except FileNotFoundError:
            pass

    def add(self, app: str, line: str) -> tuple[str, list[str]]:
        """Append one note for `app`; returns the app's stored name (as first
        added, so "mail.app" adds to "Mail") and its notes."""
        app, line = _check_app(app), _check_line(line)
        with self._locked():
            notes = self._read()
            stored = next((a for a in notes if app_key(a) == app_key(app)), None)
            if stored is None:
                if len(notes) >= MAX_APPS:
                    raise AppNotesError(f"notes are kept for at most {MAX_APPS} apps; remove one first")
                stored, notes[app] = app, []
            if line in notes[stored]:
                # Exact text only (case counts). Two equal notes add nothing,
                # and a list that names one note twice confuses the screen.
                raise AppNotesError(f"{stored} already has that note")
            if len(notes[stored]) >= MAX_LINES:
                raise AppNotesError(f"{stored} already has {MAX_LINES} notes. Use notes edit or notes remove-line.")
            notes[stored].append(line)
            self._write(notes)
        return stored, notes[stored]

    def edit(self, app: str, old: str, new: str) -> tuple[str, list[str]]:
        """Replace the exact text the user saw, in its current position."""
        return self._change_line(app, old, _check_line(new))

    def remove_line(self, app: str, old: str) -> tuple[str, list[str]]:
        """Forget one exact note. An app with no notes disappears from the list."""
        return self._change_line(app, old, None)

    def _change_line(self, app: str, old: str, new: str | None) -> tuple[str, list[str]]:
        key = app_key(_check_app(app))
        _check_line(old)  # Validate it, but never trim it to match a different value.
        try:
            with self._locked():
                try:
                    notes = self._read(exact=True)
                except AppNotesError as exc:
                    raise AppNotesError(
                        "Cannot change one note safely. Check app-notes.json for duplicate, hidden or invalid entries."
                    ) from exc
                stored = next((name for name in notes if app_key(name) == key), None)
                if stored is None or old not in notes[stored]:
                    raise AppNotesError("That note changed or was removed. Refresh the list and try again.")
                lines = notes[stored]
                if new == old:
                    return stored, lines
                if new is None:
                    lines.remove(old)
                    if not lines:
                        del notes[stored]
                else:
                    if new in lines:
                        raise AppNotesError("That app already has the replacement note.")
                    lines[lines.index(old)] = new
                self._write(notes)
                return stored, lines
        except OSError as exc:
            raise AppNotesError("Cannot save the note change. Check folder access and free space.") from exc

    def remove(self, app: str) -> str | None:
        """Forget every note for `app`; returns its stored name, or None when
        it had none."""
        if not app_key(app):
            return None
        with self._locked():
            notes = self._read()
            stored = next((a for a in notes if app_key(a) == app_key(app)), None)
            if stored is None:
                return None
            del notes[stored]
            self._write(notes)
        return stored

    def clear(self) -> None:
        """Delete the notes file (all apps)."""
        with self._locked():
            self._unlink()

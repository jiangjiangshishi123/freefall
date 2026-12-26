"""Inspect synthetic CLI and app logs without opening a client, a model or a desktop."""

import json
import os
from codecs import BOM_UTF8
from pathlib import Path

import pytest

from freefall import cli

CLI = "20261226-110000-abcdef.jsonl"
APP = "s_" + "a" * 32 + ".jsonl"
TIMING = "timing-" + "b" * 32 + ".jsonl"
PRIVATE = "private-request"


def write(folder, name, *events, stamp=0):
    path = folder / name
    path.write_bytes(b"".join(json.dumps(event).encode() + b"\n" for event in events))
    os.utime(path, (1700000000 + stamp,) * 2)
    return path


def listing(capsys, *args):
    assert cli.main(["runs", "--json", *map(str, args)]) == 0
    output = capsys.readouterr()
    assert not output.err and PRIVATE not in output.out
    return json.loads(output.out)


def test_empty_newest_log_does_not_hide_a_previous_timeout_or_replay_it(tmp_path, capsys):
    earlier = write(tmp_path, CLI, {"type": "run_done", "t": 1, "status": "timeout", "summary": PRIVATE})
    write(tmp_path, APP, stamp=1)
    assert cli.main(["replay", str(tmp_path)]) == 1
    output = capsys.readouterr()
    assert not output.out and "empty" in output.err and "freefall runs" in output.err
    assert str(tmp_path) not in output.err and PRIVATE not in output.err
    assert cli.main(["runs", str(tmp_path)]) == 0
    report = capsys.readouterr().out
    assert report.index(APP) < report.index(CLI)
    assert "empty" in report and "timeout=1" in report and "task_start=0" in report
    assert str(tmp_path) not in report and PRIVATE not in report
    assert cli.main(["replay", str(earlier)]) == 0
    assert PRIVATE in capsys.readouterr().out


def test_only_counter_fields_are_emitted_even_for_multiple_runs_without_ids(tmp_path, capsys):
    write(
        tmp_path,
        TIMING,
        {"type": "session", "provider": PRIVATE, "decider": PRIVATE},
        {"type": "task_start", "mode": PRIVATE, "task_id": PRIVATE},
        {"type": "timing", "command": PRIVATE},
        {"type": "run_done", "status": "done", "summary": PRIVATE},
        {"type": "task_start"},
        {"type": "run_done", "status": "no_change"},
        {"type": "run_done", "status": "unchecked"},
        {"type": "run_done", "status": PRIVATE},
        {"type": "run_done", "status": ["done"]},
        {"type": "run_done"},
        {"type": "task_start"},
        {"type": PRIVATE, "text": PRIVATE},
    )
    assert listing(capsys, tmp_path) == [
        dict(
            name=TIMING,
            state="read",
            modified_utc="2023-11-14T22:13:20Z",
            markers=3,
            timings=1,
            endings={"done": 1, "no_change": 1, "unchecked": 1, "unknown": 3},
        )
    ]


@pytest.mark.parametrize(
    "tail, state",
    [
        (b'{"type":', "partial"),
        (b'{"type":"\xe2', "partial"),
        (b'{"type":\n', "invalid"),
        (b"\xff\n", "invalid"),
        (b"[]\n", "invalid"),
        (b'{"type":"timing"}', "read"),
    ],
)
def test_a_bad_log_cannot_hide_the_other_files(tmp_path, capsys, tail, state):
    path = write(tmp_path, APP, {"type": "run_done", "status": "asked"})
    path.write_bytes(BOM_UTF8 + b"\r\n" + path.read_bytes() + tail)
    write(tmp_path, CLI, {"type": "run_done", "status": "error"})
    rows = {r["name"]: r for r in listing(capsys, tmp_path)}
    assert rows[CLI]["endings"] == {"error": 1}
    assert rows[APP]["state"] == state
    assert rows[APP]["endings"] == ({} if state == "invalid" else {"asked": 1})


def test_no_terminal_event_is_distinct_from_an_empty_log(tmp_path, capsys):
    write(tmp_path, APP, {"type": "task_start"})
    (tmp_path / CLI).write_bytes(BOM_UTF8 + b" \r\n\n")
    rows = {r["name"]: r for r in listing(capsys, tmp_path)}
    assert rows[CLI]["state"] == "empty"
    assert rows[APP]["state"] == "read" and rows[APP]["markers"] == 1 and not rows[APP]["endings"]


def test_directory_replay_still_accepts_a_renamed_nonempty_log(tmp_path, capsys):
    write(tmp_path, CLI, stamp=1)
    write(tmp_path, "saved.jsonl", {"type": "run_done", "t": 4, "status": "done", "summary": PRIVATE}, stamp=2)
    assert [r["name"] for r in listing(capsys, tmp_path)] == [CLI]
    assert cli.main(["replay", str(tmp_path)]) == 0
    assert PRIVATE in capsys.readouterr().out


def test_empty_directory_remains_empty_and_has_a_valid_json_listing(tmp_path, capsys):
    assert listing(capsys, tmp_path) == []
    assert cli.main(["runs", str(tmp_path)]) == 0
    assert "No Freefall logs" in capsys.readouterr().out
    assert not list(tmp_path.iterdir())


def test_only_the_requested_number_are_opened_even_with_equal_timestamps(tmp_path, capsys, monkeypatch):
    names = [f"s_{i:032x}.jsonl" for i in range(12)]
    for name in names:
        write(tmp_path, name, {"type": "timing"})
    write(tmp_path, PRIVATE + ".jsonl", {"type": "timing"}, stamp=10)
    (tmp_path / CLI).mkdir()
    opened = []
    real_open = os.open

    def track(path, flags, *args, **kwargs):
        if str(path).endswith(".jsonl"):
            assert flags & (os.O_CREAT | os.O_WRONLY | os.O_RDWR | os.O_TRUNC) == 0
            opened.append(Path(path).name)
        return real_open(path, flags, *args, **kwargs)

    monkeypatch.setattr(os, "open", track)
    rows = listing(capsys, tmp_path)
    assert opened == [r["name"] for r in rows] == names[::-1][:10]
    opened.clear()
    assert len(listing(capsys, tmp_path, "--limit", 1)) == 1
    assert opened == [names[-1]]


def test_bounds_apply_to_both_file_and_line_size(tmp_path, capsys, monkeypatch):
    from freefall import run_index

    monkeypatch.setattr(run_index, "MAX_LINE", 32)
    monkeypatch.setattr(run_index, "MAX_FILE", 64)
    (tmp_path / CLI).write_bytes(b" " * 33)
    (tmp_path / APP).write_bytes(b"\n" * 65)
    assert [row["state"] for row in listing(capsys, tmp_path)] == ["oversize", "oversize"]


@pytest.mark.parametrize("problem", [RecursionError, ValueError])
def test_parser_limits_are_local_to_the_file(tmp_path, monkeypatch, capsys, problem):
    from freefall import run_index

    write(tmp_path, APP, {"type": "timing"}, stamp=1)
    write(tmp_path, CLI, {"type": "timing"})
    parse = run_index.iter_records

    def limited(rows):
        event = next(parse(rows))
        if not limited.failed:
            limited.failed = True
            raise problem(PRIVATE)
        yield event

    limited.failed = False
    monkeypatch.setattr(run_index, "iter_records", limited)
    assert [r["state"] for r in listing(capsys, tmp_path)] == ["invalid", "read"]


@pytest.mark.skipif(os.name == "nt", reason="FIFO and symlink creation are not portable on Windows")
def test_symlinks_pipes_and_hard_links_are_skipped(tmp_path, capsys):
    target = write(tmp_path, "unrelated.log", {"type": "timing"})
    (tmp_path / CLI).symlink_to(target)
    (tmp_path / APP).hardlink_to(target)
    os.mkfifo(tmp_path / TIMING)
    assert listing(capsys, tmp_path) == []
    alias = tmp_path / "linked-directory"
    alias.symlink_to(tmp_path, target_is_directory=True)
    assert cli.main(["runs", str(alias)]) == 1
    assert str(tmp_path) not in capsys.readouterr().err


def test_unreadable_and_rotated_files_are_local_diagnostics(tmp_path, monkeypatch, capsys):
    write(tmp_path, CLI, {"type": "run_done", "status": "done"})
    write(tmp_path, APP, {"type": "run_done", "status": "stopped"})
    write(tmp_path, TIMING, {"type": "timing"})
    original = os.open

    def rotate(path, flags, *args, **kwargs):
        if Path(path).name == CLI:
            raise PermissionError(PRIVATE)
        if Path(path).name == APP:
            Path(path).rename(tmp_path / "rotated")
            write(tmp_path, APP, {"type": "run_done", "status": "done"})
        return original(path, flags, *args, **kwargs)

    monkeypatch.setattr(os, "open", rotate)
    rows = {r["name"]: r for r in listing(capsys, tmp_path)}
    assert rows[CLI]["state"] == "unreadable"
    assert rows[APP]["state"] == "changed" and not rows[APP]["endings"]
    assert rows[TIMING]["timings"] == 1


def test_a_log_that_changes_during_read_discards_the_snapshot(tmp_path, monkeypatch, capsys):
    from freefall import run_index

    path = write(tmp_path, APP, {"type": "run_done", "status": "done"})
    parse = run_index.iter_records

    def appended(rows):
        yield from parse(rows)
        with path.open("ab") as f:
            f.write(b'{"type":"task_start"}\n')

    monkeypatch.setattr(run_index, "iter_records", appended)
    (row,) = listing(capsys, tmp_path)
    assert row["state"] == "changed" and not row["endings"]


def test_configured_directory_and_explicit_overrides(tmp_path, monkeypatch, capsys):
    from freefall import config

    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr(config, "CONFIG_PATHS", [tmp_path / "fixture.toml"])
    monkeypatch.setenv("FREEFALL_RUNS_DIR", str(tmp_path))
    write(tmp_path, CLI, {"type": "timing"})
    assert listing(capsys)[0]["name"] == CLI
    (tmp_path / "fixture.toml").write_text("bad = [", encoding="utf-8")
    assert listing(capsys, tmp_path)[0]["name"] == CLI
    assert cli.main(["runs"]) == 1
    assert str(tmp_path) not in capsys.readouterr().err


@pytest.mark.parametrize("directory", ["", " ", "missing"])
def test_never_fall_back_to_the_current_directory(tmp_path, monkeypatch, capsys, directory):
    monkeypatch.chdir(tmp_path)
    write(tmp_path, CLI, {"type": "timing"})
    assert cli.main(["runs", directory, "--json"]) == 1
    assert not capsys.readouterr().out
    assert not (tmp_path / "missing").exists()


@pytest.mark.parametrize("limit", ["0", "-2", "101", "1.0", "9" * 5000])
def test_reject_invalid_limits(tmp_path, limit, capsys):
    with pytest.raises(SystemExit) as exc:
        cli.main(["runs", str(tmp_path), "--limit", limit])
    assert exc.value.code == 2
    assert "1 to 100" in capsys.readouterr().err

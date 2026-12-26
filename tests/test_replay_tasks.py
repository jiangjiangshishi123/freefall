"""Inspect one logged task without replaying unrelated requests or guessing their IDs."""

import asyncio
import json
import os

import pytest

from freefall.cli import main
from freefall.telemetry import read_run
from test_routines import app
from test_task_list import cli_run


def write(path, *events):
    path.write_text("".join(json.dumps(dict(t=i, **e)) + "\n" for i, e in enumerate(events)), encoding="utf-8")
    return str(path)


def task(key, text):
    return [
        dict(type="task_start", task_id=key, mode="dry-run"),
        dict(type="turn", turn=1, frame_seq=1),
        dict(type="turn_done", text=text),
        dict(type="timing", turn=1, index=1, command=text),
        dict(type="run_done", status="done", summary=text),
    ]


def test_cli_records_task_boundaries_without_the_request(tmp_path, monkeypatch, capsys):
    rc, _, _, _ = cli_run(
        monkeypatch, tmp_path, ["first request", "second request"], ['done "alpha"\n', 'done "beta"\n'], capsys
    )
    assert rc == 0
    (path,) = (tmp_path / "runs").glob("*.jsonl")
    starts = [e for e in read_run(path) if e["type"] == "task_start"]
    assert [s["task_id"] for s in starts] == [1, 2]
    assert all(set(s) == {"type", "t", "mode", "task_id"} and s["mode"] == "dry-run" for s in starts)
    assert main(["replay", str(path), "--task-id", "2"]) == 0
    out = capsys.readouterr().out
    assert "beta" in out and "alpha" not in out and out.count("1.1 ") == 1


def test_a_marker_write_failure_does_not_cancel_the_cli_task(monkeypatch, tmp_path, capsys):
    from freefall.telemetry import Telemetry

    event = Telemetry.event

    def log(self, kind, **fields):
        if kind == "task_start":
            raise OSError("private storage error")
        event(self, kind, **fields)

    monkeypatch.setattr(Telemetry, "event", log)
    rc, titles, _, out = cli_run(monkeypatch, tmp_path, ["request"], ['done "ok"\n'], capsys)
    assert rc == 0 and titles == [("request", "done")]
    assert "Replay may be incomplete" in out and "private storage error" not in out


def test_ordinary_replay_groups_the_repeated_turn_numbers_by_task(tmp_path, capsys):
    path = write(tmp_path / "run.jsonl", *task(41, "alpha"), *task(42, "beta"))
    assert main(["replay", path]) == 0
    out = capsys.readouterr().out
    assert out.count("1.1 ") == 2
    assert out.index("task_id=41") < out.index("1.1 ") < out.index("task_id=42") < out.rindex("1.1 ")


def test_server_instant_commands_keep_their_own_clocks(tmp_path, monkeypatch, capsys):
    async def run():
        async with app(tmp_path, monkeypatch) as client:
            await client.ask("type private words")
            last = await client.ask("scroll down")
            return client.session.telemetry.path, last["task_id"]

    path, key = asyncio.run(run())
    assert main(["replay", str(path), "--task-id", str(key)]) == 0
    out = capsys.readouterr().out
    assert "done: scroll" in out and "type" not in out and "private" not in out
    assert out.count("1.1 ") == 1


def test_listing_prints_only_known_metadata_and_never_echoes_fields(tmp_path, capsys):
    path = write(
        tmp_path / "private.jsonl",
        dict(type="session", provider="private"),
        *task(41, "private"),
        dict(type="task_start", task_id=True, mode=["private"], title="private"),
        dict(type="run_done", status="private", summary="private"),
    )
    assert main(["replay", path, "--list-tasks"]) == 0
    assert capsys.readouterr().out.splitlines() == [
        "index=1 task_id=41 mode=dry-run status=done",
        "index=2 task_id=? mode=? status=?",
    ]
    assert main(["replay", path, "--task-id", "1"]) == 1
    assert not capsys.readouterr().out


def test_reactivated_id_requires_an_explicit_occurrence(tmp_path, capsys):
    path = write(tmp_path / "retry.jsonl", *task(7, "first"), *task(8, "other"), *task(7, "last"))
    assert main(["replay", path, "--task-id", "7"]) == 1
    captured = capsys.readouterr()
    assert not captured.out and "--task-index" in captured.err
    assert main(["replay", path, "--task-index", "3"]) == 0
    out = capsys.readouterr().out
    assert "last" in out and "first" not in out and "other" not in out


def test_interleaved_records_and_text_after_the_end_stay_out(tmp_path, capsys):
    requested = task(2, "wanted")
    path = write(
        tmp_path / "mixed.jsonl",
        dict(type="turn_done", text="outside"),
        requested[0],
        dict(type="task_note", text="outside"),
        dict(type="turn_done", task_id=8, text="outside"),
        dict(type="run_done", task_id=8, status="error", summary="outside"),
        *requested[1:],
        dict(type="turn_done", text="outside"),
    )
    assert main(["replay", path, "--task-id", "2"]) == 0
    out = capsys.readouterr().out
    assert "done: wanted" in out and "outside" not in out


def test_an_unidentified_attempt_is_selectable_only_by_position(tmp_path, capsys):
    path = write(tmp_path / "run.jsonl", dict(type="task_start"), *task(9, "unnamed")[1:])
    assert main(["replay", path, "--task-id", "9"]) == 1
    assert not capsys.readouterr().out
    assert main(["replay", path, "--task-index", "1"]) == 0
    out = capsys.readouterr().out
    assert "task_id=?" in out and "done: unnamed" in out


@pytest.mark.parametrize("boundary", [dict(type="task_start"), dict(type="session", provider="elsewhere")])
def test_next_boundary_ends_an_unfinished_task(tmp_path, capsys, boundary):
    path = write(tmp_path / "partial.jsonl", *task(1, "kept")[:-1], boundary, dict(type="turn_done", text="unrelated"))
    assert main(["replay", path, "--task-id", "1"]) == 1
    captured = capsys.readouterr()
    assert "kept" in captured.out and "unrelated" not in captured.out and "incomplete" in captured.out


def test_a_partial_last_line_keeps_only_complete_records_of_the_selected_task(tmp_path, capsys):
    path = tmp_path / "partial.jsonl"
    write(path, *task(1, "outside"), *task(2, "chosen")[:-1])
    with path.open("ab") as stream:
        stream.write(b'{"type":"run_done","summary":"broken')
    assert main(["replay", str(path), "--task-index", "2"]) == 1
    captured = capsys.readouterr()
    assert "chosen" in captured.out and "incomplete" in captured.out
    assert "outside" not in captured.out and "broken" not in captured.out and "warning:" in captured.err


def test_index_stops_at_run_done_but_id_checks_the_rest_for_duplicates(tmp_path, capsys):
    path = tmp_path / "run.jsonl"
    write(path, *task(9, "kept"), dict(type="turn_done", text="outside"))
    with path.open("ab") as stream:
        stream.write(b"broken interior record\n")
    assert main(["replay", str(path), "--task-index", "1"]) == 0
    assert "outside" not in capsys.readouterr().out
    assert main(["replay", str(path), "--task-id", "9"]) == 1
    captured = capsys.readouterr()
    assert not captured.out and "invalid JSON" in captured.err


def test_unmarked_log_keeps_full_replay_and_never_guesses_a_task(tmp_path, capsys):
    path = write(tmp_path / "old.jsonl", *task(3, "legacy")[1:])
    assert main(["replay", path]) == 0
    assert "legacy" in capsys.readouterr().out
    for flags in (["--list-tasks"], ["--task-id", "3"], ["--task-index", "1"]):
        assert main(["replay", path, *flags]) == 1
        captured = capsys.readouterr()
        assert not captured.out and "task_start" in captured.err


def test_directory_does_not_search_older_sessions_for_a_matching_id(tmp_path, capsys):
    older = write(tmp_path / "old.jsonl", *task(9, "earlier"))
    os.utime(older, (1, 1))
    write(tmp_path / "current.jsonl", *task(1, "latest"))
    assert main(["replay", str(tmp_path), "--task-id", "9"]) == 1
    captured = capsys.readouterr()
    assert not captured.out and "not found" in captured.err


@pytest.mark.parametrize(
    "options",
    [["--task-id", "0"], ["--task-index", "-1"], ["--task-id", "1.0"], ["--task-id", "3", "--list-tasks"]],
)
def test_task_options_are_positive_and_exclusive(options):
    with pytest.raises(SystemExit) as exc:
        main(["replay", *options])
    assert exc.value.code == 2


def test_task_selection_uses_the_configured_directory_when_no_path_is_given(tmp_path, monkeypatch, capsys):
    monkeypatch.chdir(tmp_path)
    monkeypatch.setenv("FREEFALL_RUNS_DIR", str(tmp_path / "history"))
    (tmp_path / "history").mkdir()
    write(tmp_path / "history" / "sample.jsonl", *task(9, "chosen"), *task(10, "other"))
    assert main(["replay", "--task-id", "9"]) == 0
    output = capsys.readouterr().out
    assert "chosen" in output and "other" not in output


def test_selected_rows_release_unused_turn_context_before_the_next_record(tmp_path, monkeypatch, capsys):
    import weakref

    from freefall import telemetry

    class Context:
        pass

    def records(_path):
        yield {"type": "task_start", "task_id": 7}
        held = Context()
        prior = weakref.ref(held)
        yield {"type": "turn", "t": 0.1, "turn": 1, "frame_seq": 2, "context": held}
        del held
        yield {"type": "turn_done", "text": "text to keep"}
        assert prior() is None
        yield {"type": "run_done", "t": 0.2, "status": "done"}

    monkeypatch.setattr(telemetry, "iter_run", records)
    for flags in ([], ["--task-id", "7"], ["--task-index", "1"], ["--list-tasks"]):
        assert main(["replay", str(tmp_path / "unused.jsonl"), *flags]) == 0
        output = capsys.readouterr().out
        assert ("text to keep" in output) == (flags != ["--list-tasks"])

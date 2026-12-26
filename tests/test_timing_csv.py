"""All files are synthetic. No recording, provider or desktop is needed."""

import csv
import io
import json
import os
from codecs import BOM_UTF8

import pytest

from freefall import cli
from freefall.clock import ActionTiming

HEADER = (
    "row,segment,task_index,mode,outcome,turn,index,kind,observation_ms,transport_ms,inference_ms,"
    "line_ms,dispatch_ms,app_response_ms,feedback_ms,total_ms"
)
PRIVATE = 'private-marker,\n"reply"'


def timing(**fields):
    row = ActionTiming(1, 2, PRIVATE, 0, 0.01, 0.02, 0.03, 0.04, 0.0401, 0.045, 0.05).to_dict()
    return {"type": "timing", **row, **fields}


def log(folder, *records):
    path = folder / "private-marker.jsonl"
    path.write_bytes(b"".join(json.dumps(r).encode() + b"\n" for r in records))
    return path


def run(path, capsys):
    assert cli.main(["timing-csv", str(path)]) == 0
    text = capsys.readouterr()
    assert not text.err and "private-marker" not in text.out
    assert text.out.splitlines()[0] == HEADER
    return list(csv.DictReader(io.StringIO(text.out)))


def refused(path, capsys):
    assert cli.main(["timing-csv", str(path)]) == 1
    out = capsys.readouterr()
    assert out.err and not out.out
    assert "private-marker" not in out.err and "Traceback" not in out.err
    assert str(path) not in out.err
    return out.err


def test_csv_distinguishes_dispatch_times_that_both_render_as_zero(tmp_path, capsys):
    path = log(
        tmp_path,
        timing(command="say private-marker"),
        timing(index=3, command="say private-marker", dispatched_t=0.0404),
        {"type": "run_done", "status": "done", "t": 1},
    )
    before = path.read_bytes()
    assert cli.main(["replay", str(path)]) == 0
    table = capsys.readouterr().out
    assert "private-marker" in table
    assert [line.split()[-4] for line in table.splitlines() if line.strip().startswith(("1.2 ", "1.3 "))] == ["0", "0"]
    rows = run(path, capsys)
    assert [r["dispatch_ms"] for r in rows] == ["0.1", "0.4"]
    assert rows == run(path, capsys)
    assert list(tmp_path.iterdir()) == [path] and path.read_bytes() == before


def test_preserve_the_clock_definitions_and_distinguish_missing_from_zero(tmp_path, capsys):
    path = log(tmp_path, timing(), timing(turn=0, index=0, headers_t=None, dispatched_t=0.04, app_response_t=None))
    full, partial = run(path, capsys)
    assert list(full.values())[8:] == ["10.0", "10.0", "10.0", "10.0", "0.1", "4.9", "5.0", "40.1"]
    assert (partial["turn"], partial["index"]) == ("0", "0")
    assert partial["transport_ms"] == "" and partial["inference_ms"] == "20.0"
    assert partial["dispatch_ms"] == "0.0" and partial["app_response_ms"] == partial["feedback_ms"] == ""
    assert partial["outcome"] == "no_end" and partial["task_index"] == ""


def test_preserve_duplicate_command_numbers_across_legacy_runs_and_restarted_tasks(tmp_path, capsys):
    start = {"type": "task_start", "task_id": 4, "mode": "guide"}
    path = log(
        tmp_path,
        {"type": "session", "provider": PRIVATE},
        timing(),
        {"type": "run_done", "status": "timeout"},
        timing(),
        {"type": "run_done", "status": "unverified"},
        start,
        timing(),
        start,
        timing(),
        timing(),
        {"type": "run_done", "task_id": 4, "status": "asked"},
        {"type": "task_start", "mode": "dry-run"},
        timing(),
        {"type": "session"},
        timing(),
    )
    rows = run(path, capsys)
    assert [r["row"] for r in rows] == list("1234567")
    assert [r["segment"] for r in rows] == list("1234456")
    assert [r["task_index"] for r in rows] == ["", "", "1", "2", "2", "3", ""]
    assert [r["outcome"] for r in rows] == ["timeout", "unverified", "no_end", "asked", "asked", "no_end", "no_end"]
    assert [r["mode"] for r in rows] == ["unknown", "unknown", "guide", "guide", "guide", "dry-run", "unknown"]


@pytest.mark.parametrize(
    "extra, command, kind",
    [
        ({"verdict": "deny", "repeat_skipped": True}, PRIVATE, "repeat_skipped"),
        ({"verdict": "deny"}, PRIVATE, "denied"),
        ({"skipped": "interrupted"}, PRIVATE, "interrupted"),
        ({}, "[skipped repeat]", "repeat_skipped"),
        ({}, "[denied]", "denied"),
        ({}, "[interrupted]", "interrupted"),
    ],
)
def test_a_refusal_timestamp_cannot_become_a_dispatch_measurement(tmp_path, capsys, extra, command, kind):
    (row,) = run(log(tmp_path, timing(extra=extra, command=command)), capsys)
    assert row["kind"] == kind and row["line_ms"] == "10.0"
    assert all(not row[column] for column in ("dispatch_ms", "app_response_ms", "feedback_ms", "total_ms"))


@pytest.mark.parametrize("prefix", ["=", "+", "-", "@", "\t", "\r", "\n"])
def test_free_text_never_becomes_a_cell_or_an_extra_row(tmp_path, capsys, prefix):
    text = prefix + PRIVATE
    path = log(
        tmp_path,
        {"type": "task_start", "mode": text},
        {"type": "turn_done", "text": text},
        timing(command=text, extra={"error": text}, clocks={"dispatch": text}),
        {"type": "run_done", "status": text, "summary": text, "error": text},
    )
    (row,) = run(path, capsys)
    assert row["mode"] == row["outcome"] == "unknown"
    assert row["dispatch_ms"] == "0.1" and row["kind"] == "recorded"


@pytest.mark.parametrize(
    "fields",
    [
        {"turn": True},
        {"index": -1},
        {"index": "=private-marker"},
        {"request_t": 10**120},
        {"frame_t": False},
        {"headers_t": float("nan")},
        {"line_start_t": float("inf")},
        {"line_done_t": "-private-marker"},
        {"dispatched_t": float("-inf")},
        {"feedback_t": {}},
        {"task_id": False},
    ],
)
def test_invalid_numbers_after_good_rows_never_leave_partial_csv(tmp_path, capsys, fields):
    path = log(tmp_path, timing(), {"type": "run_done", "status": "done"}, timing(**fields))
    assert "Invalid" in refused(path, capsys)


def test_conflicting_ids_do_not_attach_a_result_to_the_wrong_action(tmp_path, capsys):
    path = log(tmp_path, {"type": "task_start", "task_id": 9}, timing(), {"type": "run_done", "task_id": 10})
    assert "Conflicting" in refused(path, capsys)


@pytest.mark.parametrize("tail", [b'{"type":', b'{"type":"\xe2', b"private-marker\n", b"[]\n"])
def test_corrupt_and_cut_records_leave_stdout_empty(tmp_path, capsys, tail):
    path = log(tmp_path, timing(), {"type": "run_done", "status": "done"})
    path.write_bytes(path.read_bytes() + tail)
    assert "line 3" in refused(path, capsys)


def test_explicit_bom_file_needs_no_config_or_final_newline(tmp_path, capsys, monkeypatch):
    monkeypatch.setattr(cli, "load_config", lambda: pytest.fail("an explicit log needs no config"))
    path = log(tmp_path, timing())
    path.write_bytes(BOM_UTF8 + path.read_bytes().rstrip(b"\n"))
    assert run(path, capsys)[0]["dispatch_ms"] == "0.1"


def test_no_log_selection_or_fallback(tmp_path, capsys, monkeypatch):
    monkeypatch.chdir(tmp_path)
    log(tmp_path, timing())
    refused(tmp_path, capsys)
    refused(tmp_path / "missing", capsys)
    assert "No timing" in refused(log(tmp_path, {"type": "task_start"}), capsys)
    with pytest.raises(SystemExit) as exc:
        cli.main(["timing-csv"])
    assert exc.value.code == 2


@pytest.mark.skipif(os.name == "nt", reason="symlink and FIFO creation are not portable on Windows")
def test_never_read_a_pipe_or_a_symlink(tmp_path, capsys):
    link = tmp_path / "link"
    link.symlink_to(log(tmp_path, timing()))
    refused(link, capsys)
    fifo = tmp_path / "fifo"
    os.mkfifo(fifo)
    refused(fifo, capsys)


def test_resource_limits_do_not_truncate_csv(tmp_path, monkeypatch, capsys):
    from freefall import timing_csv

    path = log(tmp_path, timing(), timing())
    monkeypatch.setattr(timing_csv, "MAX_ROWS", 1)
    assert "Too many" in refused(path, capsys)
    monkeypatch.setattr(timing_csv, "MAX_BYTES", 1)
    assert "limit" in refused(path, capsys)


def test_an_append_during_export_prevents_an_inconsistent_result(tmp_path, monkeypatch, capsys):
    from freefall import timing_csv

    path = log(tmp_path, timing())
    reader = timing_csv.iter_run

    def changing(source):
        yield from reader(source)
        with source.open("ab") as stream:
            stream.write(b"\n")

    monkeypatch.setattr(timing_csv, "iter_run", changing)
    assert "changed" in refused(path, capsys)

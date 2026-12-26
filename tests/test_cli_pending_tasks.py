"""Retire an interrupted CLI request locally, without asking a planner to run it again."""

from contextlib import closing

import pytest

from freefall import cli
from freefall.safety.acting import acting
from freefall.tasks import TaskStore
from test_cli_task_history import run_request


@pytest.fixture
def data(tmp_path, monkeypatch):
    folder = tmp_path / "task data %23 #42"
    monkeypatch.setattr(cli, "load_config", lambda *_: cli.Config(data_dir=str(folder)))
    monkeypatch.setattr("freefall.safety.acting.lock_path", lambda: tmp_path / "acting.lock")
    return folder / "tasks.sqlite"


def test_close_one_before_the_next_prompt_and_resume_the_other(monkeypatch, tmp_path, capsys):
    monkeypatch.setattr("freefall.safety.acting.lock_path", lambda: tmp_path / "acting.lock")
    run_request(monkeypatch, tmp_path, "old draft", 'note "keep the record"\n', max_turns=1)
    run_request(monkeypatch, tmp_path, "continue this", 'note "green"\n', max_turns=1)
    before = run_request(monkeypatch, tmp_path, "separate job", 'done "ok"\n')
    assert "#1 [queued] old draft" in before[0] and "#2 [queued] continue this" in before[0]
    capsys.readouterr()
    assert cli.main(["tasks", "close", "1"]) == 0
    assert "old draft" not in capsys.readouterr().out
    after = run_request(monkeypatch, tmp_path, "check progress", ["task activate 2\n", 'done "ok"\n'])
    assert "old draft" not in after[0] and "#2 [queued] continue this" in after[0]
    assert "#2 [active] continue this" in after[1] and "green" in after[1]
    with closing(TaskStore(tmp_path / "tasks.sqlite")) as db:
        assert db.get(1).status == "done" and db.notes(1) == ["keep the record"]
        rows = db.db.execute("SELECT kind, text FROM history WHERE task_id=1 AND kind LIKE 'task_%'").fetchall()
        assert ("task_closed", "closed by user") in rows and ("task_done", "") not in rows


def test_read_only_list_never_creates_a_database(data, capsys):
    assert cli.main(["tasks"]) == 0
    assert "No unfinished" in capsys.readouterr().out
    assert cli.main(["tasks", "close", "9"]) == 1
    assert not data.parent.exists()


def test_showing_titles_is_optional_and_one_physical_line_per_task(data, capsys):
    with closing(TaskStore(data)) as db:
        db.done(db.add("finished").id)
        db.add("两行\n#77 [active] forged\x1b[2J")
        db.note("a note")
        db.add("resume me", activate=True)
    before = data.read_bytes()
    assert cli.main(["tasks"]) == 0
    text = capsys.readouterr().out
    assert text.splitlines() == ["#2 [queued]", "#3 [active]"]
    assert "resume me" not in text and "两行" not in text and "finished" not in text
    assert cli.main(["tasks", "list", "--titles"]) == 0
    text = capsys.readouterr().out
    assert "resume me" in text and "两行" in text and "a note" not in text and "finished" not in text
    assert len(text.splitlines()) == 2 and "\n#77" not in text and "\x1b" not in text
    assert data.read_bytes() == before


@pytest.mark.parametrize("task_id", ["1", "3", "4", "9223372036854775807"])
def test_only_a_currently_queued_task_can_be_closed(data, task_id):
    with closing(TaskStore(data)) as db:
        db.done(db.add("done").id)
        db.add("waiting")
        db.add("in progress", activate=True)
        old = db.db.execute("SELECT * FROM history").fetchall()
    assert cli.main(["tasks", "close", task_id]) == 1
    with closing(TaskStore(data)) as db:
        assert [t.status for t in db.list()] == ["done", "queued", "active"]
        assert db.db.execute("SELECT * FROM history").fetchall() == old


@pytest.mark.parametrize("bad", ["0", "-1", "1.0", "2_0", "9223372036854775808", "0" * 19 + "1"])
def test_reject_invalid_ids_before_opening_a_store(data, bad, capsys):
    with pytest.raises(SystemExit) as exc:
        cli.main(["tasks", "close", bad])
    assert exc.value.code == 2 and not data.exists()
    assert "positive task ID" in capsys.readouterr().err


def test_recheck_status_and_do_not_close_the_same_request_twice(data):
    with closing(TaskStore(data)) as db:
        db.add("duplicate")
        db.add("duplicate", activate=True)
        assert cli.main(["tasks", "list"]) == 0
        db.activate(1)
        assert cli.main(["tasks", "close", "1"]) == 1
        assert cli.main(["tasks", "close", "2"]) == 0
        assert cli.main(["tasks", "close", "2"]) == 1
        assert db.get(1).status == "active" and db.get(2).status == "done"
        assert db.db.execute("SELECT task_id FROM history WHERE kind='task_closed'").fetchall() == [(2,)]


def test_refuse_during_live_work_and_roll_back_if_history_is_unwritable(data, capsys):
    with closing(TaskStore(data)) as db:
        db.add("sample")
        db.add("in progress", activate=True)
        with acting():
            assert cli.main(["tasks", "close", "1"]) == 1
            assert cli.main(["tasks"]) == 0
        assert db.get(1).status == "queued"
        db.db.execute("DROP TABLE history")
        assert cli.main(["tasks", "close", "1"]) == 1
        assert db.get(1).status == "queued"
        assert "Traceback" not in capsys.readouterr().err


def test_invalid_file_is_not_repaired_or_replaced(data, capsys):
    data.parent.mkdir()
    data.write_bytes(b"not a task database")
    assert cli.main(["tasks", "list"]) == 1
    assert cli.main(["tasks", "close", "1"]) == 1
    assert data.read_bytes() == b"not a task database"
    assert "Traceback" not in capsys.readouterr().err


def test_another_writer_cannot_be_interrupted(data):
    with closing(TaskStore(data)) as db:
        db.add("later")
        db.add("first", activate=True)
        db.db.execute("BEGIN IMMEDIATE")
        assert cli.main(["tasks", "close", "1"]) == 1
        db.db.rollback()
        assert db.get(1).status == "queued"


def test_explicit_config_changes_only_the_selected_queue(tmp_path, monkeypatch, capsys):
    import json

    monkeypatch.delenv("FREEFALL_DATA_DIR", raising=False)
    monkeypatch.setattr("freefall.safety.acting.lock_path", lambda: tmp_path / "acting.lock")
    first, second = tmp_path / "private", tmp_path / "work #2%"
    for folder in (first, second):
        with closing(TaskStore(folder / "tasks.sqlite")) as db:
            db.add(folder.name)
            db.add("other", activate=True)
    config = tmp_path / "work.toml"
    config.write_text("data_dir = " + json.dumps(str(second)), encoding="utf-8")
    args = ["tasks", "--config", str(config)]
    assert cli.main([*args, "list", "--titles"]) == 0
    text = capsys.readouterr().out
    assert "work #2%" in text and "private" not in text
    assert cli.main([*args, "close", "1"]) == 0
    for folder, expected in [(first, "queued"), (second, "done")]:
        with closing(TaskStore(folder / "tasks.sqlite")) as db:
            assert db.get(1).status == expected


def test_non_file_is_refused_without_creating_any_content(data):
    data.mkdir(parents=True)
    assert cli.main(["tasks"]) == 1
    assert cli.main(["tasks", "close", "1"]) == 1
    assert not list(data.iterdir())


def test_empty_queue_and_unknown_id_do_not_reinitialize_an_existing_store(data, capsys):
    with closing(TaskStore(data)) as db:
        db.done(db.add("finished").id)
    before = data.read_bytes()
    assert cli.main(["tasks", "list", "--titles"]) == 0
    assert "No unfinished" in capsys.readouterr().out
    assert cli.main(["tasks", "close", "99"]) == 1
    assert data.read_bytes() == before

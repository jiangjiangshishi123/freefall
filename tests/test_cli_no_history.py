"""A one-off CLI run need not share task context or leave a replay behind."""

from contextlib import closing

import pytest

from freefall import cli
from freefall.providers.fake import FakeProvider
from freefall.tasks import TaskStore
from test_voice_local import _fake_capture


def setup_run(monkeypatch, tmp_path, script):
    _fake_capture(monkeypatch)
    planner = FakeProvider(script=script)
    monkeypatch.setattr("freefall.providers.get_provider", lambda *_: planner)
    cfg = cli.Config(
        provider="fake:scripted",
        decider="fake",
        data_dir=str(tmp_path / "data"),
        runs_dir=str(tmp_path / "runs"),
        max_turns=3,
    )
    monkeypatch.setattr(cli, "load_config", lambda *_: cfg)
    return cfg, planner


def test_no_history_isolates_prior_requests_before_the_first_turn(monkeypatch, tmp_path):
    _, planner = setup_run(monkeypatch, tmp_path, ['note "session note"\n', 'done "ok"\n'])
    path = tmp_path / "data" / "tasks.sqlite"
    with closing(TaskStore(path)) as old:
        old.add("earlier customer")
        old.note("earlier note")
        old.add("one-off request")
    before = path.read_bytes()
    # Exercise the history policy independently of whether the CLI exposes the flag.
    args = cli.build_parser().parse_args(["run", "--no-tap", "--text", "one-off request"])
    args.no_history = True
    # Let the command validate and prepare the request before the async loop.
    assert cli.cmd_run(args) == 0
    first, second = [call["messages"][-1].content for call in planner.calls]
    assert "earlier customer" not in first
    assert "one-off request" in first
    assert "session note" in second and "earlier note" not in second
    # Even the unfinished task of the same name must stay resumable.
    assert path.read_bytes() == before
    assert not (tmp_path / "runs").exists()


def test_no_history_keeps_a_task_list_in_memory_and_prints_timings(monkeypatch, tmp_path, capsys):
    _, planner = setup_run(monkeypatch, tmp_path, 'done "ok"\n')
    assert cli.main(["run", "--no-history", "--no-tap", "--text", "first", "--text", "second"]) == 0
    first, second = [call["messages"][-1].content for call in planner.calls]
    assert "#1 [active] first" in first and "#2 [active] second" in second
    out = capsys.readouterr().out
    assert "task list: 2 of 2 done" in out and "Per-action clocks" in out
    assert "log: None" not in out and "history off" in out
    assert not (tmp_path / "data").exists()
    assert not (tmp_path / "runs").exists()


def test_no_history_leaves_no_files_when_a_voice_run_exits_early(monkeypatch, tmp_path):
    setup_run(monkeypatch, tmp_path, 'done "ok"\n')

    async def silence(*args):
        return None

    monkeypatch.setattr(cli, "_voice_start", silence)
    assert cli.main(["run", "--no-tap", "--no-history", "--voice-file", "unused.wav"]) == 1
    assert not (tmp_path / "data").exists()
    assert not (tmp_path / "runs").exists()


def test_history_setting_is_per_run(monkeypatch, tmp_path):
    setup_run(monkeypatch, tmp_path, 'done "ok"\n')
    assert cli.main(["run", "--no-tap", "--text", "temporary", "--no-history"]) == 0
    assert cli.main(["run", "--no-tap", "--text", "ordinary"]) == 0
    with closing(TaskStore(tmp_path / "data" / "tasks.sqlite")) as store:
        assert [row.title for row in store.list()] == ["ordinary"]
    (log,) = (tmp_path / "runs").glob("*.jsonl")
    text = log.read_text(encoding="utf-8")
    assert "ordinary" in text and "temporary" not in text


def test_explicit_replay_directory_and_no_history_conflict(capsys):
    with pytest.raises(SystemExit) as exc:
        cli.build_parser().parse_args(["run", "--no-history", "--runs-dir", "logs"])
    assert exc.value.code == 2
    err = capsys.readouterr().err
    assert "--runs-dir" in err and "--no-history" in err and "not allowed with" in err

"""Session timings are projected at the writer, before anything goes to disk."""

import asyncio
import json
import os

import pytest
from test_routines import App

from freefall import cli, config
from freefall.clock import ActionTiming
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server.session import Session
from freefall.telemetry import read_run


def session(tmp_path, minimal=True, client=None):
    cfg = Config(
        provider="fake:demo",
        decider="fake",
        log_sessions=True,
        data_dir=str(tmp_path),
        runs_dir=str(tmp_path / "fixture"),
    )
    cfg.session_timings_only = minimal
    return Session(cfg, client)


@pytest.mark.parametrize("minimal", [True, False], ids=["timings", "regular"])
def test_answer_reaches_the_user_but_only_the_normal_log_keeps_its_text(tmp_path, monkeypatch, capsys, minimal):
    async def run():
        client = App(tmp_path)
        await client.session.close()
        client.session = session(tmp_path, minimal, client)
        monkeypatch.setattr(
            "freefall.server.session.get_provider", lambda *_: FakeProvider(script='done "Orchard is ready"\n')
        )
        try:
            await client.session.create(dict(mode="dry-run", modes=["dry-run"], target_app="FixtureApp"))
            client.frame()
            answer = await client.ask("Summarize the draft for Tangerine")
            assert "Orchard is ready" in answer["notes"]
            return client.session.telemetry.path
        finally:
            await client.session.close()

    path = asyncio.run(run())
    rows = read_run(path)
    assert [r["status"] for r in rows if r["type"] == "run_done"] == ["done"]
    assert len([r for r in rows if r["type"] == "timing"]) == 1
    capsys.readouterr()
    assert cli.main(["replay", str(path)]) == 0
    replay = capsys.readouterr().out
    assert "disp" in replay and "total" in replay
    if minimal:
        assert "Orchard" not in path.read_text() and "Tangerine" not in path.read_text()
        assert "Orchard" not in replay and "[action]" in replay
        assert all("task_id" not in row and "context" not in row for row in rows)
    else:
        assert "Orchard" in path.read_text() and "Tangerine" in path.read_text()
        assert "Orchard" in replay


def test_timing_fields_survive_and_extra_metadata_never_reaches_disk(tmp_path, capsys):
    async def run():
        current = session(tmp_path)
        log = current.telemetry
        try:
            marks = ActionTiming(
                1, 2, "press #2 SecretLabel", 0.0, 0.1, 0.12, 0.16, 0.17, 0.18, 0.23, 0.25, {"error": "SecretReason"}
            )
            log.event("turn", turn=1, frame_seq=4, context="SecretContext", grab_ms=0, encode_ms=2)
            log.event("turn_done", turn=1, text="SecretText", prose=["SecretProse"], ttft_ms=0)
            log.event("decision", backend="SecretVendor", answers=["SecretAnswer"], ms=25.5)
            log.event("timing", **marks.to_dict())
            log.event("run_done", status="asked", summary="SecretSummary", error="SecretProblem", commands=1, turns=1)
            assert b"Secret" not in log.path.read_bytes()
            return log.path, marks.clocks()
        finally:
            await current.close()

    path, expected = asyncio.run(run())
    rows = read_run(path)
    assert [r["type"] for r in rows] == ["turn", "turn_done", "decision", "timing", "run_done"]
    assert rows[0]["grab_ms"] == 0 and rows[0]["encode_ms"] == 2
    assert rows[1]["ttft_ms"] == 0 and rows[2]["ms"] == 25.5
    assert rows[3]["clocks"] == expected
    assert rows[4]["status"] == "asked"
    assert len(list(path.parent.iterdir())) == 1
    if os.name != "nt":
        assert path.stat().st_mode & 0o077 == 0
    assert cli.main(["replay", str(path)]) == 0
    output = capsys.readouterr().out
    assert "[action]" in output and "180" in output and "Secret" not in output


def test_unknown_events_and_unexpected_values_are_omitted_without_stringification(tmp_path):
    class Private:
        def __str__(self):
            raise AssertionError("unexpected string conversion")

    async def run():
        current = session(tmp_path)
        log = current.telemetry
        try:
            log.event("custom-private", payload=Private())
            log.event("turn", turn="private", frame_seq=Private(), context=Private())
            log.event("task_start", task_id="private", mode=["private"], instant="private")
            log.event(
                "timing",
                turn=1,
                index=2,
                command=Private(),
                frame_t=1.0,
                request_t=float("nan"),
                headers_t=10**400,
                dispatched_t=True,
                extra={"private": Private()},
                clocks={"private": "private"},
            )
            log.event("run_done", status={"private": True}, turns=True, commands="private", error=Private())
            log.event("stt_early", wait_ms=float("inf"))
            log.event("stt_early", wait_ms=0.0)
            return log.path
        finally:
            await current.close()

    path = asyncio.run(run())
    text = path.read_text()
    assert "private" not in text and "NaN" not in text and "Infinity" not in text
    rows = read_run(path)
    assert rows[0]["type"] == "task_start" and rows[0]["mode"] == "unknown"
    assert rows[1]["request_t"] is None and rows[1]["headers_t"] is None and rows[1]["dispatched_t"] is None
    assert rows[2]["status"] == "unknown" and rows[3]["wait_ms"] == 0 and len(rows) == 4


def test_skipped_repeats_and_missing_measurements_never_invent_a_dispatch(tmp_path, capsys):
    async def run():
        current = session(tmp_path)
        log = current.telemetry
        try:
            log.event(
                "timing",
                turn=1,
                index=1,
                command="click",
                frame_t=0,
                line_done_t=0.1,
                dispatched_t=2,
                extra={"repeat_skipped": True},
            )
            current._log_instant("scroll", "done", [ActionTiming(0, 1, "scroll", frame_t=1, dispatched_t=1.125)])
            return log.path
        finally:
            await current.close()

    path = asyncio.run(run())
    skipped, instant, end = read_run(path)
    assert skipped["dispatched_t"] is None and skipped["clocks"]["total"] is None
    assert instant["clocks"]["inference"] is None and instant["clocks"]["total"] == 125
    assert "scroll" not in path.read_text() and end["status"] == "done"
    assert cli.main(["replay", str(path)]) == 0
    assert "[skipped repeat]" in capsys.readouterr().out


def test_serve_requires_an_explicit_recording_and_does_not_enable_logging_by_default(tmp_path, monkeypatch):
    selected = []

    async def serve(host, port, cfg, on_listening=None, *, allow_remote=False):
        assert not allow_remote
        selected.append(cfg)

    monkeypatch.setattr("freefall.server.serve", serve)
    monkeypatch.setattr("freefall.typed_text.scrub_console", lambda: None)
    monkeypatch.setattr(config, "CONFIG_PATHS", [])
    for name in os.environ.copy():
        if name.startswith("FREEFALL_"):
            monkeypatch.delenv(name)
    args = ["serve", "--provider", "fake:demo", "--decider", "local", "--stt", "off"]
    assert cli.main(args + ["--timings-only"]) == 2 and not selected
    assert cli.main(args) == 0 and not selected[-1].log_sessions
    assert cli.main([*args, "--runs-dir", str(tmp_path), "--timings-only"]) == 0
    assert selected[-1].log_sessions and selected[-1].session_timings_only
    assert cli.main([*args, "--runs-dir", str(tmp_path)]) == 0
    assert not selected[-1].session_timings_only


def test_project_config_cannot_turn_a_timing_log_into_a_full_log(tmp_path, monkeypatch):
    path = tmp_path / "user.toml"
    path.write_text("log_sessions=true\nsession_timings_only=true\n")
    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr(config, "CONFIG_PATHS", [path, config.CWD_CONFIG])
    monkeypatch.delenv("FREEFALL_SESSION_TIMINGS_ONLY", raising=False)
    config.CWD_CONFIG.write_text("session-timings-only=false\n")
    assert config.load_config().session_timings_only


@pytest.mark.parametrize(
    "extra,label", [({"verdict": "deny"}, "[denied]"), ({"skipped": "interrupted"}, "[interrupted]")]
)
def test_an_instant_refusal_keeps_no_dispatch_or_client_details(tmp_path, extra, label):
    async def run():
        current = session(tmp_path)
        try:
            step = ActionTiming(
                0, 1, "open SecretPlace", frame_t=1, dispatched_t=2, extra={**extra, "error": "SecretFailure"}
            )
            current._log_instant("open", "stopped", [step])
            assert step.dispatched_t == 2
            return current.telemetry.path
        finally:
            await current.close()

    path = asyncio.run(run())
    start, end = read_run(path)
    assert start["command"] == label and start["clocks"]["dispatch"] is None and start["clocks"]["total"] is None
    assert "Secret" not in path.read_text() and end["status"] == "stopped"


def test_reusing_a_session_id_does_not_append_to_an_older_transcript(tmp_path):
    from freefall.clock import SessionClock
    from freefall.telemetry import Telemetry

    old = tmp_path / "private-session.jsonl"
    old.write_bytes(b"old transcript\n")
    log = Telemetry(tmp_path, SessionClock(), session_id="private-session", timings_only=True)
    try:
        log.event("run_done", status="done", summary="private words")
        assert "private" not in log.path.name and log.path != old
        assert "private" not in log.path.read_text()
    finally:
        log.close()
    assert old.read_bytes() == b"old transcript\n"


def test_timing_log_values_have_a_closed_vocabulary(tmp_path):
    async def run():
        current = session(tmp_path)
        log = current.telemetry
        try:
            for i in range(100):
                text = f"fixture-{i}"
                log.event("task_start", task_id=i, mode="background", title=text)
                log.event("turn_done", turn=i, ttft_ms=0, text=text, prose=[text])
                log.event("timing", turn=i, index=i, command=text, extra={"reply": text}, clocks={text: text})
                log.event("run_done", status=text, summary=text)
            return log.path
        finally:
            await current.close()

    path = asyncio.run(run())
    assert "fixture-" not in path.read_text()
    values = {v for row in path.read_text().splitlines() for v in json.loads(row).values() if isinstance(v, str)}
    assert values == {"task_start", "turn_done", "timing", "run_done", "background", "unknown", "[action]"}
    assert len(read_run(path)) == 400

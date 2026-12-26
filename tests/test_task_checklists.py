"""A checked item in a pasted task list is already done. No desktop or model."""

import asyncio
import json
from unittest.mock import AsyncMock

import pytest
from mcp.shared.memory import create_connected_server_and_client_session

from freefall import cli
from freefall.config import Config
from freefall.mcp import build
from freefall.server.session import Session
from freefall.tasks import queue
from test_task_list import scripted

MIXED = "Tasks:\n- [x] complete A\n- [ ] read B\n- [X] complete C\n- [ ] read B"
DONE = "Tasks:\n- [x] complete A\n- [X] complete C"
KEEP = "keep going if one fails"


@pytest.mark.parametrize(
    "text, pending",
    [
        (MIXED, ["read B", "read B"]),
        ("- [x] complete A\n- [ ] read B", ["read B"]),
        ("Do these:\r\n* [ ] [x] is a literal\r\n* [X] complete B", ["[x] is a literal"]),
        ("- [x] keep going if one fails\n- [ ] first\n- [ ] second", ["first", "second"]),
        ("- [ ] keep going if one fails\n- [ ] second", [KEEP, "second"]),
        ("- [x] A\n- [ ] Send only if approved", ["Send only if approved"]),
        ("1) [x] keep the label\n2. [ ] and this one", ["[x] keep the label", "[ ] and this one"]),
        ('- "[x] quoted"\n- [x](url)', ['"[x] quoted"', "[x](url)"]),
    ],
)
def test_only_a_mark_immediately_after_a_bullet_counts(text, pending):
    assert queue.split(text) == queue.TaskList(pending)


@pytest.mark.parametrize(
    "text",
    [
        "Make a note with:\n- [x] first\n- [ ] second",
        "Send Bob this email:\n- [ ] first\n- [x] second",
        "```markdown\n- [x] first\n- [ ] second\n```",
        "    - [x] first\n    - [ ] second",
        "> - [x] first\n> - [ ] second",
        "任务清单：\n1、查看日历\n- [x] 打开文件",
        "タスク一覧：\n- [ ] 開く\n２）確認",
    ],
)
def test_checkboxes_in_content_stay_with_the_original_request(text):
    assert queue.split(text) is None
    assert queue.from_texts([text]) == queue.TaskList([text])


@pytest.mark.parametrize(
    "text",
    [DONE, f"- [X] complete A\n{KEEP}", "- [x] A\n- B", "- [ ] A\n1. B", "- [ ] A\n  - [x] B", "- [ ]\n- [x] B"],
)
def test_unusable_checklists_never_fall_back_to_a_single_task(text):
    with pytest.raises(ValueError, match="Nothing was started"):
        queue.split(text)


def test_count_original_rows_and_preserve_the_limit_across_cli_arguments():
    full = "\n".join(f"- [ ] task {i}" for i in range(queue.MAX_ITEMS))
    assert len(queue.split(full).items) == queue.MAX_ITEMS
    with pytest.raises(ValueError, match="at most 20"):
        queue.split(full + "\n- [x] complete A")
    with pytest.raises(ValueError, match="at most 20"):
        queue.from_texts([full, "another task"])
    assert queue.from_texts([DONE + "\n" + KEEP, "first", "second"]) == queue.TaskList(["first", "second"])
    assert queue.from_texts(["- [x] first", "- [ ] second"]) == queue.TaskList(["second"])
    assert queue.split(MIXED + "\n" + KEEP) == queue.TaskList(["read B", "read B"], keep_going=True)
    with pytest.raises(ValueError, match="already checked"):
        queue.from_texts([DONE, KEEP, "- [X] third"])


def session():
    s = Session(Config(provider="fake:scripted", decider="fake"), ws=object())
    s.emit = AsyncMock()
    assert not s.local and s.mode == "dry-run"
    return s


def no_side_effects(s):
    assert s.capture is None and s.ring.seq == 0 and s.telemetry is None and not s.acted
    assert not s.tasks.list() and not s.user_tasks
    assert s.tasks.db.execute("SELECT count(*) FROM history").fetchone()[0] == 0
    assert s.job is None and s.list_job is None and s.list is None


def test_typed_rejection_does_not_create_a_task_and_the_session_stays_usable():
    async def go():
        s = session()
        seen = []
        scripted(s, ["done"] * 4, seen)
        try:
            for text in (DONE, "- [X] complete A\n" + KEEP):
                await s.receive(json.dumps({"type": "input.text.append", "data": {"text": text}}))
                no_side_effects(s)
                assert not seen
                error = s.emit.await_args.kwargs
                assert error["code"] == "invalid_task_list"
                assert "already checked" in error["message"] and "complete A" not in error["message"]
            first = await s.start("- [x] complete A\n- [ ] read B", user=True)
            await s.list_job
            assert len(first["list"]) == 1 and seen == ["read B"]
        finally:
            await s.close()

    asyncio.run(go())


def test_mcp_rejects_completed_lists_then_runs_only_pending_items():
    async def go():
        s = session()
        seen = []
        made = scripted(s, ["done"] * 6, seen)
        async with create_connected_server_and_client_session(build(s)) as client:
            done = await client.call_tool("freefall_run_task", {"text": DONE})
            assert done.isError and "already checked" in done.content[0].text
            no_side_effects(s)
            result = await client.call_tool("freefall_run_task", {"text": MIXED})
            assert not result.isError
            ids = json.loads(result.content[0].text)["list"]
            await s.list_job
            assert len(set(ids)) == 2 and seen == ["read B", "read B"]
            assert made[0].gate is not made[1].gate and made[1].carried == [made[0]]
            assert not s.user_tasks and not s.acted and s.capture is None

    asyncio.run(go())


def test_local_mcp_checks_a_completed_list_before_looking_for_a_desktop():
    class NoDesktop:
        local = True
        mode = "dry-run"

        def validate_mode(self, mode):
            assert mode == self.mode

        @property
        def capture(self):
            pytest.fail("an already completed list reached desktop setup")

    with pytest.raises(ValueError, match="already checked"):
        asyncio.run(Session.call(NoDesktop(), "run_task", text=DONE))


@pytest.mark.parametrize("status", ["stopped", "asked"])
def test_a_decline_or_question_stops_the_remaining_items_even_with_keep_going(status):
    async def go():
        s = session()
        seen = []
        scripted(s, [status, "done"], seen)
        try:
            await s.start(MIXED + "\n" + KEEP, user=True)
            await s.list_job
            assert seen == ["read B"]
            assert [t["state"] for t in await s.call("tasks")][1:] == ["stopped"]
        finally:
            await s.close()

    asyncio.run(go())


def test_a_checked_followup_does_not_change_a_running_list_or_enable_keep_going():
    async def go():
        s = session()
        hold = asyncio.Event()
        seen = []
        scripted(s, ["hold:error", "done"], seen, hold)
        try:
            await s.start("1. first\n2. second", user=True)
            before = s.tasks.list()
            with pytest.raises(ValueError, match="already checked"):
                await s.start("- [x] complete A\n" + KEEP, user=True)
            assert s.tasks.list() == before and not s.list[0].keep_going
            hold.set()
            await s.list_job
            assert seen == ["first"]
        finally:
            hold.set()
            await s.close()

    asyncio.run(go())


def test_cli_filters_before_session_setup(monkeypatch, capsys):
    start = AsyncMock(return_value=0)
    monkeypatch.setattr(cli, "_run_async", start)
    monkeypatch.setattr(cli, "load_config", lambda *_: Config(provider="fake:scripted", decider="fake"))
    assert cli.main(["run", "--text", DONE]) == 2
    start.assert_not_awaited()
    assert "already checked" in capsys.readouterr().err
    assert cli.main(["run", "--text", MIXED, "--text", "last"]) == 0
    assert start.await_args.args[0].task_list == queue.TaskList(["read B", "read B", "last"])

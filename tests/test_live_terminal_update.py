"""A task is done in the store while the app is still receiving its final update."""

import asyncio
from unittest.mock import AsyncMock

import pytest

from freefall.config import Config
from freefall.live.agent import LiveAgent
from freefall.live.base import LiveEvent
from freefall.live.fake import FakeLiveBackend
from freefall.providers.fake import FakeProvider
from freefall.server.session import Session
from freefall.types import Frame


@pytest.mark.parametrize("text", ["prepare a draft", "scroll down"])
@pytest.mark.parametrize("close_live", [False, True])
def test_close_during_final_task_update(monkeypatch, text, close_live):
    monkeypatch.setattr("freefall.server.session.get_provider", lambda *_: FakeProvider(script='say "Which folder?"\n'))

    async def run():
        session = Session(Config(provider="fake", decider="fake"), ws=object())
        session.ring.push(Frame(b"fixture", 100, 80, session.clock.now()))
        session.request = AsyncMock(return_value={"ok": True, "at": 1})
        agent = session.live = LiveAgent(session, FakeLiveBackend(), None, None)
        sending, drain = asyncio.Event(), asyncio.Event()
        received = []

        async def emit(kind, **data):
            if kind == "task.updated":
                if data["state"] == "done":
                    sending.set()
                    await drain.wait()
                received.append(data["state"])
            elif kind == "computer.label.updated":
                received.append(data["label"])

        session.emit = emit
        try:
            call = LiveEvent("tool_call", call_id="a", name="task", args={"op": "delegate", "text": text})
            await agent._on_event(call)
            await sending.wait()
            job, tools = session.job, list(agent.tasks)
            assert session.current is None and not job.done()
            assert session.describe(session.tasks.recent(1)[0])["state"] == "done"
            if close_live:
                await session.live_stop()  # the app stays connected
            drain.set()
            await asyncio.gather(job, *tools, return_exceptions=True)
            session.request.assert_awaited_once()
            assert received[-2:] == ["done", "Listening"], received
        finally:
            drain.set()
            await session.close()

    asyncio.run(asyncio.wait_for(run(), 3))

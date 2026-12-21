"""Returning a completed Responses stream to its pool needs no new request."""

import asyncio

import httpx
import pytest

from freefall.providers import openai_responses
from freefall.providers.base import Message


@pytest.mark.parametrize("terminal", [b"[DONE]", b'{"type":"response.completed","response":{}}'])
@pytest.mark.parametrize("ending", ["eof", "held", "reset", "extra"])
def test_buffered_end_after_a_completed_response(monkeypatch, terminal, ending):
    class Body(httpx.AsyncByteStream):
        resumed = closed = False

        async def __aiter__(self):
            yield b'data: {"type":"response.output_text.delta","delta":"first"}\n\n'
            yield b"data: " + terminal + b"\n\n"
            self.resumed = True
            if ending == "held":
                await asyncio.Future()
            if ending == "reset":
                raise httpx.ReadError("connection closed after completion")
            if ending == "extra":
                yield b'data: {"type":"response.output_text.delta","delta":"later"}\n\n'

        async def aclose(self):
            self.closed = True

    async def run():
        body = Body()
        transport = httpx.MockTransport(lambda _: httpx.Response(200, stream=body))
        async with httpx.AsyncClient(transport=transport) as client:
            monkeypatch.setattr(openai_responses, "client", lambda _: client)
            provider = openai_responses.OpenAIResponses(
                "fixture", api_key="fixture", base_url="https://fixture.invalid"
            )
            reply = provider.stream([Message("user", "fixture")])
            assert [text async for text in reply] == ["first"]
        assert body.resumed and body.closed

    asyncio.run(asyncio.wait_for(run(), 2))


@pytest.mark.parametrize("held", [False, True])
@pytest.mark.parametrize("cancel", [False, True])
def test_finished_response_awaits_transport_close(monkeypatch, held, cancel):
    async def run():
        closing, release, closed = asyncio.Event(), asyncio.Event(), asyncio.Event()

        class Body(httpx.AsyncByteStream):
            async def __aiter__(self):
                yield b"data: [DONE]\n\n"
                if held:
                    await asyncio.Future()

            async def aclose(self):
                closing.set()
                await release.wait()
                closed.set()
                raise httpx.CloseError("fixture close")

        transport = httpx.MockTransport(lambda _: httpx.Response(200, stream=Body()))
        async with httpx.AsyncClient(transport=transport) as client:
            monkeypatch.setattr(openai_responses, "client", lambda _: client)
            provider = openai_responses.OpenAIResponses(
                "fixture", api_key="fixture", base_url="https://fixture.invalid"
            )
            reply = provider.stream([Message("user", "fixture")])
            task = asyncio.create_task(anext(reply, None))
            await closing.wait()
            if cancel:
                task.cancel("first")
                await asyncio.sleep(0)
                task.cancel("second")
            release.set()
            if cancel:
                with pytest.raises(asyncio.CancelledError, match="first"):
                    await task
            else:
                with pytest.raises(httpx.CloseError, match="fixture close"):
                    await task
            assert closed.is_set()

    asyncio.run(asyncio.wait_for(run(), 2))

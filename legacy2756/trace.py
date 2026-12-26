import asyncio
from io import BytesIO
from unittest.mock import patch

import httpx
from PIL import Image
from freefall.decide import openai_decisions as decisions
from freefall.decide.base import risk
from freefall.types import Frame


async def check():
    jpeg = BytesIO()
    Image.new("RGB", (64, 48), "blue").save(jpeg, "JPEG")
    frame = Frame(jpeg.getvalue(), 64, 48, 0)
    adapter = decisions.OpenAIDecisions(base_url="https://fixture.invalid")
    called = []
    hold, ready = asyncio.Event(), asyncio.Event()

    async def handle(request):
        i = len(called) + 1
        called.append(i)
        if i == 1:
            ready.set()
            await hold.wait()
        return httpx.Response(200, json={"answers": [{"name":"risk", "type":"score", "score":i}]})

    async with httpx.AsyncClient(transport=httpx.MockTransport(handle), trust_env=False) as client:
        with (
            patch.object(adapter, "api_key", "fixture"),
            patch.object(decisions, "client", return_value=client),
            patch.object(decisions, "image_part", wraps=decisions.image_part) as encoded,
        ):
            first = asyncio.create_task(adapter.decide([risk()], text="first", images=[frame]))
            await asyncio.wait_for(ready.wait(), 5)
            second = await adapter.decide([risk()], text="second", images=[frame])
            print("Overlapping requests", len(called), "| JPEG encodings", encoded.call_count)
            hold.set()
            answers = await first
            print("Independent answers", answers[0].score, second[0].score)
            await adapter.decide([risk()], text="later", images=[frame])
            print("With one later request", len(called), "| JPEG encodings", encoded.call_count)


asyncio.run(check())

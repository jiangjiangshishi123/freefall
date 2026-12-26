import asyncio
from unittest.mock import patch
from scripts import bench_decision_overlap as bench

original = bench.Judge.decide
async def observe(self, questions, **kwargs):
    print("decision batch", [q.name for q in questions], flush=True)
    return await original(self, questions, **kwargs)
with patch.object(bench.Judge, "decide", observe):
    try:
        result=asyncio.run(bench.trial("continue", prefill_ms=0,delay_ms=0))
        print("outcome",result["outcome"])
    except RuntimeError as exc:
        print("outcome",type(exc).__name__,str(exc))

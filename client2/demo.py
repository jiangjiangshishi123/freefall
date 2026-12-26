"""Use synthetic tasks, a loopback receiver and the fake OS backends only."""
import asyncio
import json
import os
import subprocess
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

async def main():
    tasks = []
    async def receive(ws):
        try:
            async for raw in ws:
                if isinstance(raw, bytes):
                    continue
                message = json.loads(raw)
                if message["type"] == "session.create":
                    assert message["data"]["mode"] == "dry-run"
                    data = {"brain":"loopback-test", "session":"test", "provider":"fake:demo"}
                    await ws.send(json.dumps({"type":"session.created","data":data}))
                if message["type"] == "input.text.append":
                    tasks.append(message["data"]["text"])
                    data = {"title":"fixture", "task_id":1, "state":"done", "origin":"user"}
                    await ws.send(json.dumps({"type":"task.updated","data":data}))
        except ConnectionClosed:
            pass
    async with serve(receive,"127.0.0.1",0,max_size=8 << 20) as server:
        url = "ws://127.0.0.1:%d/v1/session" % server.sockets[0].getsockname()[1]
        sample = 'Draft_A19_测试 "notes"\r\n' + 'x'*1120 + ' C:\\Reports\\'
        print("Test with a loopback WebSocket stub and synthetic data only")
        for name in ("freefall-linux","freefall-windows"):
            print(name)
            for mode, text in [
                ("argv", sample),
                ("argv", "x"*(1<<20)),
                ("bare", sample),
                ("stdin", sample),
                ("stdin", "x"*(1<<20)),
                ("stdin", "x"*((1<<20)+1)),
            ]:
                tasks.clear()
                argv = ["clients/target/debug/"+name, "--fake", "--brain", url]
                raw = None
                if mode == "argv":
                    argv += ["--text",text]
                elif mode == "stdin":
                    argv += ["--text-stdin"]
                    raw = text.encode()
                else:
                    raw = text.encode()
                details = f" {mode:5s} input={len(text.encode())} bytes in_argv={text in argv}"
                try:
                    run = await asyncio.to_thread(subprocess.run, argv, env={}, input=raw, capture_output=True,timeout=15)
                    why = run.stderr.decode(errors="replace").splitlines()
                    print(details, f"exit={run.returncode} received={len(tasks)} exact={tasks==[text]}", why[0] if why else "")
                except OSError as exc:
                    print(details,exc.errno,exc.strerror)
asyncio.run(main())

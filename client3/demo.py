"""Reproduce an interrupted CLI session with one result, fake OS and a loopback peer."""
import asyncio
import json
import subprocess
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

async def main():
    scenario = None
    acknowledgements = []
    async def peer(ws):
        async def emit(event, data):
            await ws.send(json.dumps({"type":event,"session":"demo","data":data}))
        try:
            async for raw in ws:
                if isinstance(raw,bytes):
                    continue
                event = json.loads(raw)
                if event["type"] == "session.create":
                    assert event["data"]["input_backend"] in ("fake", "none", "dry-run", "guide"),event["data"]["input_backend"]
                    await emit("session.created", {"session":"demo","brain":"loopback","provider":"fake:demo","decider":"local","stt":"off"})
                if event["type"] == "input.text.append":
                    await emit("computer.commands", {"cmds":[dict(cmd_id="c1",line=scenario,mode=mode,frame_seq=1)]})
                if event["type"] == "computer.command.results":
                    acknowledgements.extend(event["data"]["results"])
                    await ws.close()
        except ConnectionClosed:
            pass
    async with serve(peer, "127.0.0.1", 0, max_size=8 << 20) as server:
        url=f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/v1/session"
        for name in ("freefall-linux","freefall-windows"):
            print(name, "with a simulated desktop")
            for mode, scenario in [("background","wait 0"), ("background","click 20 12"), ("dry-run","click 20 12")]:
                acknowledgements.clear()
                args=[f"clients/target/debug/{name}", "--fake", "--brain",url, "--private","Fixture", "--mode",mode,"--text","fixture"]
                r=await asyncio.to_thread(subprocess.run,args,env={},capture_output=True,timeout=10)
                print(" ",mode,scenario,"| peer", [(ack["ok"],(ack.get("observed") or {}).get("via")) for ack in acknowledgements])
                lines = r.stdout.decode().strip().splitlines()
                print("   ",*lines[3:],r.stderr.decode().strip(),"exit",r.returncode,sep=" | ")
asyncio.run(main())

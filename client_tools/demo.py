import subprocess, sys, tempfile
from pathlib import Path
with tempfile.TemporaryDirectory() as data:
    p = subprocess.Popen([sys.executable, "clients/scripts/fake_brain.py", "--data-dir", data],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env={})
    try:
        line = p.stdout.readline().strip()
        assert line.startswith("PORT "), line
        addr = f"ws://127.0.0.1:{int(line.split()[1])}/v1/session"
        for client in ("freefall-linux","freefall-windows"):
            body = "1. show a dry run\n2. show a dry run again\n3. show a final dry run"
            print(f"{client} --fake --mode dry-run --text {body!r}", flush=True)
            reply = subprocess.run([f"clients/target/debug/{client}", "--fake", "--mode", "dry-run", "--brain", addr, "--text", body],
                                   env={}, text=True, capture_output=True, timeout=36)
            print(reply.stdout,reply.stderr,sep="",end="")
            print("exit",reply.returncode,"| demo replies",reply.stdout.count("say: This is a dry run."),"of 3",flush=True)
    finally:
        p.stdin.close()
        p.wait(timeout=8)

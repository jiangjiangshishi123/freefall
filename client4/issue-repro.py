import subprocess, sys, tempfile
slow = """
import runpy, time
from freefall.server import session
load = session.load_task_modules
def delayed():
    if not session._task_path_loaded:
        time.sleep(5.5)
    return load()
session.load_task_modules = delayed
runpy.run_path("clients/scripts/fake_brain.py", run_name="__main__")
"""
for name in ("freefall-windows", "freefall-linux"):
    with tempfile.TemporaryDirectory() as tmp:
        p = subprocess.Popen([sys.executable, "-c", slow, "--data-dir", tmp],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             env={"PYTHONPATH": "src"}, text=True)
        try:
            port = p.stdout.readline().split()[1]
            url = f"ws://127.0.0.1:{port}/v1/session"
            r = subprocess.run(["clients/target/debug/" + name, "--fake", "--brain", url],
                               env={}, timeout=15, capture_output=True, text=True)
            print(name, r.returncode, r.stderr.strip(), flush=True)
        finally:
            p.stdin.close()
            p.wait(timeout=30)

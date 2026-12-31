"""Run from a Freefall checkout on macOS with .venv/bin/python.

Only local loopback sockets are used. Temporary home directories are private.
The offline provider is sufficient to exercise serve startup without a client.
"""
import contextlib
import os
import selectors
import signal
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HOST = "127.0.0.1"


def listener(port=0):
    sock = socket.socket()
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind((HOST, port))
        sock.listen()
        return sock
    except BaseException:
        sock.close()
        raise


def check(source, directory, port, size, hold):
    suffix = f"/.freefall/control-{port}.sock"
    pad = size - len(os.fsencode(directory)) - 1 - len(os.fsencode(suffix))
    if pad < 1:
        raise RuntimeError("Use a shorter temporary directory")
    home = directory / ("x" * pad)
    home.mkdir(mode=0o700)
    address = home / suffix[1:]
    assert len(os.fsencode(address)) == size
    env = dict(
        HOME=str(home),
        CFFIXED_USER_HOME=str(home),
        TMPDIR=str(home),
        PYTHONPATH=str(source),
        PYTHONNOUSERSITE="1",
        PATH="/usr/bin:/bin",
        LANG="en_US.UTF-8",
    )
    command = [
        sys.executable, "-Bu", "-m", "freefall", "serve", "--host", HOST,
        "--port", str(port), "--stt", "off", "--provider", "fake:demo",
    ]
    with contextlib.ExitStack() as stack:
        test_socket = listener(port)
        if hold:
            stack.enter_context(test_socket)
        else:
            test_socket.close()
        server = subprocess.Popen(
            command, cwd=home, env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )
        output = b""
        try:
            deadline = time.monotonic() + 20
            with selectors.DefaultSelector() as selector:
                selector.register(server.stdout, selectors.EVENT_READ)
                while time.monotonic() < deadline:
                    if not selector.select(0.25):
                        continue
                    data = os.read(server.stdout.fileno(), 8192)
                    if not data:
                        break
                    output += data
                    if b"brain listening on " in output:
                        assert address.is_socket() and not hold
                        server.send_signal(signal.SIGTERM)
                        break
                else:
                    raise TimeoutError("No startup result within 20 seconds")
            output += server.communicate(timeout=10)[0]
        finally:
            if server.poll() is None:
                server.kill()
                server.wait()
    with listener(port):
        pass
    print(size, "held" if hold else "free", "exit", server.returncode,
          "traceback", b"Traceback" in output, "home shown", os.fsencode(home) in output)
    for line in output.splitlines():
        if line.startswith((b"error:", b"brain listening on ")):
            print(line.replace(os.fsencode(home), b"<test-home>").decode(errors="replace"))


def main():
    if sys.platform != "darwin":
        raise SystemExit("These byte lengths were measured on macOS")
    source = Path.cwd() / "src"
    assert (source / "freefall/cli.py").is_file()
    with listener() as test_socket:
        port = test_socket.getsockname()[1]
    for size, hold in ((104, False), (103, True), (103, False)):
        with tempfile.TemporaryDirectory(dir="/tmp") as directory:
            check(source, Path(directory), port, size, hold)


if __name__ == "__main__":
    main()

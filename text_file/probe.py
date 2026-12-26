"""Read a synthetic file through the CLI. The stubbed loop cannot open a desktop."""
import errno
import os
import subprocess
import sys
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import AsyncMock, patch

from freefall import cli
from freefall.tasks import queue

payload = "x" * (1024 * 1024)
try:
    check = subprocess.run(
        [sys.executable, "-I", "-S", "-c", "pass", "--text", payload],
        stdin=subprocess.DEVNULL, env={"PATH": os.defpath}, timeout=8, check=True
    )
    print("One 1 MiB text argument | accepted by this OS")
except OSError as exc:
    if exc.errno != errno.E2BIG and getattr(exc, "winerror", 0) != 206:
        raise
    print("One 1 MiB text argument | process launch refused", errno.errorcode.get(exc.errno, "too long"))

with TemporaryDirectory() as temp, ExitStack() as stack:
    guards = [stack.enter_context(patch(name, side_effect=AssertionError(name))) for name in (
        "builtins.input", "socket.socket.connect", "socket.create_connection", "httpx.AsyncClient.send",
        "freefall.capture.backends.make_backend", "freefall.capture.capturer.Capturer.start",
        "freefall.act.backend.make_input_backend", "freefall.providers.get_provider",
    )]
    stack.enter_context(patch.object(cli, "load_config", return_value=cli.Config(provider="fake:demo", stt="off")))
    run = stack.enter_context(patch.object(cli, "_run_async", new_callable=AsyncMock))
    run.return_value=0
    path = Path(temp) / "request.txt"
    cases = [
        ("UTF-8 file", payload.encode()),
        ("BOM and two lines", b"\xef\xbb\xbf1. first\r\n2. second\r\n"),
        ("malformed byte", b"secret-marker\xff"),
        ("one byte too many", payload.encode() + b"x"),
    ]
    for label, raw in cases:
        path.write_bytes(raw)
        run.reset_mock()
        hidden = StringIO()
        with redirect_stderr(hidden), redirect_stdout(hidden):
            try:
                rc=cli.main(["run","--text-file",str(path)])
            except SystemExit as stop:
                rc=stop.code
        assert "secret-marker" not in hidden.getvalue()
        content=run.await_args.args[0].text if run.await_count else ""
        items=queue.from_texts([content]).items if content else []
        print(f"{label:20} exit {rc} handoffs {run.await_count} characters {len(content)} tasks {len(items)}")
        if label=="UTF-8 file" and rc==0:
            assert content==payload
        if label=="BOM and two lines" and rc==0:
            assert items==["first","second"]
    assert not any(call.called for call in guards)
    print("Confirmation, backend, provider and network attempts 0")

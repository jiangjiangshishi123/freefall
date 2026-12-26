import contextlib
from io import StringIO
from pathlib import Path
import tempfile

import pytest

from freefall import cli
from freefall.tasks import TaskStore
from test_cli_task_history import run_request


def run():
    with tempfile.TemporaryDirectory() as tmp, pytest.MonkeyPatch.context() as patch:
        data = Path(tmp)
        patch.setattr("freefall.safety.acting.lock_path", lambda: data / "acting.lock")
        with contextlib.redirect_stdout(StringIO()):
            run_request(patch, data, "old draft", 'note "preserve"\n', max_turns=1)
            run_request(patch, data, "keep for later", 'note "use blue"\n', max_turns=1)
            before = run_request(patch, data, "third job", 'done "ok"\n')[0]
        print("Before cleanup | old draft and keep for later both queued")
        assert "#1 [queued] old draft" in before and "#2 [queued] keep for later" in before
        for args in [["tasks"], ["tasks","list","--titles"], ["tasks","close","1"]]:
            print("$ freefall", *args)
            out, err = StringIO(), StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                try:
                    rc = cli.main(args)
                except SystemExit as exc:
                    rc = exc.code
            if rc:
                assert "invalid choice" in err.getvalue() and "tasks" in err.getvalue()
                print("exit", rc, "| no tasks command in this checkout")
            else:
                print(out.getvalue().rstrip())
        with contextlib.redirect_stdout(StringIO()):
            after = run_request(patch, data, "check progress", ["task activate 2\n", 'done "ok"\n'])
        print("Next prompt | old draft:", "old draft" in after[0], "| keep for later:", "keep for later" in after[0])
        assert "#2 [active] keep for later" in after[1] and "use blue" in after[1]
        with contextlib.closing(TaskStore(data / "tasks.sqlite")) as db:
            closed = db.db.execute("SELECT task_id FROM history WHERE kind='task_closed'").fetchall()
            print("Notes kept:", db.notes(1)==["preserve"], "| resumed #2:", db.active().id==2, "| closed IDs:", [i for i, in closed])
            assert db.notes(1)==["preserve"] and db.active().id==2
            assert ("old draft" in after[0]) == (closed == [])


if __name__ == "__main__":
    run()

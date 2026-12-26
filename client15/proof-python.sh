(
set -eu
home="$(mktemp -d)"
trap 'rmdir "$home" 2>/dev/null || true' EXIT
env -i WITH_RELATED=no PATH=/usr/bin:/bin HOME="$home" PYTHONPATH="$PWD/src:$PWD/tests" \
  PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 "$PWD/.venv/bin/python" -B - <<'PY'
import os,subprocess as sp,shutil,sys,tempfile
from pathlib import Path
root=Path.cwd()
base="97ea463fa60fb9d44dce1b1114b1c0ff58abacb9"
def archive(ref,folder):
    folder.mkdir()
    with sp.Popen(["git","archive",ref,"src","tests","clients","protocol","pyproject.toml"],stdout=sp.PIPE) as p:
        sp.run(["tar","-xf","-","-C",folder],stdin=p.stdout,check=True)
        assert p.wait()==0
def combined(work):
    env=dict(os.environ,GIT_INDEX_FILE=str(work/"index"))
    def git(*args,data=None):
        return sp.check_output(["git",*args],input=data,env=env)
    git("read-tree","0e1b13645526c67258cc72fc3b19b656935fd260")
    for start,end in (
        ("a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a","1d4528b320980d6f79e480b88ae80603fcd1fa10"),
        (base,"2266dd678b7df4eae8e59d073b5014c072cbf69d"),(base,"HEAD")):
        git("apply","--cached","--3way","-",data=git("diff","--binary",start,end))
    tree=git("write-tree").decode().strip()
    print("Combined tree",tree)
    assert tree=="648fedc88152feca2a0cac683a753cb6d61d17ff"
    folder=work/"combined"
    archive(tree,folder)
    return folder
guard=r'''from contextlib import ExitStack,contextmanager
from unittest.mock import patch

FORBIDDEN=(
    "socket.socket.connect","socket.socket.connect_ex","socket.create_connection","socket.getaddrinfo",
    "httpx.Client.send","httpx.AsyncClient.send","httpx.Client.request","httpx.AsyncClient.request",
    "freefall.capture.backends.make_backend","freefall.capture.backends.SCKBackend.__init__",
    "freefall.capture.backends.MSSBackend.__init__","freefall.capture.capturer.Capturer.start",
    "freefall.capture.capturer.Capturer.capture_once","freefall.capture.displays.pick_display",
    "freefall.capture.displays.list_displays","freefall.capture.displays.cursor_position",
    "freefall.act.backend.make_input_backend","freefall.act.backend.live_backend",
    "freefall.act.quartz.QuartzBackend.__init__","freefall.act.executor.Executor.__init__",
    "freefall.telemetry.Telemetry.__init__",
)

@contextmanager
def isolated():
    with ExitStack() as stack:
        blocked={name:stack.enter_context(patch(name,side_effect=AssertionError("blocked "+name))) for name in FORBIDDEN}
        try:
            yield
        finally:
            touched=[name for name,mock in blocked.items() if mock.called]
            assert not touched, touched
            print("Guarded calls: capture=0 display=0 cursor=0 HTTP=0 socket=0 input=0 telemetry=0")

def verify(session):
    assert session.ws is not None and not session.local
    assert session.mode=="dry-run" and session.modes=={"dry-run"} and not session.consent
    assert session.capture is None and session.ring.seq==0 and not session.ring.latest()
    assert session.telemetry is None and not session.tasks.on_disk
    assert session.warming is None and session.connecting is None
    assert not session.pending and not session.acted and not session.action_times and not session.held'''
probe_body=r'''import asyncio
from unittest.mock import AsyncMock

samples={
    "pending": "Tasks:\n- [x] Completed one\n- [ ] Read new\n- [X] Completed two\n- [ ] Compare new",
    "done": "Tasks:\n- [x] Completed one\n- [X] Completed two",
    "content": "Make a note with:\n- [x] Completed one\n- [ ] Read new",
}

async def run():
    from freefall.config import Config
    from freefall.server.session import Session
    from test_task_list import scripted
    for entry in ("typed","MCP"):
        for label,text in samples.items():
            s=Session(Config(provider="fake:scripted",decider="fake",log_sessions=False),ws=object())
            verify(s)
            s.emit=AsyncMock()
            seen=[]
            scripted(s,["done"]*5,seen)
            try:
                try:
                    if entry=="typed":
                        await s.start(text,user=True)
                    else:
                        await s.call("run_task",text=text)
                except ValueError:
                    assert label=="done" and s.job is None and s.list_job is None
                    assert not seen and not s.tasks.list()
                if s.list_job: await s.list_job
                elif s.job: await s.job
                verify(s)
                assert not any(c.args[0]=="computer.commands" for c in s.emit.await_args_list)
                print(entry,label,"tasks",len(s.tasks.list()),"planner calls",len(seen),
                      "checked tasks",sum(t.startswith(("[x]","[X]")) for t in seen),
                      "single original",seen==[text])
            finally:
                await s.close()
            verify(s)

with isolated():
    asyncio.run(run())'''
pytest_body=r'''import sys

with isolated():
    import pytest
    from freefall.server.session import Session
    original=Session.__init__
    checked=[]
    def tracked(self,*args,**kw):
        assert kw.get("ws") is not None
        original(self,*args,**kw)
        verify(self)
        checked.append(self)
    with patch.object(Session,"__init__",tracked):
        result=pytest.main(sys.argv[1:])
    for s in checked:
        verify(s)
    print("Session checks",len(checked),"dry-run, no frames, no commands")
raise SystemExit(result)'''
combo_body=r'''import asyncio,sqlite3
from unittest.mock import AsyncMock

async def combined():
    from freefall.config import Config
    from freefall.server.session import Session
    from freefall.tasks import queue
    from test_task_list import scripted
    assert queue.split("任务清单：\n1、打开备忘录\n2、打开日历").items==["打开备忘录","打开日历"]
    assert queue.split("タスク一覧：\n（１）メモを開く\n（２）カレンダーを開く").items==["メモを開く","カレンダーを開く"]
    assert queue.split("任务清单：\n1、打开备忘录\n- [x] 打开日历") is None
    print("Chinese and Japanese numbering preserved. Mixed numbering stays one request.")
    s=Session(Config(provider="fake:scripted",decider="fake",log_sessions=False),ws=object())
    verify(s)
    s.emit=AsyncMock()
    seen=[]
    scripted(s,["done"]*4,seen)
    try:
        s.tasks.db.executescript("""CREATE TEMP TRIGGER reject_pending BEFORE INSERT ON tasks
            WHEN NEW.title='blocked' BEGIN SELECT RAISE(ABORT,'test refusal'); END;""")
        try:
            await s.start("Tasks:\n- [x] complete\n- [ ] first\n- [ ] blocked",user=True)
        except sqlite3.IntegrityError:
            pass
        else:
            raise AssertionError("expected rollback")
        assert not s.tasks.list() and not seen and not s.user_tasks
        assert not s.tasks.db.execute("SELECT count(*) FROM history").fetchone()[0]
        assert s.list_job is None and s.job is None
        print("Refused pending item: tasks=0 history=0 planner calls=0")
        await s.start("Tasks:\n- [x] blocked\n- [ ] first\n- [ ] first",user=True)
        await s.list_job
        assert seen==["first","first"] and len(s.tasks.list())==2
        print("Checked blocked item: pending tasks=2 planner calls=2 duplicate preserved")
        verify(s)
    finally:
        await s.close()
    verify(s)

with isolated():
    asyncio.run(combined())'''
def check(folder,body,*args,expected=0):
    with tempfile.TemporaryDirectory() as home:
        env=dict(HOME=home,PATH="/usr/bin:/bin",PYTHONDONTWRITEBYTECODE="1",
                 PYTEST_DISABLE_PLUGIN_AUTOLOAD="1",PYTHONPATH=os.pathsep.join([str(folder/"src"),str(folder/"tests")]))
        r=sp.run([sys.executable,"-B","-c",guard+"\n"+body,*args],cwd=folder,env=env,
                 stdout=sp.PIPE,stderr=sp.STDOUT,text=True)
    assert r.returncode==expected and "Guarded calls: capture=0" in r.stdout,r.stdout[-450:]
    if body==pytest_body:
        print(*r.stdout.strip().splitlines()[-3:],sep="\n")
    else:
        print(r.stdout.strip())
    return r.stdout
focus="tests/test_task_checklists.py"
checks=[focus,"tests/test_cli_task_input.py"]+["tests/test_task_list.py::test_"+name for name in (
    "a_list_splits_into_its_tasks","anything_else_stays_one_task","cli_texts_make_a_list_and_the_keep_going_line_is_not_a_task",
    "tasks_run_in_order_one_at_a_time","a_failed_task_stops_the_list_by_default",
    "keep_going_starts_the_next_task_after_a_failure","a_refused_task_is_a_failure_for_the_list",
    "a_stop_stops_the_task_and_the_rest_even_with_keep_going","a_question_for_the_user_stops_the_list")]
localized=["tests/test_task_list.py::test_"+name for name in (
    "localized_task_lists_preserve_the_item_text","localized_lists_preserve_ambiguous_requests_as_one",
    "localized_task_lists_keep_the_same_limit_without_truncating")]
with tempfile.TemporaryDirectory() as d:
    work=Path(d)
    old=work/"main"
    archive(base,old)
    shutil.copyfile(root/focus,old/focus)
    print("Main")
    check(old,probe_body)
    check(old,pytest_body,focus,"--tb=no",expected=1)
    print("PR")
    trace=check(root,probe_body)
    check(root,pytest_body,focus,"--tb=no")
    check(root,pytest_body,*checks,"--tb=short")
    if os.environ.get("WITH_RELATED")=="yes":
        folder=combined(work)
        check(folder,pytest_body,*checks,*localized,"--tb=short")
        assert check(folder,probe_body)==trace
        check(folder,combo_body)
PY
)

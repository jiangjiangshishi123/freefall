(
set -eu
py="${PYTHON:-$PWD/.venv/bin/python}"
home="$(mktemp -d "${TMPDIR:-/tmp}/cjk-replay.XXXXXXXXXX")"
trap 'rmdir "$home" 2>/dev/null || true' EXIT
env -i PATH=/usr/bin:/bin HOME="$home" TMPDIR="$home" GIT_CONFIG_NOSYSTEM=1 GIT_OPTIONAL_LOCKS=0 \
 PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 "$py" -I -B - <<'PY'
files={
'guard.py':r'''import os,sys,socket
from pathlib import Path
from contextlib import ExitStack,contextmanager
from unittest.mock import patch
ROOT=Path(os.environ["CHECK_ROOT"]).resolve()
OUT=Path(__file__).resolve().parent
BLOCKED_IMPORTS={"Quartz","AppKit","AVFoundation","ScreenCaptureKit","mss","pynput","sounddevice","pyaudio","freefall.accounts","freefall.mcp"}
BLOCKED_CALLS=(
    "socket.socket.connect","socket.socket.connect_ex","socket.socket.bind","socket.socket.listen",
    "socket.socket.sendto","socket.socket.accept","socket.create_connection","socket.getaddrinfo",
    "httpx.Client.__init__","httpx.AsyncClient.__init__","httpx.Client.send","httpx.AsyncClient.send",
    "httpx.Client.request","httpx.AsyncClient.request","subprocess.Popen","os.system","threading.Thread.start",
    "freefall.capture.backends.make_backend","freefall.capture.backends.SCKBackend.__init__",
    "freefall.capture.backends.MSSBackend.__init__","freefall.capture.capturer.Capturer.start",
    "freefall.capture.capturer.Capturer.capture_once","freefall.capture.displays.pick_display",
    "freefall.capture.displays.list_displays","freefall.capture.displays.cursor_position","freefall.capture.ring.FrameRing.push",
    "freefall.act.backend.make_input_backend","freefall.act.backend.live_backend","freefall.act.quartz.QuartzBackend.__init__",
    "freefall.act.executor.Executor.__init__","freefall.act.interrupt.UserInputMonitor.__init__",
    "freefall.telemetry.Telemetry.__init__","freefall.config.Config.api_key","freefall.config.Config.api_key_source",
    "freefall.config.load_config","freefall.config.Config.base_url","freefall.providers.get_provider",
    "freefall.decide.get_decider","freefall.server.session.get_provider","freefall.server.session.get_decider",
    "freefall.server.session.Session.create","freefall.server.session.Session.brain","freefall.server.session.Session.call",
    "freefall.server.session.Session.live_start","freefall.server.session.Session.live_act",
    "freefall.server.session.Session.media","freefall.server.session.Session.emit_media","freefall.server.session.Session.insert_answer",
    "freefall.server.session.Session.start_warming","freefall.server.session.Session.start_instant",
    "freefall.server.session.Session.warm_connections","freefall.server.listen","freefall.server.Hub.__init__",
    "freefall.providers.fake.FakeProvider.__init__","freefall.cli._run_async"
)
HITS=[]
def deny(which):
    HITS.append(which)
    raise AssertionError("forbidden call: "+which)
def audit(event,args):
    if event in ("socket.connect","socket.bind","socket.getaddrinfo","socket.sendto","subprocess.Popen","os.system","os.startfile"):
        deny(event)
    if event=="socket.__new__" and args[1] in (socket.AF_INET,socket.AF_INET6):
        deny("network socket")
    if event=="sqlite3.connect" and args[0]!=":memory:":
        deny("persistent database")
    if event=="open" and isinstance(args[0],(str,bytes)):
        path=Path(os.fsdecode(args[0]))
        if any(p in path.parts for p in (".freefall","Keychains",".codex",".ssh",".aws",".gnupg")):
            deny("sensitive file")
        if args[2] & (os.O_WRONLY|os.O_RDWR|os.O_CREAT|os.O_TRUNC):
            if not any(path.resolve().is_relative_to(scope) for scope in (ROOT,OUT)):
                deny("write outside dedicated paths")
class Block:
    def find_spec(self,fullname,path=None,target=None):
        if fullname in BLOCKED_IMPORTS:deny("native module "+fullname)
def verify(s):
    assert s.ws is not None and not s.local
    assert s.mode=="dry-run" and s.modes=={"dry-run"} and not s.consent
    assert s.capture is None and s.ring.seq==0 and not s.ring.latest()
    assert s.telemetry is None and not s.tasks.on_disk
    assert s.warming is None and s.connecting is None
    assert not s.pending and not s.acted and not s.action_times and not s.held
@contextmanager
def isolated(*,allow_session=False):
    assert Path.cwd().resolve().parent==ROOT
    assert not BLOCKED_IMPORTS.intersection(sys.modules)
    sys.meta_path.insert(0,Block())
    sys.addaudithook(audit)
    with ExitStack() as stack:
        blocked={name:stack.enter_context(patch(name,side_effect=AssertionError("blocked: "+name))) for name in BLOCKED_CALLS}
        from freefall.server.session import Session
        from freefall.tasks import queue
        import freefall.server.session as module
        assert Path(module.__file__).resolve()==Path("src/freefall/server/session.py").resolve()
        assert Path(queue.__file__).resolve()==Path("src/freefall/tasks/queue.py").resolve()
        original=Session.__init__
        tracked=[]
        def guarded(self,*args,**kw):
            if not allow_session or kw.get("ws") is None:deny("non-isolated Session")
            original(self,*args,**kw)
            verify(self)
            tracked.append(self)
        stack.enter_context(patch.object(Session,"__init__",guarded))
        try:
            yield
        finally:
            for s in tracked:verify(s)
            assert not HITS,HITS
            touched=[name for name,mock in blocked.items() if mock.called]
            assert not touched,touched
            assert not BLOCKED_IMPORTS.intersection(sys.modules)
            print("Guard assertions OK. Scripted sessions",len(tracked),
                  "native=0 input=0 capture=0 telemetry=0 HTTP=0 network=0 provider=0 account=0")
''',
'allowed-tests.json':r'''{
  "fixture_sha256": "db75545beb4b553e0b7c5d8513b4f525ceb7d5f1e3ce10f9e4c144314f67edc2",
  "localized": [
    "test_localized_task_lists_preserve_the_item_text",
    "test_localized_lists_preserve_ambiguous_requests_as_one",
    "test_localized_task_lists_keep_the_same_limit_without_truncating"
  ],
  "controls": [
    "test_a_list_splits_into_its_tasks",
    "test_anything_else_stays_one_task",
    "test_cli_texts_make_a_list_and_the_keep_going_line_is_not_a_task",
    "test_tasks_run_in_order_one_at_a_time",
    "test_a_failed_task_stops_the_list_by_default",
    "test_keep_going_starts_the_next_task_after_a_failure",
    "test_a_refused_task_is_a_failure_for_the_list",
    "test_a_stop_stops_the_task_and_the_rest_even_with_keep_going",
    "test_a_question_for_the_user_stops_the_list",
    "test_one_text_parses_as_before_and_several_make_a_list",
    "test_the_switch_is_a_whole_line_that_only_says_it",
    "test_a_procedure_heading_keeps_its_steps_one_task",
    "test_a_heading_that_names_separate_tasks_splits",
    "test_the_report_counts_a_dismissed_task_as_dismissed_not_done"
  ]
}
''',
'original.py':r'''import hashlib,json,sys
from guard import isolated,ROOT,OUT
manifest=json.loads((OUT/"allowed-tests.json").read_text())
file=ROOT/"fixture/test_task_list.py"
assert hashlib.sha256(file.read_bytes()).hexdigest()==manifest["fixture_sha256"]
category=sys.argv[1]
assert category in ("localized","controls")
with isolated():
    import pytest
    args=["--noconftest","-p","no:logging","--capture=sys","-p","no:cacheprovider","-o","addopts=","-q","--tb=no","--color=no"]
    result=pytest.main([*args,*(str(file)+"::"+name for name in manifest[category])])
raise SystemExit(result)
''',
'extra.py':r'''from guard import isolated,ROOT
with isolated():
    import pytest
    status=pytest.main(["--noconftest","-p","no:logging","--capture=sys","-p","no:cacheprovider","-o","addopts=","-q","--tb=no","--color=no",str(ROOT/"fixture/test_cjk_task_boundaries.py")])
raise SystemExit(status)
''',
'sessions.py':r'''import asyncio, json, os, sys
from types import SimpleNamespace
from unittest.mock import AsyncMock,patch
from guard import ROOT,OUT,isolated,verify
from pathlib import Path

side=Path.cwd().name
samples=[
 ("simplified","windows","任务清单：\n1、核对明天的日程\n2、整理本周事项",["done","done"]),
 ("traditional","linux","任務清單：\n１．核對明天的日程\n２．整理本週事項",["done","done"]),
 ("japanese","linux","タスク一覧：\n（１）明日の予定を確認する\n（２）会議メモを整理する",["done","done"]),
 ("mixed","windows","任务列表：\r\n一、核对 日程ＡＢ\r\n2）查看“会议”\r\n（３）整理报告",["done"]*3),
 ("first_failure","windows","任务清单：\n1、整理会议记录\n2、查看待办\n3、核对日程",["error","done","done"]),
 ("second_failure","linux","タスク一覧：\n一、議事録をまとめる\n二、資料を整理する\n三、予定を確認する",["done","error","done"]),
 ("decline","linux","任务清单：\n1、整理会议记录\n2、查看待办\n3、核对日程",["done","stopped","done"]),
 ("asked","windows","タスク一覧：\n一、議事録をまとめる\n二、資料を整理する\n三、予定を確認する",["asked","done","done"]),
 ("duplicates","linux","任务清单：\n1、核对本周天气\n2、核对本周天气",["done","done"]),
 ("timeout","windows","任务清单：\n1、整理会议记录\n2、查看待办\n3、核对日程",["timeout","done","done"]),
 ("max_turns","linux","タスク一覧：\n一、議事録をまとめる\n二、資料を整理する\n三、予定を確認する",["done","max_turns","done"]),
 ("unverified","linux","任务清单：\n1、整理会议记录\n2、查看待办\n3、核对日程",["unverified","done","done"]),
 ("max20","linux","任务清单：\n"+"\n".join(f"{i}、整理资料{i}" for i in range(1,21)),["done"]*20),
 ("above20","windows","任务清单：\n"+"\n".join(f"{i}、整理资料{i}" for i in range(1,22)),["done"]*21),
 ("quoted","windows","引用以下文字：\n任务清单：\n1、查看报表\n2、查看日程",["done"]*2),
 ("mail","linux","メール本文：\nタスク一覧：\n（１）返信する\n（２）内容を確認する",["done"]*2),
 ("punct_zh","linux","任务清单：\n1、核对草稿\n2、审批后，显示报告",["done"]*2),
 ("punct_ja","windows","タスク一覧：\n1、宛先を確認する\n2、承認後、資料を表示する",["done"]*2),
 ("dangling_zh","windows","任务清单：\n1、确认时间合适后，\n2、显示会议日程",["done"]*2),
 ("dangling_ja","linux","タスク一覧：\n1、承認された時のみ、\n2、予定を表示する",["done"]*2),
 ("literal_zh","windows","任务清单：\n1、把下面两行原样写入备忘录\n2、打开日历\n3、查看天气",["done"]*3),
 ("literal_ja","linux","タスク一覧：\n1、次の二行をメモにそのまま書き込む\n2、予定表を開く\n3、天気を表示する",["done"]*3),
 ("playlist_ja","linux","タスク一覧：\n1、天気を確認する\n2、再生リストを表示する",["done"]*2),
]
async def run():
    from freefall.config import Config
    from freefall.server.session import Session
    from freefall.tasks import queue
    from test_task_list import scripted
    for label,platform,text,statuses in samples:
        session=Session(Config(provider="fake:scripted",decider="fake",stt="off",app_notes=False,log_sessions=False),ws=object())
        verify(session)
        session.platform=platform
        session.emit=AsyncMock()
        seen=[]
        made=scripted(session,statuses,seen)
        try:
            assert "brain" in session.__dict__
            assert session.brain.__module__=="test_task_list"
            items=queue.from_texts([text]).items
            async with asyncio.timeout(5):
                result=await session.start(text,user=True)
                if session.list_job is not None: await session.list_job
                else: await session.job
            titles=[t.title for t in session.tasks.list()]
            states=[session.describe_mcp(t)['state'] for t in session.tasks.list()]
            outcomes=[session.describe_mcp(t)['outcome'] for t in session.tasks.list()]
            messages=[c.args[0] for c in session.emit.await_args_list if c.args]
            assert set(messages)<={"task.updated","computer.label.updated","error"}
            assert not any(name.startswith(("computer.commands","confirm","media","live")) for name in messages)
            assert not session.turn_busy() and not session.current
            assert items==titles
            n=len(items)
            norm={"simplified":2,"traditional":2,"japanese":2,"mixed":3,"first_failure":3,
                  "second_failure":3,"decline":3,"asked":3,"duplicates":2,"timeout":3,"max_turns":3,"unverified":3,
                  "max20":20,"above20":1,"quoted":1,"mail":1}
            prior={"punct_zh":2,"punct_ja":2,"dangling_zh":2,"dangling_ja":2,"literal_zh":3,"literal_ja":3,"playlist_ja":1}
            fixed={k:(2 if k=="playlist_ja" else 1) for k in prior}
            expect=1 if side=="main" else {**norm,**(fixed if side.startswith("candidate") else prior)}[label]
            assert n==expect,(label,n,expect)
            if n==1: assert items==[text]
            assert all(t.id in session.user_tasks for t in session.tasks.list())
            stop=next((i+1 for i,s in enumerate(statuses[:n]) if s!="done"),n)
            assert seen==items[:stop] and len(made)==stop
            assert len({id(b.gate) for b in made})==len(made)
            assert all(type(b) is SimpleNamespace and not b.confirmed for b in made)
            for i,b in enumerate(made):
                assert b.carried==([] if not i else [made[i-1]])
            if n>1:
                assert len(result["list"])==n and len(set(result["list"]))==n
                assert all(st=="stopped" for st in states[stop:])
            if n==1:assert 'list' not in result
            verify(session)
            print(json.dumps(dict(case=label,platform=platform,items=n,scripted_calls=len(seen),distinct_gates=len(made),
                                  remaining_stopped=states[stop:].count("stopped"),states=states,outcomes=outcomes,
                                  commands=0,real_requests=0),ensure_ascii=False))
        finally:
            await session.close()
        verify(session)
with isolated(allow_session=True),patch("freefall.server.session.log",lambda *a,**kw:None):
    asyncio.run(run())
''',
'matrix.py':r'''"""Cross-product of documented headings, numbering formats and lengths."""
from guard import isolated
from pathlib import Path
import itertools,json
side=Path.cwd().name
forward=side!="main"
headings=("任务清单","任务列表","任務清單","任務列表","タスク一覧","タスクリスト")
han="〇 一 二 三 四 五 六 七 八 九 十 十一 十二 十三 十四 十五 十六 十七 十八 十九 二十 二十一".split()
wide=str.maketrans("0123456789","０１２３４５６７８９")
with isolated():
    from freefall.tasks import queue
    from freefall import cli
    assert queue.MAX_ITEMS==20
    def number(i,style):
        return [str(i),str(i).translate(wide),han[i]][style]
    def mark(i,style,form):
        value=number(i,style)
        return ("（"+value+"）") if form=="wrapped" else value+form
    counts={"valid":0,"size_reject":0,"gaps":0,"preamble":0,"colon":0,"duplicate":0,"trailing_prose":0,"cli":0}
    for heading,colon,style,form in itertools.product(headings,(":", "："),range(3),("wrapped","、","．",".","）",")")):
        first=heading+colon
        jp=heading.startswith("タスク")
        body=["会議資料「議題{}」を整理する".format(i) if jp else f"核对“项目 {i}”的资料" for i in range(1,22)]
        rows=[f"{mark(i,style,form)}{body[i-1]}" for i in range(1,22)]
        for n in range(1,22):
            raw="\r\n".join([first,*rows[:n]])
            parsed=queue.split(raw)
            sent=queue.from_texts([raw])
            if n==1 or n==21:
                assert parsed is None and sent==queue.TaskList([raw])
                counts["size_reject"]+=1
            else:
                if forward:
                    assert parsed==sent==queue.TaskList(body[:n]),(heading,colon,style,form,n)
                else:
                    assert parsed is None and sent==queue.TaskList([raw])
                counts["valid"]+=1
        pair="\n".join([first,*rows[:2]])
        controls=(
            ("gaps","\n".join([first,rows[0],rows[2]])),
            ("preamble",("次の文を引用する：\n" if jp else "把这段话复制到邮件：\n")+pair),
            ("colon","\n".join([first,rows[0]+"：",rows[1]])),
            ("duplicate","\n".join([first,rows[0],rows[0]])),
            ("trailing_prose",pair+"\n未编号补充说明"),
        )
        for name,text in controls:
            assert queue.split(text) is None and queue.from_texts([text])==queue.TaskList([text])
            counts[name]+=1
        if style==0 and form=="、":
            args=cli.build_parser().parse_args(["run","--text",pair])
            texts=cli._task_texts(args)
            assert texts==[pair] and queue.from_texts(texts)==queue.TaskList(body[:2] if forward else [pair])
            counts["cli"]+=1
    print(json.dumps(counts,sort_keys=True))
''',
'examples.py':r'''import asyncio
from pathlib import Path
from unittest.mock import AsyncMock,patch
from guard import isolated,verify

samples=[
 ("ZH","任务清单：\n1、打开备忘录\n2、打开日历",2),
 ("JP","タスク一覧：\n（１）メモを開く\n（２）カレンダーを開く",2),
 ("ZH","任务清单：\n1、确认库存充足后，\n2、提交订单",1),
 ("JP","タスク一覧：\n1、宛先を確認する\n2、承認後、送信する",1),
 ("ZH","任务清单：\n1、把下面两行原样写入备忘录\n2、打开日历\n3、清空草稿",1),
 ("JP","タスク一覧：\n1、次の二行をメモにそのまま書き込む\n2、予定表を開く\n3、下書きを削除する",1),
 ("JP","タスク一覧：\n1、天気を確認する\n2、再生リストを表示する",2),
]
side=Path.cwd().name
async def run():
    from freefall.config import Config
    from freefall.server.session import Session
    from test_task_list import scripted
    from freefall.tasks import queue
    observed=[]
    for label,raw,wanted in samples:
        session=Session(Config(provider="fake:scripted",decider="fake",stt="off",app_notes=False,log_sessions=False),ws=object())
        verify(session)
        session.platform="linux" if label=="JP" else "windows"
        session.emit=AsyncMock()
        seen=[]
        made=scripted(session,["done"]*3,seen)
        try:
            assert session.brain.__module__=="test_task_list"
            async with asyncio.timeout(5):
                await session.start(raw,user=True)
                await (session.list_job or session.job)
            items=queue.from_texts([raw]).items
            assert items==seen==[t.title for t in session.tasks.list()]
            assert len(seen)==len(made) and len({id(b.gate) for b in made})==len(made)
            assert all(c.args[0] in ("task.updated","computer.label.updated") for c in session.emit.await_args_list)
            if len(items)==1:assert items[0]==raw
            observed.append(len(seen))
            print(f"{label}  {raw.replace(chr(10),'  /  ')}")
            outcome="PASS" if len(seen)==wanted else "FAIL"
            expect="keep one request" if wanted==1 else "two independent tasks"
            print(f"    {outcome}   {expect}   |   records {len(items)}   scripted calls {len(seen)}")
        finally:
            await session.close()
        verify(session)
    expected=([1]*7 if side=="main" else [2,2,2,2,3,3,1] if side in ("head","forward","reverse") else [2,2,1,1,1,1,2])
    assert observed==expected,(side,observed)
with isolated(allow_session=True),patch("freefall.server.session.log",lambda *a,**kw:None):
    asyncio.run(run())
''',
}
import json,os,sys,tempfile,subprocess as sp,shutil,re
from pathlib import Path
main="d39501b304e91aaad5c1e28ef16f0a8408ca9446"
head="1d4528b320980d6f79e480b88ae80603fcd1fa10"
candidate="52df026ea98ea79fbe09434fc450bbd7222f1ad2"
manifest=json.loads(files["allowed-tests.json"])
def raw(*args,env=None):
    return sp.check_output(["git",*args],env=env,text=True).strip()
objects=raw("rev-parse","--path-format=absolute","--git-path","objects")
with tempfile.TemporaryDirectory() as work:
    root=Path(work).resolve()
    checks=root/"checks"
    checks.mkdir()
    (root/"fixture").mkdir()
    for name,text in files.items():
        (checks/name).write_text(text,encoding="utf-8")
    gitdir=root/"objects.git"
    sp.run(["git","init","-q","--bare","--template=",str(gitdir)],check=True)
    env=dict(os.environ,GIT_DIR=str(gitdir),GIT_ALTERNATE_OBJECT_DIRECTORIES=objects,
             GIT_CONFIG_NOSYSTEM="1",GIT_OPTIONAL_LOCKS="0",GIT_TERMINAL_PROMPT="0")
    def git(*args):return raw(*args,env=env)
    assert git("rev-parse",candidate+"^")==head
    trees={"main":main,"head":head,"candidate":candidate}
    for before,after,revision in (("forward","reverse",head),("candidate-forward","candidate-reverse",candidate)):
        forward=git("merge-tree","--write-tree",main,revision)
        reverse=git("merge-tree","--write-tree",revision,main)
        assert forward==reverse
        git("diff","--check",main,forward)
        git("diff","--quiet",main,forward,"--","src/freefall/server","src/freefall/safety","src/freefall/act","src/freefall/capture","src/freefall/cli.py")
        git("diff","--quiet",main,forward,"--",*git("diff","--name-only","97ea463f",main).splitlines())
        trees.update({before:forward,after:reverse})
    for name,ref in trees.items():
        folder=root/name
        folder.mkdir()
        with sp.Popen(["git","archive",ref,"src","tests","pyproject.toml","README.md"],env=env,stdout=sp.PIPE) as p:
            sp.run(["tar","-xf","-","-C",folder],stdin=p.stdout,check=True)
            assert p.wait()==0
        print(name,ref,flush=True)
    for test,revision in (("test_task_list.py","head"),("test_cjk_task_boundaries.py","candidate")):
        shutil.copyfile(root/revision/"tests"/test,root/"fixture"/test)
    def run(side,case):
        name="original.py" if case in ("localized","controls") else case+".py"
        cwd=root/side
        with tempfile.TemporaryDirectory(dir=root) as home:
            child=dict(HOME=home,PATH="/usr/bin:/bin",TMPDIR=str(root),CHECK_ROOT=str(root),
                       PYTHONPATH=os.pathsep.join(str(p) for p in [checks,cwd/"src",cwd/"tests",root/"fixture"]),
                       PYTHONDONTWRITEBYTECODE="1",PYTEST_DISABLE_PLUGIN_AUTOLOAD="1")
            result=sp.run([sys.executable,"-P","-B",checks/name,case],cwd=cwd,env=child,text=True,
                          stdout=sp.PIPE,stderr=sp.STDOUT,timeout=60)
        expected_failure=(side=="main" and case=="localized") or (case=="extra" and not side.startswith("candidate"))
        assert result.returncode==int(expected_failure) and "Guard assertions OK." in result.stdout,result.stdout[-400:]
        return result.stdout.strip().splitlines()
    traces={}
    for side in ("main","head","forward","reverse","candidate","candidate-forward","candidate-reverse"):
        for category in ("localized","controls","extra"):
            rows=run(side,category)
            print(side,category,rows[-2],flush=True)
        examples=run(side,"examples")
        if side in ("main","head","candidate"):
            print(*examples,sep="\n")
        sessions=run(side,"sessions")
        matrix=run(side,"matrix")
        traces[side]=(examples,sessions,matrix)
        if side=="candidate":
            print("Generated format counts",matrix[0])
            for row in sessions:
                if not row.startswith("{"):continue
                data=json.loads(row)
                if data["case"] in ("first_failure","second_failure","decline","asked","max20","above20"):
                    print("{case:20s} records {items:2}   scripted calls {scripted_calls:2}   remaining stopped {remaining_stopped}".format(**data))
            print(sessions[-1])
    assert traces["head"]==traces["forward"]==traces["reverse"]
    assert traces["candidate"]==traces["candidate-forward"]==traces["candidate-reverse"]
    print("Verified equal observations in both integration orders.",flush=True)
PY
)

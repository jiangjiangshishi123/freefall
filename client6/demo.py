"""Two synthetic tasks share the same turn and command numbers."""
import json, os, sys, tempfile
from pathlib import Path
from freefall.cli import main

events = []
def add(key, mode, name):
    events.extend([
        dict(type="task_start", task_id=key, mode=mode),
        dict(type="timing", turn=1, index=1, command=name),
        dict(type="run_done", status="done", summary=name),
    ])
def replay(*args):
    print("$ freefall replay demo.jsonl", *args, flush=True)
    code=main(["replay","demo.jsonl",*args])
    if code: print("exit",code,flush=True)
    return code
def write():
    Path("demo.jsonl").write_text("".join(json.dumps(dict(t=i,**e))+"\n" for i,e in enumerate(events)),encoding="utf-8")
with tempfile.TemporaryDirectory() as tmp:
    cwd=os.getcwd()
    os.chdir(tmp)
    try:
        add(41,"dry-run","type")
        add(42,"background","scroll")
        write()
        assert replay()==0
        if sys.argv[1]=="new":
            assert replay("--list-tasks")==0
            assert replay("--task-id","42")==0
            print("Reactivated task 41 in the same synthetic session.")
            add(41,"guide","point")
            write()
            assert replay("--task-id","41")==1
            assert replay("--task-index","3")==0
            print("An interrupted fourth task has no end record.")
            events.append(dict(type="task_start",task_id=43,mode="dry-run"))
            write()
            assert replay("--task-index","4")==1
    finally:
        os.chdir(cwd)

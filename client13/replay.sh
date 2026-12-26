(
set -eu
check_home="$(mktemp -d)"
trap 'rmdir "$check_home" 2>/dev/null || true' EXIT
env -i PATH="$PATH" HOME="$check_home" \
  CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" \
  WITH_RELATED=no "$PWD/.venv/bin/python" -B - <<'PY'
from pathlib import Path
import os,shutil,subprocess as sp,sys,tempfile
base="97ea463fa60fb9d44dce1b1114b1c0ff58abacb9"
root=Path.cwd()
py=sys.executable
tool=Path(sp.check_output(["rustup","which","--toolchain","1.98.1","cargo"],text=True).strip()).parent
fixture_home=tempfile.TemporaryDirectory()
def clean(folder):
    home=Path(fixture_home.name)
    return dict(PATH=f"{tool}:/usr/bin:/bin:/usr/sbin:/sbin",HOME=str(home),
                RUSTUP_TOOLCHAIN="1.98.1",CARGO_NET_OFFLINE="true",
                CARGO_HOME=os.environ.get("CARGO_HOME",str(Path.home()/".cargo")),
                RUSTUP_HOME=os.environ.get("RUSTUP_HOME",str(Path.home()/".rustup")),
                CARGO_TARGET_DIR=str(folder/"clients/target"),CARGO_BUILD_JOBS="1",
                CARGO_INCREMENTAL="0",CARGO_PROFILE_DEV_DEBUG="0",CARGO_PROFILE_TEST_DEBUG="0",
                CARGO_PROFILE_DEV_STRIP="none",CARGO_PROFILE_TEST_STRIP="none",
                PYTHONPATH=str(folder/"src"),PYTHONDONTWRITEBYTECODE="1",
                RUST_TEST_THREADS="1",FREEFALL_PYTHON=py)
def cargo(folder,cmd,expected=0):
    r=sp.run(["cargo",*cmd.split()],cwd=folder,env=clean(folder),stdout=sp.PIPE,stderr=sp.STDOUT,text=True)
    for line in r.stdout.splitlines():
        if line.startswith(("test a_connection_check","test result:")):
            print(line)
    if r.returncode!=expected: raise RuntimeError(r.stdout[-700:])
    if expected==101: assert "0 passed; 2 failed" in r.stdout
def archive(ref,folder):
    folder.mkdir(parents=True,exist_ok=True)
    with sp.Popen(["git","archive",ref,"clients","src","tests","protocol","pyproject.toml"],stdout=sp.PIPE) as p:
        sp.run(["tar","-xf","-","-C",folder],stdin=p.stdout,check=True)
        assert p.wait()==0
build="build --locked -j 1 --manifest-path clients/Cargo.toml -p freefall-linux -p freefall-windows"
target="test --locked -j 1 --manifest-path clients/Cargo.toml -p freefall-client-core --test keyless_instant a_connection_check"
packages="-p freefall-client-core -p freefall-linux -p freefall-windows -p freefall-protocol"
trace=r'''"""Exercise ordinary no-request checks and explicit simulated follow-ups with a real loopback Hub."""
import asyncio
import os
from pathlib import Path
import subprocess
import tempfile
from unittest.mock import patch
import httpx
from websockets.asyncio.server import serve
from freefall.config import Config
from freefall.server import Hub
from freefall.server.session import Session

async def main():
    binaries=Path(os.environ.get("BIN_DIR","clients/target/debug"))
    assert not (binaries.parent/"brain"/"python"/"python.exe").exists()
    events=[]
    http=[]
    async def block(*a,**kw):
        http.append(1)
        raise AssertionError("unexpected HTTP call")
    emit=Session.emit
    receive=Session.receive
    async def record(s,kind,**data):
        if kind=="session.created": events.append(("key",bool(data.get("missing_key_env"))))
        if kind=="error":events.append(("error",data["code"]))
        return await emit(s,kind,**data)
    async def track(s,msg):
        if isinstance(msg,bytes):events.append(("frame",1))
        elif "input.text.append" in msg:events.append(("request",1))
        return await receive(s,msg)
    with tempfile.TemporaryDirectory() as home,patch.object(httpx.AsyncClient,"send",block), \
         patch.object(Session,"emit",record),patch.object(Session,"receive",track):
        for profile,spec in (("keyless","openai:fixture"),("Demo","fake:demo"),("custom","ollama:fixture")):
            cfg=Config(provider=spec,decider="local",stt="off",data_dir=home)
            assert not cfg.api_key("openai")
            async with serve(Hub(cfg).websocket,"127.0.0.1",0,max_size=8<<20,origins=[None]) as server:
                url=f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/v1/session"
                for name in ("freefall-linux","freefall-windows"):
                    async def invoke(text=None):
                        events.clear()
                        args=[str(binaries/name),"--brain",url]
                        if text is not None:
                            args+=["--fake","--mode","dry-run","--text",text]
                        return await asyncio.to_thread(subprocess.run,args,env={"HOME":home},capture_output=True,text=True,timeout=35)
                    original=await invoke()
                    assert original.returncode==0 and events==[("key",profile=="keyless")]
                    lines=original.stdout.strip().splitlines()
                    assert lines[-1].startswith("connected, no screen sent")
                    hints=[x for x in lines if x.startswith("The brain reports")]
                    samples=[x.split('--fake --mode dry-run --text "',1)[1].removesuffix('"') for x in lines if '--fake --mode dry-run --text "' in x]
                    print(name,profile,"check exit=0 frames=0 requests=0","hint="+str(bool(hints)),
                          "example="+(samples[0] if samples else "absent"))
                    if os.environ.get("SHOW_GUIDE")=="yes" and profile!="custom":
                        for line in lines:
                            if line.startswith(("The brain reports","With the brain running separately,")):
                                print("  "+line)
                    if profile=="custom":
                        assert not hints and not samples
                        continue
                    if profile=="keyless":
                        planned=await invoke("Count the visible items")
                        assert planned.returncode==1 and ("error","missing_key") in events
                        assert "The brain reports" not in planned.stdout
                        print("  planning request exit=1 missing_key")
                    expected="scroll down" if profile=="keyless" else "show me a dry run"
                    if samples: assert samples==[expected]
                    trial=await invoke(samples[0] if samples else expected)
                    assert trial.returncode==0 and events.count(("request",1))==1
                    assert "The brain reports" not in trial.stdout
                    print("  explicit simulated preview exit=0 acknowledgements="+str(trial.stdout.count("ok=true")))
        assert not http
        print("HTTP calls",len(http))
asyncio.run(main())'''
controls=r'''"""Keep existing diagnostics and exit codes, including Windows's single-purpose probe."""
import asyncio,json,os,subprocess,tempfile
from pathlib import Path
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

def guide(line):
    return line.startswith(("The brain reports","With the brain running separately,"))

async def main():
    base=Path(os.environ["BASE_BIN"])
    updated=Path(os.environ["TEST_BIN"])
    combined=os.environ.get("COMBINED")=="yes"
    for path in (base,updated):
        assert not (path.parent/"brain"/"python"/"python.exe").exists()
    seen=[]
    async def peer(ws):
        async def emit(event,data):
            await ws.send(json.dumps({"type":event,"session":"s","data":data}))
        try:
            async for raw in ws:
                if isinstance(raw,bytes):
                    seen.append("frame")
                    continue
                m=json.loads(raw)
                seen.append(m["type"])
                if m["type"]=="session.create":
                    await emit("session.created",dict(session="s",brain="fixture",**metadata))
                if m["type"]=="input.text.append":
                    for state in ("active","done"):
                        await emit("task.updated",dict(task_id=1,title="private-title",origin="user",state=state,notes=["fixture result"]))
        except ConnectionClosed:
            pass
    cases=[
        ("older",{},False),
        ("local",dict(provider="ollama:private-model"),False),
        ("custom",dict(provider="openai-compatible:private-model"),False),
        ("near miss",dict(provider="fake:demo-private-model"),False),
        ("missing",dict(provider="openai:private-model",missing_key_env="private-value $HOME"),True),
        ("demo",dict(provider="fake:demo"),True),
        ("mixed",dict(provider="fake:demo",missing_key_env="private-key"),True),
    ]
    with tempfile.TemporaryDirectory() as home:
        env={"HOME":home,"FREEFALL_OPENAI_COMPATIBLE_BASE_URL":"https://example.invalid/private-path",
             "HTTPS_PROXY":"http://proxy.invalid/private-proxy"}
        async with serve(peer,"127.0.0.1",0,max_size=8<<20,origins=[None]) as server:
            url=f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/v1/session"
            for name in ("freefall-linux","freefall-windows"):
                checked=changed=0
                async def launch(folder,args,data=None):
                    seen.clear()
                    argv=[str(folder/name),"--brain",url,*args]
                    return await asyncio.to_thread(subprocess.run,argv,env=env,input=data,capture_output=True,text=True,timeout=9)
                for kind,metadata,eligible in cases:
                    for args in ([],["--fake"],["--fake","--text","private-request"]):
                        original=await launch(base,args)
                        now=await launch(updated,args)
                        again=await launch(updated,args)
                        assert original.returncode==now.returncode==again.returncode==0
                        assert now.stdout==again.stdout and original.stderr==now.stderr==again.stderr
                        if "--text" not in args:
                            assert seen==["session.create"],seen
                        else:
                            assert seen.count("input.text.append")==1
                        expected=eligible and "--text" not in args and not (name=="freefall-windows" and args==["--fake"])
                        extra=[s for s in now.stdout.splitlines() if guide(s)]
                        assert len(extra)==(2 if expected else 0),(name,args,kind)
                        filtered="".join(s for s in now.stdout.splitlines(keepends=True) if not guide(s))
                        assert filtered==original.stdout,(name,args,kind)
                        if expected:
                            assert all(t not in " ".join(extra) for t in ["private-","$HOME","://","example.invalid","proxy.invalid"])
                            assert ("scroll down" in extra[-1])==("missing_key_env" in metadata)
                            changed+=1
                        checked+=1
                print(name,"checked",checked,"expected guides",changed,"same output on repeat, original lines and exit codes preserved")
                if combined:
                    metadata=dict(provider="fake:demo")
                    direct=await launch(updated,["--fake","--result-json"])
                    assert direct.returncode==2 and not direct.stdout
                    for flags,payload in [(["--text","fixture"],None),(["--text-stdin"],"fixture\n")]:
                        result=await launch(updated,["--fake","--result-json",*flags],payload)
                        doc=json.loads(result.stdout)
                        assert result.returncode==0 and len(result.stdout.splitlines())==1
                        assert doc=={"mode":"dry-run","simulated":True,"pending":0,"tasks":[{"task_id":1,"state":"done","last_note":"fixture result"}]}
                        assert not any(guide(s) for s in result.stderr.splitlines())
                    print(name,"JSON request required, one document for argv and stdin, no preview hint")
asyncio.run(main())'''
def probe(folder,binary):
    env=clean(folder)
    env["BIN_DIR"]=str(binary/"clients/target/debug")
    return sp.check_output([py,"-B","-c",trace],env=env,cwd=folder,text=True)
def compare(old,binary,mixed):
    env=clean(binary)
    env.update(BASE_BIN=str(old/"clients/target/debug"),TEST_BIN=str(binary/"clients/target/debug"),COMBINED=mixed)
    sp.run([py,"-B","-c",controls],env=env,cwd=binary,check=True)
with tempfile.TemporaryDirectory() as d:
    old=Path(d)/"main"
    archive(base,old)
    for folder in (old,root):
        cargo(folder,build)
        results=probe(folder,folder)
        assert results.count("hint=True")==(0 if folder==old else 4)
        print(results)
    compare(old,root,"no")
    if os.environ.get("WITH_RELATED")=="yes":
        env=dict(os.environ,GIT_INDEX_FILE=str(Path(d)/"index"))
        def git(*args,data=None):
            return sp.check_output(["git",*args],input=data,env=env)
        def apply(start,end):
            git("apply","--cached","--3way","-",data=git("diff","--binary",start,end))
        prev="a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a"
        startup="20c549cf9a0d80ee643e4f7b6bbbbf177c0b4b41"
        preview="3b16a93e7a6dd3e962f794a96073a0844101c0ec"
        result="f5f7c6f0adfefc6b82ad9653177cc81f1e0f3518"
        for label in ("3230","3264","combined"):
            git("read-tree",base)
            if label=="combined":
                for ref in ("2266dd678b7df4eae8e59d073b5014c072cbf69d",
                            "7ea3d4dc18713fd99c27968df04af5c541f26870",
                            "c22abdcf3cf4664df6e723fec7e6ed6cfd73b2ea"):
                    apply(base,ref)
                apply(prev,result)
            if label!="3264": apply(prev,startup)
            if label!="3230": apply(prev,preview)
            apply(base,"HEAD")
            tree=git("write-tree").decode().strip()
            folder=Path(d)/label
            archive(tree,folder)
            if label=="combined":
                cargo(folder,build)
                compare(old,folder,"yes")
                binary=folder
            else:
                git("diff","--quiet","HEAD",tree,"--","clients/core","clients/linux","clients/protocol","clients/windows")
                binary=root
            assert probe(folder,binary)==results
            print(label,tree,"same probe output")
PY
)

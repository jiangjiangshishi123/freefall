import os
from pathlib import Path
import subprocess
import sys
import tempfile

main="97ea463fa60fb9d44dce1b1114b1c0ff58abacb9"
head="3c6e5b17bab8390634879041cc5c0e6d64dd519d"
combined=subprocess.check_output(["git","merge-tree","--write-tree",main,head],text=True).strip()
assert combined=="67256acddf8361bebef0a1051597d076addc1efd"
tools=Path(subprocess.check_output(["rustup","which","--toolchain","1.98.1","cargo"],text=True).strip()).parent
def check(argv,cwd,env,expected=0):
    r=subprocess.run(argv,cwd=cwd,env=env)
    assert r.returncode==expected,(argv[0],r.returncode)

with tempfile.TemporaryDirectory() as tmp:
    root=Path(tmp)
    home=root/"home"
    home.mkdir()
    for label,ref in [("main",main),("head",head),("combined",combined)]:
        print(label,ref,flush=True)
        source=root/label
        source.mkdir()
        with subprocess.Popen(["git","archive",ref,"clients","protocol","src","pyproject.toml"], stdout=subprocess.PIPE) as checkout:
            subprocess.run(["tar","-xf","-","-C",str(source)],stdin=checkout.stdout,check=True)
            assert checkout.wait()==0
    (root/"extract-test.py").write_text(r'''"""Copy the committed parser assertion and its string helper unchanged."""
import sys
from pathlib import Path
root=Path(sys.argv[1])
head=(root/"head/clients/core/src/runner.rs").read_text()
merged=(root/"combined/clients/core/src/runner.rs").read_text()
def item(text,marker):
    i=text.index(marker)
    j=text.index("\n    }\n",i)
    return text[i:j+7]
helper=item(head,"    fn s(v: &[&str]) -> Vec<String> {")
test=item(head,"    #[test]\n    fn model_options_explain_where_to_select_the_provider()")
assert helper in merged and test in merged
print("mod tests {")
print("    use freefall_client_core::runner::{parse_args, USAGE};")
print(helper)
print(test)
print("}")
''',encoding="utf8")
    (root/"matrix.py").write_text(r'''"""Run the actual fake-mode binaries. Every destination is a private loopback fixture."""
import asyncio,json,subprocess,sys
from pathlib import Path
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

async def main():
    bin_dir=Path(sys.argv[1])
    fixed=sys.argv[2]!="main"
    requests=[]
    sessions=[]
    async def peer(ws):
        try:
            async for value in ws:
                if isinstance(value,bytes):continue
                item=json.loads(value)
                if item["type"]=="session.create":
                    sessions.append(item["data"].get("target_app"))
                    await ws.send(json.dumps({"type":"session.created","data":{"session":"s","brain":"fixture","provider":"fake:demo","decider":"local","stt":"off"}}))
                if item["type"]=="input.text.append":
                    requests.append(item["data"]["text"])
                    await ws.send(json.dumps({"type":"task.updated","data":{"task_id":1,"origin":"user","state":"done","title":"fixture"}}))
        except ConnectionClosed:
            pass
    async with serve(peer,"127.0.0.1",0,max_size=8<<20,origins=[None]) as server:
        url=f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}/v1/session"
        for name in ("freefall-linux","freefall-windows"):
            async def run(extra):
                cmd=[str(bin_dir/name),"--fake","--brain",url,*extra]
                return await asyncio.to_thread(subprocess.run,cmd,env={},text=True,capture_output=True,timeout=15)
            checked=hints=echoes=literal=controls=0
            sample="lmstudio:fixture-private-value"
            for flag in ("--provider","--model"):
                for form in ([flag,sample],[flag+"="+sample]):
                    for prefix in ([],["--mode","dry-run"],["--text","demo"],["--private","Fixture"],["--seconds","2"]):
                        sessions.clear();requests.clear()
                        r=await run(prefix+form)
                        assert r.returncode==2 and not r.stdout and not sessions and not requests,(name,form,r.returncode)
                        guide="--provider PROVIDER:MODEL" in r.stderr and "--brain URL" in r.stderr
                        echoed=sample in r.stderr
                        assert guide==fixed and echoed==(not fixed and len(form)==1),r.stderr
                        assert "usage:" in r.stderr and ("unknown argument" in r.stderr)==(not fixed)
                        if not prefix and flag=="--provider" and len(form)==1:
                            print(name,"--provider=VALUE", " | ".join(r.stderr.splitlines()[:2] if fixed else r.stderr.splitlines()[:1]))
                        checked+=1;hints+=int(guide);echoes+=int(echoed)
                    sessions.clear();requests.clear()
                    value=form[0]
                    r=await run(["--text",value,"--private",value])
                    assert r.returncode==0 and requests==[value] and sessions==[value],(name,value,sessions,requests,r.stderr)
                    literal+=1
            for other in ("--provider-extra","--providers","--modelname","--model-id"):
                r=await run([other])
                assert r.returncode==2 and "unknown argument" in r.stderr and "--provider PROVIDER:MODEL" not in r.stderr
                controls+=1
            print(name,"flag cases",checked,"hints",hints,"value echoes",echoes,"literal pairs",literal,"near misses",controls)
asyncio.run(main())
''',encoding="utf8")
    for label in ["main","head","combined"]:
        source=root/label
        target=source/"clients"/"target"
        env={"PATH":str(tools)+os.pathsep+os.defpath,"HOME":str(home),
             "CARGO_HOME":os.environ.get("CARGO_HOME",str(Path.home()/".cargo")),
             "RUSTUP_HOME":os.environ.get("RUSTUP_HOME",str(Path.home()/".rustup")),
             "RUSTUP_TOOLCHAIN":"1.98.1","CARGO_NET_OFFLINE":"true","CARGO_INCREMENTAL":"0","CARGO_TARGET_DIR":str(target),
             "CARGO_PROFILE_DEV_DEBUG":"0","CARGO_PROFILE_TEST_DEBUG":"0",
             "CARGO_PROFILE_DEV_STRIP":"none","CARGO_PROFILE_TEST_STRIP":"none",
             "RUST_TEST_THREADS":"1","PYTHONPATH":str(source/"src"),"PYTHONDONTWRITEBYTECODE":"1"}
        flags=["--locked","--manifest-path","clients/Cargo.toml","-j","1"]
        deps="dependency="+str(target/"debug"/"deps")
        print(label,flush=True)
        check(["cargo","build",*flags,"-p","freefall-client-core","-p","freefall-linux","-p","freefall-windows"],source,env)
        case=root/"parser-case.rs"
        case.write_bytes(subprocess.check_output([sys.executable,"-B",str(root/"extract-test.py"),str(root)],env=env))
        binary=target/"parser-test"
        lib=target/"debug"/"libfreefall_client_core.rlib"
        check(["rustc","--test","--edition=2024","-C","debuginfo=0","-L",deps,
               "--extern","freefall_client_core="+str(lib),str(case),"-o",str(binary)],source,env)
        check([str(binary)],source,env,101 if label=="main" else 0)
        check([sys.executable,"-B",str(root/"matrix.py"),str(target/"debug"),label],source,env)
        check([sys.executable,"-B","-c",'from freefall.cli import build_parser; opts=build_parser().parse_args(["serve","--provider","lmstudio:fixture"]); assert opts.provider=="lmstudio:fixture"'],source,env)
        if label!="main":
            check(["cargo","test",*flags,"-p","freefall-client-core","--lib","model_options_explain_where_to_select_the_provider"],source,env)

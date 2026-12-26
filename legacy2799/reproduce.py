import os
from pathlib import Path
import subprocess
import sys
import tempfile

main="97ea463fa60fb9d44dce1b1114b1c0ff58abacb9"
head="aaa4344f8b533f7f4c7c882e0407554e1402d5d5"
combined=subprocess.check_output(["git","merge-tree","--write-tree",main,head],text=True).strip()
assert combined=="87e6e8af0cfcaf6a142859016a1d8f2c0e0a21ea"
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
    (root/"startup.rs").write_text(r'''//! Exercise the Windows startup API on a temporary simulated installation.
//! The marker python.exe is empty and non-executable, so no brain is launched.
use freefall_windows::brain::ensure_with;
use std::net::ToSocketAddrs;
use std::path::Path;
use std::time::Duration;

fn main() {
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    if args.is_empty() {
        let mut seen = Vec::new();
        for addr in ("localhost", 8765).to_socket_addrs().unwrap() {
            assert!(addr.ip().is_loopback());
            if !seen.contains(&addr.ip()) {
                println!("{}", addr.ip());
                seen.push(addr.ip());
            }
        }
        return;
    }
    let marker = "synthetic-launcher".to_string();
    let launcher = (args[2] == "launcher").then_some(marker);
    match ensure_with(&args[0], Path::new(&args[1]), Duration::from_secs(2), launcher.clone()) {
        Ok(found) => {
            assert!(found.started.is_none());
            assert_eq!(found.owner_token, launcher);
            println!("selected {}", found.url);
        }
        Err(reason) if reason.starts_with("cannot start the bundled brain") => println!("start-attempt"),
        Err(reason) => panic!("unexpected startup result: {reason}"),
    }
}
''',encoding="utf8")
    (root/"startup.py").write_text(r'''"""Require a host with both IPv4 and IPv6 loopback results for localhost."""
import asyncio, ipaddress, socket, subprocess, sys, tempfile
from pathlib import Path
from websockets.asyncio.server import serve
from freefall.config import Config
from freefall.server import Hub

harness = sys.argv[1]
fixed = sys.argv[2] != "main"
ips = subprocess.check_output([harness], env={}, text=True).splitlines()
assert len(ips) >= 2 and all(ipaddress.ip_address(ip).is_loopback for ip in ips), ips
first, alt = ips[:2]
assert ipaddress.ip_address(first).version != ipaddress.ip_address(alt).version
print("localhost order", first, "then", alt)
def numerical(ip, port):
    host=f"[{ip}]" if ":" in ip else ip
    return f"ws://{host}:{port}/v1/session"
def sock(ip):
    s = socket.socket(socket.AF_INET6 if ":" in ip else socket.AF_INET, socket.SOCK_STREAM)
    if ":" in ip:
        s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    return s

async def main():
    with tempfile.TemporaryDirectory() as data:
        root=Path(data)
        exe=root/"bin"/"freefall-windows.exe"
        exe.parent.mkdir()
        marker=root/"brain"/"python"/"python.exe"
        marker.parent.mkdir(parents=True)
        marker.touch(mode=0o600)
        hub=Hub(Config(provider="fake",decider="fake",stt="fake:search",data_dir=data))
        for live,idle in [(alt,first),(first,alt)]:
            paths=[]
            async def handle(ws):
                paths.append(ws.request.path)
                await hub.websocket(ws)
            with sock(live) as server_sock, sock(idle) as reserved:
                server_sock.bind((live,0))
                port=server_sock.getsockname()[1]
                reserved.bind((idle,port))  # reserve only, never listen
                async with serve(handle,sock=server_sock,origins=[None]):
                    url=f"ws://localhost:{port}/v1/session"
                    existing=numerical(live,port)
                    alias=live==alt
                    tests=[("numeric listening",existing,"manual",True,existing,1),
                           ("numeric idle",numerical(idle,port),"manual",True,None,0),
                           ("unbundled localhost",url,"manual",False,url,0),
                           ("installed localhost",url,"manual",True,existing if fixed else (None if alias else url),int(fixed or not alias))]
                    if alias:
                        tests.append(("launcher localhost",url,"launcher",True,existing if fixed else None,int(fixed)))
                    for label,requested,launcher,bundled,selected,probes in tests:
                        paths.clear()
                        path=exe if bundled else root/"outside"/"bin"/"freefall-windows.exe"
                        r=await asyncio.to_thread(subprocess.run,[harness,requested,str(path),launcher],env={},
                                                  capture_output=True,text=True,timeout=8)
                        expected=f"selected {selected}" if selected else "start-attempt"
                        assert r.returncode==0 and r.stdout.strip()==expected,(label,r.stdout,r.stderr)
                        assert ("Starting the bundled brain" in r.stderr)==(selected is None)
                        assert paths==["/v1/freefall-probe"]*probes and not hub.sessions,(label,paths)
                        print("listener",live,"|",label,"|",r.stdout.strip().replace(str(port),"PORT"),
                              "| probes",len(paths),"| sessions",len(hub.sessions))
asyncio.run(main())
''',encoding="utf8")
    (root/"reuse.py").write_text(r'''import asyncio, socket, subprocess, sys, tempfile
from pathlib import Path
from websockets.asyncio.server import serve
from freefall.config import Config
from freefall.server import Hub

binary=sys.argv[1]
first, other, *_=subprocess.check_output([binary],env={},text=True).splitlines()
def bind(ip,port):
    s=socket.socket(socket.AF_INET6 if ":" in ip else socket.AF_INET)
    if ":" in ip:
        s.setsockopt(socket.IPPROTO_IPV6,socket.IPV6_V6ONLY,1)
    s.bind((ip,port))
    return s

async def main():
    with tempfile.TemporaryDirectory() as folder, bind(other,0) as live:
        port=live.getsockname()[1]
        root=Path(folder)
        (root/"bin").mkdir()
        marker=root/"brain"/"python"/"python.exe"
        marker.parent.mkdir(parents=True)
        marker.touch(mode=0o600)
        hub=Hub(Config(provider="fake",decider="fake",stt="fake:search",data_dir=folder))
        probes=[]
        async def handler(ws):
            probes.append(ws.request.path)
            await hub.websocket(ws)
        with bind(first,port):
            async with serve(handler,sock=live,origins=[None]):
                cmd=[binary,f"ws://localhost:{port}/v1/session",str(root/"bin"/"freefall-windows.exe"),"manual"]
                r=await asyncio.to_thread(subprocess.run,cmd,env={},capture_output=True,text=True,timeout=8)
                assert r.returncode==0
                selected=f"[{other}]" if ":" in other else other
                expected=f"selected ws://{selected}:{port}/v1/session"
                print(first,other,r.stdout.strip().replace(str(port),"PORT"),"probes",len(probes),"sessions",len(hub.sessions))
                assert r.stdout.strip()==expected and probes==["/v1/freefall-probe"] and not hub.sessions, "expected reuse of the running brain"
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
        check(["cargo","build",*flags,"-p","freefall-windows","--lib"],source,env)
        lib=target/"debug"/"libfreefall_windows.rlib"
        binary=target/"startup"
        check(["rustc","--edition=2024","-C","debuginfo=0","-L",deps,
               "--extern","freefall_windows="+str(lib),str(root/"startup.rs"),"-o",str(binary)],source,env)
        check([sys.executable,"-B",str(root/"reuse.py"),str(binary)],source,env,1 if label=="main" else 0)
        check([sys.executable,"-B",str(root/"startup.py"),str(binary),label],source,env)
        if label!="main":
            tests=["a_second_answer_to_the_same_name_can_already_be_the_brain",
                   "an_invalid_list_is_rejected_before_the_first_probe",
                   "a_reply_or_an_explicit_address_does_not_start_a_family_search",
                   "choosing_a_numeric_address_keeps_the_launchers_proof_requirement",
                   "an_idle_first_address_adds_at_most_one_more_check"]
            check(["cargo","test",*flags,"-p","freefall-windows","--lib","--","--exact",
                   *("brain::tests::"+name for name in tests)],source,env)

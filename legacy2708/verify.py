"""Offline counter for the name lookups made while choosing a Linux application.
Compile only source-extracted lookup bodies over an in-memory bus. No OS enumeration.
"""
from pathlib import Path
import tempfile, subprocess, os
main="d39501b304e91aaad5c1e28ef16f0a8408ca9446"
head="466d420b871e00c4f318ba4fb366723fb22108db"
tree="6c882fd6141273421571891ed6cc4483999d7980"
def git(*a):
    return subprocess.check_output(["git",*a],text=True).strip()
def file(ref, name):
    return git("show",ref+":clients/linux/src/"+name+".rs")
assert git("merge-tree","--write-tree",main,head)==tree
compiler=Path(subprocess.check_output(["rustup","which","--toolchain","1.98.1","rustc"],text=True).strip())
fixtures=r'''
#![allow(dead_code)]
#[derive(Clone)]
pub struct App { bus: String, path: String }
const ACCESSIBLE:&str = "fixture";
mod atspi {
    use super::App;
    pub trait Source {
        fn apps(&mut self)->Result<Vec<App>,String>;
        fn pid(&mut self,bus:&str)->Option<u32>;
        fn app_name(&mut self,app:&App)->Option<String>;
    }
}
use atspi::Source;
#[derive(Default)]
struct Bus { names: Vec<u32>, pids: Vec<u32> }
impl Source for Bus {
    fn apps(&mut self)->Result<Vec<App>,String> {
        Ok([10,22,10].iter().map(|id|App{bus:id.to_string(),path:"fixture".to_owned()}).collect())
    }
    fn pid(&mut self,bus:&str)->Option<u32>{
        let id=bus.parse().unwrap();
        self.pids.push(id);
        Some(id)
    }
    fn app_name(&mut self,app:&App)->Option<String>{
        self.prop(&app.bus, &app.path, ACCESSIBLE, "Name").ok()
    }
}
impl Bus {
    fn prop<T: From<String>>(&mut self,bus:&str,_:&str,_:&str,field:&str)->Result<T,String>{
        assert_eq!(field,"Name");
        self.names.push(bus.parse().unwrap());
        Ok(T::from(String::from("example")))
    }
    LOOKUP
}
mod target {
    FUNCTION
}
'''
checks=r'''
#[test]
fn compare() {
    let mut counts=vec![];
    for query in ["  pid:010  ","pid:99","example"] {
        let mut bus=Bus::default();
        let _ = CALL;
        println!("query={} pid_ids={:?} name_ids={:?}",query.trim(),bus.pids,bus.names);
        assert_eq!(bus.pids,[10,22,10]);
        counts.push(bus.names.len());
    }
    assert_eq!(counts,[2,0,3]);
}
'''
with tempfile.TemporaryDirectory() as tmp:
    root=Path(tmp)
    for side,rev in [("Main",main),("PR",head),("Combined",tree)]:
        lib=file(rev,"lib")
        dbus=file(rev,"atspi_dbus")
        target=file(rev,"target")
        if side=="Main":
            assert "src.app_names()" in lib
            begin=dbus.index("    pub fn app_names(")
            body=dbus[begin:dbus.index("\n    }",begin)+6]
            assert 'self.prop::<String>' in body
            lookup="bus.app_names()"
            function=""
        else:
            assert "target::registered_apps(src, private)" in lib
            assert 'self.prop(&app.bus, &app.path, ACCESSIBLE, "Name").ok()' in dbus
            begin=target.index("fn requested_pid(")
            function=target[begin:target.index("/// The instances",begin)]
            assert "fn registered_apps(" in function
            lookup="target::registered_apps(&mut bus, Some(query))"
            body=""
        code=fixtures.replace("LOOKUP",body).replace("FUNCTION",function)+checks.replace("CALL",lookup)
        f=root/(side+".rs")
        exe=root/side
        f.write_text(code)
        env={"PATH":str(compiler.parent)+os.pathsep+os.defpath,"HOME":str(root)}
        subprocess.run([str(compiler),"--edition=2024","--test","--crate-name","offline_fixture",str(f),"-o",str(exe)],env=env,check=True)
        proc=subprocess.run([str(exe),"--nocapture","--test-threads=1"],text=True,capture_output=True,env=env)
        print(side,rev[:8])
        for line in (proc.stdout+proc.stderr).splitlines():
            if "query=" in line:print(line[line.index("query="):])
            elif line.startswith("test result:"):print(line.partition("; 0 ignored")[0])
        assert proc.returncode==(101 if side=="Main" else 0)
        assert proc.stdout.count("query=")==3

"""Replay the exact protocol parser test cases in temporary, isolated checkouts."""
import os,subprocess,tempfile,sys,re
from pathlib import Path
base='d39501b304e91aaad5c1e28ef16f0a8408ca9446'
head='518f1f13da2325cd1106fef6c870a8910c68852e'
pair='0e96ec33e6f8e3fd4bd01908f280c001d7ef4fbe'
lib='clients/protocol/src/lib.rs'
def git(*args):return subprocess.check_output(['git',*args],text=True).strip()
def text_at(tree):return git('show',tree+':'+lib)
assert git('merge-tree','--write-tree',base,head)==pair
source=text_at(head)
def tests(s):
    start=s.index('    #[test]\n    fn label_data_must_be_an_object()')
    return s[start:s.index('    #[test]\n    fn parses_commands_and_rejects_unknown_events',start)]
cases=tests(source)
assert cases==tests(text_at(pair))
program=r'''use freefall_protocol::BrainEvent;
fn main() {
    let label = "computer.label.updated";
    for (kind, data) in [(label,r#"{"label":"Working"}"#),(label,r#"["Working"]"#),
                          ("live.state",r#"{"on":true}"#),("live.state","[]"),("nope","[]")] {
        let input=format!(r#"{{"type":"{}","data":{}}}"#,kind,data);
        let result=BrainEvent::parse(&input);
        println!("{:25} {:6} {}",kind,if data.starts_with('{') {"object"} else {"array"},
                 if result.is_ok() {"accepted"} else {"rejected"});
    }
}
'''
tools=Path(subprocess.check_output(['rustup','which','--toolchain','1.98.1','cargo'],text=True).strip()).parent
with tempfile.TemporaryDirectory() as d:
    tmp=Path(d)
    for side,tree in [('main',base),('head',head),('combined',pair)]:
        branch=tmp/side
        branch.mkdir()
        with subprocess.Popen(['git','archive',tree,'clients','protocol'],stdout=subprocess.PIPE) as proc:
            subprocess.run(['tar','-xf','-','-C',str(branch)],stdin=proc.stdout,check=True)
            assert proc.wait()==0
        file=branch/lib
        if side=='main':
            marker='    #[test]\n    fn parses_commands_and_rejects_unknown_events'
            original=file.read_text()
            assert original.count(marker)==1
            file.write_text(original.replace(marker,cases+marker))
            assert file.read_text().replace(cases,'')==original
        assert tests(file.read_text())==cases
        example=branch/'clients/protocol/examples/shape.rs'
        example.parent.mkdir(exist_ok=True)
        example.write_text(program)
        home=branch/'home';home.mkdir()
        env=dict(PATH=str(tools)+os.pathsep+os.defpath,HOME=str(home),
                 CARGO_HOME=os.getenv('CARGO_HOME',str(Path.home()/'.cargo')),
                 RUSTUP_HOME=os.getenv('RUSTUP_HOME',str(Path.home()/'.rustup')),
                 CARGO_INCREMENTAL='0',CARGO_PROFILE_DEV_DEBUG='0',CARGO_PROFILE_TEST_DEBUG='0',CARGO_PROFILE_DEV_STRIP='none',CARGO_PROFILE_TEST_STRIP='none',
                 CARGO_TARGET_DIR=str(branch/'target'),RUST_TEST_THREADS='1')
        def run(cmd,*args):
            proc=subprocess.run([str(tools/'cargo'),cmd,'--locked','--offline','-q','-j1','--manifest-path','clients/Cargo.toml',
                                  '-p','freefall-protocol',*args],env=env,cwd=branch,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
            print(proc.stdout.rstrip(),flush=True)
            return proc.returncode
        print(side,tree[:8],flush=True)
        assert run('run','--example','shape')==0
        result=run('test','--lib','--','label_data_must_be_an_object','ignored_events_still_need_object_data')
        assert result==(101 if side=='main' else 0)

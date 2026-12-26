(
set -eu
home="$(mktemp -d)"
trap 'rmdir "$home" 2>/dev/null || true' EXIT
env -i WITH_RELATED=no PATH="$PATH" RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" HOME="$home" PYTHONPATH="$PWD/src:$PWD/tests" \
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
tool=Path(sp.check_output(["rustup","which","--toolchain","1.98.1","cargo"],text=True).strip()).parent
refusal="runner::tests::a_refused_request_ends_at_once_with_the_brains_words"
lists="runner::tests::task_lists_wait_for_user_tasks_only_and_report_partial_failure"
def check(folder,case,expected=0):
    with tempfile.TemporaryDirectory() as home:
        env=dict(HOME=home,PATH=f"{tool}:/usr/bin:/bin:/usr/sbin:/sbin",RUSTUP_TOOLCHAIN="1.98.1",
                 RUSTUP_HOME=os.environ["RUSTUP_HOME"],CARGO_HOME=os.environ["CARGO_HOME"],
                 CARGO_NET_OFFLINE="true",CARGO_TARGET_DIR=str(folder/"clients/target"),CARGO_INCREMENTAL="0",
                 CARGO_PROFILE_DEV_DEBUG="0",CARGO_PROFILE_TEST_DEBUG="0",CARGO_PROFILE_DEV_STRIP="none",
                 CARGO_PROFILE_TEST_STRIP="none",RUST_TEST_THREADS="1")
        r=sp.run(["cargo","test","--offline","--locked","-j","1","--manifest-path","clients/Cargo.toml",
                  "-p","freefall-client-core","--lib",case,"--","--exact"],env=env,cwd=folder,
                 stdout=sp.PIPE,stderr=sp.STDOUT,text=True)
    assert r.returncode==expected and "running 1 test" in r.stdout,r.stdout[-450:]
    for line in r.stdout.splitlines():
        if line.startswith(("  left: Err"," right: Err","test result:")): print(line)
with tempfile.TemporaryDirectory() as d:
    work=Path(d)
    old=work/"main"
    archive(base,old)
    file="clients/core/src/runner.rs"
    before=(old/file).read_text()
    after=(root/file).read_text()
    def test_body(src):
        start=src.index("    fn a_refused_request_ends_at_once_with_the_brains_words()")
        return src[start:src.index("\n    }",start)+6]
    (old/file).write_text(before.replace(test_body(before),test_body(after)))
    check(old,refusal,101)
    check(root,refusal)
    if os.environ.get("WITH_RELATED")=="yes":
        folder=combined(work)
        check(folder,refusal)
        check(folder,lists)
PY
)

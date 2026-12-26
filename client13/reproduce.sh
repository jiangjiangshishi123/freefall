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
with tempfile.TemporaryDirectory() as d:
    old=Path(d)/"main"
    archive(base,old)
    testfile="clients/core/tests/keyless_instant.rs"
    shutil.copyfile(root/testfile,old/testfile)
    for folder in (old,root):
        cargo(folder,target,101 if folder==old else 0)
    cargo(root,"test --locked -j 1 --manifest-path clients/Cargo.toml "+packages)
    cargo(root,"clippy --locked -j 1 --manifest-path clients/Cargo.toml "+packages+" --all-targets -- -D warnings")
    cargo(root,"fmt --manifest-path clients/Cargo.toml --all --check")
PY
)

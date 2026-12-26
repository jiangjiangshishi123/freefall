#!/bin/sh
set -eu
py="$(git rev-parse --show-toplevel)/.venv/bin/python"
head=8771d7a55bbddd3d9bb46a72023f6b894d1b5304
prev=6179b15cfc25c3781291f28a297b3da8fdcc7d2d
base=a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a
tree=$(git merge-tree --write-tree "$base" "$head")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for view in main previous head combined; do
    case "$view" in
        main) revision="$base";;
        previous) revision="$prev";;
        head) revision="$head";;
        combined) revision="$tree";;
    esac
    mkdir "$work/$view"
    git archive "$revision" | tar -xf - -C "$work/$view"
done
cd "$work"
testfile=tests/test_bench_click.py
cp "head/$testfile" "main/$testfile"
cp "head/$testfile" "previous/$testfile"
probe="$work/fixture.py"
cat > "$probe" <<'FIXTURE'
import asyncio,contextlib,io,json
from freefall.providers.base import Delta
from freefall.providers.fake import FakeProvider
from scripts import bench_click as b
class Incomplete(FakeProvider):
    async def stream(self,*args,**kwargs):
        yield Delta("click 734 144",0)
        yield Delta("click ",0,1)
        yield Delta("click 734 144",0)
        yield Delta("click ",0,1)
        yield Delta("click ",0,1)
case=b.load_cases(b.SMOKE)[0]
row=asyncio.run(b.measure(Incomplete(),b.render(case),case,1))
print("Restart cut off at 'click '   |   trial status",row['status'],"  |   counted actions",row['actions'])
if row["status"]=="incomplete":
    with contextlib.redirect_stdout(io.StringIO()) as out:
        code=b.main(["--provider","fake:scripted","--provider","fake:fixed","--runs","2"])
    assert code==1
    for provider,d in json.loads(out.getvalue())["summary"].items():
        print(provider,"| trials passed",d["passed"],"/",d["trials"],"| positive first hits",d["first_hits"],"/",d["positives"])
        print("   position checks",d["position_checks"]["passed"],"/",d["position_checks"]["groups"],"| latency",d["latency_status"])
FIXTURE
export PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONPATH=.:src
testfile="tests/test_bench_click.py"
node="$testfile::test_truncated_restart_cannot_complete_a_click_or_unlock_latency"
for x in previous combined main; do cmp "head/$testfile" "$x/$testfile"; done
run_test() {
   (cd "$1" && "$py" -m pytest -o addopts= -p no:cacheprovider -q --tb=short --show-capture=no "$2")
}
printf 'Before | A truncated retry must not earn a first click\n'
printf 'Main a85dec96 does not contain this tool. The red test uses its earlier revision.\n'
printf 'Earlier revision 6179b15c | Same test file as the current PR\n'
(cd previous && "$py" "$probe")
printf '\n$ pytest -q -k test_truncated_restart_cannot_complete_a_click_or_unlock_latency\n'
status=0
before=$(run_test previous "$node" 2>&1) || status=$?
test "$status" = 1
printf '%s\n' "$before" | grep -E '^E   (Failed:|AssertionError:|assert )|^[1-9][0-9]* failed' | cut -c1-98
printf '\nPR 8771d7a5   |   Same synthetic inputs and regression test\n'
(cd head && "$py" "$probe")
run_test head "$node"
printf '\n$ pytest -q %s\n' "$testfile"
printf 'PR alone\n'
run_test head "$testfile"
printf 'Local combination with a85dec96   |   tree 98a468c6\n'
run_test combined "$testfile"

status=0
run_test main "$testfile" > "$work/main.log" 2>&1 || status=$?
test "$status" = 2
grep -E 'ImportError: cannot import name' "$work/main.log" | cut -d '(' -f1

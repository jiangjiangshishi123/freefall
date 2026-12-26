#!/bin/sh
set -eu
py="$(git rev-parse --show-toplevel)/.venv/bin/python"
head=ab9aa28d6c27813351f655510db415c35e6102fc
prev=11e63a77d1c44772f9a5063c7cecec719738228e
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
testfile=tests/test_bench_tools.py
cp "head/$testfile" "main/$testfile"
cp "head/$testfile" "previous/$testfile"
probe="$work/fixture.py"
cat > "$probe" <<'FIXTURE'
import asyncio
from scripts import bench_tools as b
schema=asyncio.run(b.registry())
steps=[dict(name="records.lookup",arguments={"record_id":s},outcome="result",value={"id":s}) for s in ("R1","R2")]
allowed=[dict(tool=x["name"],args=x["arguments"],value=x["value"]) for x in steps]
t=dict(id="read",route="fixture",paths=[allowed],serial=steps,goal={})
try:
    v=b.score(t,schema)
except KeyError as exc:
    print('A serial trace has no asynchronous event array. Missing field',exc)
else:
    print('Two serial lookups, R1 then R2   | correlation',v['correlation'],'| passed',v['passed'])
    steps.reverse()
    w=b.score(t,schema)
    print('Same lookups, R2 then R1        | passed',w['passed'],'| errors',w['errors'])
FIXTURE
export PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONPATH=.:src
testfile="tests/test_bench_tools.py"
node="$testfile::test_strictly_serial_tools_use_position_only"
for x in previous combined main; do cmp "head/$testfile" "$x/$testfile"; done
run_test() {
   (cd "$1" && "$py" -m pytest -o addopts= -p no:cacheprovider -q --tb=short --show-capture=no "$2")
}
printf 'Before | Score serial observations without inventing call IDs\n'
printf 'Main a85dec96 does not contain this tool. The red test uses its earlier revision.\n'
printf 'Earlier revision 11e63a77 | Same test file as the current PR\n'
(cd previous && "$py" "$probe")
printf '\n$ pytest -q -k test_strictly_serial_tools_use_position_only\n'
status=0
before=$(run_test previous "$node" 2>&1) || status=$?
test "$status" = 1
printf '%s\n' "$before" | grep -E '^E   (Failed:|AssertionError:|KeyError:|assert )|^[1-9][0-9]* failed' | cut -c1-98
printf '\nPR ab9aa28d   |   Same synthetic inputs and regression test\n'
(cd head && "$py" "$probe")
run_test head "$node"
printf '\n$ pytest -q %s\n' "$testfile"
printf 'PR alone\n'
run_test head "$testfile"
printf 'Local combination with a85dec96   |   tree 585bfa38\n'
run_test combined "$testfile"

status=0
run_test main "$testfile" > "$work/main.log" 2>&1 || status=$?
test "$status" = 2
grep -E 'ImportError: cannot import name' "$work/main.log" | cut -d '(' -f1

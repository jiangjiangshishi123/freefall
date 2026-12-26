#!/bin/sh
set -eu
py="$(git rev-parse --show-toplevel)/.venv/bin/python"
head=5529b09cf48da483469361c6c58bf1646619f7a2
prev=9001ca478a0eb0abe0882197a0f5b30e77deeb4a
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
testfile=tests/test_bench_compare.py
cp "head/$testfile" "main/$testfile"
cp "head/$testfile" "previous/$testfile"
probe="$work/fixture.py"
cat > "$probe" <<'FIXTURE'
import sys,math
sys.path.insert(0,'tests')
from test_bench_compare import clicks,paired
a,b=clicks(2),clicks(2)
for row,ms in zip(a["trials"],[1e308,0],strict=True):row["first_hit_ms"]=ms
for row,ms in zip(b["trials"],[0,1e308],strict=True):row["first_hit_ms"]=ms
d=paired(a,b)
print("Opposite deltas on two matched samples. Expected midpoint 0.")
print("Matched",d["paired_times"],"| midpoint",d["median_delta_ms"],"| finite",math.isfinite(d["median_delta_ms"]))
a,b=clicks(),clicks()
b["trials"][1].update(status="timeout",first_correct=False,first_hit_ms=None)
d=paired(a,b)
print("Keep one timeout in a five-trial control. Paired times",d["paired_times"],"| total trials",d["right"]["n"])
FIXTURE
export PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONPATH=.:src
testfile="tests/test_bench_compare.py"
node="$testfile::test_opposite_latency_changes_keep_a_finite_midpoint"
for x in previous combined main; do cmp "head/$testfile" "$x/$testfile"; done
run_test() {
   (cd "$1" && "$py" -m pytest -o addopts= -p no:cacheprovider -q --tb=short --show-capture=no "$2")
}
printf 'Before | Opposite finite latency changes must have a finite midpoint\n'
printf 'Main a85dec96 does not contain this tool. The red test uses its earlier revision.\n'
printf 'Earlier revision 9001ca47 | Same test file as the current PR\n'
(cd previous && "$py" "$probe")
printf '\n$ pytest -q -k test_opposite_latency_changes_keep_a_finite_midpoint\n'
status=0
before=$(run_test previous "$node" 2>&1) || status=$?
test "$status" = 1
printf '%s\n' "$before" | grep -E '^E   (Failed:|AssertionError:|KeyError:|assert )|^[1-9][0-9]* failed' | cut -c1-98
printf '\nPR 5529b09c   |   Same synthetic inputs and regression test\n'
(cd head && "$py" "$probe")
run_test head "$node"
printf '\n$ pytest -q %s\n' "$testfile"
printf 'PR alone\n'
run_test head "$testfile"
printf 'Local combination with a85dec96   |   tree 06260bc4\n'
run_test combined "$testfile"

status=0
run_test main "$testfile" > "$work/main.log" 2>&1 || status=$?
test "$status" = 2
grep -E 'ImportError: cannot import name' "$work/main.log" | cut -d '(' -f1

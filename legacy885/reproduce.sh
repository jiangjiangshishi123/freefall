#!/bin/sh
set -eu
py="$(git rev-parse --show-toplevel)/.venv/bin/python"
head=95362c0476d99e00adb7cbc9504a9824421d64fc
prev=14b59ea5ef9f7aabd92745e9b7f11e314b147f8f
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
testfile=tests/test_bench_clients.py
cp "head/$testfile" "main/$testfile"
cp "head/$testfile" "previous/$testfile"
probe="$work/fixture.py"
cat > "$probe" <<'FIXTURE'
from scripts import bench_clients as c
layout=c.LAYOUTS['secondary']
for intent,extra in [('find','move 200 150'),('replace','scroll 200 150 0 40'),('single','scroll 200 150 0 40'),('drag','scroll 200 150 0 40'),('scroll','wait 50')]:
    lines=c.plan(intent,'macos')
    print(f'{intent:<8}  planned: {c.check(intent,"macos",layout,lines):8}   plus {extra:<21} {c.check(intent,"macos",layout,[extra,*lines])}')
FIXTURE
export PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONPATH=.:src
testfile="tests/test_bench_clients.py"
node="$testfile::test_expected_events_cannot_hide_an_unrelated_event"
for x in previous combined main; do cmp "head/$testfile" "$x/$testfile"; done
run_test() {
   (cd "$1" && "$py" -m pytest -o addopts= -p no:cacheprovider -q --tb=short --show-capture=no "$2")
}
printf 'Before | Plans with extra events must fail\n'
printf 'Main a85dec96 does not contain this tool. The red test uses its earlier revision.\n'
printf 'Earlier revision 14b59ea5 | Same test file as the current PR\n'
(cd previous && "$py" "$probe")
printf '\n$ pytest -q -k test_expected_events_cannot_hide_an_unrelated_event\n'
status=0
before=$(run_test previous "$node" 2>&1) || status=$?
test "$status" = 1
printf '%s\n' "$before" | grep -E '^E   (Failed:|AssertionError:|KeyError:|assert )|^[1-9][0-9]* failed' | cut -c1-98
printf '\nPR 95362c04   |   Same synthetic inputs and regression test\n'
(cd head && "$py" "$probe")
run_test head "$node"
printf '\n$ pytest -q %s\n' "$testfile"
printf 'PR alone\n'
run_test head "$testfile"
printf 'Local combination with a85dec96   |   tree 23bc57e7\n'
run_test combined "$testfile"

status=0
run_test main "$testfile" > "$work/main.log" 2>&1 || status=$?
test "$status" = 2
grep -E 'ImportError: cannot import name' "$work/main.log" | cut -d '(' -f1

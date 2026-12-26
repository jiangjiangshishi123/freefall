#!/bin/sh
set -eu
py="$(git rev-parse --show-toplevel)/.venv/bin/python"
head=7d6a053332bb121b466f8377ff0ca41c72f09762
prev=34c94ff3f6e4bae19f03a59ab7439c0747e39abb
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
testfile=tests/test_bench_sessions.py
cp "head/$testfile" "main/$testfile"
cp "head/$testfile" "previous/$testfile"
probe="$work/fixture.py"
cat > "$probe" <<'FIXTURE'
from scripts import bench_sessions as b
for n in (5,15,30):
    a=b.example("switch",n,False)
    print(f"{n:>2} turns   | completed notes {len(a['completed'])-1:>2}   | remaining events {len(a['events'])}   | elapsed {a['elapsed_ms']} ms")
    if n==30 and len(a["completed"])>1:
        a['events'].insert(0,dict(kind="ack",step=a["completed"][1],epoch=a["epoch"]))
        a['budget']+=1
        print('Repeated a completed note:',b.score(a)['errors'])
FIXTURE
export PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONPATH=.:src
testfile="tests/test_bench_sessions.py"
node="$testfile::test_checkpoint_histories_grow_but_only_the_remaining_events_are_timed"
for x in previous combined main; do cmp "head/$testfile" "$x/$testfile"; done
run_test() {
   (cd "$1" && "$py" -m pytest -o addopts= -p no:cacheprovider -q --tb=short --show-capture=no "$2")
}
printf 'Before | Checkpoints must remember each completed note\n'
printf 'Main a85dec96 does not contain this tool. The red test uses its earlier revision.\n'
printf 'Earlier revision 34c94ff3 | Same test file as the current PR\n'
(cd previous && "$py" "$probe")
printf '\n$ pytest -q -k test_checkpoint_histories_grow_but_only_the_remaining_events_are_timed\n'
status=0
before=$(run_test previous "$node" 2>&1) || status=$?
test "$status" = 1
printf '%s\n' "$before" | grep -E '^E   (Failed:|AssertionError:|KeyError:|assert )|^[1-9][0-9]* failed' | cut -c1-98
printf '\nPR 7d6a0533   |   Same synthetic inputs and regression test\n'
(cd head && "$py" "$probe")
run_test head "$node"
printf '\n$ pytest -q %s\n' "$testfile"
printf 'PR alone\n'
run_test head "$testfile"
printf 'Local combination with a85dec96   |   tree 54e0689a\n'
run_test combined "$testfile"

status=0
run_test main "$testfile" > "$work/main.log" 2>&1 || status=$?
test "$status" = 2
grep -E 'ImportError: cannot import name' "$work/main.log" | cut -d '(' -f1

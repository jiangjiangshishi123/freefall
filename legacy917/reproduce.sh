#!/bin/sh
set -eu
py="$(git rev-parse --show-toplevel)/.venv/bin/python"
head=0258b2afb1e11576e51e20fc01a78fdf330c2412
prev=97dd92aecdbb2fb4c2937eb00cfb389363cc4d51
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
testfile=tests/test_bench_model_card.py
cp "head/$testfile" "main/$testfile"
cp "head/$testfile" "previous/$testfile"
probe="$work/fixture.py"
cat > "$probe" <<'FIXTURE'
from pathlib import Path
import json,sys,tempfile
sys.path.insert(0,"tests")
from test_bench_model_card import click,manifest,cards,TODAY
with tempfile.TemporaryDirectory() as d:
    path=Path(d)
    doc=click()
    for r in doc['trials']: r['first_hit_ms']=1e308
    card=cards.build(manifest(path,doc),path,TODAY)
    print('Two finite timing observations | calculated median',card['measured']['median_ms'])
    try: json.dumps(card,allow_nan=False)
    except ValueError: print('Strict JSON encoding failed')
    else: print('Strict JSON encoding passed')
FIXTURE
export PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONPATH=.:src
testfile="tests/test_bench_model_card.py"
node="$testfile::test_large_finite_click_times_still_produce_json"
for x in previous combined main; do cmp "head/$testfile" "$x/$testfile"; done
run_test() {
   (cd "$1" && "$py" -m pytest -o addopts= -p no:cacheprovider -q --tb=short --show-capture=no "$2")
}
printf 'Before | The arithmetic mean of two finite times must stay finite\n'
printf 'Main a85dec96 does not contain this tool. The red test uses its earlier revision.\n'
printf 'Earlier revision 97dd92ae | Same test file as the current PR\n'
(cd previous && "$py" "$probe")
printf '\n$ pytest -q -k test_large_finite_click_times_still_produce_json\n'
status=0
before=$(run_test previous "$node" 2>&1) || status=$?
test "$status" = 1
printf '%s\n' "$before" | grep -E '^E   (Failed:|AssertionError:|assert )|^[1-9][0-9]* failed' | cut -c1-98
printf '\nPR 0258b2af   |   Same synthetic inputs and regression test\n'
(cd head && "$py" "$probe")
run_test head "$node"
printf '\n$ pytest -q %s\n' "$testfile"
printf 'PR alone\n'
run_test head "$testfile"
printf 'Local combination with a85dec96   |   tree 63cda96e\n'
run_test combined "$testfile"

status=0
run_test main "$testfile" > "$work/main.log" 2>&1 || status=$?
test "$status" = 2
grep -E 'ImportError: cannot import name' "$work/main.log" | cut -d '(' -f1

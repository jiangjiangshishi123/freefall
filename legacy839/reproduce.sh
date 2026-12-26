#!/bin/sh
set -eu
py="$(git rev-parse --show-toplevel)/.venv/bin/python"
head=d55e01ba15034e2eb70e6ed4521e86b75b88dde1
prev=7fa666d493a0550aaa9eea49f320985c02c86074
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
testfile=tests/test_bench_cases.py
cp "head/$testfile" "main/$testfile"
cp "head/$testfile" "previous/$testfile"
probe="$work/fixture.py"
cat > "$probe" <<'FIXTURE'
import contextlib,io,json,tempfile
from pathlib import Path
from scripts import bench_cases as b
row=dict(id="bad id",family="crop",task="Next",size=[640,360],controls=[["button","Next",560,316,640,360],["icon","+",5,10,25,30]],target=0)
try:b.validate_input_list([row])
except ValueError:print("Invalid identifier with a space   |   rejected")
else:print("Invalid identifier with a space   |   accepted")
if hasattr(b,'derive'):
    with tempfile.TemporaryDirectory() as tmp:
        path=Path(tmp)/'v1'
        b.build(path,11)
        rows,labels=b.validate(path)
        print('Generated',len(rows),'cases |',len({r['frame_sha256'] for r in rows}),'frames | seed 11')
        print('Regression split',len(b.export(rows,labels,'regression')),'cases')
        args=['derive',str(path),'--id','layout-36-en-0','--crop','971','514','1271','594','--size','225','60']
        for title,options in [('Crop and rescale',[]),('Cover one pixel of Edit',['--cover','1135','522','1136','523'])]:
            with contextlib.redirect_stdout(io.StringIO()) as out:
                assert b.main(args+options)==0
            r,=json.loads(out.getvalue())
            print(title,'| visible',[c[1] for c in r['controls']],'| target',r['target'])
FIXTURE
export PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONPATH=.:src
testfile="tests/test_bench_cases.py"
node="$testfile::test_validate_handwritten_list_and_cropped_geometry"
for x in previous combined main; do cmp "head/$testfile" "$x/$testfile"; done
run_test() {
   (cd "$1" && "$py" -m pytest -o addopts= -p no:cacheprovider -q --tb=short --show-capture=no "$2")
}
printf 'Before | Validate imported cases before generating variants\n'
printf 'Main a85dec96 does not contain this tool. The red test uses its earlier revision.\n'
printf 'Earlier revision 7fa666d4 | Same test file as the current PR\n'
(cd previous && "$py" "$probe")
printf '\n$ pytest -q -k test_validate_handwritten_list_and_cropped_geometry\n'
status=0
before=$(run_test previous "$node" 2>&1) || status=$?
test "$status" = 1
printf '%s\n' "$before" | grep -E '^E   (Failed:|AssertionError:|assert )|^[1-9][0-9]* failed' | cut -c1-98
printf '\nPR d55e01ba   |   Same synthetic inputs and regression test\n'
(cd head && "$py" "$probe")
run_test head "$node"
printf '\n$ pytest -q %s\n' "$testfile"
printf 'PR alone\n'
run_test head "$testfile"
printf 'Local combination with a85dec96   |   tree 75e0920b\n'
run_test combined "$testfile"

status=0
run_test main "$testfile" > "$work/main.log" 2>&1 || status=$?
test "$status" = 2
grep -E 'ImportError: cannot import name' "$work/main.log" | cut -d '(' -f1

#!/bin/sh
set -eu
repo=$(git rev-parse --show-toplevel)
cd "$repo"
py=$repo/.venv/bin/python
export PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONPATH=.:src
old=a6f921e4b1a91580cb3d3addfefad4e77eb540ff
new=a80a0cb24c64163a5d5a741264b59035a0e821f5
main=a85dec96ac00fbbd59b36a1f308a3b57c9a1c16a
test "$(git rev-parse "$new^")" = "$old"
work=$(mktemp -d)
for kind in old_head old_main new_head new_main; do
  case "$kind" in
    old_head) ref=$old ;;
    old_main) ref=$(git merge-tree --write-tree "$main" "$old") ;;
    new_head) ref=$new ;;
    new_main) ref=$(git merge-tree --write-tree "$main" "$new") ;;
  esac
  mkdir "$work/$kind"
  git archive "$ref" | tar -xf - -C "$work/$kind"
  printf '%s %s\n' "$kind" "$ref"
done
cat > "$work/compare.py" <<'PY'
"""Use only the 16 repository reports. Write candidate exports to temporary storage."""
import json
import tempfile
from collections import Counter
from pathlib import Path

from scripts.bench_export import derive, export

assert Path(__import__('scripts.bench_export',fromlist=['']).__file__).resolve() == Path('scripts/bench_export.py').resolve()
tally=Counter()
with tempfile.TemporaryDirectory() as tmp:
    for path in sorted(Path("benchmarks").glob("*.json")):
        returned=Path(tmp)/path.name
        original=path.read_bytes()
        try:
            export(path,returned)
        except ValueError:
            tally["rejected"]+=1
            assert not returned.exists()
            continue
        assert original==path.read_bytes()
        card=json.loads(returned.read_text())
        assert card==derive(path)
        reduced=card["summary"]
        assert reduced["simulator"] is True
        assert set(reduced) <= {
            "format","reproduction","clock","simulator","attempted","passed",
            "failed","timed_successes","median_ms","timing_withheld_groups"
        }
        tally.update(exported=1,attempted=reduced["attempted"],passed=reduced["passed"],failed=reduced["failed"])
        if reduced["format"]=="speed":
            assert derive(path,True)["summary"]["reproduction"]=="synthetic_fixture_ids"
        if path.stem in ("launch-baseline","speed-loop-baseline"):
            print(path.name,"|",reduced["clock"],"|",reduced["timed_successes"],"samples | median",reduced["median_ms"])
print("Exports",tally["exported"]," |  Rejected",tally["rejected"])
if tally["exported"]:
    print("Recorded trials",tally["attempted"]," |  Passed",tally["passed"]," |  Failed",tally["failed"])
PY
cd "$work"
cmp old_main/tests/test_bench_export.py new_main/tests/test_bench_export.py
for kind in old_head old_main new_head new_main; do
    (
        cd "$kind"
        printf '%s\n' "$kind"
        case "$kind" in old_main|new_main) "$py" "$work/compare.py" ;; esac
        result=0
        "$py" -m pytest -p no:cacheprovider -o addopts= -q --tb=short tests/test_bench_export.py > original.log 2>&1 || result=$?
        tail -1 original.log
        if [ "$kind" = old_main ]; then
            test "$result" = 1
            cp ../new_main/tests/test_bench_export_simulator.py tests/
            result=0
            "$py" -m pytest -p no:cacheprovider -o addopts= -q --tb=short tests/test_bench_export*.py > expanded.log 2>&1 || result=$?
            test "$result" = 1
            tail -1 expanded.log
        else
            test "$result" = 0
            case "$kind" in new*) "$py" -m pytest -p no:cacheprovider -o addopts= -q --tb=short tests/test_bench_export*.py ;; esac
        fi
    )
done

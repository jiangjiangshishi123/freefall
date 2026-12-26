#!/bin/sh
set -eu
py="$(git rev-parse --show-toplevel)/.venv/bin/python"
head=4b7a25bce3b00c3deaaab0c81b2cf5992e0379f5
prev=5b7a5192d2c450ddf00706bdfdc42c07a534d4e1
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
testfile=tests/test_bench_provider.py
cp "head/$testfile" "main/$testfile"
cp "head/$testfile" "previous/$testfile"
probe="$work/fixture.py"
cat > "$probe" <<'FIXTURE'
from collections import Counter
import asyncio,os,json
from unittest.mock import patch
import httpx
from scripts import bench_provider as b
seen=Counter()
handle=httpx.MockTransport.handle_async_request
async def record(transport,request):
    seen[request.url.host]+=1
    return await handle(transport,request)
def refuse(*args,**kwargs):
    raise AssertionError('Unexpected outbound request')
env={'FREEFALL_OPENAI_COMPATIBLE_BASE_URL':'https://chat.invalid/v1','FREEFALL_GEMINI_BASE_URL':'https://gemini.invalid/v1beta'}
with patch.dict(os.environ,env),patch.object(httpx.AsyncHTTPTransport,'handle_async_request',refuse),patch.object(httpx.MockTransport,'handle_async_request',record):
    d=asyncio.run(b.report(b.PROFILES))
print('Hosts seen in MockTransport:',dict(seen))
print('Real outbound requests: 0')
print('Adapter fixture summary:',d['summary'])
FIXTURE
export PYTHONDONTWRITEBYTECODE=1 PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONPATH=.:src
testfile="tests/test_bench_provider.py"
node="$testfile::test_vendor_endpoints_do_not_change_the_fixture_host"
for x in previous combined main; do cmp "head/$testfile" "$x/$testfile"; done
run_test() {
   (cd "$1" && "$py" -m pytest -o addopts= -p no:cacheprovider -q --tb=short --show-capture=no "$2")
}
printf 'Before | Keep the fixture host independent of provider settings\n'
printf 'Main a85dec96 does not contain this tool. The red test uses its earlier revision.\n'
printf 'Earlier revision 5b7a5192 | Same test file as the current PR\n'
(cd previous && "$py" "$probe")
printf '\n$ pytest -q -k test_vendor_endpoints_do_not_change_the_fixture_host\n'
status=0
before=$(run_test previous "$node" 2>&1) || status=$?
test "$status" = 1
printf '%s\n' "$before" | grep -E '^E   (Failed:|AssertionError:|KeyError:|assert )|^[1-9][0-9]* failed' | cut -c1-98
printf '\nPR 4b7a25bc   |   Same synthetic inputs and regression test\n'
(cd head && "$py" "$probe")
run_test head "$node"
printf '\n$ pytest -q %s\n' "$testfile"
printf 'PR alone\n'
run_test head "$testfile"
printf 'Local combination with a85dec96   |   tree 6ef8f742\n'
run_test combined "$testfile"

status=0
run_test main "$testfile" > "$work/main.log" 2>&1 || status=$?
test "$status" = 2
grep -E 'ImportError: cannot import name' "$work/main.log" | cut -d '(' -f1

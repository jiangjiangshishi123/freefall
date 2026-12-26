"""Run the real CLI loop with the repository's synthetic capture and fake planner."""
import contextlib
import io
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import pytest

sys.path.insert(0, 'tests')
from freefall import cli
from freefall.tasks import TaskStore
from freefall.providers.fake import FakeProvider
from test_voice_local import _fake_capture

def demonstrate():
    with TemporaryDirectory() as root, pytest.MonkeyPatch.context() as patch:
        folder = Path(root)
        path = folder / 'tasks.sqlite'
        with contextlib.closing(TaskStore(path)) as existing:
            existing.add('earlier customer')
            existing.add('one-off request')
        original = path.read_bytes()
        _fake_capture(patch)
        fake = FakeProvider(script=['note "session note"\n','done "ok"\n'])
        patch.setattr("freefall.providers.get_provider", lambda *_: fake)
        config = cli.Config(provider="fake:scripted",decider="fake",data_dir=root,runs_dir=str(folder/'runs'),max_turns=3)
        patch.setattr(cli,'load_config',lambda *_:config)
        args = ["run","--no-tap","--text","one-off request"]
        if '--no-history' in sys.argv:
            args.append('--no-history')
        print('$ freefall run --text "one-off request" --no-tap' + (' --no-history' if '--no-history' in args else ''))
        with contextlib.redirect_stdout(io.StringIO()):
            code = cli.main(args)
        first, second = [row["messages"][-1].content for row in fake.calls]
        print('Planner task context on turn 1')
        print('\n'.join('   '+ln for ln in first.splitlines() if ln.startswith('#')))
        print('Previous title in the prompt   ', 'earlier customer' in first)
        print('Note available on turn 2       ', 'session note' in second)
        print('Saved task database unchanged  ', original == path.read_bytes())
        print('New replay logs                ', len(list((folder/'runs').glob('*.jsonl'))))
        print('Exit status                    ',code)
        assert code == 0 and ('earlier customer' not in first) == ('--no-history' in args)

if __name__ == "__main__":
    demonstrate()

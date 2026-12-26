"""Explicit, bounded request files are another way to supply one --text value."""

import os
import sys
from unittest.mock import AsyncMock, Mock

import pytest

from freefall import cli
from freefall.tasks import queue


@pytest.fixture
def start(monkeypatch):
    run = AsyncMock(return_value=0)
    monkeypatch.setattr(cli, "_run_async", run)
    monkeypatch.setattr("builtins.input", Mock(side_effect=AssertionError("unexpected confirmation")))
    monkeypatch.setattr(cli, "load_config", lambda *_: cli.Config(provider="fake:demo", stt="off"))
    return run


def request(path, *extra):
    return cli.main(["run", "--text-file", str(path), *extra])


@pytest.mark.parametrize("eol", ["", "\n", "\r\n", "\r"])
@pytest.mark.parametrize("bom", [b"", b"\xef\xbb\xbf"])
def test_read_one_utf8_request_preserving_quotes_and_spaces(start, tmp_path, capsys, eol, bom):
    path = tmp_path / "request #1.txt"
    text = '  说明 “Élodie”\nwith "quotes" and a \\ inside.  '
    path.write_bytes(bom + (text + eol).encode())
    assert request(path) == 0
    start.assert_awaited_once()
    args, cfg = start.await_args.args
    assert args.text == text
    assert args.voice_file is None and not args.voice and not args.live
    assert cfg.dry_run and "Élodie" not in str(capsys.readouterr())


def test_task_list_and_policy_are_the_same_as_for_one_text_argument(start, tmp_path):
    path = tmp_path / "tasks.txt"
    text = "Tasks:\r\n1. first\r\n2. second\r\nkeep going if one fails"
    path.write_bytes((text + "\r\n").encode())
    assert request(path) == 0
    args = start.await_args.args[0]
    listed = queue.from_texts(cli._task_texts(args))
    assert listed == queue.from_texts([text]) == queue.TaskList(["first", "second"], keep_going=True)
    assert args.text == text
    assert path.read_bytes() == (text + "\r\n").encode()


@pytest.mark.parametrize("size", [1024 * 1024 - 1, 1024 * 1024])
def test_large_request_needs_only_a_filename_in_argv(start, tmp_path, size):
    path = tmp_path / "long.txt"
    path.write_bytes(b"a" * size)
    assert request(path) == 0
    assert start.await_args.args[0].text == "a" * size


@pytest.mark.parametrize(
    "raw",
    [b"", b"  \r\n\t", b"\xef\xbb\xbf", b"secret-marker\xff", b"secret-marker\0ok", b"x" * (1024 * 1024 + 1)],
)
def test_invalid_contents_stop_before_setup_without_echoing_text(start, tmp_path, capsys, raw):
    path = tmp_path / "invalid.txt"
    path.write_bytes(raw)
    assert request(path) == 2
    start.assert_not_awaited()
    out = capsys.readouterr()
    assert "--text-file" in out.err and "secret-marker" not in out.err + out.out


@pytest.mark.parametrize("source", ["--text", "--text-file", "--voice", "--voice-file"])
@pytest.mark.parametrize("reverse", [True, False])
def test_never_guess_between_input_sources(start, tmp_path, capsys, source, reverse):
    first = ["--text-file", str(tmp_path / "missing")]
    other = [source] if source == "--voice" else [source, "other"]
    assert cli.main(["run", *(other + first if reverse else first + other)]) == 2
    assert "one request source" in capsys.readouterr().err
    start.assert_not_awaited()


def test_special_characters_are_literal_file_names(start, tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    path = tmp_path / "–foo.txt"
    path.write_bytes(b"--live --yes-live\n\n")
    assert request(path.name) == 0
    args = start.await_args.args[0]
    assert args.text == "--live --yes-live\n" and not args.live and not args.yes_live


def test_blank_missing_directory_and_stdin_are_not_input_sources(start, tmp_path, monkeypatch, capsys):
    monkeypatch.setattr(sys, "stdin", Mock(read=Mock(side_effect=AssertionError("no stdin"))))
    for value in [" ", "", "-", tmp_path, tmp_path / "absent.txt"]:
        assert request(value) == 2
        assert "--text-file" in capsys.readouterr().err
    start.assert_not_awaited()


@pytest.mark.skipif(not hasattr(os, "mkfifo"), reason="POSIX named pipe")
def test_named_pipe_is_refused_before_open(start, tmp_path, capsys, monkeypatch):
    pipe = tmp_path / "pipe"
    os.mkfifo(pipe)
    original = os.open

    def safe_open(path, flags, *args, **kwargs):
        if os.fspath(path) == str(pipe):
            pytest.fail("opened a named pipe")
        return original(path, flags, *args, **kwargs)

    monkeypatch.setattr(os, "open", safe_open)
    assert request(pipe) == 2
    assert "regular" in capsys.readouterr().err
    start.assert_not_awaited()


def test_detect_a_modified_file_before_handoff(start, tmp_path, monkeypatch, capsys):
    from freefall.tasks import request_file

    path = tmp_path / "request.txt"
    path.write_bytes(b"first")
    real = request_file.os.fstat
    calls = []

    def changed(fd):
        info = real(fd)
        calls.append(info.st_size)
        if len(calls) == 1:
            return info
        from types import SimpleNamespace

        return SimpleNamespace(st_size=info.st_size, st_mtime_ns=info.st_mtime_ns + 1)

    monkeypatch.setattr(request_file.os, "fstat", changed)
    assert request(path) == 2
    assert len(calls) >= 2 and "changed" in capsys.readouterr().err
    start.assert_not_awaited()


def test_home_relative_unicode_path(start, tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    path = tmp_path / "案内 質問.txt"
    path.write_text("first line\nsecond line\n", encoding="utf-8")
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("USERPROFILE", str(tmp_path))
    assert request("~/" + path.name) == 0
    args, _ = start.await_args.args
    assert args.text == "first line\nsecond line"


def test_empty_live_file_never_reaches_confirmation(start, tmp_path, monkeypatch, capsys):
    path = tmp_path / "empty.txt"
    path.write_bytes(b"\t")
    monkeypatch.setattr(cli, "load_config", lambda *_: cli.Config(provider="ollama:fixture", stt="off"))
    assert request(path, "--live") == 2
    assert "nonblank" in capsys.readouterr().err
    start.assert_not_awaited()


def test_utf8_error_does_not_include_the_private_name_or_contents(start, tmp_path, capsys):
    path = tmp_path / "private-fixture-marker.txt"
    path.write_bytes(b"private-fixture-marker\xff")
    assert request(path) == 2
    message = capsys.readouterr()
    assert "UTF-8" in message.err and "private-fixture-marker" not in message.err + message.out
    start.assert_not_awaited()

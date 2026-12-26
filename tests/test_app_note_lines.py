"""Change one existing instruction without deleting its neighbours."""

import json
import os
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier

import pytest

from freefall.app_notes import MAX_APPS, MAX_CHARS, MAX_LINES, AppNotes, AppNotesError
from freefall.cli import main

OLD = "--old-private-marker"
NEW = "--new-private-marker"


@pytest.fixture
def notes(tmp_path, monkeypatch, capsys):
    monkeypatch.chdir(tmp_path)
    for name in ("HOME", "USERPROFILE", "XDG_CONFIG_HOME"):
        monkeypatch.setenv(name, str(tmp_path))
    monkeypatch.setenv("FREEFALL_DATA_DIR", str(tmp_path / "data"))
    monkeypatch.setattr("freefall.cli._running_apps", lambda: pytest.fail("queried desktop apps"))
    cfg = tmp_path / "config.toml"
    cfg.write_text("app_notes = false\n", encoding="utf-8")
    store = AppNotes.in_data_dir(tmp_path / "data")

    def run(*args):
        try:
            code = main(["notes", "--config", str(cfg), *args])
        except SystemExit as exc:
            code = exc.code
        captured = capsys.readouterr()
        return code, captured.out, captured.err

    return store, run


def record(run, action, *args, ok=True):
    rc, stdout, stderr = run("--json", action, "--", *args)
    assert rc == (0 if ok else 1) and not stderr
    assert stdout.isascii() and len(stdout.splitlines()) == 1
    body = json.loads(stdout)
    assert set(body) == {"ok", "error", "app", "apps", "enabled"}
    assert body["ok"] is ok and body["enabled"] is False
    if ok:
        assert body["error"] is None
    else:
        assert body["app"] is None and 0 < len(body["error"]) < 160
        assert OLD not in body["error"] and NEW not in body["error"]
    return body


def test_edit_at_capacity_then_make_room_for_another_note(notes):
    store, run = notes
    lines = ["First", OLD, "Third", "Fourth", "Fifth"]
    for line in lines:
        store.add("Mail", line)
    store.add("Calendar", "Leave this alone")
    assert "already has 5" in record(run, "add", "Mail", "Sixth", ok=False)["error"]
    answer = record(run, "edit", "mail.app", OLD, NEW)
    lines[1] = NEW
    assert answer["app"] == "Mail" and answer["apps"] == {"Mail": lines, "Calendar": ["Leave this alone"]}
    answer = record(run, "remove-line", "MAIL.exe", NEW)
    lines.pop(1)
    assert answer["app"] == "Mail" and answer["apps"]["Mail"] == lines
    record(run, "add", "Mail", "Sixth")
    assert store.all() == {"Mail": [*lines, "Sixth"], "Calendar": ["Leave this alone"]}


def test_exact_text_and_stored_name_survive_a_single_line_edit(notes):
    store, run = notes
    store.add("Courrier", "Bonjour")
    store.add("Courrier", "bonjour")
    rc, out, err = run("edit", "COURRIER", "Bonjour", "  新しい挨拶  ")
    assert rc == 0 and "Courrier" in out and "新しい挨拶" not in out and not err
    assert store.for_app("courrier.app") == ("Courrier", ["新しい挨拶", "bonjour"])
    rc, out, err = run("remove-line", "courrier", "bonjour")
    assert rc == 0 and "Courrier" in out and "bonjour" not in out and not err
    assert store.all() == {"Courrier": ["新しい挨拶"]}


def test_removing_the_last_line_drops_just_its_app_then_the_empty_file(notes):
    store, run = notes
    store.add("Mail", OLD)
    store.add("-Editeur", "--config=not-an-option")
    first = record(run, "remove-line", "MAIL", OLD)
    assert first["app"] == "Mail" and first["apps"] == {"-Editeur": ["--config=not-an-option"]}
    last = record(run, "remove-line", "-Editeur", "--config=not-an-option")
    assert last["app"] == "-Editeur" and last["apps"] == {} and not store.path.exists()


@pytest.mark.parametrize("action", ["edit", "remove-line"])
def test_stale_or_similar_text_never_changes_another_note(notes, action):
    store, run = notes
    store.add("Mail", "Keep first")
    store.add("Mail", "--OLD-private-marker")
    store.add("Mailer", OLD)
    before = store.path.read_bytes()
    for stale in [OLD, "  Keep first", "Keep first "]:
        args = ["Mail", stale] + ([NEW] if action == "edit" else [])
        record(run, action, *args, ok=False)
        code, out, err = run(action, "--", *args)
        assert code == 2 and not out and "error" in err and OLD not in err and NEW not in err
        assert store.path.read_bytes() == before
    record(run, action, "Absent", OLD, *([NEW] if action == "edit" else []), ok=False)
    assert store.path.read_bytes() == before


def test_an_old_view_cannot_undo_another_writers_change(notes):
    store, run = notes
    store.add("Mail", OLD)
    store.add("Mail", "Other")
    record(run, "edit", "Mail", OLD, NEW)
    before = store.path.read_bytes()
    for action, extra in [("edit", ["stale replacement"]), ("remove-line", [])]:
        reply = record(run, action, "Mail", OLD, *extra, ok=False)
        assert reply["apps"] == {"Mail": [NEW, "Other"]}
        assert store.path.read_bytes() == before


def test_duplicate_and_invalid_replacements_do_not_rewrite_the_file(notes):
    store, run = notes
    store.add("Mail", OLD)
    store.add("Mail", "Existing")
    before = store.path.read_bytes()
    for new in ["Existing", "  Existing ", "", " \t", "one\ntwo", "x" * (MAX_CHARS + 1)]:
        record(run, "edit", "Mail", OLD, new, ok=False)
        assert store.path.read_bytes() == before
    record(run, "edit", "Mail", OLD, OLD)
    assert store.path.read_bytes() == before
    assert record(run, "edit", "Mail", OLD, "x" * MAX_CHARS)["apps"]["Mail"][1] == "Existing"


@pytest.mark.parametrize("op", ["edit", "remove-line"])
def test_hand_edited_data_that_the_read_view_would_hide_stays_byte_for_byte(notes, op):
    store, run = notes
    store.path.parent.mkdir(parents=True)
    ordinary = {"Mail": [OLD, "keep"]}
    docs = [
        {"version": 2, "apps": ordinary},
        {"version": True, "apps": ordinary},
        {"apps": ordinary, "future": {"keep": "hidden"}},
        {"apps": {**ordinary, "Other": "not a list"}},
        {"apps": {**ordinary, "Other": []}},
        {"apps": {**ordinary, "Other": ["ok", 5]}},
        {"apps": {**ordinary, "Other": ["ok", ""]}},
        {"apps": {**ordinary, "Other": ["text with a trailing space "]}},
        {"apps": {**ordinary, " Other": ["keep"]}},
        {"apps": {**ordinary, "Other": ["keep"] * 2}},
        {"apps": {**ordinary, "MAIL.exe": ["another"]}},
        {"apps": {**ordinary, "mail.app": [OLD]}},
        {"apps": {"Mail": [OLD, OLD]}},
        {"apps": {**ordinary, "Other": ["x" * (MAX_CHARS + 1)]}},
        {"apps": {**ordinary, "Other": [str(i) for i in range(MAX_LINES + 1)]}},
        {"apps": {**ordinary, **{f"App {i}": ["keep"] for i in range(MAX_APPS)}}},
    ]
    bad = [json.dumps(doc) for doc in docs] + [
        '{"apps":{"Old":["hidden"]},"apps":{"Mail":["--old-private-marker"]}}',
        '{"apps":{"Mail":["hidden"],"Mail":["--old-private-marker"]}}',
        '{"version":1,"version":1,"apps":{"Mail":["--old-private-marker"]}}',
        '{"apps":',
    ]
    for raw in bad:
        store.path.write_bytes(raw.encode("utf-8"))
        record(run, op, "Mail", OLD, *([NEW] if op == "edit" else []), ok=False)
        assert store.path.read_bytes() == raw.encode("utf-8")


def test_versionless_utf8_with_bom_is_still_editable(notes):
    store, run = notes
    store.path.parent.mkdir(parents=True)
    store.path.write_text(json.dumps({"apps": {"工具": ["一", "二"]}}, ensure_ascii=False), encoding="utf-8-sig")
    assert record(run, "edit", "工具", "二", "三")["apps"] == {"工具": ["一", "三"]}


@pytest.mark.parametrize("op", ["edit", "remove-line"])
def test_a_failed_write_reports_no_note_text_and_preserves_the_original(notes, monkeypatch, op):
    store, run = notes
    store.add("Mail", OLD)
    store.add("Mail", "keep")
    before = store.path.read_bytes()

    def failure(*args):
        raise OSError("fixture error " + OLD + NEW)

    monkeypatch.setattr("freefall.app_notes.os.replace", failure)
    args = ["Mail", OLD] + ([NEW] if op == "edit" else [])
    assert record(run, op, *args, ok=False)["apps"] == {"Mail": [OLD, "keep"]}
    code, out, err = run(op, "--", *args)
    assert code == 2 and not out and OLD not in err and NEW not in err
    assert store.path.read_bytes() == before and not list(store.path.parent.glob("*.tmp"))


def test_competing_changes_to_one_note_cannot_both_commit(notes):
    store, _ = notes
    store.add("Mail", OLD)
    store.add("Mail", "keep")
    barrier = Barrier(2)

    def change(edit):
        writer = AppNotes(store.path)
        barrier.wait(timeout=5)
        try:
            if edit:
                writer.edit("mail.app", OLD, NEW)
            else:
                writer.remove_line("MAIL.exe", OLD)
            return True
        except AppNotesError:
            return False

    with ThreadPoolExecutor(max_workers=2) as pool:
        outcomes = list(pool.map(change, [True, False]))
    assert sum(outcomes) == 1
    assert store.all()["Mail"] in ([NEW, "keep"], ["keep"])


def test_concurrent_changes_to_distinct_notes_keep_both_results(notes):
    store, _ = notes
    for line in ["First", OLD, "Third", "Fourth"]:
        store.add("Mail", line)
    barrier = Barrier(2)

    def change(edit):
        writer = AppNotes(store.path)
        barrier.wait(timeout=5)
        if edit:
            writer.edit("Mail", OLD, NEW)
        else:
            writer.remove_line("Mail", "First")

    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(change, [True, False]))
    assert store.all() == {"Mail": [NEW, "Third", "Fourth"]}


@pytest.mark.parametrize("failure", ["_locked", "_unlink"])
def test_lock_or_last_note_write_error_keeps_the_file_and_returns_json(notes, monkeypatch, failure):
    store, run = notes
    store.add("Mail", OLD)
    before = store.path.read_bytes()

    def denied(*args):
        raise PermissionError(OLD)

    monkeypatch.setattr(AppNotes, failure, denied)
    reply = record(run, "remove-line", "Mail", OLD, ok=False)
    assert reply["apps"] == {"Mail": [OLD]}
    assert store.path.read_bytes() == before


CHANGE = "FREEFALL_NOTE_CHANGE_JSON"


def change_result(run, *args, ok=False):
    code, stdout, stderr = run("--json", *args)
    assert code == (0 if ok else 1) and not stderr
    reply = json.loads(stdout)
    assert set(reply) == {"ok", "error", "app", "apps", "enabled"}
    assert reply["ok"] is ok and reply["enabled"] is False
    if not ok:
        assert 0 < len(reply["error"]) < 160
        assert OLD not in reply["error"] and NEW not in reply["error"]
    return reply


def test_explicit_environment_change_reuses_the_same_json_response(notes, monkeypatch):
    store, run = notes
    store.add("-Mail", "first")
    store.add("-Mail", OLD)
    store.add("-Mail", "last")
    new = "新規の署名 " + NEW
    monkeypatch.setenv(CHANGE, json.dumps({"old": OLD, "new": new}, ensure_ascii=False))
    changed = change_result(run, "edit", "--from-env", "--", "-MAIL.app", ok=True)
    assert changed["app"] == "-Mail" and changed["apps"] == {"-Mail": ["first", new, "last"]}
    # The first payload has been consumed. A second request cannot reuse it.
    assert CHANGE not in os.environ
    change_result(run, "edit", "--from-env", "--", "-Mail")
    monkeypatch.setenv(CHANGE, json.dumps({"old": new}))
    removed = change_result(run, "remove-line", "--from-env", "--", "-Mail", ok=True)
    assert removed["apps"] == {"-Mail": ["first", "last"]}


@pytest.mark.parametrize("action", ["edit", "remove-line"])
def test_environment_change_rejects_missing_invalid_or_ambiguous_input(notes, monkeypatch, action):
    store, run = notes
    store.add("Mail", OLD)
    before = store.path.read_bytes()
    valid = {"old": OLD, "new": NEW} if action == "edit" else {"old": OLD}
    args = [action, "--from-env", "--", "Mail"]
    wrong = {"old": OLD} if action == "edit" else {"old": OLD, "new": NEW}
    for payload in [
        None,
        "",
        "  ",
        "null",
        "[]",
        "{}",
        "bad JSON " + NEW,
        json.dumps(wrong),
        json.dumps(dict(valid, unknown=NEW)),
        '{"old":"ignored",' + json.dumps(valid)[1:],
        json.dumps(dict(valid, old=False)),
        json.dumps(dict(valid, old=[])),
        json.dumps(dict(valid, old="")),
        json.dumps(dict(valid, old="x" * (MAX_CHARS + 1))),
        " " * 8192 + json.dumps(valid),
        "[" * 1200 + json.dumps(valid) + "]" * 1200,
    ]:
        if payload is None:
            monkeypatch.delenv(CHANGE, raising=False)
        else:
            monkeypatch.setenv(CHANGE, payload)
        change_result(run, *args)
        assert CHANGE not in os.environ and store.path.read_bytes() == before
    if action == "edit":
        for raw in [
            '{"new":"ignored",' + json.dumps(valid)[1:],
            " " * 7900 + json.dumps({"old": OLD, "new": "🌿" * 100}, ensure_ascii=False),
        ]:
            monkeypatch.setenv(CHANGE, raw)
            change_result(run, *args)
            assert store.path.read_bytes() == before
        for new in [None, False, ["wrong"], {}, "", "  ", "first\nsecond", "\ud800", "x" * (MAX_CHARS + 1)]:
            monkeypatch.setenv(CHANGE, json.dumps({"old": OLD, "new": new}))
            change_result(run, *args)
            assert store.path.read_bytes() == before
    for flags in [
        ["--from-env", "--", "Mail", OLD, NEW],
        ["--from-env", "--from-env", "--", "Mail"],
        ["--from-env", "--", "Mail", ""],
        ["--from-env", "Mail", OLD, NEW],
    ]:
        monkeypatch.setenv(CHANGE, json.dumps(valid))
        change_result(run, action, *flags)
        assert store.path.read_bytes() == before


def test_environment_change_fits_two_fully_escaped_maximum_notes(notes, monkeypatch):
    store, run = notes
    old = "🌿" * MAX_CHARS
    new = "🐟" * MAX_CHARS
    store.add("Mail", old)
    monkeypatch.setenv(CHANGE, json.dumps({"old": old, "new": new}, ensure_ascii=True).rjust(8192))
    answer = change_result(run, "edit", "--from-env", "--", "Mail", ok=True)
    assert answer["apps"] == {"Mail": [new]}


def test_environment_change_never_takes_priority_over_a_direct_command(notes, monkeypatch):
    store, run = notes
    store.add("Mail", OLD)
    store.add("Mail", "keep")
    monkeypatch.setenv(CHANGE, json.dumps({"old": "keep", "new": "unexpected"}))
    assert record(run, "edit", "Mail", OLD, NEW)["apps"] == {"Mail": [NEW, "keep"]}
    monkeypatch.setenv(CHANGE, json.dumps({"old": "keep"}))
    assert record(run, "remove-line", "Mail", NEW)["apps"] == {"Mail": ["keep"]}
    assert CHANGE in os.environ


def test_environment_change_option_after_the_app_cannot_delete_a_literal_option(notes):
    store, run = notes
    store.add("Mail", "--from-env")
    store.add("Mail", "--help")
    before = store.path.read_bytes()
    for option in ["--from-env", "--help"]:
        change_result(run, "remove-line", "Mail", option)
        assert store.path.read_bytes() == before
    assert record(run, "remove-line", "Mail", "--from-env")["apps"] == {"Mail": ["--help"]}

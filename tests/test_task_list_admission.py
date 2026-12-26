"""Submitting several tasks is one operation. A failure while storing them
must not schedule a prefix, even when another request is already running."""

import asyncio
import sqlite3
from contextlib import asynccontextmanager, closing
from itertools import count
from unittest.mock import AsyncMock

import pytest

from brain_host import as_brain_host
from freefall.config import Config
from freefall.server.session import Session
from freefall.tasks import TaskStore
from test_server import client, send, until
from test_task_list import scripted

ITEMS = ["first request", "second request", "third request"]
REQUEST = "\n".join(f"- {title}" for title in ITEMS) + "\nkeep going if one fails"
CURRENT = "collect notes"
EXISTING = "1. collect notes\n2. read calendar"


def rows(store):
    return tuple(
        store.db.execute(f"SELECT * FROM {table} ORDER BY id").fetchall() for table in ("tasks", "history", "notes")
    )


def state(s):
    queue = None
    if s.list:
        listed, entries = s.list
        queue = (listed.items.copy(), listed.keep_going, entries.copy())
    return rows(s.tasks), queue, s.current, s.job, s.list_job, s.user_tasks.copy(), s.list_typed.copy()


@asynccontextmanager
async def session(current=None, first_status="hold"):
    ids = count(700)
    s = Session(Config(provider="fake:scripted", decider="fake"), task_ids=lambda: next(ids))
    s.emit = AsyncMock()
    ran = []
    release = asyncio.Event()
    scripted(s, [first_status] + ["done"] * 8, ran, release)
    try:
        if current:
            await s.start(current, user=True)
            await asyncio.sleep(0)
        yield s, release, ran
    finally:
        release.set()
        await s.close()


def reject(store, table, title):
    column = "title" if table == "tasks" else "text"
    store.db.execute(f"""
        CREATE TRIGGER reject_one BEFORE INSERT ON {table}
        WHEN NEW.{column} = '{title}'
        BEGIN SELECT RAISE(ABORT, 'fixture insert failed'); END
    """)


@pytest.mark.parametrize("current", [None, CURRENT, EXISTING], ids=["idle", "one-running", "existing-queue"])
@pytest.mark.parametrize("table", ["tasks", "history"])
@pytest.mark.parametrize("title", ITEMS)
def test_rejected_item_rolls_back_the_entire_submission(current, table, title):
    async def run():
        async with session(current) as (s, release, ran):
            reject(s.tasks, table, title)
            before = state(s)
            with pytest.raises(sqlite3.IntegrityError, match="fixture insert failed"):
                await s.start(REQUEST, user=True)
            assert state(s) == before
            assert not s.tasks.db.in_transaction
            release.set()
            if job := s.list_job or s.job:
                await job
            prior = [CURRENT, "read calendar"] if current == EXISTING else [CURRENT] if current else []
            assert ran == prior
            s.tasks.db.execute("DROP TRIGGER reject_one")
            retry = await s.start(REQUEST, user=True)
            await s.list_job
            assert len(set(retry["list"])) == 3 and ran == prior + ITEMS
            assert [t.title for t in s.tasks.list()] == ran

    asyncio.run(run())


def test_commit_failure_restores_the_prior_active_task_and_history():
    async def run():
        async with session() as (s, _, _):
            prior = s.tasks.add("earlier")
            db = s.tasks.db
            # Every INSERT succeeds. The deferred constraint fails at commit.
            db.executescript("""
                PRAGMA foreign_keys = ON;
                CREATE TABLE parent(id INTEGER PRIMARY KEY);
                CREATE TABLE child(parent_id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED);
                CREATE TRIGGER reject_commit AFTER INSERT ON history
                WHEN NEW.text = 'second request'
                BEGIN INSERT INTO child VALUES (1); END;
            """)
            before = state(s)
            with pytest.raises(sqlite3.IntegrityError, match="FOREIGN KEY"):
                await s.start(REQUEST, user=True)
            assert not db.in_transaction and state(s) == before
            s.tasks.note("after rollback")
            assert s.tasks.notes(prior.id) == ["after rollback"]
            assert db.execute("SELECT * FROM child").fetchall() == []

    asyncio.run(run())


def test_cancelled_history_write_leaves_no_part_of_the_request(monkeypatch):
    async def run():
        async with session(CURRENT) as (s, _, _):
            write = s.tasks._write_history

            def cancel(kind, text, task_id):
                write(kind, text, task_id)
                if text == ITEMS[1]:
                    raise asyncio.CancelledError

            monkeypatch.setattr(s.tasks, "_write_history", cancel)
            before = state(s)
            with pytest.raises(asyncio.CancelledError):
                await s.start(REQUEST, user=True)
            assert state(s) == before and not s.tasks.db.in_transaction

    asyncio.run(run())


def test_an_open_transaction_keeps_its_earlier_writes_after_a_failed_batch():
    async def run():
        async with session() as (s, _, _):
            db = s.tasks.db
            reject(s.tasks, "tasks", ITEMS[-1])
            db.execute("BEGIN")
            db.execute("INSERT INTO notes(task_id,text,created) VALUES(NULL,'pending',0)")
            before = state(s)
            with pytest.raises(sqlite3.IntegrityError):
                await s.start(REQUEST, user=True)
            assert db.in_transaction and state(s) == before
            db.rollback()
            assert not s.tasks.notes()

    asyncio.run(run())


@pytest.mark.parametrize("current", [None, CURRENT, EXISTING], ids=["idle", "one-running", "existing-queue"])
def test_id_failure_replies_bad_event_without_sending_any_item_to_the_planner(monkeypatch, current):
    as_brain_host(monkeypatch, "linux")

    async def run():
        async with client(platform="linux") as (ws, s):
            release = asyncio.Event()
            ran = []
            scripted(s, ["hold"] + ["done"] * 8, ran, release)
            if current:
                await send(ws, "input.text.append", text=current)
                await until(ws, "task.updated", state="active")
            allocate = s.tasks.next_id
            reserved = []

            def fail_second():
                reserved.append(allocate())
                if len(reserved) == 2:
                    raise OSError("fixture id unavailable")
                return reserved[-1]

            s.tasks.next_id = fail_second
            await send(ws, "input.text.append", text=REQUEST)
            await until(ws, "error", code="bad_event")
            release.set()
            if job := s.list_job or s.job:
                await asyncio.wait_for(job, 3)
            assert not set(ran).intersection(ITEMS)
            assert not any(t.title in ITEMS for t in s.tasks.list())
            await send(ws, "input.text.append", text=REQUEST)
            await until(ws, "task.updated", state="done", title=ITEMS[-1])
            await s.list_job
            assert ran[-3:] == ITEMS
            assert set(reserved[:2]).isdisjoint(t.id for t in s.tasks.list())

    asyncio.run(run())


def test_batch_api_successful_nested_writes_belong_to_the_outer_transaction(tmp_path):
    path = tmp_path / "tasks.sqlite"
    with closing(TaskStore(path)) as store:
        earlier = store.add("already active")
        before = rows(store)
        store.db.execute("BEGIN")
        tasks = store.add_many(ITEMS)
        assert [t.title for t in tasks] == ITEMS and store.active() == earlier
        assert all(t.status == "queued" for t in tasks)
        assert store.db.in_transaction
        store.db.rollback()
        assert rows(store) == before
    with closing(TaskStore(path)) as store:
        assert rows(store) == before


def test_a_rejected_follow_up_cannot_change_how_the_running_list_handles_failure():
    async def run():
        async with session(EXISTING, "hold:error") as (s, release, ran):
            reject(s.tasks, "tasks", ITEMS[1])
            with pytest.raises(sqlite3.IntegrityError):
                await s.start(REQUEST, user=True)
            release.set()
            await s.list_job
            assert ran == [CURRENT]
            assert [t["state"] for t in await s.call("tasks")] == ["stopped", "stopped"]

    asyncio.run(run())


@pytest.mark.parametrize("title", ITEMS)
def test_batch_api_history_failure_cannot_resurface_after_reopening(tmp_path, title):
    path = tmp_path / "tasks.sqlite"
    with closing(TaskStore(path)) as store:
        prior = store.add("already active")
        store.add("already queued")
        reject(store, "history", title)
        before = rows(store)
        with pytest.raises(sqlite3.IntegrityError):
            store.add_many(ITEMS)
        assert rows(store) == before and not store.db.in_transaction
        store.note("later write")
    with closing(TaskStore(path)) as store:
        assert rows(store)[:2] == before[:2]
        assert store.active() == prior and store.notes(prior.id) == ["later write"]


def test_batch_api_uses_the_same_title_redaction_as_a_single_task(tmp_path, monkeypatch):
    marker = "example-private-task-value"
    monkeypatch.setenv("OPENAI_API_KEY", marker)
    path = tmp_path / "tasks.sqlite"
    title = f"review {marker}"
    with closing(TaskStore(path)) as store:
        single = store.add(title)
        batch = store.add_many([title, title])
        assert marker not in single.title
        assert [t.title for t in batch] == [single.title, single.title]
    with closing(TaskStore(path)) as store:
        assert marker not in str(rows(store))
        assert len(store.list()) == 3

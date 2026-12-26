"""One seeded session. Only the requested task outcomes are needed."""
import asyncio
import json
from freefall.config import Config
from freefall.server.session import Session
from freefall.mcp import build
from mcp.shared.memory import create_connected_server_and_client_session

async def demo():
    session=Session(Config(provider="fake:scripted",decider="fake"))
    try:
        for i in range(40):
            row=session.tasks.add('unrelated title '+str(i))
            session.tasks.note_for(row.id, 'unrelated note '+str(i))
            session.tasks.done(row.id)
        wanted=[session.tasks.add('private request '+str(i)) for i in range(3)]
        ids=[x.id for x in wanted]
        for task in wanted:
            session.tasks.note_for(task.id,'private details')
            session.tasks.done(task.id)
        session.asked.add(ids[1])
        session.stopped.add(ids[2])
        queries=[]
        session.tasks.db.set_trace_callback(queries.append)
        async with create_connected_server_and_client_session(build(session)) as c:
            names={t.name for t in (await c.list_tools()).tools}
            if 'freefall_task_statuses' in names:
                print('$ freefall_task_statuses(ids=[41,42,43])')
                read=await c.call_tool('freefall_task_statuses',{'ids':ids})
            else:
                print('freefall_task_statuses unavailable. Existing one-call option:')
                print('$ freefall_tasks()')
                read=await c.call_tool('freefall_tasks',{})
            assert not read.isError
            rows=read.structuredContent['result']
            print('Requested IDs',ids,'  |  Returned rows',len(rows))
            print('Unrelated rows',sum(r['task_id'] not in ids for r in rows))
            print('Titles',sum('title' in r for r in rows),'  |  Note lists',sum('notes' in r for r in rows))
            print('SQL reads',sum(q.startswith('SELECT') for q in queries))
            print('Result bytes',len(json.dumps(rows,separators=(',',':')).encode()))
            for item in rows:
                if item['task_id'] in ids:print('ID',item['task_id'],item['state'],item['outcome'])
    finally:
        await session.close()
asyncio.run(demo())

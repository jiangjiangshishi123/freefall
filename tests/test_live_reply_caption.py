"""OpenAI Live final reply captions, through the adapter and agent without a connection."""

import asyncio
import json
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest

from freefall.live.agent import LiveAgent
from freefall.live.openai import OpenAIRealtimeBackend
from freefall.live.qwen import QwenOmniBackend


def created(rid):
    return dict(type="response.created", response=dict(id=rid, status="in_progress", output=[]))


def delta(rid, text, *, audio=False):
    kind = "response.output_audio_transcript.delta" if audio else "response.output_text.delta"
    return dict(type=kind, response_id=rid, item_id=f"item-{rid}", output_index=0, content_index=0, delta=text)


def message(rid, text, *, audio=False):
    part = dict(type="output_audio", transcript=text) if audio else dict(type="output_text", text=text)
    return dict(id=f"item-{rid}", type="message", role="assistant", status="completed", content=[part])


def done(rid, *output, status="completed"):
    return dict(type="response.done", response=dict(id=rid, status=status, output=list(output)))


def replay(*events, backend=OpenAIRealtimeBackend):
    async def run():
        wire = backend(api_key="fixture")
        socket = Mock(recv=AsyncMock(side_effect=map(json.dumps, events)))
        wire._ws = socket
        session = SimpleNamespace(clock=SimpleNamespace(now=lambda: 0.0), emit=AsyncMock())
        agent = LiveAgent(session, wire, None, None)
        observed = []
        try:
            async for event in wire.events():
                observed.append(event)
                if event.kind != "tool_call":
                    await agent._on_event(event)
                if socket.recv.await_count == len(events) and event.kind == "turn_complete":
                    break
        finally:
            await agent.close()
        captions = [
            (c.kwargs["text"], c.kwargs["final"])
            for c in session.emit.await_args_list
            if c.args[0] == "live.transcript" and c.kwargs["role"] == "agent"
        ]
        return captions, observed

    return asyncio.run(run())


@pytest.mark.parametrize("audio", [False, True], ids=["text", "audio"])
@pytest.mark.parametrize(
    "parts", [[], ["I did ", "send it."], ["I did not ", "send it."]], ids=["final", "gap", "intact"]
)
def test_completed_response_supplies_one_final_caption(audio, parts):
    full = "I did not send it."
    captions, _ = replay(
        created("r"),
        *(delta("r", part, audio=audio) for part in parts),
        done("r", message("r", full, audio=audio)),
    )
    assert [text for text, final in captions if final] == [full]
    assert [text for text, final in captions if not final] == ["".join(parts[: n + 1]) for n in range(len(parts))]


@pytest.mark.parametrize("status", ["completed", "cancelled", "incomplete", "failed"])
def test_late_response_cannot_finish_or_clear_the_current_caption(status):
    captions, events = replay(
        created("old"),
        delta("old", "Earlier "),
        created("new"),
        delta("new", "New "),
        delta("old", "late"),
        done("old", message("old", "Stale"), status=status),
        delta("new", "answer"),
        done("new", message("new", "New answer.")),
        done("old", message("old", "Stale")),
        done("new", message("new", "New answer.")),
    )
    assert captions == [("Earlier ", False), ("New ", False), ("New answer", False), ("New answer.", True)]
    assert sum(e.kind == "interrupted" for e in events) == int(status == "cancelled")


@pytest.mark.parametrize("status", ["cancelled", "failed", "incomplete"])
def test_unfinished_response_cannot_publish_a_complete_answer(status):
    captions, _ = replay(
        created("r"),
        delta("r", "cut off"),
        dict(type="response.output_text.done", response_id="r", text="not complete"),
        done("r", message("r", "not complete"), status=status),
        created("next"),
        done("next", message("next", "Fresh.")),
    )
    assert captions == [("cut off", False), ("Fresh.", True)]


@pytest.mark.parametrize("rid", [None, "", "  ", 42])
def test_missing_or_unusable_ids_keep_the_streamed_text(rid):
    captions, _ = replay(created(rid), delta(rid, "Streamed."), done(rid, message(rid, "Unattributed.")))
    assert captions == [("Streamed.", False), ("Streamed.", True)]


def test_an_unidentified_event_cannot_seize_a_known_response():
    captions, _ = replay(
        created("r"),
        delta("r", "New "),
        created(None),
        delta(None, "old"),
        done(None, message(None, "unknown")),
        delta("r", "caption"),
        done("r", message("r", "New caption.")),
    )
    assert captions == [("New ", False), ("New caption", False), ("New caption.", True)]


def test_a_delta_can_identify_a_reply_without_the_create_event():
    captions, _ = replay(delta("r", "我"), done("r", message("r", "我没有发送。")))
    assert captions == [("我", False), ("我没有发送。", True)]


def test_empty_or_malformed_fragments_cannot_replace_a_valid_source():
    captions, _ = replay(
        created("r"),
        delta("r", "One "),
        dict(delta("r", None), item_id="other"),
        dict(delta("r", ""), item_id="other"),
        done("r", message("r", "One answer.")),
    )
    assert captions == [("One ", False), ("One answer.", True)]


def test_only_assistant_output_can_supply_a_caption():
    tool = dict(type="function_call", name="say", arguments='{"text":"tool argument"}')
    user = dict(message("r", "user input"), role="user")
    captions, events = replay(created("r"), done("r", tool, user, message("r", "Actual answer")))
    assert captions == [("Actual answer", True)]
    assert not any(e.kind == "tool_call" for e in events)


@pytest.mark.parametrize(
    "items",
    [
        [message("r", "one"), message("other", "two")],
        [
            dict(
                message("r", ""),
                content=[dict(type="output_text", text="one"), dict(type="output_audio", transcript="two")],
            )
        ],
        [dict(message("r", "unfinished"), status="incomplete")],
        [message("r", " ")],
        [message("r", ["not", "text"])],
        [dict(message("r", ""), content=[{"type": "output_audio", "audio": "AAE="}])],
        [dict(message("r", ""), content=[None])],
        [dict(type="function_call", arguments="not a caption")],
        [None],
    ],
)
def test_ambiguous_or_invalid_outputs_never_invent_a_caption(items):
    assert replay(created("r"), done("r", *items))[0] == []


def test_identical_text_and_audio_transcript_appear_once():
    item = message("r", "Same.")
    item["content"].append(dict(type="output_audio", transcript="Same."))
    assert replay(created("r"), done("r", item))[0] == [("Same.", True)]


def test_multiple_messages_follow_the_visible_item_without_joining_text():
    first = message("r", "First.")
    last = message("second", "Second.")
    captions, _ = replay(
        created("r"),
        delta("r", "First."),
        dict(delta("r", "Sec"), item_id=last["id"], output_index=1),
        delta("r", "late fragment from the first item"),
        done("r", first, last),
    )
    assert captions == [("First.", False), ("Sec", False), ("Second.", True)]


def test_text_and_spoken_parts_do_not_mix_or_replace_each_other():
    item = message("r", "Written.")
    item["content"].append(dict(type="output_audio", transcript="Spoken."))
    captions, _ = replay(
        created("r"),
        delta("r", "Written."),
        dict(delta("r", "Spo", audio=True), content_index=1),
        delta("r", "late text fragment"),
        done("r", item),
    )
    assert captions == [("Written.", False), ("Spo", False), ("Spoken.", True)]


def test_an_unrelated_item_never_replaces_streamed_words():
    captions, _ = replay(created("r"), delta("r", "Visible"), done("r", message("another", "Different")))
    assert captions == [("Visible", False), ("Visible", True)]


def test_item_id_and_output_index_must_agree():
    # The streamed item named item-r was at index 0. The final structure disagrees.
    captions, _ = replay(
        created("r"),
        delta("r", "Visible"),
        done("r", message("other", "Not that item."), message("r", "Wrong index.")),
    )
    assert captions == [("Visible", False), ("Visible", True)]


def test_no_item_id_can_still_match_a_unique_index_within_the_known_response():
    captions, _ = replay(
        created("r"),
        dict(delta("r", "Sec"), item_id=None, output_index=1),
        done("r", message("other", "First."), message("r", "Second.")),
    )
    assert captions == [("Sec", False), ("Second.", True)]


def test_audio_bytes_and_tool_dispatch_stay_on_their_own_event_paths():
    tool = dict(type="function_call", status="completed", call_id="c1", name="say", arguments='{"text":"hello"}')
    captions, events = replay(
        created("r"),
        dict(type="response.output_audio.delta", delta="AAE="),
        dict(type="response.output_item.done", item=tool),
        done("r", tool, message("r", "Only the caption.", audio=True)),
    )
    assert captions == [("Only the caption.", True)]
    assert [e.kind for e in events] == ["audio_out", "tool_call", "turn_complete"]
    assert events[0].audio == bytes([0, 1])
    assert (events[1].call_id, events[1].name, events[1].args) == ("c1", "say", {"text": "hello"})


def test_completed_caption_keeps_the_display_limit_and_usage():
    full = "回" * 441 + "。"
    end = done("r", message("r", full))
    end["response"]["usage"] = {"input_tokens": 5, "output_tokens": 8}
    captions, events = replay(created("r"), end)
    assert captions == [(full[-400:], True)]
    assert [e.kind for e in events] == ["usage", "turn_complete"]
    assert events[0].usage.total() == 13


def test_qwen_and_unannounced_completions_keep_their_previous_behavior():
    assert replay(done("r", message("r", "Unannounced.")))[0] == []
    captions, _ = replay(created("r"), delta("r", "Qwen"), done("r", message("r", "Other")), backend=QwenOmniBackend)
    assert captions == [("Qwen", False), ("Qwen", True)]


def test_reconnecting_can_reuse_response_ids_without_replaying_old_text(monkeypatch):
    from freefall.live import openai

    socket = AsyncMock()
    connection = AsyncMock()
    connection.__aenter__.return_value = socket
    monkeypatch.setattr(openai, "connect", lambda *args, **kwargs: connection)
    monkeypatch.setattr(openai, "ws_proxy", lambda _: None)

    async def run():
        backend = OpenAIRealtimeBackend(api_key="fixture")
        session = SimpleNamespace(clock=SimpleNamespace(now=lambda: 0.0), emit=AsyncMock())
        agent = LiveAgent(session, backend, None, None)
        for text in ("First.", "Second."):
            socket.recv.side_effect = map(json.dumps, [created("r"), done("r", message("r", text))])
            await backend.connect("fixture", [])
            try:
                async for event in backend.events():
                    await agent._on_event(event)
                    if event.kind == "turn_complete":
                        break
            finally:
                await backend.close()
        assert [c.kwargs["text"] for c in session.emit.await_args_list] == ["First.", "Second."]

    asyncio.run(run())


def test_corrected_and_final_only_captions_do_not_add_words_to_echo_matching(monkeypatch):
    from freefall.live.echo import TranscriptEcho

    raw = []
    note = TranscriptEcho.note

    def record(self, text, now):
        raw.append(text)
        note(self, text, now)

    monkeypatch.setattr(TranscriptEcho, "note", record)
    captions, _ = replay(
        created("a"),
        delta("a", "The draft was sent.", audio=True),
        done("a", message("a", "The draft was not sent.", audio=True)),
        created("b"),
        done("b", message("b", "Only in the final caption.")),
    )
    assert [text for text, final in captions if final] == ["The draft was not sent.", "Only in the final caption."]
    assert raw == ["The draft was sent."]


def test_late_cancellation_flushes_playback_without_erasing_the_active_caption():
    async def run():
        events = [
            created("old"),
            dict(type="response.output_audio.delta", delta="AAE="),
            created("current"),
            delta("current", "New "),
            delta("old", "late"),
            done("old", status="cancelled"),
            delta("current", "answer."),
            done("current"),  # No terminal wording. Keep the matching streamed words.
        ]
        backend = OpenAIRealtimeBackend(api_key="fixture", speak=True)
        socket = Mock(recv=AsyncMock(side_effect=map(json.dumps, events)))
        backend._ws = socket
        session = SimpleNamespace(clock=SimpleNamespace(now=lambda: 0.0), emit=AsyncMock(), emit_media=AsyncMock())
        agent = LiveAgent(session, backend, None, None, speak=True)
        try:
            async for event in backend.events():
                if event.kind == "audio_out":
                    assert backend._playback.reference == bytes([0, 1])
                if event.kind == "interrupted":
                    assert not backend._playback.reference
                await agent._on_event(event)
                if socket.recv.await_count == len(events) and event.kind == "turn_complete":
                    break
        finally:
            await agent.close()
        session.emit_media.assert_awaited_once_with(3, bytes([0, 1]))
        assert agent.metrics.interrupts == 1
        assert [c.kwargs["text"] for c in session.emit.await_args_list if c.args[0] == "live.transcript"] == [
            "New ",
            "New answer.",
            "New answer.",
        ]

    asyncio.run(run())

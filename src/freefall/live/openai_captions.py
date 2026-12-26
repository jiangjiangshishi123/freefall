"""Match OpenAI Realtime reply captions to response and content IDs.

The adapter keeps streaming partials. Only a matching, completed response
can supply the final wording. This code never plays audio or dispatches tools.
"""

from __future__ import annotations

from collections import deque
from typing import NamedTuple


class _CaptionPart(NamedTuple):
    item_id: str | None
    output_index: int | None
    content_index: int | None
    kind: str

    def earlier_than(self, visible: _CaptionPart) -> bool:
        if self.output_index is not None and visible.output_index is not None:
            if self.output_index != visible.output_index:
                return self.output_index < visible.output_index
        elif not self.item_id or self.item_id != visible.item_id:
            return False  # content indices are comparable only inside one output item
        return (
            self.content_index is not None
            and visible.content_index is not None
            and self.content_index < visible.content_index
        )


def _assistant_caption(output: object, source: _CaptionPart | None) -> str | None:
    """One unambiguous verbatim answer. Never concatenate separate messages or modalities."""
    if not isinstance(output, list):
        return None
    caption = None
    for output_index, item in enumerate(output):
        if source and source.output_index is not None and source.output_index != output_index:
            continue
        if not isinstance(item, dict):
            return None
        if item.get("type") != "message" or item.get("role") != "assistant":
            continue
        if source and source.item_id and item.get("id") != source.item_id:
            continue
        if item.get("status", "completed") != "completed":
            return None
        parts = item.get("content")
        if not isinstance(parts, list) or not parts:
            return None
        for index, part in enumerate(parts):
            if source and source.content_index is not None and index != source.content_index:
                continue
            if not isinstance(part, dict):
                return None
            if source and part.get("type") != source.kind:
                continue
            if part.get("type") == "output_text":
                text = part.get("text")
            elif part.get("type") == "output_audio":
                text = part.get("transcript")
            else:
                return None
            if not isinstance(text, str) or not text.strip() or (caption is not None and text != caption):
                return None
            caption = text
    return caption


def _caption_id(value: object) -> str | None:
    return value if isinstance(value, str) and value.strip() else None


def _index(value: object) -> int | None:
    return value if type(value) is int and value >= 0 else None


class ReplyCaptions:
    """Keep response ownership local to the socket. Only caption delivery uses this state."""

    def __init__(self):
        self.current: str | None = None
        self.retired: deque[str] = deque(maxlen=64)
        self.part: _CaptionPart | None = None
        self.visible: str | None = None  # display only, independent of the stream used for echo matching

    def start(self, response: object) -> None:
        rid = _caption_id(response.get("id")) if isinstance(response, dict) else None
        if self.current and not rid:
            return
        if rid and (rid in self.retired or rid == self.current):
            return
        if self.current:
            self.retired.append(self.current)
        self.current, self.part, self.visible = rid, None, ""

    def stale(self, rid: str | None) -> bool:
        # Preserve ID-less streams, but an unidentified event can't take over
        # or finish a response whose ID we do know.
        return (self.current is not None and rid != self.current) or rid in self.retired

    def delta(self, event: dict) -> dict | None:
        rid = _caption_id(event.get("response_id"))
        if not isinstance(event.get("delta"), str) or not event["delta"]:
            return None
        if self.stale(rid):
            self.visible = self.visible or ""
            return {"preserve_caption": True}
        self.current = self.current or rid
        kind = "output_text" if event["type"] == "response.output_text.delta" else "output_audio"
        source = _CaptionPart(
            _caption_id(event.get("item_id")),
            _index(event.get("output_index")),
            _index(event.get("content_index")),
            kind,
        )
        if self.current and self.part and source.earlier_than(self.part):
            return {"preserve_caption": True}
        # A new content part is a separate caption, even inside one response.
        previous = self.visible if self.part == source else ""
        self.visible = ((previous or "") + event["delta"])[-400:]
        self.part = source
        return {"caption": self.visible}

    def finish(self, response: dict) -> dict:
        rid = _caption_id(response.get("id"))
        if self.stale(rid):
            return {"preserve_caption": True}
        current, part, visible = self.current, self.part, self.visible
        if current:
            self.retired.append(current)
        self.current = self.part = self.visible = None
        if rid and rid == current:
            # Individual text or transcript parts also finish on cancellation.
            # Only response.done reports the final status of the whole reply.
            if response.get("status") != "completed":
                return {"caption": ""}
            caption = _assistant_caption(response.get("output"), part)
            if caption is not None:
                return {"caption": caption}
        # No delta in a new response: don't close an older partial as this reply.
        return {"caption": visible} if visible is not None else {}

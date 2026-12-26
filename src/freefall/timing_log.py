"""Project session events onto fixed, replayable measurements before writing JSONL.

Do not pass arbitrary fields through (including nested clocks, context, errors,
model names or new event kinds). The normal session log has its own scrubber.
"""

from __future__ import annotations

from typing import Any

from .clock import ActionTiming

MODES = {"dry-run", "background", "drive", "guide", "live"}
STATES = {"done", "asked", "error", "stopped", "timeout", "max_turns", "stuck", "unverified", "unchecked", "no_change"}


def _label(value: Any, allowed: set[str]) -> str:
    return value if type(value) is str and value in allowed else "unknown"


def _counter(value: Any) -> bool:
    return type(value) is int and 0 <= value < 2**63


def _number(value: Any) -> float | int | None:
    # Real marks can precede the session's origin. Bound them before computing
    # differences, excluding bool, NaN, infinities and overflowing integers.
    return value if type(value) in (int, float) and -1e12 <= value <= 1e12 else None


def timing_fields(kind: str, fields: dict[str, Any]) -> dict[str, Any] | None:
    if type(kind) is not str:
        return None
    if kind == "task_start":
        return {"mode": _label(fields.get("mode"), MODES)}
    if kind == "timing":
        if not all(_counter(fields.get(k)) for k in ("turn", "index")):
            return None
        extra = fields.get("extra")
        label = "[action]"
        if type(extra) is dict:
            if extra.get("repeat_skipped") is True:
                label = "[skipped repeat]"
            elif extra.get("verdict") == "deny":
                label = "[denied]"
            elif extra.get("skipped") == "interrupted":
                label = "[interrupted]"
        # The refusal itself can have a timestamp. It was never a dispatch.
        sent = label == "[action]"
        return ActionTiming(
            turn=fields["turn"],
            index=fields["index"],
            command=label,
            frame_t=_number(fields.get("frame_t")),
            request_t=_number(fields.get("request_t")),
            headers_t=_number(fields.get("headers_t")),
            line_start_t=_number(fields.get("line_start_t")),
            line_done_t=_number(fields.get("line_done_t")),
            dispatched_t=_number(fields.get("dispatched_t")) if sent else None,
            app_response_t=_number(fields.get("app_response_t")) if sent else None,
            feedback_t=_number(fields.get("feedback_t")) if sent else None,
        ).to_dict()
    if kind == "run_done":
        counts = {k: fields[k] for k in ("turns", "commands") if _counter(fields.get(k))}
        return {"status": _label(fields.get("status"), STATES), **counts}
    if kind == "turn":
        if not all(_counter(fields.get(k)) for k in ("turn", "frame_seq")):
            return None
        return {
            "turn": fields["turn"],
            "frame_seq": fields["frame_seq"],
            **{k: _number(fields.get(k)) for k in ("frame_t", "request_t", "grab_ms", "encode_ms")},
        }
    if kind == "turn_done" and _counter(fields.get("turn")):
        return {"turn": fields["turn"], "ttft_ms": _number(fields.get("ttft_ms"))}
    if kind in ("stt_early", "decision"):
        name = "wait_ms" if kind == "stt_early" else "ms"
        duration = _number(fields.get(name))
        if duration is not None and duration >= 0:
            return {name: duration}
    return None

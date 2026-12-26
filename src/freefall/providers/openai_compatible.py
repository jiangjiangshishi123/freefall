"""Chat Completions for Ollama, LM Studio, vLLM and compatible servers.
Streaming is the default. An openai-compatible planner can request one
complete JSON response. OpenRouter, Vercel and DeepSeek also subclass this."""

from __future__ import annotations

from typing import AsyncIterator, Sequence
from urllib.parse import urlsplit

from ..commands import model_space
from ..config import _is_loopback
from ..redact import redact_provider_text
from ._http import completion_json, sse_json
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec

OLLAMA_PORT = 11434
# Thinking off on Ollama. /v1/chat/completions reads `reasoning_effort`
# ("none" turns thinking off; GPT-OSS maps it to "low"); the native /api/chat
# reads `think`. Ollama ignores fields it does not know, so both are sent and
# whichever this Ollama version reads takes effect.
OLLAMA_THINK_OFF = {"reasoning_effort": "none", "think": False}


def _requires_unit_temperature(model: str) -> bool:
    # Moonshot's Kimi models (kimi-k2.5 and later, also as moonshotai/kimi-*
    # on OpenRouter) answer HTTP 400 "only 1 is allowed" to any other value.
    leaf = model.rsplit("/", 1)[-1].lower()
    return leaf.startswith("kimi-")


def build_payload(model: str, messages: list[Message], images: Sequence[Frame], max_tokens: int) -> dict:
    out: list[dict] = [{"role": m.role, "content": m.content} for m in messages]
    if images:
        if not out or out[-1]["role"] != "user":
            out.append({"role": "user", "content": ""})
        text = out[-1]["content"]
        parts: list[dict] = [{"type": "image_url", "image_url": {"url": f.data_url()}} for f in images]
        if text:
            parts.append({"type": "text", "text": text})
        out[-1]["content"] = parts
    return {
        "model": model,
        "messages": out,
        "stream": True,
        "max_tokens": max_tokens,
        "temperature": 1 if _requires_unit_temperature(model) else 0.2,
        "stream_options": {"include_usage": True},
    }


def _completion_text(reply: dict, timing: StreamTiming) -> str:
    """Accept exactly one complete assistant message before yielding any line."""
    if reply.get("error") is not None:
        raise ProviderError("openai-compatible returned an error instead of a Chat Completion")
    choices = reply.get("choices")
    if not isinstance(choices, list) or len(choices) != 1 or not isinstance(choices[0], dict):
        raise ProviderError("expected one JSON Chat Completion choice")
    choice = choices[0]
    index = choice.get("index", 0)
    if type(index) is not int or index != 0 or choice.get("delta") is not None:
        raise ProviderError("expected a single complete choice at index zero")
    usage = reply.get("usage")
    if isinstance(usage, dict):
        prompt, completion = usage.get("prompt_tokens"), usage.get("completion_tokens")
        if type(prompt) is int and prompt >= 0:
            timing.input_tokens = prompt
        if type(completion) is int and completion >= 0:
            timing.output_tokens = completion
    if choice.get("finish_reason") == "length":
        timing.truncated = True
        raise ProviderError("JSON Chat Completion stopped at the output token limit")
    message = choice.get("message")
    if choice.get("finish_reason") != "stop" or not isinstance(message, dict) or message.get("role") != "assistant":
        raise ProviderError("expected a finished assistant message in the JSON Chat Completion")
    if (
        message.get("refusal") not in (None, "")
        or message.get("tool_calls") not in (None, [])
        or message.get("function_call") is not None
    ):
        raise ProviderError("JSON Chat Completion contains a refusal or tool request")
    text = message.get("content")
    if not isinstance(text, str) or not text.strip():
        raise ProviderError("JSON Chat Completion has no assistant text")
    return text


class OpenAICompatibleProvider:
    supports_images = True
    supports_audio_in = False
    vendor = "openai-compatible"
    single_json = False

    def __init__(
        self,
        model: str,
        api_key: str | None,
        base_url: str,
        vendor: str | None = None,
        think_off: bool = False,
        reasoning_effort: str = "",
    ):
        if vendor:
            self.vendor = vendor
        # Ollama thinking models spend seconds thinking before the first
        # command line; off unless config keeps it on (is_ollama, create).
        self.think_off = think_off
        # Config reasoning_effort, only from create() below: the OpenRouter,
        # DeepSeek and Vercel subclasses build their own and never send it.
        self.reasoning_effort = reasoning_effort.strip()
        self.model = model
        self.name = f"{self.vendor}:{model}"
        self._key = api_key
        self.base_url = base_url
        self.timing = StreamTiming()
        self.coordinate_space = model_space(model)

    def headers(self) -> dict[str, str]:
        h = {"content-type": "application/json"}
        if self._key:
            h["authorization"] = f"Bearer {self._key}"
        return h

    def payload(self, messages: list[Message], images: Sequence[Frame], max_tokens: int) -> dict:
        p = build_payload(self.model, messages, images, max_tokens)
        if self.single_json:
            p["stream"] = False
            del p["stream_options"]
        if self.think_off:
            p.update(OLLAMA_THINK_OFF)
        elif self.reasoning_effort:
            p["reasoning_effort"] = self.reasoning_effort
        return p

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,
    ) -> AsyncIterator[str]:
        if not self.base_url:
            raise ProviderError(f"no base URL for {self.vendor}")
        self.timing = StreamTiming()
        url = f"{self.base_url}/chat/completions"
        headers = self.headers()
        payload = self.payload(messages, images, max_tokens)
        if self.single_json:
            reply = await completion_json(
                url,
                headers={**headers, "accept": "application/json"},
                payload=payload,
                timing=self.timing,
                base_url=self.base_url,
                model_spec=self.name,
            )
            text = _completion_text(reply, self.timing)
            self.timing.mark_token()
            self.timing.mark_done()
            yield text
            return
        async for ev in sse_json(
            url,
            headers=headers,
            payload=payload,
            timing=self.timing,
            base_url=self.base_url,
            model_spec=self.name,
        ):
            if "error" in ev:
                err = ev["error"]
                msg = err.get("message", "") if isinstance(err, dict) else str(err)
                raise ProviderError(f"{self.vendor} error: {redact_provider_text(msg)[:200]}")
            for choice in ev.get("choices") or []:
                text = (choice.get("delta") or {}).get("content")
                if text:
                    self.timing.mark_token()
                    yield text
                if choice.get("finish_reason") == "length":
                    self.timing.truncated = True
            usage = ev.get("usage")
            if usage:
                self.timing.input_tokens = usage.get("prompt_tokens")
                self.timing.output_tokens = usage.get("completion_tokens")
                cost = usage.get("cost")
                if isinstance(cost, (int, float)) and not isinstance(cost, bool) and cost >= 0:
                    self.timing.cost_usd = float(cost)
        self.timing.mark_done()


def is_ollama(vendor: str, base_url: str) -> bool:
    """The `ollama:` spec, or any compatible spec at Ollama's port on this Mac."""
    if vendor == "ollama":
        return True
    try:
        parts = urlsplit(base_url)
        return parts.port == OLLAMA_PORT and _is_loopback(parts.hostname)
    except ValueError:
        return False


def create(model: str, config, vendor: str = "openai-compatible") -> OpenAICompatibleProvider:
    key_vendor = vendor if vendor in config.key_envs else "openai-compatible"
    base_url = config.base_url(vendor)
    think_off = is_ollama(vendor, base_url) and not config.ollama_think(model)
    return OpenAICompatibleProvider(
        model,
        config.api_key(key_vendor),
        base_url,
        vendor=vendor,
        think_off=think_off,
        reasoning_effort=config.reasoning_effort,
    )

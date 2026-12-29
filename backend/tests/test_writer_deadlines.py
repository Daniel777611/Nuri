"""Offline writer deadline and result-trace checks; the provider is always fake."""

import asyncio
import json
from types import SimpleNamespace

import pytest

from backend.feed import editorial_writer as writer


SOURCE = [{"url": "https://example.org/guide", "title": "Original caregiver guide",
           "text": "The original caregiver guide says to wash vegetables before cooking them until soft."}]
QUOTE = "wash vegetables before cooking them"


def draft(kind="tip", subtype="quick_tip"):
    block = {"block_id": "one", "kind": kind, "heading": None,
             "text": "先清洗食材，再煮软。", "source_indices": [0],
             "image_required": False, "image_requested": False,
             "chapter_id": None, "chapter_title": None,
             "evidence_quotes": [{"source_index": 0, "quote": QUOTE}]}
    if kind == "section":
        block.update(chapter_id="chapter-1", chapter_title="准备")
    blocks = [block]
    if kind == "section":
        blocks.append({**block, "block_id": "end", "kind": "summary",
                       "chapter_id": None, "chapter_title": None})
    return {"title": "食材怎么准备", "summary": "原文支持先洗再煮。",
            "subtype": subtype, "blocks": blocks,
            "podcast_script": "先清洗食材，再煮到柔软。"}


class FakeClient:
    def __init__(self):
        self.value = draft()
        self.calls = []
        self.options = []
        self.chat = SimpleNamespace(completions=SimpleNamespace(create=self.create))

    def with_options(self, **kwargs):
        self.options.append(kwargs)
        return self

    async def create(self, **kwargs):
        self.calls.append(kwargs)
        if isinstance(self.value, Exception):
            raise self.value
        return SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(
            content=json.dumps(self.value)))], usage=SimpleNamespace(prompt_tokens=8, completion_tokens=9))


@pytest.fixture
def fake(monkeypatch):
    client = FakeClient()
    events, usage = [], []

    async def record(*args, **kwargs):
        usage.append((args, kwargs))

    monkeypatch.setattr(writer.runtime, "aoai", client)
    monkeypatch.setattr(writer.llm_usage, "arecord", record)
    monkeypatch.setattr(writer.execution_trace, "emit", lambda *args, **kwargs: events.append((args, kwargs)))
    monkeypatch.setattr(writer, "MODEL", "gpt-5.5")
    return client, events, usage


def run(content_type="U1"):
    return asyncio.run(writer.write_edition(
        sources=SOURCE, locale="zh-CN", content_type=content_type, topic="食材准备"))


def test_u1_u2_default_to_ninety_seconds_with_one_low_reasoning_call(fake, monkeypatch):
    client, events, usage = fake
    monkeypatch.delenv("EDITORIAL_WRITER_U12_TIMEOUT_S", raising=False)
    assert run() is not None
    assert client.options[-1] == {"timeout": 90.0, "max_retries": 0}
    assert client.calls[-1]["reasoning_effort"] == "low"
    client.value = draft("section", "synthesis")
    assert run("U2") is not None
    assert client.options[-1]["timeout"] == 90.0
    assert len(client.calls) == 2 and len(usage) == 2
    assert ("写作结果", "ok") in [args for args, _ in events]


def test_u12_timeout_is_configurable_but_never_above_one_hundred(fake, monkeypatch):
    client, _, _ = fake
    monkeypatch.setenv("EDITORIAL_WRITER_U12_TIMEOUT_S", "99")
    assert run() is not None
    assert client.options[-1]["timeout"] == 99.0
    monkeypatch.setenv("EDITORIAL_WRITER_U12_TIMEOUT_S", "900")
    assert run() is not None
    assert client.options[-1]["timeout"] == 100.0
    monkeypatch.setenv("EDITORIAL_WRITER_U12_TIMEOUT_S", "invalid")
    assert run() is not None
    assert client.options[-1]["timeout"] == 90.0


def test_other_templates_keep_existing_timeout_and_model_options(fake):
    client, events, _ = fake
    client.value = draft("guide", None)
    assert run("U3") is not None
    assert client.options[-1]["timeout"] == writer.TIMEOUT_S
    assert "reasoning_effort" not in client.calls[-1]
    assert events[-1][0] == ("写作结果", "ok")


def test_bad_input_and_bad_structure_have_distinct_safe_trace_results(fake):
    client, events, usage = fake
    assert asyncio.run(writer.write_edition(
        sources=[], locale="zh-CN", content_type="U1", topic="食材准备")) is None
    assert not client.calls and not usage
    assert events[-1] == (("写作结果", "skip"), {"reason": "input_rejected", "template": "U1"})
    client.value = {**draft(), "publication": {"status": "approved"}}
    assert run() is None
    assert events[-1] == (("写作结果", "error"), {"reason": "invalid_structure", "template": "U1"})
    assert usage[-1][1]["status"] == "error"


def test_timeout_and_provider_error_do_not_leak_messages_or_retry(fake):
    client, events, usage = fake
    client.value = TimeoutError("private timeout details")
    assert run() is None
    assert events[-1] == (("写作结果", "timeout"), {"reason": "deadline_exceeded", "template": "U1"})
    client.value = RuntimeError("private provider details")
    assert run() is None
    assert events[-1] == (("写作结果", "error"), {"reason": "provider_failure", "template": "U1"})
    assert all("private" not in repr(event) for event in events)
    assert all(option["max_retries"] == 0 for option in client.options)
    assert len(client.calls) == len(usage) == 2

"""Offline chat trace checks; no trace storage, model or business database."""

import asyncio
from types import SimpleNamespace

import pytest
from fastapi import BackgroundTasks

from backend import main
import backend


class TraceSpy:
    def __init__(self):
        self.events = []
        self.actors = []
        self.links = []
        self.results = []

    def actor(self, uid):
        self.actors.append(uid)

    def link(self, identifier):
        self.links.append(identifier)

    def emit(self, step, status, **details):
        self.events.append((step, status, details))

    def finish(self, status, summary):
        self.results.append((status, summary))


@pytest.fixture
def trace(monkeypatch):
    spy = TraceSpy()
    monkeypatch.setattr(backend, "execution_trace", spy, raising=False)
    return spy


def test_context_counts_and_failure_stage_have_no_private_text(trace):
    rc = SimpleNamespace(card="private card", memory="private memory", profile="private profile",
                         state="private summary", internal="private rules", evidence=SimpleNamespace(risk_tier="medical"),
                         route=SimpleNamespace(needs_search=True), search_results=["private URL"],
                         trace=SimpleNamespace(facts={"family_enrich_error": "TimeoutError"}))
    main._trace_reply_context(rc, four_model=True)
    assert ("检索公开来源", "ok", {"count": 1}) in trace.events
    assert ("读取家庭记忆", "timeout", {"error": "TimeoutError"}) in trace.events
    assert all("private" not in repr(item) for item in trace.events)


def _replay_fakes(monkeypatch):
    async def allowed(*_args):
        return None

    async def prepare(*_args):
        return SimpleNamespace(replayed_ai_message={"id": "answer", "text": "synthetic answer"},
                               user_msg={"id": "question"}, generation_claim_token=None)

    async def released(*_args):
        return None

    monkeypatch.setattr(main, "_require_chat_allowance", allowed)
    monkeypatch.setattr(main, "_prepare_turn", prepare)
    monkeypatch.setattr(main, "_require_chat_storage", lambda: object())
    monkeypatch.setattr(main, "_release_generation_claim", released)
    monkeypatch.setattr(main, "_turn_envelope", lambda *_args, **_kwargs: {"ai_messages": [{"id": "answer"}]})
    monkeypatch.setattr(main, "_turn_product_recommendations", lambda *_args: None)
    monkeypatch.setattr(main, "_turn_media_kinds", lambda *_args: ())


def test_http_replay_records_skip_without_generation(monkeypatch, trace):
    _replay_fakes(monkeypatch)
    result = asyncio.run(main.post_message("session", SimpleNamespace(), BackgroundTasks(), uid="parent"))
    assert result["ai_messages"][0]["id"] == "answer"
    assert trace.results == [("skipped", "已返回原回答")]
    assert not any(step == "生成回复" for step, _status, _detail in trace.events)


def test_sse_replay_preserves_done_and_records_skip(monkeypatch, trace):
    _replay_fakes(monkeypatch)

    async def run():
        response = await main.post_message_stream("session", SimpleNamespace(), uid="parent")
        return [chunk async for chunk in response.body_iterator]

    chunks = asyncio.run(run())
    assert any('"type": "delta"' in chunk for chunk in chunks)
    assert any('"type": "done"' in chunk for chunk in chunks)
    assert trace.results == [("skipped", "已返回原回答")]


def test_memory_completion_and_error_are_traced(monkeypatch, trace):
    async def succeeds(*_args, **_kwargs):
        return None

    async def fails(*_args, **_kwargs):
        raise RuntimeError("private failure details")

    monkeypatch.setattr(main.core_family, "extract_and_upsert_memories", succeeds)
    asyncio.run(main._trace_memory_update([], "parent", "session"))
    assert ("异步记忆", "ok", {}) in trace.events
    monkeypatch.setattr(main.core_family, "extract_and_upsert_memories", fails)
    with pytest.raises(RuntimeError):
        asyncio.run(main._trace_memory_update([], "parent", "session"))
    assert ("异步记忆", "error", {"error": "RuntimeError"}) in trace.events
    assert all("private failure details" not in repr(item) for item in trace.events)


def test_scripted_http_turn_traces_generation_and_durable_reply(monkeypatch, trace):
    _replay_fakes(monkeypatch)

    async def prepare(*_args):
        return SimpleNamespace(replayed_ai_message=None, fix_text=None, session={},
                               user_msg={"id": "question"}, generation_claim_token="claim",
                               owner_uid="parent")

    async def scripted(*_args):
        return "synthetic reply", [], None, 1, 2

    async def persist(*_args, **_kwargs):
        return {"id": "answer", "text": "synthetic reply"}

    async def advance(*_args):
        return None

    monkeypatch.setattr(main, "_prepare_turn", prepare)
    monkeypatch.setattr(main, "_scripted_reply", scripted)
    monkeypatch.setattr(main, "_persist_ai_turn", persist)
    monkeypatch.setattr(main, "_advance_script_step", advance)
    monkeypatch.setattr(main, "_turn_metadata", lambda *_args: {})
    monkeypatch.setattr(main, "oai", None)
    body = SimpleNamespace(input_method="voice", image_base64=None, text="synthetic request")
    result = asyncio.run(main.post_message("session", body, BackgroundTasks(), uid="parent"))
    assert result["ai_messages"][0]["id"] == "answer"
    assert ("生成回复", "ok", {"reason": "预设流程"}) in trace.events
    assert ("保存AI回复", "ok", {"created": True}) in trace.events
    assert trace.results == [("ok", "对话已保存")]

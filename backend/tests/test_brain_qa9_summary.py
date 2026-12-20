"""Synthetic rolling-summary failures: bounded delta, late writes, and model rejection."""

import asyncio
from types import SimpleNamespace

import pytest

from backend.nuri_core import state_store


class FakeModel:
    def __init__(self, content, *, finish="stop", refusal=None):
        self.content = content
        self.finish = finish
        self.refusal = refusal
        self.calls = []

    def create(self, **kwargs):
        self.calls.append(kwargs)
        return SimpleNamespace(choices=[SimpleNamespace(
            finish_reason=self.finish,
            message=SimpleNamespace(content=self.content, refusal=self.refusal),
        )], usage=None)


def _model(monkeypatch, content, **kwargs):
    model = FakeModel(content, **kwargs)
    monkeypatch.setattr(state_store, "oai", SimpleNamespace(
        chat=SimpleNamespace(completions=model)))
    monkeypatch.setattr(state_store.llm_usage, "record", lambda *_args, **_kwargs: None)
    return model


@pytest.mark.parametrize("finish,refusal,content", [
    ("length", None, "旧信息"),
    ("stop", "refused", "旧信息"),
    ("stop", None, ""),
])
def test_incomplete_or_refused_summary_does_not_replace_previous(monkeypatch, finish, refusal, content):
    _model(monkeypatch, content, finish=finish, refusal=refusal)
    assert state_store.summarize_sync("家长：不是十个月，是十二个月", "可信的旧摘要") == "可信的旧摘要"


def test_explicit_correction_must_be_present_in_result(monkeypatch):
    model = _model(monkeypatch, "孩子仍是十个月。")
    result = state_store.summarize_sync("家长：不是十个月，是十二个月。", "孩子十个月。")
    assert result == "孩子十个月。"
    prompt = model.calls[0]["messages"][0]["content"]
    assert "明确纠正" in prompt and "新" in prompt


def test_explicit_denial_cannot_be_rewritten_as_positive_fact(monkeypatch):
    _model(monkeypatch, "孩子花生过敏。")
    assert state_store.summarize_sync("家长：孩子没有花生过敏。", "旧摘要") == "旧摘要"
    _model(monkeypatch, "孩子没有花生过敏。")
    assert state_store.summarize_sync("家长：孩子没有花生过敏。", "旧摘要") == "孩子没有花生过敏。"


def test_capped_result_cannot_clip_away_the_correction(monkeypatch):
    monkeypatch.setattr(state_store.context_budget, "STATE_TOKEN_LIMIT", 20)
    _model(monkeypatch, "旧内容。" * 40 + "孩子十二个月。")
    assert state_store.summarize_sync("家长：不是十个月，是十二个月。", "可信旧摘要") == "可信旧摘要"


def test_trusted_timestamp_cannot_become_relative_today(monkeypatch):
    _model(monkeypatch, "孩子昨天开始咳嗽。")
    transcript = "家长：[历史消息时间：2026-08-21 12:00:00 Asia/Shanghai；该消息中的昨天=2026-08-20]昨天开始咳嗽"
    assert state_store.summarize_sync(transcript, "孩子睡眠欠佳。") == "孩子睡眠欠佳。"


def test_missing_timestamp_cannot_invent_relative_summary_date(monkeypatch):
    _model(monkeypatch, "孩子昨天开始咳嗽。")
    assert state_store.summarize_sync("家长：昨天开始咳嗽", "之前情况未明") == "之前情况未明"


def test_refresh_sends_only_new_dropped_messages(monkeypatch):
    captured = {}
    history = [{"role": "user", "text": f"旧消息{i}" * 12} for i in range(6)]
    covered = sum(state_store.context_budget.estimate_tokens(m["text"]) for m in history[:3])

    async def load(_): return "已有可信摘要", covered
    async def save(_, summary, tokens): captured["saved"] = (summary, tokens)
    def summarize(transcript, previous=""):
        captured["transcript"] = transcript
        captured["previous"] = previous
        return "新摘要"

    monkeypatch.setattr(state_store, "load", load)
    monkeypatch.setattr(state_store, "save", save)
    monkeypatch.setattr(state_store, "summarize_sync", summarize)
    monkeypatch.setattr(state_store.context_budget, "STATE_REFRESH_TOKENS", 0)
    asyncio.run(state_store.refresh_if_needed("s", history, kept=[]))
    assert "旧消息0" not in captured["transcript"]
    assert "旧消息1" not in captured["transcript"]
    assert "旧消息5" in captured["transcript"]
    assert captured["previous"] == "已有可信摘要"


def test_late_older_summary_cannot_overwrite_newer_coverage(monkeypatch):
    row = {"id": "s", "state_summary": "新纠正：十二个月", "state_covered_tokens": 400}

    class Query:
        def __init__(self): self.filters = []
        def update(self, patch): self.patch = patch; return self
        def eq(self, key, value): self.filters.append(lambda: row.get(key) == value); return self
        def lt(self, key, value): self.filters.append(lambda: row.get(key, 0) < value); return self
        def execute(self):
            if all(f() for f in self.filters): row.update(self.patch)
            return SimpleNamespace(data=[row])

    db = SimpleNamespace(table=lambda name: Query())
    monkeypatch.setattr(state_store.runtime, "get_supabase", lambda: db)
    asyncio.run(state_store.save("s", "旧摘要：十个月", 300))
    assert row["state_summary"] == "新纠正：十二个月"
    assert row["state_covered_tokens"] == 400


def test_summary_input_is_bounded_and_coverage_advances_by_one_chunk(monkeypatch):
    captured = {}
    history = [{"role": "user", "text": f"消息{i}:" + "x" * 250} for i in range(80)]

    async def load(_): return "前版", 0
    async def save(_, summary, tokens): captured["tokens"] = tokens
    def summarize(transcript, previous=""):
        captured["transcript"] = transcript
        return "本轮摘要"

    monkeypatch.setattr(state_store, "load", load)
    monkeypatch.setattr(state_store, "save", save)
    monkeypatch.setattr(state_store, "summarize_sync", summarize)
    monkeypatch.setattr(state_store.context_budget, "STATE_REFRESH_TOKENS", 0)
    asyncio.run(state_store.refresh_if_needed("s", history, kept=[]))
    assert len(captured["transcript"]) < 12000
    assert 0 < captured["tokens"] < sum(
        state_store.context_budget.estimate_tokens(m["text"]) for m in history)


def test_short_page_cannot_reconstruct_missing_covered_prefix(monkeypatch):
    async def load(_): return "已覆盖更早消息", 100000
    def no_model(*_): raise AssertionError("cannot safely summarize a missing prefix")
    monkeypatch.setattr(state_store, "load", load)
    monkeypatch.setattr(state_store, "summarize_sync", no_model)
    monkeypatch.setattr(state_store.context_budget, "STATE_REFRESH_TOKENS", 0)
    history = [{"role": "user", "text": "这页只剩下最新消息"}]
    asyncio.run(state_store.refresh_if_needed("s", history, kept=[]))

"""Session-wide summary coverage must not slide with the latest storage page."""
import asyncio

import pytest

from backend import main
from backend.nuri_core import state_store
from backend.tests.test_brain_qa8_long_turn import _prepare, history, no_model
from backend.tests.test_brain_qa9_summary import _model
from backend.tests.test_chat_history_paging import Database, Query


def test_summary_recovers_only_missing_prefix_and_does_not_move_prompt(history, monkeypatch):
    sb, _ = history
    for i, row in enumerate(sb.message_inserts):
        row["id"] = f"m{i:04d}"
        row["text"] = f"line-{i:04d}"
    # Same timestamp as the first visible row, older ID. A timestamp-only
    # cursor would skip this message and move the coverage boundary.
    rows = sb.message_inserts
    rows[2]["transition"] = {"kind": "push_branch"}
    rows[3]["transition"] = {"kind": main._GENERATION_CLAIM_KIND}
    rows[-1]["created_at"] = rows[4]["created_at"]
    turn = _prepare("long", main.UserMessageIn(text="这周呢？"))
    assert turn.msgs[0]["id"] == "m0008"
    # The insert fixture sorts only on time; use the keyset-aware reader
    # below to exercise the tie at the boundary.
    rows[7]["created_at"] = rows[8]["created_at"]
    db = Database(0)
    db.tables["chat_messages"] = rows
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    monkeypatch.setattr(main, "_require_chat_storage", lambda: db)
    captured = []
    n = state_store.context_budget.estimate_tokens(rows[0]["text"])

    async def load(sid):
        assert sid == "long"
        return "已覆盖首五条可见消息", 5 * n

    async def save(sid, summary, tokens):
        captured.append((sid, summary, tokens))

    monkeypatch.setattr(state_store, "load", load)
    monkeypatch.setattr(state_store, "save", save)
    monkeypatch.setattr(state_store.context_budget, "STATE_REFRESH_TOKENS", 0)
    model = _model(monkeypatch, "有效新摘要")
    asyncio.run(main._after_turn(main._ReplyContext(), turn, "long"))
    assert len(model.calls) == len(captured) == 1
    request = model.calls[0]["messages"][0]["content"]
    assert "line-0007" in request and "line-0008" in request
    assert all(f"line-{i:04d}" not in request for i in [0, 2, 3, 6, 1008])
    assert turn.msgs[0]["id"] == "m0008"
    assert db.selects and all(cols != "*" and "image" not in cols for _, cols in db.selects)
    assert captured[0][2] == n * (5 + request.count("line-"))


@pytest.mark.parametrize("failure", ["read_error", "repeated_page"])
def test_no_write_from_incomplete_prefix(history, monkeypatch, failure):
    sb, _ = history
    turn = _prepare("long", main.UserMessageIn(text="给我两步"))
    db = Database(0)
    db.tables["chat_messages"] = sb.message_inserts
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    monkeypatch.setattr(main, "_require_chat_storage", lambda: db)
    reads = []

    def broken(self):
        reads.append(True)
        if failure == "read_error":
            raise RuntimeError("do not log a private query")
        return type("Result", (), {"data": list(reversed(sb.message_inserts[8:1008]))})()

    async def forbidden(*args, **kwargs):
        pytest.fail("cannot advance a summary over a page gap")

    monkeypatch.setattr(Query, "execute", broken)
    monkeypatch.setattr(state_store, "refresh_if_needed", forbidden)
    asyncio.run(main._after_turn(main._ReplyContext(), turn, "long"))
    assert 1 <= len(reads) <= 3


def test_per_message_floor_and_separators_cannot_exceed_model_budget(monkeypatch):
    budget = state_store.context_budget
    history = [{"role": "user", "text": "abcd"} for _ in range(30)]
    updates = []

    async def load(_):
        return "", 0

    async def save(_sid, text, tokens):
        updates.append(tokens)

    monkeypatch.setattr(state_store, "load", load)
    monkeypatch.setattr(state_store, "save", save)
    monkeypatch.setattr(state_store, "SUMMARY_INPUT_TOKEN_LIMIT", 24)
    monkeypatch.setattr(budget, "STATE_REFRESH_TOKENS", 0)
    model = _model(monkeypatch, "短句摘要")
    asyncio.run(state_store.refresh_if_needed("test", history, kept=[]))
    assert len(model.calls) == 1
    transcript = model.calls[0]["messages"][0]["content"].split("对话：\n")[-1]
    assert budget.estimate_tokens(transcript) <= 24
    assert updates == [transcript.count("abcd") * budget.estimate_tokens("abcd")]


@pytest.mark.parametrize("dialogue", [
    "NURI：不是周一，是周二。\n家长：不是周二，是周四。",
    "家长：是不是周二，是周二吗？\n家长：刚核对过，是周四。",
    "家长：不是周一，是周二。\n家长：更正，不是周二，是周四。",
])
def test_parent_confirmation_beats_earlier_assistant_or_superseded_date(monkeypatch, dialogue):
    _model(monkeypatch, "活动确认在周四。")
    assert state_store.summarize_sync(dialogue, "活动时间待核") == "活动确认在周四。"


def test_unrelated_negation_does_not_justify_the_reverse_of_a_denial(monkeypatch):
    _model(monkeypatch, "没有发热。孩子花生过敏。")
    assert state_store.summarize_sync("家长：孩子没有花生过敏。", "旧摘要") == "旧摘要"

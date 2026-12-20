"""An account's single conversation can exceed the hosted result window."""

from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock

import pytest

from backend import main
from backend.tests.test_single_session import (
    _MessageTable, _Supabase, _install_turn_dependencies, _prepare, no_model,
)


@pytest.fixture
def history(no_model, monkeypatch):
    base = datetime(2026, 12, 1, tzinfo=timezone.utc)
    sid = "long"
    session = dict(id=sid, user_id="parent-1", title="fixture", created_at=base.isoformat())
    sb = _Supabase([session])
    monkeypatch.setattr(main, "_get_supabase", lambda: sb)
    monkeypatch.setattr(main.core_dialogue_reply, "style_rules_fingerprint", AsyncMock(return_value="stub"))
    normalized = []
    _install_turn_dependencies(monkeypatch, normalized)
    execute = _MessageTable.execute

    def capped(table):
        response = execute(table)
        response.data = response.data[:1000]
        return response

    monkeypatch.setattr(_MessageTable, "execute", capped)
    for i in range(1008):
        sb.message_inserts.append(dict(
            id=str(i), session_id=sid, created_at=(base + timedelta(seconds=i)).isoformat(),
            role="ai" if i % 2 else "user", text="synthetic", transition=None,
        ))
    sb.message_inserts[1004]["text"] = "时间改成十二分钟，之前的安排不用了"
    sb.message_inserts[1005]["text"] = "好的，按新时间"
    sb.message_inserts[1006]["transition"] = {"kind": "push_branch"}
    sb.message_inserts[1007]["transition"] = {"kind": main._GENERATION_CLAIM_KIND}
    sb.message_inserts.append({**sb.message_inserts[1005], "session_id": "other", "id": "not-here"})
    return sb, normalized


def test_current_turn_sees_latest_correction_beyond_page_cap(history):
    _, normalized = history
    turn = _prepare("long", main.UserMessageIn(text="那按这个时间安排吧"))
    assert [m["id"] for m in turn.msgs[-3:]] == ["1004", "1005", turn.user_msg["id"]]
    assert "十二分钟" in turn.msgs[-3]["text"]
    assert all(m["id"] not in {"not-here", "1006", "1007"} for m in turn.msgs)
    assert len(normalized) == 1


def test_retry_prior_to_window_still_replays_one_answer(history):
    sb, normalized = history
    body = main.UserMessageIn(text="first", client_message_id="old-turn-retry")
    qid = main._user_message_id("long", body.client_message_id)
    aid = main._ai_message_id("long", qid)
    sb.message_inserts[0].update(id=qid, text="first")
    sb.message_inserts[1].update(id=aid, text="old reply")
    count = len(sb.message_inserts)
    turn = _prepare("long", body)
    assert turn.replayed_ai_message["id"] == aid
    assert not normalized and len(sb.message_inserts) == count
    with pytest.raises(main.HTTPException) as exc:
        _prepare("long", body.model_copy(update={"text": "different"}))
    assert exc.value.status_code == 409

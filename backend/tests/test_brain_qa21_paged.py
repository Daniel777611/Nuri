"""An older chat page must not revive a summary after its profile scope expires."""

import asyncio
from types import SimpleNamespace

import pytest

from backend import family_plans, main
from backend.tests.test_brain_qa8_long_turn import history
from backend.tests.test_single_session import _prepare, no_model


CURRENT_CHILD = {"id": "current-child", "nickname": "小满", "birth_date": "2025-12-15"}
OLD_CHILD = {**CURRENT_CHILD, "id": "removed-child"}
OLD_SUMMARY = "旧档案的合成摘要，不应进入当前回复"


class _OlderPage:
    """Only the minimal existence probe is available after the turn is prepared."""

    def __init__(self, *, fail=False, conflicts=1):
        self.fail = fail
        self.conflicts = conflicts
        self.columns = []
        self.executed = False

    def table(self, name):
        assert name == "chat_messages"
        return self

    def select(self, columns, *, count, head):
        assert columns == "id"
        assert count == "exact" and head
        self.columns.append(columns)
        return self

    def eq(self, field, value):
        assert (field, value) == ("session_id", "long")
        return self

    def or_(self, *_args):
        return self

    def limit(self, count):
        assert count <= 1
        return self

    def execute(self):
        self.executed = True
        if self.fail:
            raise RuntimeError("synthetic older-page read failure")
        return SimpleNamespace(data=[], count=self.conflicts)


@pytest.mark.parametrize("older_page", ["old_roster", "unverified_parent_voice", "read_failure"])
def test_paged_history_never_reuses_unverified_old_summary(history, monkeypatch, older_page):
    sb, _ = history

    async def current_profile(_uid, *, include_child_ids):
        assert include_child_ids
        return {}, [CURRENT_CHILD]

    monkeypatch.setattr(main.core_family_store, "load_profile", current_profile)
    if older_page == "old_roster":
        sb.message_inserts[1]["transition"] = {
            main._GENERATION_OWNER_KEY: {"metadata": {
                "roster_context": family_plans.roster_stamp("parent-1", [OLD_CHILD]),
            }},
        }
    elif older_page == "unverified_parent_voice":
        sb.message_inserts[0]["transition"] = {"kind": "realtime_voice"}

    turn = _prepare("long", main.UserMessageIn(text="当前家长的新问题"))
    assert turn.summary_cursor is not None
    assert turn.summary_offset == 0
    assert all(row["id"] not in {"0", "1"} for row in turn.msgs)
    assert turn.msgs[-1]["id"] == turn.user_msg["id"]

    older = _OlderPage(fail=older_page == "read_failure")
    monkeypatch.setattr(main, "_require_chat_storage", lambda: older)
    monkeypatch.setattr(main, "_get_supabase", lambda: older)

    async def stored_summary(_sid):
        return OLD_SUMMARY, 2000

    before = list(turn.msgs)
    summary, _ = asyncio.run(main._turn_state(turn, "long", stored_summary))
    assert summary == ""
    assert older.executed and older.columns == ["id"]
    assert turn.msgs == before
    assert turn.msgs[-1]["text"] == "当前家长的新问题"


def test_matching_old_page_keeps_summary_and_latest_question(history, monkeypatch):
    turn = _prepare("long", main.UserMessageIn(text="What should we do next?"))
    db = _OlderPage(conflicts=0)
    monkeypatch.setattr(main, "_require_chat_storage", lambda: db)

    async def stored_summary(_sid):
        return "verified summary", 2000

    assert turn.summary_cursor
    assert asyncio.run(main._turn_state(turn, "long", stored_summary)) == ("verified summary", 2000)
    assert db.executed and db.columns == ["id"]
    assert turn.msgs[-1]["id"] == turn.user_msg["id"]

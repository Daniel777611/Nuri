"""No SMTP, account or model connections: assert consent at delivery time."""
import asyncio
from unittest.mock import AsyncMock, Mock

import pytest

from backend import main, stores
from backend.tests.test_chat_message_feedback import Database


@pytest.mark.parametrize("change", ["ok", "opted_out", "unavailable", "withdrew", "changed_address",
                                    "closed", "no_draft", "no_opt_in"])
def test_proactive_delivery(monkeypatch, change):
    db = Database()
    account = db.tables["users"][0]
    account["daily_push"] = None if change == "no_opt_in" else True
    notice = {"id": "f1", "topic": "sensitive-topic"}
    smtp = Mock()
    asked = AsyncMock()
    current = AsyncMock(return_value=change != "closed")

    async def draft(*_):
        if change == "withdrew":
            account["daily_push"] = False
        if change == "changed_address":
            account["email"] = "other@example.test"
        return None if change == "no_draft" else "Synthetic check-in"

    compose = AsyncMock(side_effect=draft)
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    monkeypatch.setattr(main, "oai", object())
    monkeypatch.setattr(main.runtime, "DAILY_PUSH_ENABLED", True)
    for name in ("SMTP_USER", "SMTP_PASSWORD"):
        monkeypatch.setattr(main, name, "unused")
    monkeypatch.setattr(stores, "get_privacy", AsyncMock(return_value={
        "daily_push": change != "opted_out", stores.PRIVACY_STORAGE_UNAVAILABLE: change == "unavailable",
    }))
    monkeypatch.setattr(main.core_family_store, "take_due_follow_up", AsyncMock(return_value=notice))
    monkeypatch.setattr(main.core_family_store, "follow_up_still_pending", current)
    monkeypatch.setattr(main.core_family_store, "mark_follow_up_asked", asked)
    monkeypatch.setattr(main.core_dialogue_reply, "compose_follow_up_message", compose)
    monkeypatch.setattr(main, "_send_email_smtp", smtp)
    result = asyncio.run(main.admin_trigger_daily_push(None))
    assert result["failed"] == 0
    assert result["sent"] == int(change == "ok")
    assert compose.await_count == int(change not in {"opted_out", "unavailable", "no_opt_in"})
    if change == "ok":
        smtp.assert_called_once_with("parent@example.test", "NURI 想问问你", "Synthetic check-in")
        current.assert_awaited_once_with("u1", notice, draft="Synthetic check-in")
        asked.assert_awaited_once()
    else:
        smtp.assert_not_called()
        asked.assert_not_awaited()

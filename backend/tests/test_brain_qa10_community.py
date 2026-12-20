"""Two independent purposes, synthetic votes, no provider, device or delivery."""
import pytest

from backend import community as c
from backend.tests.test_brain_qa7_community import (
    _approve, _grant, _request, _translate, chat, env, err, ok, people,
)


def _activity(e):
    return ok(e.call("u_ann", "GET", e.root + "/ai-participation"))


def _inbox(e):
    return ok(e.call("u_ann", "GET", "/me/inbox"))["items"][0]["ai"]


@pytest.mark.parametrize("purpose", ["translation", "conversation_notes"])
@pytest.mark.parametrize("damage", ["missing", "different_parent", "wrong_notice", "declined"])
def test_a_grant_needs_two_current_votes_for_that_exact_purpose(chat, purpose, damage):
    grants = {p: _grant(chat, p)["request_id"] for p in c.AI_PURPOSES}
    assert _inbox(chat)["effective"]
    votes = chat.db.rows("community_ai_consent_decisions")
    peer = next(r for r in votes if r["request_id"] == grants[purpose] and r["user_id"] == "u_ben")
    if damage == "missing":
        votes.remove(peer)
    elif damage == "different_parent":
        peer["user_id"] = "u_cat"
    elif damage == "wrong_notice":
        peer["notice_version"] = "old"
    else:
        peer["decision"] = "decline"

    if purpose == "translation":
        err(_translate(chat), 403, "CONSENT_REQUIRED")
        assert not chat.completed
    else:
        ok(_translate(chat))
        assert chat.completed == ["u_ann"]
    view = _activity(chat)
    assert view["effective"] == _inbox(chat)["effective"] == (purpose != "conversation_notes")
    for p in c.AI_PURPOSES:
        assert view["purposes"][p]["effective"] == (p != purpose)
        if view["requests"][p]:
            assert view["requests"][p]["effective"] == (p != purpose)


@pytest.mark.parametrize("purpose", ["translation", "conversation_notes"])
def test_epoch_advances_before_old_grants_are_retired(chat, purpose):
    _grant(chat, purpose)
    chat.db.rows("community_conversations")[0]["ai_epoch"] += 1
    again = chat.call("u_ann", "POST", chat.root + "/ai-consent-requests",
                      json={"purpose": purpose, "notice_version": c.AI_NOTICE_VERSION,
                            "client_request_id": f"req-qa7-{purpose}-a"})
    err(again, 409, "CONSENT_REVOKED_OR_CHANGED")
    assert not _activity(chat)["purposes"][purpose]["effective"]
    fresh = _request(chat, purpose, "fresh")
    assert fresh["state"] == "pending" and not fresh["effective"]


@pytest.mark.parametrize("change", ["revoke", "disconnect", "notice"])
def test_approval_must_not_report_success_after_concurrent_change(chat, monkeypatch, change):
    request = _request(chat, "translation")
    update = c._versioned_update

    async def interleave(table, row, patch, **kw):
        result = await update(table, row, patch, **kw)
        if table == "community_ai_consent_requests" and patch.get("state") == "effective":
            if change == "revoke":
                await c.revoke_ai("u_ann", chat.chat)
            elif change == "disconnect":
                chat.db.rows("community_relationships")[0]["state"] = "disconnected"
            else:
                monkeypatch.setattr(c, "AI_NOTICE_VERSION", "synthetic-new")
        return result

    monkeypatch.setattr(c, "_versioned_update", interleave)
    result = _approve(chat, request)
    assert result.status_code in (403, 409)
    assert not _activity(chat)["purposes"]["translation"]["effective"]
    assert _translate(chat).status_code == 403 and not chat.completed


def test_revoking_one_purpose_supersedes_old_epoch_but_not_new_grants(chat):
    for p in c.AI_PURPOSES:
        _grant(chat, p)
    before = _activity(chat)
    off = ok(chat.call("u_ben", "DELETE", chat.root + "/ai-participation", params={"purpose": "translation"}))
    assert off["epoch"] == before["epoch"] + 1
    states = {r["purpose"]: r["state"] for r in chat.db.rows("community_ai_consent_requests")}
    assert states == {"translation": "revoked", "conversation_notes": "superseded"}
    assert not any(r["effective"] for r in off["purposes"].values())
    fresh = _request(chat, "conversation_notes", "fresh")
    ok(_approve(chat, fresh))
    assert _inbox(chat)["effective"]
    err(_translate(chat), 403, "CONSENT_REQUIRED")
    assert not chat.completed


def test_mid_read_revoke_never_reports_a_mix_of_two_epochs(chat, monkeypatch):
    _grant(chat, "conversation_notes")
    read = c._ai_state

    async def interleave(conv, **kw):
        state = await read(conv, **kw)
        if state["effective"]:
            await c._revoke_ai(conv)
        return state

    monkeypatch.setattr(c, "_ai_state", interleave)
    result = chat.call("u_ann", "GET", chat.root + "/ai-participation")
    if result.status_code == 409:
        err(result, 409, "CONSENT_REVOKED_OR_CHANGED")
    else:
        view = ok(result)
        assert not view["effective"] and not view["purposes"]["conversation_notes"]["effective"]
    assert not _activity(chat)["effective"]

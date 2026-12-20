"""Alpha: revoke consent or change eligibility while synthetic work is in flight."""
import pytest

from backend import community as c, runtime
from backend.tests.test_community import ask, connect, env, err, make_profile, ok, pid


@pytest.fixture
def people(env, monkeypatch):
    env.completed = []
    env.notifications = []

    async def record(recipient, kind, *args, **kwargs):
        env.notifications.append((recipient, kind))

    async def translate(site, uid, system, text):
        assert site == "community.translate"
        env.completed.append(uid)
        return "test-only-translation"

    monkeypatch.setattr(c, "_complete", translate)
    monkeypatch.setattr(c, "_notify", record)
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(runtime, "aoai", None)
    for u in ("u_ann", "u_ben", "u_cat"):
        make_profile(env, u)
    return env


@pytest.fixture
def chat(people):
    e = people
    e.chat = connect(e, "u_ann", "u_ben")
    e.root = f"/conversations/{e.chat}"
    message = ok(e.call("u_ben", "POST", e.root + "/messages",
                        json={"text": "Hello", "client_message_id": "msg-qa7-0001"}), 201)["message"]
    e.path = f"/messages/{message['message_id']}/translations"
    e.payload = {"target_language": "fr", "ai_consent_version": c.NURI_AI_CONSENT_VERSION,
                 "client_request_id": "translate-qa7-0001"}
    return e


def _request(e, purpose, suffix="a"):
    return ok(e.call("u_ann", "POST", e.root + "/ai-consent-requests",
                     json={"purpose": purpose, "notice_version": c.AI_NOTICE_VERSION,
                           "client_request_id": f"req-qa7-{purpose}-{suffix}"}))["request"]


def _approve(e, req):
    return e.call("u_ben", "PUT", f"/ai-consent-requests/{req['request_id']}/my-decision",
                  json={"decision": "allow", "notice_version": req["notice_version"],
                        "client_request_id": "approve-" + req["request_id"]})


def _grant(e, purpose="translation"):
    req = _request(e, purpose)
    assert ok(_approve(e, req))["request"]["effective"]
    return req


def _translate(e):
    return e.call("u_ann", "POST", e.path, json=e.payload)


def test_contact_and_notes_do_not_grant_translation(chat):
    _grant(chat, "conversation_notes")
    err(_translate(chat), 403, "CONSENT_REQUIRED")
    pending = _request(chat, "translation")
    err(_translate(chat), 403, "CONSENT_REQUIRED")
    assert not chat.completed
    ok(_approve(chat, pending))
    assert ok(_translate(chat))["translation"]["text"] == "test-only-translation"
    ok(_translate(chat))
    assert len(chat.completed) == 1
    ok(chat.call("u_ben", "DELETE", chat.root + "/ai-participation", params={"purpose": "translation"}))
    err(_translate(chat), 403, "CONSENT_REQUIRED")
    assert len(chat.completed) == 1


def test_new_notice_rejects_old_sheet_and_requires_new_decisions(chat, monkeypatch):
    req = _request(chat, "translation")
    monkeypatch.setattr(c, "AI_NOTICE_VERSION", "synthetic-version-2")
    err(_approve(chat, req), 409, "CONSENT_REVOKED_OR_CHANGED")
    new = _request(chat, "translation", "new")
    assert new["request_id"] != req["request_id"] and new["state"] == "pending"
    assert ok(_approve(chat, new))["request"]["effective"]


def test_previous_notice_does_not_authorize_new_translation_or_notes(chat, monkeypatch):
    _grant(chat)
    _grant(chat, "conversation_notes")
    monkeypatch.setattr(c, "AI_NOTICE_VERSION", "synthetic-version-2")
    active = ok(chat.call("u_ann", "GET", chat.root + "/ai-participation"))
    assert not any(p["effective"] for p in active["purposes"].values())
    inbox = ok(chat.call("u_ann", "GET", "/me/inbox"))
    assert not inbox["items"][0]["ai"]["effective"]
    err(_translate(chat), 403, "CONSENT_REQUIRED")
    assert not chat.completed


def test_revocation_during_translation_write_blocks_delivery_and_retry(chat, monkeypatch):
    _grant(chat)
    original = c._create_once

    async def interleave(table, **kw):
        row = await original(table, **kw)
        if table == "community_ai_requests":
            await c.revoke_ai("u_ben", chat.chat, purpose="translation")
        return row

    monkeypatch.setattr(c, "_create_once", interleave)
    for _ in range(2):
        result = _translate(chat)
        assert result.status_code in (403, 409)
        assert "test-only-translation" not in result.text
    assert len(chat.completed) == 1


def test_block_prevents_cached_translation_even_if_epoch_cleanup_has_not_run(chat):
    _grant(chat)
    ok(_translate(chat))
    chat.db.rows("community_blocks").append({"blocker_id": "u_ben", "blocked_id": "u_ann"})
    err(_translate(chat), 403, "BLOCKED_OR_DISCONNECTED")
    state = ok(chat.call("u_ann", "GET", chat.root + "/ai-participation"))
    assert not state["purposes"]["translation"]["effective"]
    assert len(chat.completed) == 1


@pytest.mark.parametrize("change", ["revoke", "regrant", "block", "disconnect", "remove_message"])
def test_recheck_before_storing_or_returning_translation(chat, monkeypatch, change):
    _grant(chat)

    async def delayed(*args):
        if change in ("revoke", "regrant"):
            await c.revoke_ai("u_ben", chat.chat, purpose="translation")
            if change == "regrant":
                fresh = await c.request_ai_consent("u_ann", chat.chat, c.ConsentRequestIn(
                    purpose="translation", client_request_id="new-allow-qa7", notice_version=c.AI_NOTICE_VERSION))
                await c.decide_ai_consent("u_ben", fresh["request"]["request_id"], c.ConsentDecisionIn(
                    decision="allow", client_request_id="new-yes-qa7", notice_version=c.AI_NOTICE_VERSION))
        elif change == "remove_message":
            chat.db.rows("community_messages").clear()
        elif change == "block":
            chat.db.rows("community_blocks").append({"blocker_id": "u_ben", "blocked_id": "u_ann"})
        else:
            chat.db.rows("community_relationships")[0]["state"] = "disconnected"
        return "late-result-do-not-return"

    monkeypatch.setattr(c, "_complete", delayed)
    response = _translate(chat)
    assert response.status_code in (403, 404, 409)
    assert "late-result" not in response.text and "Hello" not in response.text
    assert not chat.db.rows("community_ai_requests")


@pytest.mark.parametrize("direction", ["author", "recipient", "hidden", "deleted_profile"])
def test_question_ranking_does_not_freeze_audience_permissions(people, monkeypatch, direction):
    e = people

    async def rank(question, ids, *args):
        assert set(ids) == {"u_ben", "u_cat"}
        if direction == "hidden":
            e.db.rows("community_preferences").append({"user_id": "u_ben", "profile_hidden": True})
        elif direction == "deleted_profile":
            profiles = e.db.rows("community_profiles")
            profiles[:] = [p for p in profiles if p["user_id"] != "u_ben"]
        else:
            a, b = ("u_ann", "u_ben") if direction == "author" else ("u_ben", "u_ann")
            e.db.rows("community_blocks").append({"blocker_id": a, "blocked_id": b})
        return ids

    monkeypatch.setattr(c, "_ai_rank", rank)
    result = ok(ask(e, "u_ann", anonymous=True), 201)
    assert result["delivery"]["recipient_count"] == 1
    assert [r["recipient_id"] for r in e.db.rows("community_question_deliveries")] == ["u_cat"]
    assert e.notifications == [("u_cat", "community_question")]
    assert not e.db.rows("community_relationships") and not e.db.rows("community_ai_consent_requests")


@pytest.mark.parametrize("state", ["closed", "deleted"])
def test_question_withdrawn_during_matching_is_never_delivered(people, monkeypatch, state):
    async def rank(question, ids, *args):
        people.db.rows("community_questions")[0]["status"] = state
        return ids

    monkeypatch.setattr(c, "_ai_rank", rank)
    result = ask(people, "u_ann")
    assert not people.db.rows("community_question_deliveries")
    assert not people.notifications
    if state == "deleted":
        err(result, 404, "NOT_FOUND_OR_NOT_ACCESSIBLE")
    else:
        assert ok(result, 201)["question"]["status"] == "closed"


def test_question_rechecks_visibility_between_recipients(people, monkeypatch):
    async def rank(question, ids, *args):
        return ["u_ben", "u_cat"]

    async def first(recipient, *args, **kwargs):
        assert recipient == "u_ben"
        people.db.rows("community_preferences").append({"user_id": "u_cat", "profile_hidden": True})

    monkeypatch.setattr(c, "_ai_rank", rank)
    monkeypatch.setattr(c, "_notify", first)
    result = ok(ask(people, "u_ann"), 201)
    assert result["delivery"]["recipient_count"] == 1


def test_answer_does_not_grant_contact_or_allow_new_answers_after_block(people):
    e = people
    ok(ask(e, "u_ann"), 201)
    delivery = next(d for d in e.db.rows("community_question_deliveries") if d["recipient_id"] == "u_ben")
    other = next(d for d in e.db.rows("community_question_deliveries") if d["recipient_id"] == "u_cat")
    reply = {"body": "test answer", "anonymous": True, "client_request_id": "reply-qa7-0001"}
    ok(e.call("u_cat", "POST", f"/question-deliveries/{other['id']}/responses", json=reply), 201)
    ok(e.call("u_ben", "PUT", "/me/blocks/" + pid(e, "u_ann"), json={"confirmed": True}))
    assert delivery["state"] == "locked"
    err(e.call("u_ben", "POST", f"/question-deliveries/{delivery['id']}/responses", json=reply),
        409, "DELIVERY_LOCKED")
    assert not e.db.rows("community_relationships")
    assert not e.db.rows("community_ai_consent_requests")


def test_late_cleanup_cannot_cancel_a_new_epoch(chat, monkeypatch):
    _grant(chat)
    original = c._update

    async def interleave(table, patch, build):
        changed = await original(table, patch, build)
        if table == "community_conversations" and "ai_epoch" in patch:
            await c.request_ai_consent("u_ben", chat.chat, c.ConsentRequestIn(
                purpose="translation", client_request_id="fresh-qa7-0001", notice_version=c.AI_NOTICE_VERSION))
        return changed

    monkeypatch.setattr(c, "_update", interleave)
    state = ok(chat.call("u_ann", "DELETE", chat.root + "/ai-participation"))
    assert state["purposes"]["translation"]["state"] == "pending"
    assert not state["purposes"]["translation"]["effective"]

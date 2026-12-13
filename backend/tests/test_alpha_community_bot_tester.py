"""An Alpha tester can exercise the same translation flow used by the app."""

from fastapi.testclient import TestClient

from backend import community, main, runtime
from backend.alpha_community_seed import PASSWORD_DISABLED, bot_email, bot_user_id, load_personas
from backend.tests.community_fakes import FakeDB


def test_invite_synthetic_parent_and_translate_after_tester_consent(monkeypatch):
    db = FakeDB()
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    tester = "alpha-translation-tester"
    parent = next(p for p in load_personas() if p["language"] == "he")
    bot = bot_user_id(parent["slug"])
    db.rows("users").extend([
        {"id": tester, "email": "tester@example.test"},
        {"id": bot, "email": bot_email(parent["slug"]), "is_internal": True,
         "hashed_password": PASSWORD_DISABLED},
    ])
    db.table("community_profiles").insert({"user_id": tester, "display_name": "Test parent"}).execute()
    profile = db.table("community_profiles").insert(
        {"user_id": bot, "display_name": parent["name"]}).execute().data[0]
    db.rows("alpha_community_bot_scheduler").append({"id": 1, "enabled": True})
    calls = []

    async def complete(call_site, uid, _system, text):
        calls.append((call_site, uid, text))
        return "这是希伯来语消息的测试译文。"

    monkeypatch.setattr(community, "_complete", complete)
    client = TestClient(main.app)
    headers = {"Authorization": f"Bearer {main._make_token(tester)}"}

    def post(path, body):
        return client.post(community.PREFIX + path, headers=headers, json=body)

    invited = post("/invitations", {"target_parent_id": profile["public_id"],
                                    "client_request_id": "invite-translation-test"})
    assert invited.status_code == 200, invited.text
    relationship = invited.json()["relationship"]
    assert relationship["state"] == "connected"
    chat_id = relationship["conversation_id"]
    original = db.rows("community_messages")[0]
    assert original["body"] == parent["question"]
    assert original["language"] == "he"
    replay = post("/invitations", {"target_parent_id": profile["public_id"],
                                   "client_request_id": "invite-translation-test"})
    assert replay.status_code == 200
    assert len(db.rows("community_messages")) == 1

    # A request left pending by the previous server resolves on opening the
    # chat, even with scheduled bot activity paused.
    db.rows("alpha_community_bot_scheduler")[0]["enabled"] = False
    bot_account = next(row for row in db.rows("users") if row["id"] == bot)
    bot_account["hashed_password"] = "not-a-verified-app-account"
    consent_path = f"/conversations/{chat_id}/ai-consent-requests"
    participation = f"{community.PREFIX}/conversations/{chat_id}/ai-participation"
    notes = post(consent_path, {
        "purpose": "conversation_notes", "notice_version": community.AI_NOTICE_VERSION,
        "client_request_id": "allow-notes-test",
    })
    assert notes.status_code == 200 and notes.json()["request"]["state"] == "pending"
    assert client.get(participation, headers=headers).json()["effective"] is False

    bot_account["hashed_password"] = PASSWORD_DISABLED
    state = client.get(participation, headers=headers)
    assert state.headers["Cache-Control"] == "private, no-store"
    assert state.json()["requests"]["conversation_notes"]["state"] == "effective"
    assert state.json()["requests"]["translation"] is None

    translate = f"/messages/{original['id']}/translations"
    body = {"target_language": "zh-CN", "ai_consent_version": community.NURI_AI_CONSENT_VERSION,
            "client_request_id": "translate-synthetic-he-test"}
    assert post(translate, body).status_code == 403
    assert calls == []

    consent = post(consent_path, {
        "purpose": "translation", "notice_version": community.AI_NOTICE_VERSION,
        "client_request_id": "allow-translation-test",
    })
    assert consent.status_code == 200, consent.text
    assert consent.json()["created"] is True
    assert consent.json()["request"]["effective"] is True
    assert consent.json()["request"]["initiated_by"] == "me"

    # A legacy cutoff can include the bot's opening message only while the
    # explicit translation grant and verified peer are current.
    grant = next(row for row in db.rows("community_ai_consent_requests") if row["purpose"] == "translation")
    grant["effective_from_seq"] = original["seq"]
    assert client.get(participation, headers=headers).json()["purposes"]["translation"]["bot_history_allowed"]
    bot_account["hashed_password"] = "not-a-verified-app-account"
    assert post(translate, body).status_code == 403
    bot_account["hashed_password"] = PASSWORD_DISABLED

    translated = post(translate, body)
    assert translated.status_code == 200, translated.text
    data = translated.json()
    assert data["original"] == {"text": parent["question"], "language": "he"}
    assert data["translation"]["target_language"] == "zh-CN"
    assert len(calls) == 1

    revoked = client.delete(participation, headers=headers, params={"purpose": "translation"})
    assert revoked.status_code == 200
    assert post(translate, body).status_code == 403
    assert client.get(participation, headers=headers).json()["effective"] is False
    assert len(db.rows("community_ai_consent_decisions")) == 4


def test_uncached_translation_probe_is_gated_and_uses_only_fixed_inputs(monkeypatch):
    from backend import alpha_community_bots

    client = TestClient(main.app)
    path = "/api/internal/alpha-community-bots/verify-translation/live"
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    calls = []

    async def complete(site, uid, system, text, **opts):
        assert uid is None
        calls.append(site)
        if site == "community.translate":
            assert text == "My child likes reading books."
            return "我的孩子喜欢读书。"
        assert opts["response_format"] == community._BOTTLE_TRANSLATION_FORMAT
        assert opts["store"] is False
        return '{"texts":["我们喜欢去公园。",null]}'

    async def authorize(_):
        return {"enabled": enabled}

    monkeypatch.setattr(community, "_complete", complete)
    assert client.post(path).status_code == 401
    monkeypatch.setattr(alpha_community_bots, "authorize_scheduler", authorize)
    enabled = False
    assert client.post(path).status_code == 409
    assert not calls
    enabled = True
    for _ in range(2):
        result = client.post(path).json()
        assert result == {"ok": True, "message": True, "bottle": True, "target_language": "zh-CN",
                          "model": community.TRANSLATION_MODEL}
    assert calls == ["community.translate", "community.translate_bottle_replies"] * 2
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: False)
    assert client.post(path).status_code == 404

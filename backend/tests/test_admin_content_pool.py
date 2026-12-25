"""Alpha manual intake. No browser, database or outbound service required."""
import pytest
from fastapi import FastAPI, Header, HTTPException
from fastapi.testclient import TestClient

from backend import admin_content_pool as pool, runtime

ROOT = "/admin/content-pool"
HEADERS = {"x-admin-key": "synthetic-key"}
ITEM = {
    "platform": "youtube", "scope": "item", "url": "https://youtu.be/Abc_123-XYZ?si=demo",
    "title": "  示例游戏  ", "topic": "亲子陪伴", "stage": "幼儿", "age_min_months": 12, "age_max_months": 35,
}
PROFILE = dict(ITEM, scope="creator", url="https://www.youtube.com/@fixture")
REVIEW = {"candidate": ITEM, "proposal": "item", "rationale": "适合此阶段", "evidence_ref": "sample-42"}


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setenv("VERCEL_GIT_COMMIT_REF", "Testing-Backend-Alpha")
    monkeypatch.setenv("VERCEL_ENV", "preview")
    monkeypatch.setattr(runtime, "SUPABASE_URL", "https://kyxnnrmyzmdutqylsxpw.supabase.co")
    monkeypatch.setattr(runtime, "SUPABASE_SERVICE_ROLE_KEY", "synthetic-only")
    monkeypatch.setattr(runtime, "get_supabase", lambda: pytest.fail("unexpected database access"))

    def admin(x_admin_key: str = Header(default="")):
        if x_admin_key != HEADERS["x-admin-key"]:
            raise HTTPException(403)

    app = FastAPI()
    app.include_router(pool.make_router(admin))
    return TestClient(app, headers=HEADERS)


def preview(client, **changes):
    return client.post(ROOT + "/preview", json={**ITEM, **changes})


def test_auth_source_and_cache(client):
    for path, method in [("", "GET"), ("/preview", "POST"), ("/review-preview", "POST"),
                         ("", "POST"), ("/review", "POST")]:
        denied = client.request(method, ROOT + path, headers={"x-admin-key": "wrong"}, json={})
        assert denied.status_code == 403
        assert "no-store" in denied.headers["cache-control"]
    assert client.get(ROOT, headers={"x-nuri-dashboard-source": "user"}).status_code == 403
    response = client.get(ROOT)
    assert response.status_code == 200 and "no-store" in response.headers["cache-control"]
    assert response.json()["mode"] == "preview_only"
    assert response.json()["can_submit"] is response.json()["can_approve"] is False


def test_only_testing_alpha_even_if_flags_set(client, monkeypatch):
    monkeypatch.setenv("NURI_ALPHA_FEATURES", "1")
    monkeypatch.setenv("VERCEL_GIT_COMMIT_REF", "unrelated-branch")
    assert preview(client).status_code == 404
    monkeypatch.delenv("VERCEL_GIT_COMMIT_REF")
    assert client.get(ROOT).status_code == 200
    monkeypatch.setattr(runtime, "SUPABASE_URL", "https://wrong.invalid")
    assert client.get(ROOT).status_code == preview(client).status_code == 404


@pytest.mark.parametrize("platform,scope,url,canonical", [
    ("youtube", "item", ITEM["url"], "www.youtube.com/watch?v=Abc_123-XYZ"),
    ("youtube", "creator", PROFILE["url"], "www.youtube.com/@fixture"),
    ("instagram", "item", "https://instagram.com/reel/Abc123/?igsh=demo", "www.instagram.com/reel/Abc123"),
    ("instagram", "item", "https://instagram.com/p/Abc123/a-play-idea?hl=en", "www.instagram.com/p/Abc123"),
    ("instagram", "creator", "https://instagram.com/studio.demo/", "www.instagram.com/studio.demo"),
    ("facebook", "item", "https://m.facebook.com/studio/posts/12345?fbclid=demo", "www.facebook.com/studio/posts/12345"),
    ("facebook", "item", "https://facebook.com/studio/posts/demo-slug/12345", "www.facebook.com/studio/posts/demo-slug/12345"),
    ("facebook", "item", "https://facebook.com/story.php?id=120&story_fbid=324", "www.facebook.com/story.php?story_fbid=324&id=120"),
    ("facebook", "creator", "https://www.facebook.com/profile.php?id=1234", "www.facebook.com/profile.php?id=1234"),
    ("xiaohongshu", "item", "https://www.xiaohongshu.com/discovery/item/" + "a"*24, "www.xiaohongshu.com/explore/" + "a"*24),
    ("xiaohongshu", "creator", "https://xiaohongshu.com/user/profile/" + "b"*24, "www.xiaohongshu.com/user/profile/" + "b"*24),
])
def test_scope_and_canonicalization(client, platform, scope, url, canonical):
    response = preview(client, platform=platform, scope=scope, url=url)
    assert response.status_code == 200
    data = response.json()
    assert data["candidate"]["url"] == "https://" + canonical
    assert data["candidate"]["scope"] == scope and data["candidate"]["title"] == "示例游戏"
    assert data["candidate"]["stage"] == "幼儿" and data["candidate"]["age_min_months"] == 12
    assert data["saved"] is data["verified"] is data["approved"] is data["eligible"] is False


@pytest.mark.parametrize("changes", [
    {"platform": "instagram"}, {"scope": "creator"}, {"url": PROFILE["url"]},
    {"url": "https://www.youtube.com/watch?v=Abc_123-XYZ&v=Abc_123-XXZ"},
    {"url": "https://www.youtube.com.evil.invalid/watch?v=Abc_123-XYZ"},
    {"url": "https://www.youtube.com/results?search_query=test"},
    {"url": "https://youtu.be/Abc_123-XYZ/extra"}, {"url": "http://youtu.be/Abc_123-XYZ"},
    {"url": "https://user@youtu.be/Abc_123-XYZ"}, {"url": "https://youtu.be:999/Abc_123-XYZ"},
    {"url": "https://youtu.be/Abc_123-XYZ?access_token=private"}, {"url": "https://localhost/foo"},
    {"url": "https://instagram.com/explore/", "scope": "creator", "platform": "instagram"},
    {"url": "https://facebook.com/groups/x", "scope": "creator", "platform": "facebook"},
    {"url": "https://facebook.com/groups/demo/posts/1", "scope": "creator", "platform": "facebook"},
    {"url": "https://instagram.com/p/Abc123/extra/path", "platform": "instagram"},
    {"url": "https://xhslink.com/abc", "platform": "xiaohongshu"},
    {"title": "   "}, {"topic": ""}, {"stage": ""}, {"age_max_months": 3},
    {"age_min_months": True}, {"age_min_months": -1}, {"age_max_months": None},
    {"approved": True}, {"verified": True}, {"decision": "approved"}, {"source": "user"},
])
def test_invalid_drafts_never_return_input(client, changes):
    response = preview(client, **changes)
    assert response.status_code == 422
    assert "private" not in response.text and "synthetic-key" not in response.text
    assert ITEM["url"] not in response.text and "no-store" in response.headers["cache-control"]


@pytest.mark.parametrize("candidate,proposal", [(ITEM, "item"), (PROFILE, "creator_all"), (PROFILE, "reject")])
def test_human_proposal_never_grants_eligibility(client, candidate, proposal):
    payload = dict(REVIEW, candidate=candidate, proposal=proposal)
    response = client.post(ROOT + "/review-preview", json=payload)
    assert response.status_code == 200
    result = response.json()
    assert result["proposal"] == proposal
    assert result["saved"] is result["verified"] is result["approved"] is result["eligible"] is False
    assert client.post(ROOT, json=candidate).status_code == 409
    assert client.post(ROOT + "/review", json=payload).status_code == 409


@pytest.mark.parametrize("changes", [
    {"proposal": "creator_all"}, {"candidate": PROFILE}, {"proposal": "approved"},
    {"rationale": " "}, {"evidence_ref": ""}, {"reviewer_ref": "pretend"},
    {"candidate": dict(ITEM, verified=True)}, {"candidate": dict(ITEM, url=PROFILE["url"])},
])
def test_review_cannot_expand_scope_or_skip_evidence(client, changes):
    assert client.post(ROOT + "/review-preview", json={**REVIEW, **changes}).status_code == 422


def test_blocked_links_and_malformed_json_fail_closed(client, monkeypatch):
    monkeypatch.setattr(pool.daily_post, "is_blocked", lambda url: "Abc_123-XYZ" in url)
    assert preview(client).status_code == 422
    assert client.post(ROOT + "/review-preview", json=REVIEW).status_code == 422
    malformed = client.post(ROOT + "/preview", content='{"private":', headers={"content-type": "application/json"})
    assert malformed.status_code == 422 and "private" not in malformed.text

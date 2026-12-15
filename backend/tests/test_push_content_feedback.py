"""Offline push contracts. No production credentials, API calls or user rows."""
from types import SimpleNamespace
from uuid import uuid4

from fastapi import HTTPException
from fastapi.testclient import TestClient
import pytest

from backend import main, runtime, stores
from backend.feed import push_content, push_feedback
from backend.recommendation_feedback import card_behavior_signal, normalize_event

URL = "https://publisher.example.org/content?id=1"
REF = {"kind": "daily_post", "item_id": "id1"}
POST = {"id": "id1", "headline": "Title", "source_url": URL, "takeaways": ["One", "Two"]}


def test_source_scope_dedup_numbering_and_versions():
    row = {**POST, "sources": [
        {"url": URL, "n": 3}, {"url": "https://127.0.0.1/x", "n": 2},
        {"url": URL[:-1]+"2", "n": 7}, {"url": URL, "n": 5},
    ], "takeaway_sources": [[3, 5, 2, 15], [7]]}
    first = push_content.enrich("daily_post", row)
    assert len(first["source_index"]) == 2 and not first["citations"]
    for i in range(2):
        assert first["blocks"][i]["source_ids"] == [first["source_index"][i]["source_id"]]
    new = push_content.enrich("daily_post", {**row, "headline": "Edited"})
    assert first["content_id"] == new["content_id"]
    assert first["content_version"] != new["content_version"]
    assert first["blocks"] == new["blocks"]
    assert first["takeaway_block_ids"] == [b["block_id"] for b in first["blocks"]]
    gap = push_content.enrich("daily_post", {**row, "takeaways": ["  ", "Two"]})
    assert gap["takeaway_block_ids"] == [None, first["takeaway_block_ids"][1]]
    assert push_content.enrich("daily_post", POST)["blocks"][0]["source_ids"] == []


def test_section_specific_reviewed_assets_and_anchors():
    photo = {"source_id": "s1", "url": URL, "asset_id": "asset-1", "review_status": "approved",
             "status": "available", "role": "source_image", "display_allowed": True, "alt": "A"}
    section = {"id": "part-a", "body": "Section A", "source_ids": ["s1", "bogus"],
               "images": [photo, {**photo, "asset_id": "pending", "review_status": "pending"},
                          {**photo, "asset_id": "asset-2"}, {**photo, "asset_id": "private", "display_allowed": False}]}
    row = {"id": "topic", "sections": [section, {"body": "Section B"}],
           "sources": [{"source_id": "s1", "url": URL, "source_version": "v1"}]}
    item = push_content.enrich("learning_card", row)
    a, b = item["blocks"]
    assert a["asset_ids"] == ["asset-1", "asset-2"]
    assert len(item["sections"][0]["images"]) == 2
    assert len(a["source_ids"]) == 1 and not b["source_ids"]
    evidence = {"block_id": a["block_id"], "source_id": "s1", "review_status": "approved",
                "source_version": "v1", "anchor": "p-7"}
    item = push_content.enrich("learning_card", {**row, "reviewed_citations": [
        evidence, {**evidence, "source_version": "v2"}, {**evidence, "block_id": b["block_id"]}]})
    assert len(item["citations"]) == 1
    assert item["blocks"][0]["citation_ids"] == [item["citations"][0]["citation_id"]]
    assert not item["blocks"][1]["citation_ids"]


def test_media_scope_and_verified_recall():
    card = {"id": "a", "video_id": "abcdef01234", "source_url": "https://youtu.be/abcdef01234"}
    assert push_content.enrich("daily_video", card)["guide_scope"] == "description"
    with pytest.raises(HTTPException):
        push_content.enrich("daily_video", {**card, "video_id": "different00"})
    podcast = {"kind": "podcast", "title": "Episode", "publisher": "Publisher", "url": URL, "source_verified": True}
    item = push_content.enrich("learning_card", {"id": "p", "template": "U3", "original_media": podcast})
    assert item["primary_source_id"] and len(item["source_index"]) == 1
    recall = {"source_verified": True, "review_status": "approved", "official_notice_id": "x42",
              "region": "xyz", "manufacturer": "M", "product_name": "Item", "model": "0001",
              "status": "active", "updated_at": "2026-12-11T04:13:05Z", "batches": ["0002"],
              "risk": "reported", "action_steps": ["Read notice"], "notice_url": URL}
    def resolve(raw):
        return push_content.enrich("learning_card", {"id": "recall", "template": "U7", "recall": raw})
    item = resolve(recall)
    assert item["recall"]["batches"] == ["0002"]
    assert item["recall"]["official_url"] == URL and item["recall"]["steps"] == ["Read notice"]
    for change in ({"review_status": "pending"}, {"steps": ["other"]}, {"model": 1}, {"official_url": URL+"2"}):
        with pytest.raises(HTTPException):
            resolve({**recall, **change})


def test_map_never_guesses():
    event = {"id": "a", "venue_name": "V", "address": "A", "event_source_verified": True, "source_url": URL}
    location = {"name": "V", "address": "A", "coordinateSource": "venue", "coordinateVerified": True,
                "coordinate": {"latitude": 30, "longitude": -90, "coordinateSystem": "WGS84"}}
    def coords(raw):
        return push_content.enrich("local_activity", {**event, "location": raw})["location"]["coordinate"]
    assert coords(location) == location["coordinate"]
    for change in ({"address": "another"}, {"coordinateVerified": False}, {"isMock": True},
                   {"coordinate": {**location["coordinate"], "latitude": float("nan")}},
                   {"coordinate": {**location["coordinate"], "coordinateSystem": "unknown"}}):
        assert coords({**location, **change}) is None
    assert coords(None) is None


class Store:
    def __init__(self):
        self.params = None
        self.status = "ok"
        self.filters = []
    def rpc(self, rpc, params):
        assert rpc == "nuri_push_feedback"
        self.params = params
        row = {**params["p_reference"], "saved": True, "disliked": True, "revision": 3,
               "reason_ids": ["concern"], "user_id": "never expose", "active": True}
        return SimpleNamespace(execute=lambda: SimpleNamespace(data={
            "item": row, "status": self.status, "signal_recorded": params["p_learn"]}))
    def table(self, name):
        assert name == "push_content_states"
        return self
    def select(self, fields):
        assert "user_id" not in fields
        return self
    def eq(self, key, value):
        self.filters.append((key, value))
        return self
    def order(self, *_args, **_kwargs):
        return self
    def range(self, first, last):
        assert (first, last) == (2, 3)
        return self
    def execute(self):
        return SimpleNamespace(data=[{**REF, "reason_ids": []}, {**REF, "item_id": "id2"}])


@pytest.fixture
def client(monkeypatch):
    store = Store()
    async def daily(uid, item_id, **_):
        assert uid == "A"
        return POST if item_id == "id1" else None
    async def privacy(uid, fail_closed):
        assert uid == "A" and fail_closed
        return {"allow_history_training": False}
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(runtime, "get_supabase", lambda: store)
    monkeypatch.setattr(stores, "get_privacy", privacy)
    monkeypatch.setattr(push_feedback.daily_post, "get_card", daily)
    http = TestClient(main.app)
    assert http.get("/api/push/feedback").status_code == 401
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "A")
    yield http, store
    http.close()


def test_boundaries_unavailability_and_authoritative_revision(client, monkeypatch):
    http, db = client
    route = "/api/push/feedback"
    body = {**REF, "action": "save", "client_event_id": str(uuid4()), "expected_revision": 2}
    assert http.post(route, json={**body, "item_id": "other"}).status_code == 404
    for change in ({"uid": "other"}, {"reason": "text"}, {"reason_ids": ["irrelevant"]},
                   {"action": "set_reasons"}, {"recommendation_id": "bogus"}, {"title": "claim"}):
        assert http.post(route, json={**body, **change}).status_code == 422
    assert db.params is None
    response = http.post(route, json=body)
    assert response.status_code == 200 and response.json()["persisted"]
    assert response.json()["item"]["revision"] == 3 and "user_id" not in response.json()["item"]
    assert db.params["p_reference"]["title"] == POST["headline"]
    assert db.params["p_uid"] == "A" and not db.params["p_learn"]
    db.status = "conflict"
    res = http.post(route, json={**body, "action": "set_reasons", "reason_ids": []})
    assert res.status_code == 409 and res.json()["detail"]["item"]["revision"] == 3
    page = http.get(route+"?offset=2&limit=1").json()
    assert page["has_more"] and len(page["items"]) == 1
    assert db.filters == [("user_id", "A"), ("active", True)]
    monkeypatch.setattr(runtime, "get_supabase", lambda: None)
    assert http.post(route, json=body).status_code == 503
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: False)
    assert http.get(route).status_code == 404


def test_signals_respect_revision_not_arrival_order():
    def event(action, revision):
        return normalize_event({"event": "push_feedback", "content_id": "pc_" + "f"*32,
                                "template": "U2", "card_id": "x", "revision": revision, "action": action},
                               occurred_at=runtime.now())
    rows = [event("unsave", 4), event("undo_dislike", 3), event("save", 2), event("dislike", 1)]
    assert card_behavior_signal("x", rows) == card_behavior_signal("x", [])


def test_feedback_only_accepts_feed_request_id(client):
    http, db = client
    feed_id = str(uuid4())
    context = {**REF, "feed_request_id": feed_id}
    assert http.post("/api/chat/push-branches", json=context).status_code == 422
    response = http.post("/api/push/feedback", json={
        **context, "action": "dislike", "reason_ids": ["irrelevant"], "client_event_id": str(uuid4())})
    assert response.status_code == 200
    assert db.params["p_reference"]["feed_request_id"] == feed_id


def test_detail_enrichment_uses_original_scope_without_changing_old_fields(client, monkeypatch):
    http, _ = client
    article = {"id": "abc", "title": "Long article", "sources": [{"url": URL, "id": "x"}],
               "sections": [{"id": "p", "body": "Content", "source_ids": ["x"]}]}
    activity = {"id": "meeting", "venue_name": "V", "address": "A", "event_source_verified": True,
                "source_url": URL, "description": "Details"}
    async def learning(item, **kw):
        assert item == article["id"] and kw["uid"] == "A" and kw["record_delivery"]
        return article
    async def local(item, uid, *, allow_ended=False):
        assert item == activity["id"] and uid == "A"
        return activity
    async def noop(*args, **kwargs): pass
    monkeypatch.setitem(main.app.dependency_overrides, main._opt_uid, lambda: "A")
    monkeypatch.setattr(main, "_resolve_card_detail", learning)
    monkeypatch.setattr(main, "_read_local_activity", local)
    monkeypatch.setattr(main.alpha_usage, "record", noop)
    urls = ["/api/feed/daily-post/id1", "/api/feed/abc/detail", "/api/feed/local-activities/meeting"]
    post, long, place = [http.get(url).json() for url in urls]
    assert post["card"]["source_index"][0]["url"] == URL
    assert all(post["card"][k] == v for k,v in POST.items())
    assert long["blocks"][0]["source_ids"] == [long["source_index"][0]["source_id"]]
    assert long["sections"][0]["push_block_id"] == long["blocks"][0]["block_id"]
    assert all(long["sections"][0][k] == v for k, v in article["sections"][0].items())
    assert all(long[k] == v for k, v in article.items() if k != "sections")
    assert place["location"]["coordinate"] is None and place["location"]["address"] == activity["address"]
    assert all(place[k] == v for k,v in activity.items())
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: False)
    post, long, place = [http.get(url).json() for url in urls]
    assert post["card"] == POST and long == article and place == activity

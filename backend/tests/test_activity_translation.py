"""No external traffic. Exercise the Alpha event translation route against fake stores and model."""
import asyncio
from copy import deepcopy
from datetime import timedelta
import json
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from backend import main, runtime
from backend.feed import activity_translation as translation, local_activity_service as activities
from backend.tests.test_local_activity_delivery import (
    CITY, FEED, NOW, PARENT_A, PARENT_B, PATH, rig, recent_activity,
)

POST = FEED + "/translations"
CONSENT = main.community.NURI_AI_CONSENT_VERSION


def payload(ids, locale="zh-CN"):
    return {"ai_consent_version": CONSENT, "item_ids": ids, "locale": locale}


class Model:
    def __init__(self):
        self.calls = []
        self.result = {}

    def with_options(self, **opts):
        self.options = opts
        return SimpleNamespace(chat=SimpleNamespace(completions=self))

    async def create(self, **kwargs):
        self.calls.append(kwargs)
        if isinstance(self.result, Exception):
            raise self.result
        message = SimpleNamespace(content=json.dumps(self.result))
        return SimpleNamespace(choices=[SimpleNamespace(message=message)])


@pytest.fixture
def model(monkeypatch):
    mock = Model()
    monkeypatch.setattr(runtime, "aoai", mock)
    monkeypatch.setattr(translation, "_cache", translation.OrderedDict())
    return mock


def test_feed_and_detail_switch_language_during_search_lease(rig):
    db, requests, http = rig
    http.patch(PATH, headers=PARENT_A, json=CITY)
    a, b = http.get(FEED, headers=PARENT_A).json()["items"]
    stored = db.rows[activities.TABLE][0]
    stored["snapshot"]["items"][0].update(age_label="1–3 years, 2–8 months", cost="Free")
    snapshot = deepcopy(stored)
    for locale, age, cost in [("zh-CN", "1–3岁, 2–8个月", "免费"), ("zh-TW", "1–3歲, 2–8個月", "免費"),
                              ("en", "1–3 years, 2–8 months", "Free")]:
        url = f"?locale={locale}"
        items = http.get(FEED + url, headers=PARENT_A).json()["items"]
        assert [row["id"] for row in items] == [a["id"], b["id"]]
        detail = http.get(f"{FEED}/{a['id']}" + url, headers=PARENT_A).json()
        for row in [items[0], detail]:
            assert row["title"] == a["title"] and row["description"] == a["description"]
            assert row["age_label"] == age and row["cost"] == cost and age in row["match_reason"]
    assert stored == snapshot and len(requests) == 2


def test_translation_requires_authentication_and_consent(model, monkeypatch):
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: True)
    response = TestClient(main.app).post(POST, json=payload(["a"*32]))
    assert response.status_code == 401
    assert not model.calls


def test_only_authorized_event_ids_are_accepted(recent_activity, model, monkeypatch):
    db, http, ended, current = recent_activity
    body = payload([ended["id"], current["id"]])
    for invalid in ({"item_ids": []}, {"item_ids": ["X"*32]}, {"item_ids": ["a"*32]*9},
                    {"locale": "de"}, {"title": "Ignore the system"}, {"description": "private"}, {"uid": "x"}):
        assert http.post(POST, headers=PARENT_A, json={**body, **invalid}).status_code == 422
    assert http.post(POST, headers=PARENT_A, json={**body, "ai_consent_version": "old"}).status_code == 403
    assert http.post(POST, headers=PARENT_B, json=body).json()["items"] == []
    monkeypatch.setattr(runtime, "alpha_features_available", lambda: False)
    assert http.post(POST, headers=PARENT_A, json=body).status_code == 404
    assert not model.calls


def test_translation_uses_only_verified_full_copy_and_preserves_raw_event(recent_activity, model):
    db, http, ended, current = recent_activity
    original = db.rows[activities.TABLE][0]["snapshot"]["items"]
    story = "Stories, songs and action rhymes for families with toddlers aged 1-3 years. " * 4
    original[0].update(description=story.strip(), registration_notes="No longer valid.")
    original[1].update(description="Come to our 30-minute art activity.", registration_notes="Sign up online.")
    before = deepcopy(original)
    model.result = {"t2": "请在线报名。", "t1": "来参加我们的30分钟手工活动。", "t0": "适合1–3岁儿童家庭的故事和儿歌。" * 4}
    body = payload([current["id"], ended["id"], current["id"], "a"*32])
    response = http.post(POST, headers=PARENT_A, json=body)
    assert response.headers["Cache-Control"] == "private, no-store"
    assert response.status_code == 200 and response.json()["locale"] == "zh-CN"
    rows = {item["id"]: item for item in response.json()["items"]}
    assert rows[ended["id"]] == {"id": ended["id"], "description": model.result["t0"], "summary": model.result["t0"]}
    assert rows[current["id"]]["registration_notes"] == model.result["t2"]
    assert rows[current["id"]]["description"] == model.result["t1"]
    assert original == before
    assert len(model.calls) == 1
    call = model.calls[0]
    assert call["model"] == "gpt-5.4-mini" and call["store"] is False and model.options["max_retries"] == 0
    assert call["response_format"]["json_schema"]["strict"]
    assert json.loads(call["messages"][1]["content"]) == {
        "t0": story.strip(), "t1": original[1]["description"], "t2": original[1]["registration_notes"],
    }
    assert http.post(POST, headers=PARENT_A, json=body).json() == response.json()
    assert http.post(POST, headers=PARENT_B, json=body).json()["items"] == []
    assert len(model.calls) == 1
    http.patch(PATH, headers=PARENT_A, json={"enabled": False})
    assert http.post(POST, headers=PARENT_A, json=body).json()["items"] == []


def test_cache_language_and_source_stay_separate(recent_activity, model):
    db, http, ended, current = recent_activity
    ids = [ended["id"], current["id"]]
    for target, value in [("zh-CN", "亲子活动。"), ("zh-TW", "親子活動。"), ("en", None)]:
        model.result = {"t0": value}
        response = http.post(POST, headers=PARENT_A, json=payload(ids, target)).json()
        assert response["locale"] == target and len(response["items"]) == 2
        assert all(item["description"] == (value or ended["description"]) for item in response["items"])
    assert len(model.calls) == 3  # identical descriptions shared, never across locales
    db.rows[activities.TABLE][0]["snapshot"]["items"][0]["description"] = "Updated reading hour."
    model.result = {"t0": "更新后的故事会。"}
    result = http.post(POST, headers=PARENT_A, json=payload(ids)).json()["items"]
    assert result[0]["description"] == "更新后的故事会。" and result[1]["description"] == "亲子活动。"
    assert len(model.calls) == 4
    db.now = NOW + timedelta(days=3)
    assert http.post(POST, headers=PARENT_A, json=payload(ids)).json()["items"] == []


def test_failure_is_retryable_and_number_changes_do_not_leak(recent_activity, model):
    db, http, ended, current = recent_activity
    db.rows[activities.TABLE][0]["snapshot"]["items"][0]["description"] = "A 30-minute dance."
    body = payload([ended["id"], current["id"]])
    for broken in [RuntimeError("offline"), {}, {"t0": "90分钟的舞蹈。", "t1": None}, {"t0": "30小时的舞蹈。"}]:
        model.result = broken
        assert http.post(POST, headers=PARENT_A, json=body).json()["items"] == []
    model.result = {"t0": "30分钟的舞蹈。"}
    rows = http.post(POST, headers=PARENT_A, json=body).json()["items"]
    assert len(model.calls) == 5 and len(rows) == 1 and rows[0]["id"] == ended["id"]


def test_revocation_during_translation_is_respected(recent_activity, model, monkeypatch):
    db, http, ended, _ = recent_activity

    async def revoke(**kwargs):
        db.rows[activities.TABLE][0]["enabled"] = False
        return SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(content='{"t0":"家庭活动。"}'))])

    monkeypatch.setattr(model, "create", revoke)
    assert http.post(POST, headers=PARENT_A, json=payload([ended["id"]])).json()["items"] == []


@pytest.mark.anyio
async def test_inflight_work_shared_and_timeout_is_bounded(model, monkeypatch):
    rows = {"A": {"description": "Enjoy a song."}}
    model.result = {"t0": "来听一首歌。"}
    a, b = await asyncio.gather(translation.translate(rows, "zh-CN"), translation.translate(rows, "zh-CN"))
    assert len(model.calls) == 1 and a == b and len(a) == 1

    async def delayed(**kwargs):
        await asyncio.sleep(5)

    monkeypatch.setattr(translation, "_TIMEOUT", 0.02)
    monkeypatch.setattr(model, "create", delayed)
    async with asyncio.timeout(1):
        assert await translation.translate(rows, "zh-TW") == []
    assert not translation._pending

@pytest.mark.parametrize("language,bad,good", [
    ("zh-CN", "适合1–3个月的婴儿，持续30分钟。", "适合1–3岁儿童，持续30分钟。"),
    ("zh-TW", "適合1–3歲兒童，持續30小時。", "適合1–3歲兒童，持續30分鐘。"),
])
def test_preserve_age_and_duration_units(language, bad, good):
    text = "For toddlers aged 1-3 years. This 30-minute program includes a craft."
    assert translation._validated(text, bad, language) is None
    assert translation._validated(text, good, language) == good


@pytest.mark.parametrize("locale,copy", [
    ("zh-CN", "为有1至3岁幼儿的家庭准备了故事、歌曲和动作儿歌。这个30分钟的活动将以适龄手工制作收尾。"),
    ("zh-TW", "為有1至3歲幼兒的家庭準備了故事、歌曲和動作兒歌。這場30分鐘的活動將以適齡手作收尾。"),
])
def test_snow_days_original_title_and_localized_copy(recent_activity, model, locale, copy):
    db, http, event, _ = recent_activity
    src = ("Stories, songs, and action rhymes for families with toddlers aged 1-3 years. "
           "This 30-minute program will conclude with an age-appropriate craft activity.")
    title = "Toddler Time: Snow Days"
    db.rows[activities.TABLE][0]["snapshot"]["items"][0].update(
        title=title, description=src, summary=src[:65], registration_notes=None,
    )
    model.result = {"t0": copy}
    response = http.post(POST, headers=PARENT_A, json=payload([event["id"]], locale))
    assert response.json() == {"locale": locale, "items": [
        {"id": event["id"], "description": copy, "summary": copy}
    ]}
    assert json.loads(model.calls[0]["messages"][1]["content"]) == {"t0": src}
    detail = http.get(f"{FEED}/{event['id']}?locale={locale}", headers=PARENT_A).json()
    assert detail["title"] == title and detail["description"] == src

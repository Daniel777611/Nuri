"""Read-only admin push history, using synthetic records and no external services."""
import copy
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from backend import main, runtime

URL = "/admin/usage/push-history"
KEY = {"x-admin-key": "local-fixture"}
NOW = "2026-12-02T08:01:00Z"
SCHEDULE = "2026-12-02T07:58:00Z"


class Query:
    def __init__(self, db, table):
        self.db = db
        self.table = table
        self.rows = db.tables.get(table, [])
        self.orders = []
        self.bounds = slice(None)

    def select(self, fields):
        self.fields = fields
        return self

    def eq(self, column, value):
        return self.in_(column, [value])

    def lt(self, column, value):
        self.rows = [row for row in self.rows if row[column] < value]
        return self

    def in_(self, column, values):
        self.rows = [row for row in self.rows if row[column] in values]
        return self

    def order(self, key, desc=False):
        self.orders.append((key, desc))
        return self

    def range(self, low, high):
        self.bounds = slice(low, high + 1)
        return self

    def execute(self):
        if self.table in self.db.fail:
            raise RuntimeError("fixture failure")
        for key, desc in reversed(self.orders):
            self.rows = sorted(self.rows, key=lambda row: row[key], reverse=desc)
        rows = self.rows[self.bounds]
        self.db.calls.append((self.table, self.fields, len(rows)))
        columns = self.fields.replace("notification_deliveries(status,sent_at)", "notification_deliveries").split(",")
        return SimpleNamespace(data=[{k: copy.deepcopy(row.get(k)) for k in columns} for row in rows])


class Database:
    def __init__(self, events):
        self.calls = []
        self.fail = set()
        self.tables = {"notification_events": events}

    def table(self, name):
        return Query(self, name)


def event(key, uid="one", status="sent", **data):
    return dict(id=key, user_id=uid, status=status, type="reminder", title=key, body="Lock screen",
                scheduled_at=SCHEDULE, data=data, full_content="Full\ncontent", notification_deliveries=[])


@pytest.fixture
def setup(monkeypatch):
    primary = Database([event("post", daily_post_id="a", debug="PRIVATE"),
                        event("queued", status="queued"), event("wrong user", uid="two")])
    secondary = Database([event("testing", daily_post_id="a")])
    monkeypatch.setattr(main, "ADMIN_KEY", KEY["x-admin-key"])
    monkeypatch.setattr(runtime, "admin_dashboard_sources", lambda: ("user", ["user", "testing"]))
    monkeypatch.setattr(runtime, "get_supabase", lambda: primary)
    monkeypatch.setattr(runtime, "get_admin_testing_supabase", lambda: secondary)
    return TestClient(main.app), primary, secondary


def read(client, source="user", **params):
    headers = {**KEY, "X-Nuri-Dashboard-Source": source} if source else KEY
    response = client.get(URL, params={"user_id": "one", **params}, headers=headers)
    assert response.status_code == 200, response.text
    assert response.headers["cache-control"] == "private, no-store"
    return response.json()


def test_auth_validation_and_no_fallback(setup, monkeypatch):
    client, primary, secondary = setup
    assert client.get(URL, params={"user_id": "one"}).status_code == 403
    for extra, code in [({"tz": "bad zone"}, 400), ({"page": 0}, 422), ({"day": "no"}, 422)]:
        assert client.get(URL, params={"user_id": "one", **extra}, headers=KEY).status_code == code
    monkeypatch.setattr(runtime, "admin_dashboard_sources", lambda: ("user", ["user"]))
    assert client.get(URL, params={"user_id": "one"},
                      headers={**KEY, "X-Nuri-Dashboard-Source": "testing"}).status_code == 503
    assert not primary.calls and not secondary.calls


def test_midnight_multiple_devices_and_open_time(setup):
    client, db, _ = setup
    first = db.tables["notification_events"][0]
    first.update(opened_at="2026-12-03T18:00:00Z", open_source="inbox", notification_deliveries=[
        {"status": "accepted", "sent_at": "2026-12-02T08:04:00Z"},
        {"status": "accepted", "sent_at": NOW}, {"status": "rejected"},
    ])
    db.tables["daily_post_cards"] = [
        dict(id="a", user_id="one", status="ready", card={"headline": "Article", "takeaways": ["Point"],
             "source_url": "https://example.invalid/a", "context": "PRIVATE"}),
        dict(id="b", user_id="one", status="ready", card={"headline": "PRIVATE"}),
    ]
    data = read(client, day="2026-12-02")
    assert data["days"] == ["2026-12-02", "2026-12-01"]
    assert data["sent_count"] == data["total"] == len(data["items"]) == 1
    item = data["items"][0]
    assert item["status"] == "partial" and item["sent_at"].startswith("2026-12-02T08:01")
    assert item["title"] == "post" and item["body"] == "Lock screen" and item["full_content"] == "Full\ncontent"
    assert item["opened_at"] == first["opened_at"] and item["category"] == "article"
    assert item["card"] == {"headline": "Article", "takeaways": ["Point"], "source_url": "https://example.invalid/a"}
    assert "PRIVATE" not in str(data) and "data" not in item
    assert read(client, day="2026-12-01")["items"] == []
    assert read(client, day="2026-12-01", sent_only=False)["items"][0]["status"] == "queued"
    assert read(client, tz="Asia/Shanghai", day="2026-12-02")["total"] == 2


def test_owner_and_source_isolation(setup):
    client, primary, secondary = setup
    secondary.tables["notification_deliveries"] = [
        dict(event_id="testing", status="accepted", sent_at=NOW, created_at=NOW)]
    result = read(client, source="testing")
    item = result["items"][0]
    assert item["title"] == "testing" and result["limited"] and item["day"] == "2026-12-02"
    assert not item["card"] and not item["full_content"] and not primary.calls
    assert all(table in ("notification_events", "notification_deliveries")
               and "full_content" not in fields and "(" not in fields for table, fields, _ in secondary.calls)
    primary.tables["daily_post_cards"] = [dict(id="a", user_id="two", status="ready", card={"title": "Private"})]
    record = read(client, source=None)["items"][0]
    assert record["has_card"] and not record["card"] and not record["sent_at"]
    assert read(client, user_id="unknown")["items"] == []


def test_article_summary_sources_and_older_schema(setup, monkeypatch):
    client, db, _ = setup
    db.tables["daily_post_cards"] = [dict(id="a", user_id="one", status="ready", card={
        "format": "summary", "sources": [
            {"title": "First", "url": "https://example.invalid/first", "query": "PRIVATE"},
            {"label": "Second", "url": "https://example.invalid/second"},
            {"url": "https://example.invalid/?access_token=PRIVATE"},
            {"url": "https://127.0.0.1/PRIVATE"}, {"url": "https://PRIVATE@example.invalid/"},
        ],
    })]
    execute = Query.execute

    def old_schema(query):
        if "system_push_opened_at" in query.fields:
            raise RuntimeError("Missing column system_push_opened_at")
        return execute(query)

    monkeypatch.setattr(Query, "execute", old_schema)
    result = read(client)
    assert "PRIVATE" not in str(result) and result["warnings"] == ["open_tracking"]
    assert result["items"][0]["card"]["sources"] == [
        {"title": "First", "url": "https://example.invalid/first"},
        {"label": "Second", "url": "https://example.invalid/second"},
    ]


def test_video_email_and_missing_sources(setup):
    client, db, _ = setup
    db.tables["notification_events"] = [event("video", daily_video_id="v"), event("care", kind="care"),
                                         event("failed", status="failed")]
    db.tables["daily_video_cards"] = [dict(id="v", user_id="one", status="ready", card={
        "display_title": "Video", "key_points": "Detail", "source_url": "javascript:void(0)"})]
    db.tables["email_logs"] = [dict(id="email", user_id="one", sent_at=NOW, card_id="x", email="PRIVATE"),
                               dict(id="old", user_id="one", sent_at=SCHEDULE, card_id="x"),
                               dict(id="other", user_id="two", sent_at=NOW, card_id="x")]
    db.tables["feed_cards"] = [dict(id="x", title="Saved", body="Story", created_at=NOW)]
    data = read(client)
    assert data["total"] == 5 and data["sent_count"] == 4 and "PRIVATE" not in str(data)
    rows = {item["id"]: item for item in data["items"]}
    assert rows["email"]["card"] == {"title": "Saved", "body": "Story"}
    assert not rows["old"]["card"] and "failed" not in rows
    assert rows["care"]["category"] == "care" and rows["video"]["category"] == "youtube_video"
    assert rows["video"]["card"] == {"display_title": "Video", "key_points": "Detail"}
    db.fail = {"email_logs", "daily_video_cards"}
    data = read(client)
    assert data["warnings"] == ["daily_video_cards", "email_logs"] and len(data["items"]) == 2
    db.fail = {"notification_events"}
    assert client.get(URL, params={"user_id": "one"}, headers=KEY).status_code == 503


def test_large_history_stable_pages_and_only_load_requested_bodies(setup):
    client, db, _ = setup
    db.tables["notification_events"] = [event(f"event-{i:04}") for i in range(1003)]
    first, last = read(client), read(client, page=51)
    assert first["pages"] == 51 and first["sent_count"] == 1003 and not first["warnings"]
    assert len(first["items"]) == 20 and first["items"][0]["id"] == "event-1002"
    assert [row["id"] for row in last["items"]] == ["event-0002", "event-0001", "event-0000"]
    assert [n for _, columns, n in db.calls if "full_content" in columns] == [20, 3]

from __future__ import annotations

import asyncio
import base64
from io import BytesIO
import json
import re
from types import SimpleNamespace

from fastapi.testclient import TestClient
from PIL import Image

from backend import main


class Query:
    def __init__(self, db, table):
        self.db, self.table = db, table
        self.filters, self.orders, self.limit_count = [], [], None
        self.columns = "*"
        self.count_option, self.head, self.page_range = None, False, None

    def select(self, columns, *, count=None, head=False):
        self.columns, self.count_option, self.head = columns, count, head
        return self
    def eq(self, key, value):
        if key == "chat_sessions.user_id":
            assert "chat_sessions!inner(user_id)" in self.columns
            owned = {session["id"] for session in self.db.tables["chat_sessions"] if session["user_id"] == value}
            self.filters.append(lambda row: row.get("session_id") in owned)
        else:
            self.filters.append(lambda row: row.get(key) == value)
        return self
    def neq(self, key, value): self.filters.append(lambda row: row.get(key) not in (None, value)); return self
    def in_(self, key, values): self.filters.append(lambda row: row.get(key) in set(values)); return self
    def lt(self, key, value):
        assert key == "created_at"
        end = main.core_temporal.parse_created_at(value)
        self.filters.append(lambda row: main.core_temporal.parse_created_at(row.get(key)) < end)
        return self
    def gte(self, key, value):
        assert key == "created_at"
        start = main.core_temporal.parse_created_at(value)
        self.filters.append(lambda row: main.core_temporal.parse_created_at(row.get(key)) >= start)
        return self
    def lte(self, key, value):
        assert key == "created_at"
        end = main.core_temporal.parse_created_at(value)
        self.filters.append(lambda row: main.core_temporal.parse_created_at(row.get(key)) <= end)
        return self
    def or_(self, expression):
        claim_filter = f"role.eq.user,transition->>kind.is.null,transition->>kind.neq.{main._GENERATION_CLAIM_KIND}"
        if expression == claim_filter:
            self.filters.append(lambda row: not main._is_pending_generation_claim(row))
            return self
        match = re.fullmatch(r"created_at\.(lt|gt)\.(.+),and\(created_at\.eq\.\2,id\.\1\.(.+)\)", expression)
        assert match, expression
        direction, stamp_raw, id_raw = match.groups()
        stamp, message_id = json.loads(stamp_raw), json.loads(id_raw)
        cursor_key = (main.core_temporal.parse_created_at(stamp), message_id)
        def matches_cursor(row):
            row_key = (main.core_temporal.parse_created_at(row.get("created_at")), row["id"])
            return row_key < cursor_key if direction == "lt" else row_key > cursor_key
        self.filters.append(matches_cursor)
        return self
    def order(self, key, desc=False): self.orders.append((key, desc)); return self
    def limit(self, count): self.limit_count = count; return self
    def range(self, start, end): self.page_range = (start, end + 1); return self

    def execute(self):
        self.db.selects.append((self.table, self.columns))
        hits = [row for row in self.db.tables.get(self.table, []) if all(f(row) for f in self.filters)]
        count = len(hits) if self.count_option == "exact" else None
        if self.head:
            return SimpleNamespace(data=[], count=count)
        for key, desc in reversed(self.orders):
            hits.sort(key=lambda row: str(row.get(key) or ""), reverse=desc)
        if self.page_range is not None:
            start, stop = self.page_range
            hits = hits[start:stop]
        if self.limit_count is not None:
            hits = hits[: self.limit_count]
        if self.columns != "*":
            hits = [{key: row.get(key) for key in self.columns.split(",")} for row in hits]
        return SimpleNamespace(data=[dict(row) for row in hits], count=count)


class Database:
    def __init__(self, count):
        self.selects = []
        self.tables = {
            "chat_sessions": [{"id": "s1", "user_id": "u1", "created_at": "2026-01-01T00:00:00Z"}],
            "chat_messages": [
                {
                    "id": f"m{i:03d}", "session_id": "s1", "role": "user" if i % 2 else "ai",
                    "text": f"message {i}", "created_at": f"2026-01-01T00:{i // 60:02d}:{i % 60:02d}Z",
                    "transition": None,
                }
                for i in range(count)
            ],
            "chat_message_feedback": [],
            "chat_message_reports": [],
        }

    def table(self, name): return Query(self, name)


def _setup(monkeypatch, count, *, mock_recovery=True):
    db = Database(count)
    monkeypatch.setattr(main, "_require_chat_storage", lambda: db)
    monkeypatch.setattr(main, "_get_supabase", lambda: db)

    async def no_recovery(*_args, **_kwargs): return None
    if mock_recovery:
        monkeypatch.setattr(main, "_memory_recovery_message", no_recovery)
    return db


def test_first_page_is_the_newest_messages_in_reading_order(monkeypatch):
    _setup(monkeypatch, 30)
    page = asyncio.run(main.get_messages("s1", "u1", limit=10))
    assert [m["id"] for m in page["messages"]] == [f"m{i:03d}" for i in range(20, 30)]
    assert page["has_more"] is True


def test_older_pages_walk_back_to_the_start(monkeypatch):
    _setup(monkeypatch, 25)
    seen: list[str] = []
    before = None
    while True:
        page = asyncio.run(main.get_messages("s1", "u1", limit=10, before=before))
        seen = [m["id"] for m in page["messages"]] + seen
        if not page["has_more"]:
            break
        before = page["messages"][0]["created_at"]
    assert seen == [f"m{i:03d}" for i in range(25)]


def test_legacy_call_keeps_the_newest_rows_when_capped(monkeypatch):
    _setup(monkeypatch, 12)
    monkeypatch.setattr(main, "CHAT_HISTORY_MAX_ROWS", 5)
    history = asyncio.run(main.get_messages("s1", "u1"))
    assert isinstance(history, list)
    assert [m["id"] for m in history] == [f"m{i:03d}" for i in range(7, 12)]


def test_keyset_paging_crosses_equal_timestamps_and_hidden_claims(monkeypatch):
    db = _setup(monkeypatch, 9)
    for row in db.tables["chat_messages"]:
        row["created_at"] = "2026-01-01T00:00:00Z"
    for i in (5, 6, 7):
        db.tables["chat_messages"][i].update(role="ai", transition={"kind": main._GENERATION_CLAIM_KIND})

    first = asyncio.run(main.get_messages("s1", "u1", page_size=3))
    assert [row["id"] for row in first["messages"]] == ["m008"]
    second = asyncio.run(main.get_messages("s1", "u1", page_size=3, history_cursor=first["next_cursor"]))
    assert [row["id"] for row in second["messages"]] == ["m003", "m004"]
    third = asyncio.run(main.get_messages("s1", "u1", page_size=3, history_cursor=second["next_cursor"]))
    assert [row["id"] for row in third["messages"]] == ["m000", "m001", "m002"]
    assert third["next_cursor"] is None


def test_keyset_page_byte_limit_keeps_all_photos_on_following_pages(monkeypatch):
    db = _setup(monkeypatch, 3)
    monkeypatch.setattr(main, "CHAT_HISTORY_PAGE_BYTES", 600)
    for index, row in enumerate(db.tables["chat_messages"]):
        row["image_base64"] = "data:image/jpeg;base64," + "ABCD" * 48 + str(index)

    cursor = None
    actual = []
    for _ in db.tables["chat_messages"]:
        page = asyncio.run(main.get_messages("s1", "u1", page_size=40, history_cursor=cursor))
        assert len(page["messages"]) == 1
        actual = page["messages"] + actual
        cursor = page["next_cursor"]
    assert cursor is None
    assert [(row["id"], row["image_base64"]) for row in actual] == [
        (row["id"], row["image_base64"]) for row in db.tables["chat_messages"]
    ]


def test_partial_first_page_keeps_only_genuine_recovery_context(monkeypatch):
    db = _setup(monkeypatch, 3, mock_recovery=False)
    db.tables["chat_messages"][1]["role"] = "ai"
    db.tables["user_memories"] = [
        {
            "user_id": "u1", "category": "child_state", "key": "orphan", "value": "A saved family detail.",
            "source_type": "chat", "source_id": "missing", "status": "active",
            "updated_at": "2026-01-02T00:00:00Z",
        },
        {
            "user_id": "u1", "category": "child_state", "key": "survived", "value": "A surviving source.",
            "source_type": "chat", "source_id": "m000", "status": "active",
            "updated_at": "2026-01-02T00:00:00Z",
        },
    ]
    first = asyncio.run(main.get_messages("s1", "u1", page_size=1))
    assert [row["id"] for row in first["messages"][1:]] == ["m002"]
    assert first["messages"][0]["transition"]["kind"] == main.MEMORY_CONTEXT
    assert [item["text"] for item in first["messages"][0]["transition"]["items"]] == ["A saved family detail."]

    db.tables["chat_messages"][0]["role"] = "user"
    first_with_older_parent = asyncio.run(main.get_messages("s1", "u1", page_size=1))
    assert [row["id"] for row in first_with_older_parent["messages"]] == ["m002"]


def _photo(color, size):
    with BytesIO() as output:
        Image.new("RGB", size, color).save(output, format="JPEG")
        return "data:image/jpeg;base64," + base64.b64encode(output.getvalue()).decode("ascii")


def test_admin_review_reads_original_chat_in_order_without_loading_photos(monkeypatch):
    db = _setup(monkeypatch, 37)
    db.tables["users"] = [{"id": "u1", "allow_history_training": True}]
    for row in db.tables["chat_messages"]:
        row["created_at"] = "2026-01-01T00:00:00Z"
    db.tables["chat_messages"][1].update(text="Original question", image_base64=_photo("red", (32, 32)))
    db.tables["chat_messages"][29].update(role="ai", transition={"kind": main._GENERATION_CLAIM_KIND})
    db.tables["chat_message_feedback"] = [
        {"user_id": "u1", "session_id": "s1", "message_id": "m002", "rating": "like"},
        {"user_id": "other", "session_id": "s1", "message_id": "m004", "rating": "dislike"},
    ]
    monkeypatch.setattr(main, "ADMIN_KEY", "synthetic-admin-key")
    client = TestClient(main.app, headers={"x-admin-key": "synthetic-admin-key"})
    path = "/admin/usage/conversations"
    listing = client.get(path, params={"user_id": "u1"})
    assert listing.status_code == 200
    assert [row["id"] for row in listing.json()["items"]] == ["s1"]
    assert "no-store" in listing.headers["cache-control"]

    selected = {"user_id": "u1", "session_id": "s1"}
    first = client.get(path, params=selected)
    assert first.status_code == 200
    page_one = first.json()
    assert page_one["items"][1]["text"] == "Original question"
    assert page_one["items"][1]["image_available"] is True
    assert page_one["items"][2]["rating"] == "like"
    assert page_one["items"][4]["rating"] is None
    next_page = client.get(path, params={**selected, "cursor": page_one["next_cursor"]})
    assert next_page.status_code == 200
    assert next_page.json()["next_cursor"] is None
    rows = page_one["items"] + next_page.json()["items"]
    assert [row["id"] for row in rows] == [f"m{i:03d}" for i in range(37) if i != 29]
    assert all("image_base64" not in columns for table, columns in db.selects if table == "chat_messages")


def test_admin_review_permissions_apply_to_text_and_photo_requests(monkeypatch):
    db = _setup(monkeypatch, 2)
    db.tables["users"] = [
        {"id": "u1", "allow_history_training": True},
        {"id": "u2", "allow_history_training": True},
    ]
    red = _photo("red", (32, 32))
    blue = _photo("blue", (64, 64))
    db.tables["chat_messages"][1]["image_base64"] = json.dumps([red, blue])
    monkeypatch.setattr(main, "ADMIN_KEY", "synthetic-admin-key")
    client = TestClient(main.app)
    key = {"x-admin-key": "synthetic-admin-key"}
    path = "/admin/usage/conversations"
    selected = {"user_id": "u1", "session_id": "s1"}
    photos = {**selected, "message_id": "m001"}
    assert client.get(path, params=selected).status_code == 403
    assert client.get(path + "/photos", params=photos).status_code == 403
    assert db.selects == []
    assert client.get(path, params={**selected, "user_id": "u2"}, headers=key).status_code == 404
    assert client.get(path + "/photos", params={**photos, "user_id": "u2"}, headers=key).status_code == 404
    assert client.get(path + "/photos", params={**photos, "message_id": "missing"}, headers=key).status_code == 404
    thumbs = client.get(path + "/photos", params=photos, headers=key)
    assert len(thumbs.json()["thumbnails"]) == 2
    assert "no-store" in thumbs.headers["cache-control"]
    original = client.get(path + "/photos", params={**photos, "index": 1}, headers=key)
    assert original.json() == {"photo": blue}
    db.tables["users"][0]["allow_history_training"] = False
    db.selects.clear()
    assert client.get(path, params=selected, headers=key).status_code == 403
    assert client.get(path + "/photos", params=photos, headers=key).status_code == 403
    assert all(table == "users" for table, _ in db.selects)


def test_admin_review_timeline_opens_latest_and_reaches_legacy_messages(monkeypatch):
    db = _setup(monkeypatch, 32)
    db.tables["users"] = [{"id": "u1", "allow_history_training": True}]
    db.tables["chat_sessions"] += [
        {"id": "old-owned", "user_id": "u1", "title": "First topic"},
        {"id": "another-parent", "user_id": "u2"},
    ]
    messages = db.tables["chat_messages"]
    messages[0]["session_id"] = "old-owned"
    messages[31]["session_id"] = "old-owned"
    messages[10]["session_id"] = "another-parent"
    db.tables["chat_message_feedback"] = [
        {"user_id": "u1", "session_id": "s1", "message_id": "m030", "rating": "dislike"},
    ]
    monkeypatch.setattr(main, "ADMIN_KEY", "synthetic-admin-key")
    client = TestClient(main.app, headers={"x-admin-key": "synthetic-admin-key"})
    params = {"user_id": "u1", "timeline": "true"}
    path = "/admin/usage/conversations"
    first = client.get(path, params=params)
    assert first.status_code == 200
    newest = first.json()
    assert [row["id"] for row in newest["items"]] == [f"m{i:03d}" for i in range(31, 0, -1) if i != 10]
    assert newest["items"][0]["session_id"] == "old-owned"
    assert newest["items"][1]["rating"] == "dislike"
    assert all("title" not in row for row in newest["items"])
    earlier = client.get(path, params={**params, "cursor": newest["next_cursor"]}).json()
    assert [row["id"] for row in earlier["items"]] == ["m000"]
    assert earlier["next_cursor"] is None


def test_admin_review_numbered_pages_count_only_visible_messages(monkeypatch):
    db = _setup(monkeypatch, 275)
    db.tables["users"] = [{"id": "u1", "allow_history_training": True}]
    db.tables["chat_sessions"].append({"id": "other", "user_id": "u2"})
    db.tables["chat_messages"][274]["session_id"] = "other"
    db.tables["chat_messages"][273].update(role="ai", transition={"kind": main._GENERATION_CLAIM_KIND})
    db.tables["chat_messages"][272]["role"] = "system"
    db.tables["chat_messages"][271]["created_at"] = "2026-01-03T00:00:00Z"
    monkeypatch.setattr(main, "ADMIN_KEY", "synthetic-admin-key")
    client = TestClient(main.app, headers={"x-admin-key": "synthetic-admin-key"})
    path = "/admin/usage/conversations"
    params = {"user_id": "u1", "timeline": "true", "page_size": 200, "snapshot": "2026-01-02T00:00:00Z"}

    first = client.get(path, params={**params, "page": 1})
    assert first.status_code == 200
    recent = first.json()
    assert (recent["total"], recent["page"], recent["page_size"]) == (271, 1, 200)
    assert recent["snapshot"] == "2026-01-02T00:00:00+00:00"
    assert [row["id"] for row in recent["items"]] == [f"m{i:03d}" for i in range(270, 70, -1)]

    earlier = client.get(path, params={**params, "page": 2}).json()
    assert (earlier["total"], earlier["page"]) == (271, 2)
    assert [row["id"] for row in earlier["items"]] == [f"m{i:03d}" for i in range(70, -1, -1)]
    assert client.get(path, params={**params, "page": 999}).json()["page"] == 2
    assert client.get(path, params={**params, "page": 1, "page_size": 201}).status_code == 422


def test_admin_review_filters_day_in_the_heatmap_timezone_for_both_paging_modes(monkeypatch):
    db = _setup(monkeypatch, 6)
    db.tables["users"] = [{"id": "u1", "allow_history_training": True}]
    # The local day includes both occurrences of 1:30 a.m. when the clock falls back.
    timestamps = [
        "2025-11-02T04:59:59Z", "2025-11-02T05:00:00Z", "2025-11-02T06:30:00Z",
        "2025-11-02T07:30:00Z", "2025-11-03T05:59:59Z", "2025-11-03T06:00:00Z",
    ]
    for row, stamp in zip(db.tables["chat_messages"], timestamps):
        row["created_at"] = stamp
    monkeypatch.setattr(main, "ADMIN_KEY", "synthetic-admin-key")
    client = TestClient(main.app, headers={"x-admin-key": "synthetic-admin-key"})
    path = "/admin/usage/conversations"
    params = {
        "user_id": "u1", "timeline": "true", "day": "2025-11-02",
        "tz": "America/Chicago", "page_size": 2,
    }
    first = client.get(path, params={**params, "page": 1, "snapshot": "2025-11-04T00:00:00Z"}).json()
    assert first["total"] == 4
    assert [row["id"] for row in first["items"]] == ["m004", "m003"]
    second = client.get(path, params={**params, "page": 2, "snapshot": first["snapshot"]}).json()
    assert [row["id"] for row in second["items"]] == ["m002", "m001"]

    current = client.get(path, params=params).json()
    assert [row["id"] for row in current["items"]] == ["m004", "m003"]
    earlier = client.get(path, params={**params, "cursor": current["next_cursor"]}).json()
    assert [row["id"] for row in earlier["items"]] == ["m002", "m001"]
    assert earlier["next_cursor"] is None
    assert client.get(path, params={**params, "tz": "invalid-zone"}).status_code == 422


def test_opt_in_history_has_all_records_links_and_annotations_without_selecting_photo_bytes(monkeypatch):
    db = _setup(monkeypatch, 50)
    rows = db.tables["chat_messages"]
    old_photo = _photo("red", (640, 480))
    new_photo = _photo("green", (480, 640))
    rows[0]["image_base64"] = old_photo
    rows[-1]["image_base64"] = json.dumps([new_photo, old_photo], separators=(",", ":"))
    rows[-2]["image_base64"] = ""
    rows[-2]["sources"] = [{"url": "https://example.com/advice"}]
    db.tables["chat_message_feedback"] = [{"user_id": "u1", "message_id": "m048", "rating": "like"}]
    db.tables["chat_message_reports"] = [{"user_id": "u1", "message_id": "m048"}]
    first = asyncio.run(main.get_messages("s1", "u1", page_size=40, defer_images=True))
    older = asyncio.run(main.get_messages("s1", "u1", page_size=40, history_cursor=first["next_cursor"], defer_images=True))
    received = older["messages"] + first["messages"]
    assert [(msg["id"], msg["text"]) for msg in received] == [(row["id"], row["text"]) for row in rows]
    assert [msg["id"] for msg in received if msg.get("image_available")] == ["m000", "m049"]
    assert not any("image_base64" in msg or "images_base64" in msg for msg in received)
    assert received[-2]["sources"] == rows[-2]["sources"]
    assert received[-2]["feedback_rating"] == "like"
    assert received[-2]["reported"] is True
    selections = [columns for table, columns in db.selects if table == "chat_messages"]
    assert selections == [main.CHAT_HISTORY_TEXT_COLUMNS, "id"] * 2
    assert older["next_cursor"] is None
    inline = asyncio.run(main.get_messages("s1", "u1", page_size=40))
    assert inline["messages"][-1]["images_base64"] == [new_photo, old_photo]
    assert len(json.dumps(first)) < len(json.dumps(inline))


def test_compact_photo_lookup_failure_returns_inline_with_same_cursor_contract(monkeypatch):
    db = _setup(monkeypatch, 41)
    stored = _photo("purple", (640, 480))
    db.tables["chat_messages"][-1]["image_base64"] = stored

    def no_metadata(*_args):
        raise RuntimeError("metadata unavailable")

    monkeypatch.setattr(Query, "neq", no_metadata)
    page = asyncio.run(main.get_messages("s1", "u1", page_size=40, defer_images=True))
    assert page["messages"][-1]["image_base64"] == stored
    assert "image_available" not in page["messages"][-1]
    assert page["next_cursor"]


def test_private_photo_routes_keep_same_order_exact_originals_and_session_boundaries(monkeypatch):
    db = _setup(monkeypatch, 3)
    photos = [_photo("green", (640, 480)), _photo("purple", (480, 640))]
    db.tables["chat_messages"][1]["image_base64"] = json.dumps(photos, separators=(",", ":"))
    db.tables["chat_messages"][2].update(session_id="s2", image_base64=photos[0])
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "u1")
    route = "/api/chat/sessions/s1/messages/m001/photos"
    with TestClient(main.app) as client:
        result = client.get(route)
        assert result.status_code == 200
        assert result.headers["cache-control"] == "private, no-store"
        assert "Authorization" in result.headers["vary"]
        for index, uri in enumerate(result.json()["thumbnails"]):
            photo = client.get(route, params={"index": index})
            assert photo.status_code == 200 and photo.json()["photo"] == photos[index]
            assert photo.headers["cache-control"] == "private, no-store"
            with Image.open(BytesIO(base64.b64decode(uri.split(",", 1)[1]))) as thumbnail:
                assert thumbnail.size == [(256, 192), (192, 256)][index]
        assert client.get(route, params={"index": 2}).status_code == 404
        assert client.get(route, params={"index": -1}).status_code == 422
        assert client.get(route.replace("m001", "m002")).status_code == 404
        monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: "u2")
        db.selects.clear()
        assert client.get(route).status_code == 404
        assert db.selects == [("chat_sessions", "*")]

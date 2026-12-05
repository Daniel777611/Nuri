import asyncio

from backend import alpha_usage


def test_alpha_usage_is_scoped_and_deduplicates_durable_actions(monkeypatch):
    calls = []

    class Store:
        def table(self, name):
            assert name == "user_feature_events"
            return self

        def upsert(self, row, *, on_conflict, ignore_duplicates):
            calls.append(row)
            assert on_conflict == "user_id,client_event_id" and ignore_duplicates
            return self

        def execute(self):
            return None

    monkeypatch.setattr(alpha_usage.runtime, "get_supabase", Store)
    monkeypatch.setattr(alpha_usage.runtime, "alpha_features_available", lambda: False)
    asyncio.run(alpha_usage.record("test-account", "alpha_live_voice", event_key="call"))
    assert calls == []

    monkeypatch.setattr(alpha_usage.runtime, "alpha_features_available", lambda: True)
    for _ in range(2):
        asyncio.run(alpha_usage.record_attachment("test-account", "turn", {"kind": "chat_media", "items": ["private"]}))
    assert calls[0] == calls[1]
    assert calls[0]["feature"] == "alpha_chat_media"
    assert set(calls[0]) == {"user_id", "feature", "action", "client_event_id"}

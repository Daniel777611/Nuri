"""Check the effective consent source across a cold start or storage error."""
import asyncio
from types import SimpleNamespace

import pytest

from backend import memstore, stores


def read(monkeypatch, settings, users=None):
    reads = []

    class Query:
        def table(self, table):
            self.name = table
            reads.append(table)
            return self

        def select(self, fields):
            if self.name == "users":
                assert set(fields.split(",")) == {"id", "allow_history_training", "daily_push"}
            return self

        def eq(self, field, value):
            assert (field, value) == (("id", "test") if self.name == "users" else
                                      ("key", stores.privacy_storage_key("test")))
            return self

        def limit(self, n):
            assert n == 1
            return self

        def execute(self):
            rows = users if self.name == "users" else settings
            if rows is None:
                raise RuntimeError("unavailable")
            return SimpleNamespace(data=rows)

    monkeypatch.setattr(stores.runtime, "get_supabase", Query)
    monkeypatch.setattr(memstore, "privacy", {"test": dict(stores.DEFAULT_PRIVACY)})
    return asyncio.run(stores.get_privacy("test", fail_closed=True)), reads


@pytest.mark.parametrize("training,push", [(False, False), (True, False), (False, True)])
def test_old_choices_read_only_when_no_new_row(monkeypatch, training, push):
    old = {"id": "test", "allow_history_training": training, "daily_push": push}
    result, reads = read(monkeypatch, [], [old])
    assert reads == ["app_settings", "users"]
    assert stores.PRIVACY_STORAGE_UNAVAILABLE not in result
    assert result["allow_history_training"] is training
    assert result["daily_push"] is push
    assert not result["anonymous_community_share"]


@pytest.mark.parametrize("choice", [True, False])
def test_saved_preference_is_authoritative(monkeypatch, choice):
    result, reads = read(monkeypatch, [{"value": {"allow_history_training": choice}}])
    assert reads == ["app_settings"]
    assert result["allow_history_training"] is choice
    assert stores.PRIVACY_STORAGE_UNAVAILABLE not in result


@pytest.mark.parametrize("setting", [None, [{"value": "{}"}], [{"value": "{"}],
                                      [{"value": {"allow_history_training": "false"}}]])
def test_corrupt_setting_never_uses_stale_consent(monkeypatch, setting):
    result, reads = read(monkeypatch, setting)
    assert reads == ["app_settings"]
    assert result[stores.PRIVACY_STORAGE_UNAVAILABLE] and not result["allow_history_training"]
    assert not result["daily_push"]


@pytest.mark.parametrize("users", [
    None, [], [{"id": "other", "allow_history_training": True, "daily_push": True}],
    [{"id": "test", "allow_history_training": "true", "daily_push": False}],
])
def test_no_legacy_proof_fails_closed(monkeypatch, users):
    result, _ = read(monkeypatch, [], users)
    assert result[stores.PRIVACY_STORAGE_UNAVAILABLE] and not result["allow_history_training"]
    assert not result["daily_push"]

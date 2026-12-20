import io
import json
from types import SimpleNamespace
from uuid import uuid4

import pytest
from docx import Document
from fastapi.testclient import TestClient
from openpyxl import load_workbook

from backend import family_plans as plans, main
from backend.tests.test_chat_message_feedback import Database, Query

PATH = "/api/family-plans"
SAMPLE = {"title": "本周交接表", "columns": ["日期", "负责人"],
          "rows": [["周一", "妈妈"], ["周三", "奶奶"]], "notes": ["交接时确认"]}
SOURCE = {"session_id": "s1", "message_id": "a1"}


class PlanQuery(Query):
    def insert(self, record):
        self.inserting = record
        return self

    def delete(self):
        self.removing = True
        return self

    def execute(self):
        table = self.db.tables.setdefault(plans.TABLE, [])
        if hasattr(self, "inserting"):
            table.append({**self.inserting, "updated_at": f"2026-12-19T00:00:{len(table):02}Z"})
        if self.table == plans.LATEST:
            self.db.tables[self.table] = list({(r["user_id"], r["id"]): r for r in table}.values())
        rows = super().execute().data
        if getattr(self, "removing", False):
            table[:] = [r for r in table if r not in rows]
        return SimpleNamespace(data=[{k: v for k, v in row.items() if k in plans.FIELDS.split(",")}
                                     for row in rows])


@pytest.fixture
def api(monkeypatch):
    db = Database()
    orig = db.table
    db.table = lambda name: PlanQuery(db, name) if name in (plans.TABLE, plans.LATEST) else orig(name)
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    monkeypatch.setattr(plans.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(plans.quota, "enforced", lambda: False)
    model_calls = []

    async def generate(**params):
        model_calls.append(params)
        return SimpleNamespace(choices=[SimpleNamespace(finish_reason="stop", message=SimpleNamespace(
            content=json.dumps(db.generated)))])

    async def no_log(*args, **kwargs):
        pass

    monkeypatch.setattr(plans.runtime, "aoai", SimpleNamespace(
        chat=SimpleNamespace(completions=SimpleNamespace(create=generate))))
    monkeypatch.setattr(plans.llm_usage, "arecord", no_log)
    db.generated = {"plans": [SAMPLE], "clarification": ""}
    user = ["u1"]
    monkeypatch.setitem(main.app.dependency_overrides, main._req_uid, lambda: user[0])
    return TestClient(main.app), db, user, model_calls


def test_draft_variants_and_only_the_changed_cell(api):
    client, db, _, calls = api
    db.generated["plans"].append({**SAMPLE, "rows": [["周末", "爸爸"]]})
    response = client.post(PATH + "/drafts", json={**SOURCE, "variants": 2})
    assert response.status_code == 200, response.text
    assert response.json()["plans"] == db.generated["plans"]
    assert "help" not in calls[0]["messages"][-1]["content"]  # no unrelated user message
    assert calls[0]["store"] is False
    db.generated = {"edits": [{"row": 1, "column": 1, "value": "爸爸"}], "clarification": ""}
    body = {**SOURCE, "instruction": "星期三换成爸爸", "base": SAMPLE}
    result = client.post(PATH + "/drafts", json=body).json()["plans"][0]
    assert result == {**SAMPLE, "rows": [["周一", "妈妈"], ["周三", "爸爸"]]}
    assert client.get(PATH).json()["plans"] == []
    db.generated["edits"][0]["row"] = -1
    assert client.post(PATH + "/drafts", json=body).status_code == 502


def test_private_library_idempotency_conflicts_and_exports(api):
    client, db, user, _ = api
    create = {"plan": SAMPLE, "request_id": str(uuid4())}
    first = client.post(PATH, json=create).json()
    assert first["version"] == 1 and first["plan"] == SAMPLE
    assert client.post(PATH, json=create).json() == first
    url = f"{PATH}/{first['id']}"
    changed = {**SAMPLE, "rows": [["周一", "=1+1"], ["周三", "爸爸"]]}
    save = {"plan": changed, "request_id": str(uuid4()), "id": first["id"], "version": 1}
    latest = client.post(PATH, json=save).json()
    assert latest["version"] == 2
    assert client.get(PATH).json() == {"plans": [latest]}
    assert client.post(PATH, json=save).json() == latest
    for invalid in ({**save, "request_id": str(uuid4())}, {**save, "plan": SAMPLE}):
        assert client.post(PATH, json=invalid).status_code == 409
    assert len(db.tables[plans.TABLE]) == 2
    doc = client.get(url + "/export?format=docx&version=1")
    assert doc.status_code == 200 and "no-store" in doc.headers["cache-control"]
    assert Document(io.BytesIO(doc.content)).tables[0].cell(2, 1).text == "奶奶"
    excel = client.get(url + "/export?format=xlsx")
    book = load_workbook(io.BytesIO(excel.content))
    assert book.active["B4"].value == "爸爸"
    assert book.active["B3"].value == "=1+1" and book.active["B3"].data_type == "s"
    assert book.active.freeze_panes == "A3"
    user[0] = "another"
    assert client.get(PATH).json() == {"plans": []}
    assert client.get(url + "/export?format=xlsx").status_code == 404
    assert client.post(PATH, json=save).status_code == 404
    assert client.delete(url).status_code == 204
    assert len(db.tables[plans.TABLE]) == 2
    user[0] = "u1"
    assert client.delete(url).status_code == 204
    assert not db.tables[plans.TABLE]


def test_no_provider_for_invalid_unsafe_or_foreign_messages(api, monkeypatch):
    client, db, user, calls = api
    for fields, code in [({"variants": 4}, 422), ({"message_id": "q1"}, 404),
                         ({"instruction": "帮我写遗书"}, 422), ({"base": SAMPLE}, 422)]:
        assert client.post(PATH + "/drafts", json={**SOURCE, **fields}).status_code == code
    private = "SECRET_FAMILY_NOTE"
    bad = {"request_id": str(uuid4()), "plan": {**SAMPLE, "rows": [[private]]}}
    rejected = client.post(PATH, json=bad)
    assert rejected.status_code == 422 and private not in rejected.text
    db.tables["chat_messages"][1]["transition"] = {"kind": main._GENERATION_CLAIM_KIND}
    assert client.post(PATH + "/drafts", json=SOURCE).status_code == 404
    db.tables["chat_messages"][1]["transition"] = None
    user[0] = "another"
    assert client.post(PATH + "/drafts", json=SOURCE).status_code == 404
    monkeypatch.setattr(plans.runtime, "alpha_features_available", lambda: False)
    assert client.get(PATH).status_code == 404
    assert not calls


def test_plans_need_authentication_and_exact_alpha_database(monkeypatch):
    monkeypatch.setenv("NURI_ALPHA_FEATURES", "1")
    monkeypatch.setattr(plans.runtime, "SUPABASE_SERVICE_ROLE_KEY", "synthetic")
    monkeypatch.setattr(plans.runtime, "SUPABASE_URL", "https://unrelated.supabase.co")
    client = TestClient(main.app)
    assert client.get(PATH).status_code == 404
    monkeypatch.setattr(plans.runtime, "SUPABASE_URL", "https://kyxnnrmyzmdutqylsxpw.supabase.co")
    for request in (client.get(PATH), client.post(PATH + "/drafts", json=SOURCE),
                    client.post(PATH, json={"plan": SAMPLE, "request_id": str(uuid4())}),
                    client.get(f"{PATH}/{uuid4()}/export?format=docx"),
                    client.delete(f"{PATH}/{uuid4()}")):
        assert request.status_code == 401
        assert "no-store" in request.headers["cache-control"]


def test_failure_does_not_show_fake_success(api, monkeypatch):
    client, db, _, _ = api
    db.generated = {"plans": [], "clarification": "要安排哪几天？"}
    response = client.post(PATH + "/drafts", json=SOURCE)
    assert response.status_code == 422 and "哪几天" in response.text
    db.generated = {"plans": [SAMPLE, SAMPLE], "clarification": ""}
    assert client.post(PATH + "/drafts", json={**SOURCE, "variants": 2}).status_code == 502
    monkeypatch.setattr(db, "table", lambda _: None)
    failed = client.post(PATH, json={"request_id": str(uuid4()), "plan": SAMPLE})
    assert failed.status_code == 503


@pytest.mark.parametrize("code,expected", [
    ("credit_balance_exhausted", "credit_balance_exhausted"),
    ("rate_limit_exceeded", "rate_limit_exceeded"),
    ("secret-value", "provider_error"),
])
def test_plan_failure_is_safe_and_diagnosable(api, monkeypatch, code, expected):
    client, _, _, _ = api
    logged = []

    async def unavailable(**kwargs):
        exc = RuntimeError("secret-value")
        exc.code = code
        raise exc

    async def observe(*args, **kwargs):
        logged.append(kwargs)

    monkeypatch.setattr(plans.runtime.aoai.chat.completions, "create", unavailable)
    monkeypatch.setattr(plans.llm_usage, "arecord", observe)
    response = client.post(PATH + "/drafts", json=SOURCE)
    assert response.status_code == 503
    assert len(logged) == 1 and logged[0]["status"] == "error"
    assert logged[0]["error"] == expected
    assert "secret-value" not in response.text + str(logged)
    assert client.get(PATH).json()["plans"] == []


def test_do_not_build_plans_from_an_old_outage_message(api):
    client, db, _, calls = api
    db.tables["chat_messages"][1]["text"] = plans.dialogue_reply.fallback_reply([])["text"]
    response = client.post(PATH + "/drafts", json=SOURCE)
    assert response.status_code == 422
    assert not calls

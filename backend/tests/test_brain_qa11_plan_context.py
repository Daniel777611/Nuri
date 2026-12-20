"""International Alpha — local only. Chat and plan providers are both stubs."""
from copy import deepcopy
import json
from types import SimpleNamespace

from fastapi.testclient import TestClient
import pytest

from backend import family_plans as plans, main
from backend.tests.test_brain_qa2_failure import env
from backend.tests.test_brain_qa8_snapshots import _create, _next, _read_file
from backend.tests.test_brain_qa9_reconnect import SID, answer, post
from backend.tests.test_chat_message_feedback import Query
from backend.tests.test_family_plans import PATH, SAMPLE, SOURCE, api

KIDS = [
    dict(id="kid-a", nickname="桐桐", birth_date="2023-07-01", notes="private-note-A",
         gender="unknown", allergies=["synthetic-A"]),
    dict(id="kid-b", nickname="豆豆", birth_date="2025-01-01", notes="private-note-B",
         gender="unknown", allergies=[]),
]
ASK = {"text": "帮桐桐安排周末的交接", "client_message_id": "qa11-child-a"}
DRAFT = PATH + "/drafts"


def _expect_changed(response):
    assert response.status_code == 409, response.text
    assert response.json()["detail"]["code"] == "plan_source_changed"
    assert response.json()["detail"]["retryable"] is False
    assert "no-store" in response.headers["cache-control"]
    assert all(token not in response.text for token in ("桐桐", "豆豆", "private-note", "synthetic-A"))


@pytest.fixture
def source(api):
    client, db, user, calls = api
    db.tables["children"] = [dict(deepcopy(k), user_id=user[0]) for k in KIDS]
    db.tables["children"].append(dict(deepcopy(KIDS[0]), id="foreign", user_id="elsewhere"))
    ai = db.tables["chat_messages"][1]
    ai["text"] = "桐桐的安排：周一妈妈，周三奶奶。"
    stamp = plans.source_stamp(user[0], db.tables["children"][:2], [], ASK["text"], ai["text"])
    ai["transition"] = {main._GENERATION_OWNER_KEY: {"metadata": {"plan_context": stamp}}}
    return api


@pytest.mark.parametrize("change", ["birth_date", "notes", "allergies", "nickname", "id", "removed"])
@pytest.mark.parametrize("edit", [False, True])
def test_changed_target_needs_fresh_reply_before_generation(source, change, edit):
    client, db, _, calls = source
    kids = db.tables["children"]
    if change == "removed":
        del kids[0]
    else:
        kids[0][change] = ["new"] if change == "allergies" else "changed"
    request = dict(SOURCE, base=SAMPLE, instruction="星期三换成爸爸") if edit else SOURCE
    _expect_changed(client.post(DRAFT, json=request))
    assert not calls and not db.tables.get(plans.TABLE)


def test_sibling_order_unrelated_edits_and_other_accounts_are_not_plan_inputs(source):
    client, db, _, calls = source
    kids = db.tables["children"]
    kids[1]["notes"] = "unrelated"
    kids[2]["nickname"] = "桐桐"
    kids.reverse()
    result = client.post(DRAFT, json=SOURCE)
    assert result.status_code == 200 and result.json()["plans"] == [SAMPLE]
    payload = calls[0]["messages"][-1]["content"]
    assert all(k not in payload for k in ("kid-a", "private-note", "synthetic-A", "豆豆", "unrelated", "plan_context"))
    assert not db.tables.get(plans.TABLE)


@pytest.mark.parametrize("where", ["instruction", "base", "result"])
def test_explicit_sibling_swap_is_never_an_edit_of_this_reply(source, where):
    client, db, _, calls = source
    request = dict(SOURCE)
    if where == "instruction":
        request["instruction"] = "给豆豆改成一份交接表"
    elif where == "base":
        request.update(base={**SAMPLE, "title": "豆豆的交接表"}, instruction="星期三换成爸爸")
    else:
        db.generated["plans"] = [{**SAMPLE, "title": "豆豆的交接表"}]
    _expect_changed(client.post(DRAFT, json=request))
    assert len(calls) == (1 if where == "result" else 0)


@pytest.mark.parametrize("change", ["profile", "answer", "session", "message"])
def test_stale_during_drafting_is_discarded(api, monkeypatch, change):
    client, db, _, calls = api
    completions = plans.runtime.aoai.chat.completions
    provider = completions.create

    async def change_during_generation(**kw):
        response = await provider(**kw)
        if change == "profile":
            db.tables["children"] = [dict(KIDS[0], user_id="u1")]
        elif change == "answer":
            db.tables["chat_messages"][1]["text"] = "replacement"
        elif change == "session":
            db.tables["chat_sessions"].clear()
        else:
            db.tables["chat_messages"].clear()
        return response

    monkeypatch.setattr(completions, "create", change_during_generation)
    result = client.post(DRAFT, json=SOURCE)
    if change in {"session", "message"}:
        assert result.status_code == 404
    else:
        _expect_changed(result)
    assert len(calls) == 1 and not db.tables.get(plans.TABLE)


def test_legacy_answer_with_no_profile_proof_does_not_guess(api):
    client, db, _, calls = api
    db.tables["children"] = [dict(KIDS[0], user_id="u1")]
    db.tables["chat_messages"][1]["text"] = "桐桐的安排：周一妈妈，周三奶奶。"
    _expect_changed(client.post(DRAFT, json=SOURCE))
    assert not calls


@pytest.mark.parametrize("question", [ASK["text"], "帮他安排交接"])
def test_source_answer_cannot_silently_pick_a_different_sibling(source, question):
    client, db, _, calls = source
    ai = db.tables["chat_messages"][1]
    ai["text"] = "豆豆的交接安排如下。"
    ai["transition"][main._GENERATION_OWNER_KEY]["metadata"]["plan_context"] = plans.source_stamp(
        "u1", KIDS, [], question, ai["text"])
    _expect_changed(client.post(DRAFT, json=SOURCE))
    assert not calls


def test_family_request_remains_possible_and_order_independent(source):
    client, db, _, calls = source
    ai = db.tables["chat_messages"][1]
    ai["text"] = "桐桐和豆豆的周末交接。"
    ai["transition"][main._GENERATION_OWNER_KEY]["metadata"]["plan_context"] = plans.source_stamp(
        "u1", KIDS, [], "安排桐桐和豆豆的周末交接", ai["text"])
    db.tables["children"].reverse()
    assert client.post(DRAFT, json=SOURCE).status_code == 200
    db.tables["children"][1]["birth_date"] = "2025-02-07"
    _expect_changed(client.post(DRAFT, json=SOURCE))
    assert len(calls) == 1


@pytest.mark.parametrize("stage", ["before", "after"])
def test_profile_storage_error_does_not_disable_verification(source, monkeypatch, stage):
    client, db, _, calls = source
    table = db.table

    def checked_table(name):
        if name == "children" and (stage == "before" or calls):
            raise RuntimeError("synthetic-internal")
        return table(name)

    monkeypatch.setattr(db, "table", checked_table)
    result = client.post(DRAFT, json=SOURCE)
    assert result.status_code == 503 and "synthetic-internal" not in result.text
    assert len(calls) == (stage == "after")
    assert not db.tables.get(plans.TABLE)


@pytest.mark.parametrize("first_stream", [True, False])
def test_sse_and_blocking_replay_never_rebind_a_profile(env, monkeypatch, first_stream):
    provider, sb, effects = env
    provider.failure = None
    kids = deepcopy(KIDS)

    async def profile(_uid, **kwargs):
        return {}, deepcopy(kids)

    monkeypatch.setattr(main.core_family_store, "load_profile", profile)
    monkeypatch.setattr(plans.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(plans.quota, "enforced", lambda: False)
    table = sb.table
    db = SimpleNamespace(tables={"children": [dict(row, user_id="parent-1") for row in kids]})
    monkeypatch.setattr(sb, "table", lambda name: Query(db, name) if name == "children" else table(name))

    async def no_draft(*args, **kwargs):
        pytest.fail("must not draft from a replayed answer after a profile correction")

    monkeypatch.setattr(plans, "_draft", no_draft)
    with TestClient(main.app) as client:
        first = answer(post(client, ASK, first_stream), first_stream)
        raw = next(m for m in sb.message_inserts if m["role"] == "ai")
        old = raw["transition"][main._GENERATION_OWNER_KEY]["metadata"]["plan_context"]
        assert old == plans.source_stamp("parent-1", kids, [], ASK["text"], raw["text"])
        kids[0]["allergies"].append("new")
        assert plans.source_stamp("parent-1", kids, [], ASK["text"], raw["text"]) != old
        again = answer(post(client, ASK, not first_stream), not first_stream)
        _expect_changed(client.post(DRAFT, json={"session_id": SID, "message_id": again["ai_messages"][0]["id"]}))
    assert again["replayed"] and first["ai_messages"] == again["ai_messages"]
    assert provider.calls == effects["memory"] == 1
    assert raw["transition"][main._GENERATION_OWNER_KEY]["metadata"]["plan_context"] == old
    public = json.dumps([first, again, main._visible_chat_messages(sb.message_inserts)])
    assert "plan_context" not in public and "private-note" not in public and old not in public


def test_fresh_reply_after_correction_does_not_rewrite_saved_revisions(source):
    client, db, user, calls = source
    original = client.post(DRAFT, json=SOURCE).json()["plans"][0]
    v1 = _create(client, original)
    db.tables["children"][0]["notes"] = "new"
    _expect_changed(client.post(DRAFT, json={**SOURCE, "base": original, "instruction": "星期三换成爸爸"}))
    ai = deepcopy(db.tables["chat_messages"][1])
    ai.update(id="a2", text="桐桐的安排：周一妈妈，周三爸爸。")
    ai["transition"][main._GENERATION_OWNER_KEY]["metadata"]["plan_context"] = plans.source_stamp(
        user[0], db.tables["children"][:2], [], ASK["text"], ai["text"])
    db.tables["chat_messages"].append(ai)
    revised = {**SAMPLE, "rows": [["周一", "妈妈"], ["周三", "爸爸"]]}
    db.generated["plans"] = [revised]
    revised_draft = client.post(DRAFT, json=dict(SOURCE, message_id="a2")).json()["plans"][0]
    save = _next(v1, revised_draft)
    v2 = client.post(PATH, json=save).json()
    assert v2["version"] == 2 and client.post(PATH, json=save).json() == v2
    assert len(calls) == 2 and len(db.tables[plans.TABLE]) == 2
    for version in (v1, v2):
        for fmt in ("docx", "xlsx"):
            file = client.get(f"{PATH}/{v1['id']}/export", params={"format": fmt, "version": version["version"]})
            assert file.status_code == 200
            assert _read_file(file.content, fmt, version["version"]) == version["plan"]
    user[0] = "elsewhere"
    assert client.get(f"{PATH}/{v1['id']}/export?format=xlsx&version=1").status_code == 404
    assert client.post(DRAFT, json=SOURCE).status_code == 404
    assert len(calls) == 2

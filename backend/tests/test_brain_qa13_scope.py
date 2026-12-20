"""Synthetic only: a family plan must not invent a sibling during conversion or replay."""
from copy import deepcopy
from types import SimpleNamespace

from fastapi.testclient import TestClient
import pytest

from backend import family_plans as plans, main
from backend.tests.test_brain_qa2_failure import env
from backend.tests.test_brain_qa9_reconnect import SID, answer, post
from backend.tests.test_brain_qa11_plan_context import DRAFT, KIDS, _expect_changed
from backend.tests.test_chat_message_feedback import Query
from backend.tests.test_family_plans import SAMPLE, SOURCE, api

KIDS3 = KIDS + [dict(KIDS[0], id="kid-c", nickname="米米")]


def bind(api, question, reply, *, kids=KIDS3):
    _, db, user, _ = api
    db.tables["children"] = [dict(k, user_id=user[0]) for k in kids]
    ai = db.tables["chat_messages"][1]
    ai["text"] = reply
    stamp = plans.source_stamp(user[0], kids, [], question, reply)
    ai["transition"] = {main._GENERATION_OWNER_KEY: {"metadata": {"plan_context": stamp}}}
    return stamp


@pytest.mark.parametrize("question", [
    "不是桐桐。", "那他呢？", "帮我做一份交接表。", "这次不是桐桐和豆豆。",
    "安排米米和豆豆的周末。",
])
@pytest.mark.parametrize("where", ["answer", "instruction", "base", "result"])
def test_conversion_never_adds_an_unconfirmed_sibling(api, question, where):
    client, db, _, calls = api
    name = "桐桐的交接表"
    bind(api, question, name if where == "answer" else "周一妈妈，周三奶奶。")
    body = dict(SOURCE)
    if where == "instruction":
        body["instruction"] = name
    elif where == "base":
        body.update(base={**SAMPLE, "notes": [name]}, instruction="周三换成爸爸")
    elif where == "result":
        db.generated["plans"] = [{**SAMPLE, "title": name}]
    _expect_changed(client.post(DRAFT, json=body))
    assert len(calls) == (1 if where == "result" else 0)
    assert not db.tables.get(plans.TABLE)


@pytest.mark.parametrize("question,reply", [
    ("那他呢？", "可以先记录谁负责接送。"),
    ("帮我把资料整理一下。", "每周一、三交接。"),
    ("安排米米和豆豆的周末。", "米米和豆豆的安排：周一妈妈，周三奶奶。"),
    ("不是桐桐，是豆豆。", "豆豆的安排：周一妈妈，周三奶奶。"),
])
def test_generic_or_confirmed_source_can_still_be_converted(api, question, reply):
    client, db, _, calls = api
    bind(api, question, reply)
    db.tables["children"].reverse()
    assert client.post(DRAFT, json=SOURCE).status_code == 200
    assert len(calls) == 1


@pytest.mark.parametrize("where", ["source", "instruction", "result"])
def test_named_group_receipt_does_not_expand_to_third_sibling(api, where):
    client, db, _, calls = api
    bind(api, "给桐桐和豆豆做交接表。", "桐桐和豆豆的交接：周一妈妈，周三奶奶。")
    body = dict(SOURCE)
    if where == "source":
        db.tables["chat_messages"][1]["text"] = "桐桐和米米的安排。"
    elif where == "instruction":
        body["instruction"] = "添加米米"
    else:
        db.generated["plans"] = [{**SAMPLE, "notes": ["加上米米"]}]
    _expect_changed(client.post(DRAFT, json=body))
    assert len(calls) == (1 if where == "result" else 0)


def test_group_stamp_distinguishes_duplicate_names_from_shared_work(api):
    client, _, _, calls = api
    twins = [dict(k, nickname="米米") for k in KIDS]
    bind(api, "给米米安排周末。", "米米的交接安排。", kids=twins)
    _expect_changed(client.post(DRAFT, json=SOURCE))
    assert not calls


def test_old_family_only_receipts_allow_generic_material_not_retargeting(api):
    client, db, uid, calls = api
    bind(api, "请整理记录。", "交接事项：周一妈妈，周三奶奶。")
    meta = db.tables["chat_messages"][1]["transition"][main._GENERATION_OWNER_KEY]["metadata"]
    meta["plan_context"] = plans._stamp(uid[0], "family", KIDS3)
    assert client.post(DRAFT, json=SOURCE).status_code == 200
    _expect_changed(client.post(DRAFT, json=dict(SOURCE, instruction="给桐桐")))
    assert len(calls) == 1


def test_long_name_alone_does_not_make_another_sibling_a_plan_subject(api):
    client, _, _, calls = api
    kids = [dict(KIDS[0], nickname="米米"), dict(KIDS[1], nickname="小米米")]
    bind(api, "给小米米安排周末。", "小米米的安排。", kids=kids)
    assert client.post(DRAFT, json=SOURCE).status_code == 200
    _expect_changed(client.post(DRAFT, json=dict(SOURCE, instruction="改给米米")))
    assert len(calls) == 1


@pytest.mark.parametrize("first_stream", [False, True])
def test_second_client_does_not_retarget_an_earlier_unnamed_reply(env, monkeypatch, first_stream):
    provider, sb, effects = env
    provider.failure = None
    kids = deepcopy(KIDS)

    async def profile(_uid, **kwargs):
        return {}, deepcopy(kids)

    async def no_draft(*args, **kwargs):
        pytest.fail("an unresolved source cannot authorize a later named plan")

    monkeypatch.setattr(main.core_family_store, "load_profile", profile)
    monkeypatch.setattr(plans.runtime, "alpha_features_available", lambda: True)
    monkeypatch.setattr(plans.quota, "enforced", lambda: False)
    monkeypatch.setattr(plans, "_draft", no_draft)
    table = sb.table
    db = SimpleNamespace(tables={"children": [dict(row, user_id="parent-1") for row in kids]})
    monkeypatch.setattr(sb, "table", lambda name: Query(db, name) if name == "children" else table(name))
    old = {"text": "怎么给他安排？", "client_message_id": "qa13-unknown"}
    new = {"text": "不是桐桐是豆豆", "client_message_id": "qa13-switch"}
    with TestClient(main.app) as first, TestClient(main.app) as second:
        original = answer(post(first, old, first_stream), first_stream)
        fresh = answer(post(second, new, not first_stream), not first_stream)
        again = answer(post(second, old, not first_stream), not first_stream)
        assert again["replayed"] and again["ai_messages"] == original["ai_messages"]
        assert provider.calls == effects["memory"] == 2
        for turn in (again, fresh):
            request = {"session_id": SID, "message_id": turn["ai_messages"][0]["id"],
                       "instruction": "给桐桐的交接表"}
            _expect_changed(second.post(DRAFT, json=request))

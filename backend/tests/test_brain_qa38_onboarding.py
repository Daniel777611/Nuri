"""Alpha onboarding: persistence receipts and the actual direct reply envelope."""
import asyncio
from datetime import date
from types import SimpleNamespace

import pytest
from fastapi import HTTPException

from backend import main
from backend.nuri_core import brain_v2, dialogue_reply, family, family_store
from backend.nuri_core.orchestrator import run_turn_context
from backend.tests.test_nuri_core import _ports, _route_turn, _async
from backend.tests.test_community import env

KIDS = [
    dict(id="c1", nickname="豆豆", birth_date="2025-10-10", gender="boy", notes="仅针对甲的说明"),
    dict(id="c2", nickname="星星", birth_date="2024-02-01", gender="girl", allergies=["芒果"]),
]


def _prompt(monkeypatch, question, kids, *, inventory=True):
    family.clear_cache()
    monkeypatch.setattr(main.runtime, "direct_replies", lambda: True)
    ports = _ports(
        settings={"profile_inventory": inventory},
        profile_ctx=lambda p, c: family_store.profile_ctx(p, c, on=date(2026, 12, 22)),
        memory_context=_async(""), follow_up_context=_async(""),
    )
    bundle = asyncio.run(run_turn_context(
        history=[], user_text=question, uid="test-parent", session_id="test-session",
        context_hints=dict(children=kids, city="甲城", parent_role="mom", content_frequency="weekly"),
        route_turn=_route_turn, ports=ports,
    ))
    system, window = main._plan_prompt(bundle)
    messages, _ = dialogue_reply.nuri_messages(
        [{"role": "user", "text": question}], system_prompt=system, history_window=window,
    )
    return str(messages)


@pytest.mark.parametrize("question", [
    "你对我们家了解多少？", "你对我家宝宝了解多少", "你知道我家几个孩子吗？",
    "我有几个孩子？", "我的孩子们分别多大了？", "你对我的家庭知道多少？",
    "What do you remember about my family?", "我家小孩几个月了？",
])
def test_direct_reply_roster_is_complete_but_not_a_combined_care_profile(monkeypatch, question):
    prompt = _prompt(monkeypatch, question, KIDS)
    for value in ("豆豆", "星星", "2025-10-10", "14个月", "2 份孩子档案", "甲城", "每周一次"):
        assert value in prompt
    for value in ("仅针对甲的说明", "芒果", "资料暂不带入", "指的是哪位孩子"):
        assert value not in prompt


@pytest.mark.parametrize("question", ["我家孩子吃什么？", "我朋友的孩子几个月了？", "他能吃这个吗？"])
def test_specific_care_or_outsider_is_not_a_request_for_all_profiles(monkeypatch, question):
    prompt = _prompt(monkeypatch, question, KIDS)
    assert not brain_v2.asks_for_family_profile(question)
    assert "豆豆" not in prompt and "星星" not in prompt


def test_empty_or_scoped_out_are_not_the_same(monkeypatch):
    q = "你对我们家了解多少？"
    prompt = _prompt(monkeypatch, q, [])
    assert "添加孩子" in prompt and "不代表家里没有孩子" in prompt
    assert "旧版默认值" in prompt
    assert "添加孩子" not in _prompt(monkeypatch, "今天吃什么？", KIDS)
    assert "添加孩子" not in _prompt(monkeypatch, q, [], inventory=False)
    assert "2 份孩子档案" not in _prompt(monkeypatch, q, KIDS, inventory=False)


@pytest.mark.parametrize("code,label", [("empathy", "先被理解"), ("solution", "具体选择"), ("both", "也希望一起想办法")])
def test_current_settings_codes_reach_memory_and_chat(code, label):
    parent = {"help_preference": code}
    assert label in family_store.profile_ctx(parent)
    assert label in family_store.profile_memories(parent, [])[0]["text"]


def test_live_memory_is_not_a_new_chat_claim_or_delete_target():
    rows = family_store.profile_memories(dict(
        nickname="新家长", parent_role="dad", city="甲城", hobbies="散步", concern_other="喜欢聊天",
        help_preference="actionable", info_source="expert", content_frequency="weekly",
        top_concerns=["food", "other"], email="not-in-memory", hashed_password="secret",
    ), KIDS)
    assert [r["id"] for r in rows] == ["profile:parent", "profile:child:c1", "profile:child:c2"]
    assert all(r["source"] == "onboarding" and not r["deletable"] for r in rows)
    for value in ("新家长", "爸爸", "甲城", "散步", "喜欢聊天", "饮食", "可执行", "专家", "每周一次",
                  "豆豆", "男孩", "芒果", "仅针对甲的说明"):
        assert value in str(rows)
    for value in ("secret", "not-in-memory", "资料使用规则", "当前年龄"):
        assert value not in str(rows)
    with pytest.raises(HTTPException) as exc:
        asyncio.run(main.forget_memory("profile:child:c1", uid="u"))
    assert exc.value.status_code == 409


class Users:
    def __init__(self, fail):
        self.writes = []
        self.fail = fail

    def table(self, name):
        assert name == "users"
        return self

    def select(self, cols): return self

    def eq(self, key, value):
        assert key == "id" and value == "u"
        return self

    def update(self, values):
        self.writes.append(values)
        return self

    def execute(self):
        if self.writes and self.fail:
            return SimpleNamespace(data=[])
        return SimpleNamespace(data=[dict(id="u", **(self.writes or [{}])[-1])])


@pytest.mark.parametrize("ids,status", [
    (None, 200), ([], 200), (["c1"], 200), (["c1", "c2"], 200),
    (["c1", "outside"], 409), (["c1", "c1"], 422), ([" "], 422),
])
def test_finish_validates_own_children_without_persisting_receipt(monkeypatch, ids, status):
    db = Users(False)

    async def children(uid):
        assert uid == "u"
        return KIDS

    monkeypatch.setattr(main, "list_children", children)
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    body = main.UserUpdate(onboarding_completed=True, onboarding_child_ids=ids, parent_role="dad")
    if status == 200:
        saved = asyncio.run(main.update_me(body, uid="u"))
        assert saved["onboarding_completed"] and saved["parent_role"] == "dad"
        assert db.writes == [{"parent_role": "dad", "onboarding_completed": True}]
    else:
        with pytest.raises(HTTPException) as exc:
            asyncio.run(main.update_me(body, uid="u"))
        assert exc.value.status_code == status
        assert db.writes == []


def test_missing_parent_save_response_is_not_a_success(monkeypatch):
    db = Users(True)
    monkeypatch.setattr(main, "_get_supabase", lambda: db)
    with pytest.raises(HTTPException) as exc:
        asyncio.run(main.update_me(main.UserUpdate(onboarding_completed=True), uid="u"))
    assert exc.value.status_code == 503


def test_signed_in_completion_profile_change_and_memory_read(env, monkeypatch):
    monkeypatch.setattr(main.runtime, "alpha_features_available", lambda: True)
    client = env.client
    headers = {"Authorization": f"Bearer {main._make_token('u_ann')}"}
    other = {"Authorization": f"Bearer {main._make_token('u_ben')}"}
    body = dict(parent_role="dad", onboarding_completed=True, onboarding_child_ids=["c1"])
    assert client.put("/api/auth/me", headers=other, json=body).status_code == 409
    assert not client.get("/api/auth/me", headers=other).json()["onboarding_completed"]
    assert client.put("/api/auth/me", headers=headers, json=body).status_code == 200
    result = client.get("/api/memories", headers=headers)
    assert result.status_code == 200
    assert "爸爸" in result.text and "Kid" in result.text and "2024-05-01" in result.text
    assert "example.test" not in result.text
    assert "Kid" not in client.get("/api/memories", headers=other).text
    assert client.delete("/api/memories/profile:child:c1", headers=headers).status_code == 409
    env.db.fail_tables = {"children"}
    assert client.get("/api/memories", headers=headers).status_code == 503

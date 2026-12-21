"""Synthetic profile changes across chat, summaries, cache and plan conversion."""
import asyncio
from copy import deepcopy
from unittest.mock import AsyncMock

from fastapi.testclient import TestClient
import pytest

from backend import main, family_plans
from backend.nuri_core import family, state_store, context_budget
from backend.nuri_core.orchestrator import run_turn_context
from backend.tests.test_brain_qa2_failure import env
from backend.tests.test_brain_qa8_long_turn import _prepare, history, no_model
from backend.tests.test_brain_qa9_reconnect import SID, post, answer
from backend.tests.test_chat_history_paging import Database
from backend.tests.test_brain_qa11_plan_context import DRAFT, _expect_changed
from backend.tests.test_family_plans import SOURCE, api
from backend.tests.test_nuri_core import _ports, _route_turn


A = {"id": "a", "nickname": "星星", "birth_date": "2024-05-01"}
B = {"id": "b", "nickname": "月月", "birth_date": "2025-06-01"}
CLONE = dict(A, id="new-id")


def test_same_profile_values_different_id_never_reuse_old_cache():
    family.clear_cache()
    lookup = AsyncMock(side_effect=["a-only", "replacement-only"])
    ports = _ports(memory_context=lookup)
    for child, expected in [(A, "a-only"), (CLONE, "replacement-only"), (CLONE, "replacement-only")]:
        ctx = asyncio.run(run_turn_context(
            history=[], user_text="周末去哪？", uid="synthetic-15", session_id="s-" + child["id"],
            context_hints={"children": [child]}, ports=ports, route_turn=_route_turn))
        assert ctx.family.memory_block == expected
    assert lookup.await_count == 2
    family.clear_cache()


@pytest.mark.parametrize("stream", [True, False])
@pytest.mark.parametrize("before,after", [
    ([A, B], [B]), ([A], [CLONE]), ([A], []), ([A, B], [A]),
    ([A], [dict(A, nickname="点点")]),
])
def test_profile_change_fences_prompt_but_not_replay_or_saved_transcript(env, monkeypatch, stream, before, after):
    provider, sb, _ = env
    provider.failure = None
    children = deepcopy(before)
    seen = []
    original = main._reply_context
    titles = AsyncMock()
    monkeypatch.setattr(main, "_maybe_set_title", titles)

    async def context(turn, *args, **kwargs):
        seen.append(turn)
        return await original(turn, *args, **kwargs)

    async def profile(*args, **kwargs):
        return {}, deepcopy(children)

    monkeypatch.setattr(main.core_family_store, "load_profile", profile)
    monkeypatch.setattr(main, "_reply_context", context)
    first = {"text": "星星只喜欢红鞋。", "client_message_id": "qa15-first"}
    second = {"text": "周末怎么准备？", "client_message_id": "qa15-second"}
    with TestClient(main.app) as client:
        a = answer(post(client, first, stream), stream)
        if stream:
            # Force the timestamp tie that can put the reply before its source.
            sb.message_inserts[0]["created_at"] = sb.message_inserts[1]["created_at"]
        children[:] = deepcopy(after)
        answer(post(client, second, not stream), not stream)
        retry = answer(post(client, first, not stream), not stream)
        assert retry["ai_messages"] == a["ai_messages"]
        assert "roster_context" not in str(retry)
    assert provider.calls == 2 and len(seen) == 2
    assert [call.args[-1] for call in titles.await_args_list] == [1, 2]
    assert [r["role"] for r in sb.message_inserts] == ["user", "ai"] * 2
    assert [r["text"] for r in seen[-1].msgs] == [second["text"]]
    assert seen[-1].summary_offset == sum(max(1, context_budget.estimate_tokens(r["text"]))
                                          for r in sb.message_inserts[:2])

@pytest.mark.parametrize("parent,description,accept", [
    ("星星没有夜醒了", "星星经常夜醒", False),
    ("星星很少夜醒", "经常夜醒", False),
    ("星星夜醒很频繁", "偶尔才会夜醒", False),
    ("星星不再挑食了", "仍然挑食", False),
    ("星星经常夜醒", "不再夜醒", False),
    ("星星没有睡眠问题", "有睡眠问题", False),
    ("星星没有夜醒了", "已不再夜醒", True),
    ("星星最近会夜醒", "最近夜醒", True),
    ("Star no longer wakes at night", "Star still wakes at night", False),
    ("Star rarely wakes at night", "Star frequently wakes at night", False),
    ("Star likes apples", "Star likes apples", True),
])
def test_matching_topic_is_not_proof_of_matching_claim(parent, description, accept):
    kids = [dict(A, nickname="Star"), B] if parent.isascii() else [A, B]
    row = dict(category="child_state", value=description, child_evidence=parent)
    assert family._memory_child_id(row, parent, kids) == ("a" if accept else None)
    row["child_evidence"] = ""
    assert family._unquoted_memory_scope(row, parent, kids[:1]) == ((True, "a") if accept else (False, None))

@pytest.mark.parametrize("parent,value,keep", [
    ("星星只爱草莓。", "喜欢草莓", False),
    ("星星喜欢草莓，月月喜欢芒果。", "家长喜欢草莓", False),
    ("月月开始学滑雪。", "滑雪", False),
    ("星星喜欢草莓，我们全家喜欢芒果。", "喜欢芒果", True),
    ("星星喜欢草莓，我们全家喜欢芒果。", "喜欢草莓", False),
    ("星星喜欢听音乐，全家喜欢一起唱歌。", "喜欢唱歌", True),
    ("Star loves apples, our family loves pears.", "loves apples", False),
    ("Star loves apples, our family loves pears.", "loves pears", True),
])
def test_single_named_child_is_not_household_evidence(parent, value, keep):
    record = {"category": "preference", "key": "favorite", "value": value}
    kids = [dict(A, nickname="Star"), B] if parent.isascii() else [A, B]
    assert family._unquoted_memory_scope(record, parent, kids) == (keep, None)

@pytest.mark.parametrize("name", [None, "", "星星"])
@pytest.mark.parametrize("change", ["rename", "replace", "same"])
def test_plan_from_one_child_requires_the_original_profile_even_without_name(api, name, change):
    client, db, uid, calls = api
    child = dict(A, user_id=uid[0], nickname=name)
    db.tables["children"] = [child]
    row = db.tables["chat_messages"][1]
    row["text"] = "周三爸爸接送，周四妈妈接送。"
    stamp = family_plans.source_stamp(uid[0], [child], [], "安排下周交接", row["text"])
    row["transition"] = {main._GENERATION_OWNER_KEY: {"metadata": {"plan_context": stamp}}}
    if change == "rename":
        child["nickname"] = "新名字"
    if change == "replace":
        child["id"] = "replacement"
    result = client.post(DRAFT, json=SOURCE)
    if change == "same":
        assert result.status_code == 200 and len(calls) == 1
    else:
        _expect_changed(result)
        assert not calls


@pytest.mark.parametrize("count", [1, 2])
def test_unchanged_roster_never_cuts_context_for_another_sibling(count):
    roster = [A, B][:count]
    meta = {"roster_context": family_plans.roster_stamp("u", roster)}
    rows = [{"role": "ai", "id": "first", "transition": {main._GENERATION_OWNER_KEY: {"metadata": meta}}}]
    assert not main._roster_boundary("u", list(reversed(roster)), rows, SID)
    assert main._roster_boundary("another", roster, rows, SID) == 1



def _old(stamp):
    return {"role": "ai", "id": "r", "transition": {
        main._GENERATION_OWNER_KEY: {"metadata": {"plan_context": stamp}}}}


@pytest.mark.parametrize("stamp,after,changed", [
    (family_plans.source_stamp("u", [A, B], [], "星星喜欢什么", "星星喜欢画画"), [B], True),
    (family_plans.source_stamp("u", [A, B], [], "星星和月月周末呢", "星星和月月都去"), [A], True),
    (family_plans.source_stamp("u", [A, B], [], "星星和月月周末呢", "星星和月月都去"), [B, A], False),
    (family_plans.source_stamp("u", [A, B], [], "全家周末呢", "适合去公园"), [B, A], False),
    (family_plans.source_stamp("u", [A], [], "星星周末呢", "星星去画画"), [CLONE], True),
    (None, [B], False),
])
def test_old_receipt_only_cuts_when_it_proves_a_change(stamp, after, changed):
    rows = [{"role":"user", "id":"first"}, {**_old(stamp), "text":"星星和月月都去"}]
    assert main._roster_boundary("u", after, rows, SID) == (2 if changed else 0)


@pytest.mark.parametrize("covered,expected", [(0, ""), (72, ""), (73, "fresh")])
def test_stale_summary_never_reenters_the_next_turn(covered, expected):
    turn = main._Turn({}, "u", {}, [], {"children": [A]}, None, None, summary_offset=72)
    load = AsyncMock(return_value=("fresh" if covered > 72 else "retired", covered))
    assert asyncio.run(main._turn_state(turn, SID, load))[0] == expected
    # If an earlier page is missing the same local token count proves nothing.
    assert asyncio.run(main._turn_state(turn._replace(summary_cursor="older"), SID, load))[0] == ""


@pytest.mark.parametrize("old_coverage", [0, 500, 600])
def test_summary_after_roster_change_retains_absolute_coverage_not_the_stale_text(monkeypatch, old_coverage):
    offset = 600
    fresh = [{"role":"user", "text": "绘本时间"} for _ in range(4)]
    model, updates = [], []
    monkeypatch.setattr(context_budget, "STATE_REFRESH_TOKENS", 0)
    monkeypatch.setattr(state_store, "load", AsyncMock(return_value=("old profile summary", old_coverage)))
    monkeypatch.setattr(state_store, "summarize_sync", lambda text, before: model.append((text, before)) or "new")
    monkeypatch.setattr(state_store, "save", AsyncMock(side_effect=lambda *args: updates.append(args)))
    asyncio.run(state_store.refresh_if_needed(SID, fresh, kept=[], offset=offset))
    assert model == [("\n".join(["家长：绘本时间"] * 4), "")]
    assert updates == [(SID, "new", offset + state_store.coverage(fresh))]


@pytest.mark.parametrize("cut", [3, 13])
def test_absolute_coverage_counts_only_visible_rows_when_a_page_is_restored(history, monkeypatch, cut):
    sb, _ = history
    for index, row in enumerate(sb.message_inserts):
        row["id"] = f"m{index:04d}"
        row["text"] = f"line-{index:04d}"
    rows = sb.message_inserts
    rows[0]["transition"] = {"kind": "push_branch"}
    rows[1]["transition"] = {"kind": main._GENERATION_CLAIM_KIND}
    rows[cut]["transition"] = _old(family_plans.roster_stamp("parent-1", [A]))["transition"]
    turn = _prepare("long", main.UserMessageIn(text="现在呢？"))
    db = Database(0)
    db.tables["chat_messages"] = rows
    monkeypatch.setattr(main, "_require_chat_storage", lambda: db)
    kept, offset = asyncio.run(main._summary_history(turn, "long"))
    assert offset == state_store.coverage(rows[2:cut+1])
    assert kept[0]["id"] == rows[cut+1]["id"]
    assert kept[-1]["id"] == turn.user_msg["id"]
    assert all("_nuri_generation_owner" not in str(row) for row in kept)
    assert [row["id"] for row in kept[:-1]] == [row["id"] for row in rows[cut+1:1006]]

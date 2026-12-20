"""Synthetic B/C regression around corrected birthdays and local midnight."""

import asyncio
from datetime import date, datetime, timezone

from backend.nuri_core import family, family_store, temporal
from backend.nuri_core.ports import CorePorts


CHILDREN = [
    {"id": "older", "nickname": "小满", "birth_date": "2023-01-01", "allergies": ["花生"]},
    {"id": "younger", "nickname": "小乐", "birth_date": "2026-01-01", "allergies": []},
]


def _ports(on, memory=None):
    async def block(_uid, *, target_child_id=None):
        return (memory or {}).get(target_child_id, "")

    return CorePorts(
        age_months=lambda birth: family_store.age_in_months(birth, on=on),
        age_label=lambda birth: family_store.stage_label(birth, on=on),
        profile_ctx=lambda profile, children: family_store.profile_ctx(profile, children, on=on),
        memory_context=block,
        standing_context=block,
        follow_up_context=block,
    )


def test_corrected_birthdays_recalculate_at_parent_local_midnight():
    before = temporal.build_context(
        "America/Los_Angeles", now_utc=datetime(2027, 1, 1, 7, 59, tzinfo=timezone.utc),
    ).user_local.date()
    after = temporal.build_context(
        "America/Los_Angeles", now_utc=datetime(2027, 1, 1, 8, 0, tzinfo=timezone.utc),
    ).user_local.date()
    assert (before, after) == (date(2026, 12, 31), date(2027, 1, 1))
    old_profile = [{**CHILDREN[1], "birth_date": "2025-12-15"}]
    assert family_store.age_in_months(old_profile[0]["birth_date"], on=before) == 12
    state_before = family.core({"children": CHILDREN}, _ports(before), uid="parent")
    state_after = family.core({"children": CHILDREN}, _ports(after), uid="parent")
    assert state_before.age_months == 11
    assert state_after.age_months == 12
    assert "小乐" in state_after.profile_block
    assert "2026-01-01" in state_after.profile_block
    assert "2025-12-15" not in state_after.profile_block
    assert "小满" in state_after.profile_block


def test_old_birthday_and_chinese_age_leave_unrelated_facts():
    old_summary = (
        "家庭摘要：小乐2025-12-15出生，喜欢听歌；小满十个月，花生过敏"
    )
    cleaned = family_store.reconcile_context_with_child_profile(old_summary, CHILDREN)
    assert "2025-12-15" not in cleaned
    assert "十个月" not in cleaned
    assert "小乐：喜欢听歌" in cleaned
    assert "小满：花生过敏" in cleaned
    assert "小乐：花生过敏" not in cleaned
    assert "小满：喜欢听歌" not in cleaned


def test_birthday_heading_is_removed_without_losing_child_subject():
    cleaned = family_store.reconcile_context_with_child_profile(
        "小乐生日：2025-12-15，习惯午睡", CHILDREN,
    )
    assert "2025-12-15" not in cleaned
    assert "小乐：习惯午睡" in cleaned


def test_parent_duration_is_not_child_age():
    text = "家长：最近一个月不吃花生"
    assert family_store.reconcile_context_with_child_profile(text, CHILDREN) == text


def test_age_under_subject_heading_is_reconciled_and_duration_not_confused():
    for heading in ("小满", "宝宝"):
        text = f"{heading}：十个月，最近一个月没吃花生"
        cleaned = family_store.reconcile_context_with_child_profile(text, CHILDREN)
        assert cleaned == f"{heading}：最近一个月没吃花生"
    unknown = [CHILDREN[0], {**CHILDREN[1], "birth_date": ""}]
    text = "小乐：年龄十个月，最近一个月没吃花生"
    assert family_store.reconcile_context_with_child_profile(text, unknown) == text


def test_age_statement_with_already_is_not_a_duration():
    cleaned = family_store.reconcile_context_with_child_profile(
        "家庭摘要：小乐已经十个月了，喜欢唱歌；小满已经三个月没吃花生", CHILDREN,
    )
    assert "十个月" not in cleaned
    assert "小乐：喜欢唱歌" in cleaned
    assert "小满已经三个月没吃花生" in cleaned
    text = "家庭摘要：小满12月开始游泳；小乐还有一个月才满两岁，喜欢看书"
    cleaned = family_store.reconcile_context_with_child_profile(text, CHILDREN)
    assert "12月开始游泳" in cleaned
    assert "两岁" not in cleaned and "小乐：喜欢看书" in cleaned


def test_removed_age_cannot_assign_sibling_or_new_sentence_to_child():
    cleaned = family_store.reconcile_context_with_child_profile(
        "家庭摘要：小乐十个月，哥哥不吃花生；小满三岁。每周一起去游泳", CHILDREN,
    )
    assert "哥哥不吃花生" in cleaned and "每周一起去游泳" in cleaned
    assert "小乐：" not in cleaned and "小满：" not in cleaned


def test_unconfirmed_sibling_and_parent_birthdays_are_not_erased():
    children = [CHILDREN[0], {**CHILDREN[1], "birth_date": "bad-date"}]
    old = "小乐生日：2025-12-15，习惯午睡\n家长生日：1988-02-02，喜欢读书"
    assert family_store.reconcile_context_with_child_profile(old, children) == old


def test_compact_old_birthdate_variants_do_not_reenter_summary():
    old = (
        "家庭摘要：小乐2025-12-15生，喜欢听歌\n"
        "History: 小满 born on 2022-12-15; likes drawing"
    )
    cleaned = family_store.reconcile_context_with_child_profile(old, CHILDREN)
    assert "2025-12-15" not in cleaned
    assert "2022-12-15" not in cleaned
    assert "喜欢听歌" in cleaned
    assert "likes drawing" in cleaned


def test_unconfirmed_child_does_not_delete_age_claim():
    old = "家庭摘要：小乐十个月；喜欢听歌"
    assert family_store.reconcile_context_with_child_profile(
        old, [{"id": "younger", "nickname": "小乐", "birth_date": "bad-date"}],
    ) == old


def test_calendar_month_and_current_safety_constraint_are_unchanged():
    text = "偏好：三月开始游泳；花生过敏，不能吃花生"
    assert family_store.reconcile_context_with_child_profile(text, CHILDREN) == text


def test_enrichment_scopes_siblings_and_refetches_after_birthdate_edit():
    family.clear_cache()
    seen = []

    async def memory(_uid, *, target_child_id=None):
        seen.append(target_child_id)
        return {
            "older": "小满三岁，花生过敏",
            "younger": "小乐十个月，喜欢听歌",
        }.get(target_child_id, "")

    async def blank(_uid, *, target_child_id=None):
        return ""

    ports = _ports(date(2027, 1, 1))
    ports.memory_context = memory
    ports.standing_context = blank
    ports.follow_up_context = blank

    async def run():
        original = family.core({"children": CHILDREN}, ports, uid="parent")
        older = await family.enrich(original, ports, target_child_id="older")
        younger = await family.enrich(original, ports, target_child_id="younger")
        corrected = [{**CHILDREN[0], "birth_date": "2023-02-01"}, CHILDREN[1]]
        changed = family.core({"children": corrected}, ports, uid="parent")
        after_edit = await family.enrich(changed, ports, target_child_id="older")
        return older, younger, after_edit

    older, younger, after_edit = asyncio.run(run())
    assert "花生过敏" in older.memory_block
    assert "三岁" not in older.memory_block
    assert "喜欢听歌" not in older.memory_block
    assert "喜欢听歌" in younger.memory_block
    assert "十个月" not in younger.memory_block
    assert "花生过敏" not in younger.memory_block
    assert after_edit.cache_hit is False
    assert seen == ["older", "younger", "older"]
    family.clear_cache()


def test_midnight_cache_hit_keeps_new_profile_age_and_clean_memory():
    family.clear_cache()

    async def memory(_uid, *, target_child_id=None):
        return "小乐十个月，喜欢听歌" if target_child_id == "younger" else ""

    async def blank(_uid, *, target_child_id=None):
        return ""

    async def run():
        before_ports = _ports(date(2026, 12, 31))
        after_ports = _ports(date(2027, 1, 1))
        for ports in (before_ports, after_ports):
            ports.memory_context = memory
            ports.standing_context = blank
            ports.follow_up_context = blank
        before = await family.enrich(
            family.core({"children": CHILDREN}, before_ports, uid="parent"),
            before_ports, target_child_id="younger",
        )
        after = await family.enrich(
            family.core({"children": CHILDREN}, after_ports, uid="parent"),
            after_ports, target_child_id="younger",
        )
        return before, after

    before, after = asyncio.run(run())
    assert before.age_months == 11
    assert after.age_months == 12
    assert after.cache_hit is True
    assert "十个月" not in after.memory_block
    assert "喜欢听歌" in after.memory_block
    assert "12个月" in after.profile_block
    family.clear_cache()

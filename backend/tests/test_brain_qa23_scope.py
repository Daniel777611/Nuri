"""Only a caregiver's explicitly named child may change delayed recall."""
import pytest

from backend.nuri_core import summary_facts


CHILDREN = [{"nickname": "小米", "id": "short"}, {"nickname": "小米米", "id": "long"}]


def scoped(text, children=CHILDREN, role="user"):
    return summary_facts.recent_child_claims([{"role": role, "text": text}], children)


def test_overlapping_subjects_and_updates_never_cross_slots():
    assert scoped("小米米不是周三，是周五。小米不是周五，是周二。小米米不是周五，是周三。") == {
        "short": {"周五": False, "周二": True},
        "long": {"周三": True, "周五": False},
    }


@pytest.mark.parametrize("subject", ["妈妈", "爸爸", "我"])
def test_second_statement_from_another_person_is_not_the_childs(subject):
    assert scoped(f"小米不是周三，是周五，{subject}不是开车，是走路。") == {
        "short": {"周三": False, "周五": True},
    }


@pytest.mark.parametrize("text", [
    "小米米和小米不是游泳，是画画。", "是不是小米？", "小米不是游泳，是画画吗？",
    "不是小米，是小米米。", "小米的朋友不是游泳，是画画。", "她不是游泳，是画画。",
    "示例：小米不是游泳，是画画。", "小米另外说爸爸不是游泳，是画画。",
])
def test_no_claim_from_ambiguous_or_unrelated_subject(text):
    assert scoped(text) == {}


def test_duplicate_names_missing_or_duplicate_ids_and_assistant_are_not_evidence():
    text = "小米不是周三，是周五。"
    assert scoped(text, role="ai") == {}
    assert scoped(text, [CHILDREN[0], {"nickname": "小米", "id": "different"}]) == {}
    assert scoped(text, [CHILDREN[0], {"nickname": "小乐", "id": "short"}]) == {}
    assert scoped(text, [{"nickname": "小米"}, CHILDREN[1]]) == {}


def test_no_cropped_sibling_at_budget_boundary(monkeypatch):
    last = "小米不是周三，是周五。"
    monkeypatch.setattr(summary_facts, "_RECENT_PARENT_CHARS", len(last))
    assert scoped("小米米和" + last) == {}


@pytest.mark.parametrize("text,claims", [
    ("Milo is not swimming, but painting.", {"swimming": False, "painting": True}),
    ("For Milo, I meant art, not football.", {"art": True, "football": False}),
    ("Milo doesn't have sleep problems.", {"sleep problems": False}),
    ("Milo沒有玩沙。", {"玩沙": False}),
])
def test_explicit_predicates(text, claims):
    children = [{"nickname": "Milo", "id": "a"}, {"nickname": "Lo", "id": "b"}]
    assert scoped(text, children) == {"a": claims}


def test_retained_group_labels_and_claims_are_independent():
    block = "其他信息：周三出门；喜欢积木\n家长习惯：喜欢绘本"
    assert summary_facts.compatible_memories(block, {"周三": False}) == "其他信息：喜欢积木\n家长习惯：喜欢绘本"

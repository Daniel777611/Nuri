"""Synthetic name-span and immediate-correction regressions."""

import pytest

from backend.nuri_core.brain_v2 import ground_turn
from backend.nuri_core.family_store import child_mentions


NESTED = [{"id": "short", "nickname": "米米"}, {"id": "long", "nickname": "小米米"}]
OTHER = [{"id": "a", "nickname": "小米"}, {"id": "b", "nickname": "小贝"}]


def _ids(text, children):
    return [child["id"] for child in child_mentions(text, children)]


def test_long_name_covers_only_the_overlapping_short_occurrence():
    assert _ids("小米米要换幼儿园", NESTED) == ["long"]
    assert ground_turn([], "小米米要换幼儿园", NESTED).child == NESTED[1]
    assert _ids("小米米和米米都要去", NESTED) == ["short", "long"]
    assert ground_turn([], "小米米和米米都要去", NESTED).ambiguous


@pytest.mark.parametrize("text,children,target", [
    ("不是小米米，是米米。请说说怎么办", NESTED, "short"),
    ("不是小米米是米米", NESTED, "short"),
    ("不是小米是小贝", OTHER, "b"),
    ("不是小米，是小贝", OTHER, "b"),
])
def test_only_explicit_named_replacement_selects_target(text, children, target):
    result = ground_turn([], text, children)
    assert result.child["id"] == target and result.corrected and not result.ambiguous


def test_never_infer_other_child_by_elimination_or_duplicate_name():
    assert ground_turn([], "不是小米", OTHER).ambiguous
    assert ground_turn([], "不是小米也不是小贝", OTHER).ambiguous
    assert ground_turn([], "小米和小贝，不是小米", OTHER).ambiguous
    assert ground_turn([], "不是小米，是小贝吗？", OTHER).ambiguous
    same = [{"id": "a", "nickname": "米米"}, {"id": "b", "nickname": "米米"}]
    assert _ids("米米今天发烧", same) == ["a", "b"]
    assert ground_turn([], "米米今天发烧", same).ambiguous


def test_one_character_and_latin_word_guards_remain():
    children = [{"id": "one", "nickname": "安"}, {"id": "two", "nickname": "安安"}]
    assert _ids("安今天发烧", children) == []
    assert _ids("安安今天发烧", children) == ["two"]
    latin = [{"id": "may", "nickname": "May"}, {"id": "maya", "nickname": "Maya"}]
    assert _ids("Maya has a fever", latin) == ["maya"]
    assert _ids("May and Maya are both sick", latin) == ["may", "maya"]


def test_adjacent_pronoun_follows_the_explicit_name_or_correction():
    history = [{"role": "user", "text": "小米米要换幼儿园"}]
    assert ground_turn(history, "她呢", NESTED).child == NESTED[1]
    corrected = [{"role": "user", "text": "不是小米米，是米米"}]
    assert ground_turn(corrected, "她现在怎么办", NESTED).child == NESTED[0]


def test_affirmed_before_negation_and_english_bridge():
    assert ground_turn([], "说的是小米，不是小贝", OTHER).child == OTHER[0]
    latin = [{"id": "m", "nickname": "Milo"}, {"id": "l", "nickname": "Luna"}]
    assert ground_turn([], "Not Milo but Luna", latin).child == latin[1]

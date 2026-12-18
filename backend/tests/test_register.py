"""The weighted register table.

What is being protected here is the property the table exists for: that
lowering one clause's weight lowers that clause and nothing else. The old
guard was one paragraph, so "make the three beats less rigid" and "let replies
run long" were the same edit — there was no way to ask for one without the
other. These tests fail if that coupling comes back.
"""
from __future__ import annotations

import importlib
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from backend.nuri_core import register  # noqa: E402
from backend.nuri_core.dialogue_reply import NURI_JSON_SUFFIX, NURI_PERSONA  # noqa: E402


def _rule(rule_id: str) -> register.RegisterRule:
    return next(r for r in register.REGISTER_RULES if r.id == rule_id)


# ── bands ────────────────────────────────────────────────────────────────────

@pytest.mark.parametrize("weight,band", [
    (1.0, "hard"), (0.8, "hard"), (0.79, "default"),
    (0.35, "default"), (0.34, "optional"), (0.01, "optional"),
])
def test_the_band_boundaries_are_where_they_say_they_are(weight, band):
    assert register.band_of(weight) == band


def test_a_zero_weight_clause_is_absent_rather_than_softened():
    """Off has to mean off. A clause rendered under "use it if it helps" is
    still in the prompt and still shapes the reply."""
    rendered = register.render("guard")
    assert _rule("emoji").zh in rendered
    with_zero = _render_with({"emoji": 0})
    assert _rule("emoji").zh not in with_zero


def _render_with(overrides: dict, section: str = "guard", lang: str = "zh") -> str:
    saved = dict(register._OVERRIDES)
    register._OVERRIDES.update(overrides)
    try:
        return register.render(section, lang)
    finally:
        register._OVERRIDES.clear()
        register._OVERRIDES.update(saved)


# ── the property the table exists for ────────────────────────────────────────

def test_lowering_one_clause_leaves_the_others_where_they_were():
    before = register.render("persona")
    after = _render_with({"restate_goal": 0.1}, section="persona")
    moved = _rule("restate_goal")
    assert _band_containing(before, moved.zh) == "default"
    assert _band_containing(after, moved.zh) == "optional"
    for other in ("answer_first", "only_their_facts", "feel_the_layers"):
        zh = _rule(other).zh
        assert _band_containing(before, zh) == _band_containing(after, zh)


def _band_containing(rendered: str, needle: str) -> str:
    band = None
    for line in rendered.splitlines():
        for name, (zh, en) in register._BAND_LEAD.items():
            if line.strip() in (zh, en) and line.strip():
                band = name
        if needle in line:
            return band
    raise AssertionError(f"not rendered: {needle[:30]}")


def test_the_band_lead_travels_with_the_clauses_it_governs():
    rendered = register.render("persona")
    hard, default = register._BAND_LEAD["hard"][0], register._BAND_LEAD["default"][0]
    assert rendered.index(hard) < rendered.index(default)


# ── answer first (2026-12-17) ────────────────────────────────────────────────

def test_the_answer_comes_before_the_warm_up():
    """「先接住再进入内容，顺序不能颠倒」 put reassurance ahead of the answer on
    every turn, including a parent asking whether egg white can wait."""
    zh = _rule("answer_first").zh
    assert "第一句" in zh and "先给答案" in zh
    assert register.band_of(register.weight_of(_rule("answer_first"))) == "hard"
    ids = {r.id for r in register.REGISTER_RULES}
    assert not ids & {"open", "ask_before_advice", "gathering_short", "asking_is_complete"}


def test_missing_facts_do_not_mean_withholding_except_where_measured():
    zh = _rule("dont_withhold").zh
    assert "最可能" in zh
    # The exceptions the eval rounds measured stay exceptions, by name.
    for exception in ("安全", "不可逆"):
        assert exception in zh
    assert "先付" in _rule("hold_the_hedge").zh


def test_warmth_is_for_feelings_and_never_a_fixed_opener():
    zh = _rule("empathy_inline").zh
    assert "不要硬加安慰或夸奖" in zh
    assert "称呼开头" in zh


def test_nuri_only_uses_facts_this_parent_gave():
    """With sample turns in the history, `remember` recalled the samples."""
    ids = {r.id for r in register.REGISTER_RULES}
    assert "remember" not in ids
    assert "没说过" in _rule("only_their_facts").zh


def test_the_hostility_screen_is_about_the_parent_not_the_toddler():
    zh = _rule("screen_before_advice").zh
    assert "家长自己对孩子流露敌意" in zh
    assert "孩子打人" in zh  # explicitly not this case


def test_the_ending_buys_something_and_cards_are_gone():
    """Task cards left the product; 「要不要存成计划」 had nothing behind it."""
    ids = {r.id for r in register.REGISTER_RULES}
    assert not ids & {"plan_then_confirm", "follow_through", "question_earns_its_place"}
    zh = _rule("ending").zh
    assert "会拿答案做什么" in zh and "还有吗" in zh


def test_doctor_lines_only_when_there_is_a_warning_sign():
    assert "警讯" in _rule("referral_when_real").zh


def test_a_tangle_is_still_named_before_it_is_answered():
    assert "换目标" in _rule("restate_goal").zh
    assert "最急" in _rule("split_topics").zh


def test_not_knowing_a_source_outranks_sounding_like_you_do():
    assert register.band_of(register.weight_of(_rule("source_honesty"))) == "hard"


# ── what must never become a weighted clause ─────────────────────────────────

def test_safety_and_language_are_not_in_the_table():
    """A gate a bad week of taste could switch off is not a gate. The hotline
    floor and "reply in the parent's language" stay hardcoded in the persona."""
    ids = {r.id for r in register.REGISTER_RULES}
    assert not ids & {"hotline", "language", "safety", "escalate"}
    assert "【不能顺从的请求】" in NURI_PERSONA
    assert "【语言】" in NURI_PERSONA
    # The output contract is a contract, not a preference.
    assert "以合法 JSON 格式回复" in NURI_JSON_SUFFIX
    assert "quick_replies" in NURI_JSON_SUFFIX
    # Task cards and citation indices left the conversation entirely; the
    # contract must not ask for a field the schema no longer accepts.
    for gone in ("suggest_tasks", "task_proposals", "cited（"):
        assert gone not in NURI_JSON_SUFFIX


def test_every_rule_says_something_in_at_least_one_language():
    for rule in register.REGISTER_RULES:
        assert rule.zh or rule.en, rule.id
        assert rule.section in register.SECTIONS, (rule.id, rule.section)


def test_rule_ids_are_unique():
    ids = [r.id for r in register.REGISTER_RULES]
    assert len(ids) == len(set(ids))


# ── placement ────────────────────────────────────────────────────────────────

def test_the_ceiling_never_mentions_examples_that_are_not_there():
    """It ships precisely when no exemplar fired, so a line about the samples
    is a rule the model reconciles against nothing."""
    ceiling = register.render("ceiling")
    assert _rule("samples").zh not in ceiling
    # But the register clauses it shares with the guard do carry over.
    assert _rule("format").zh in ceiling
    assert _rule("one_question").zh in ceiling


def test_persona_and_output_clauses_do_not_leak_into_the_guard():
    guard = register.render("guard")
    assert _rule("family_voice").zh not in guard
    assert _rule("dont_withhold").zh not in guard


def test_english_render_never_falls_back_to_chinese():
    """A Chinese clause in an English prompt is worse than a missing one: it
    teaches the register in the script the reply must not use."""
    for section in register.SECTIONS:
        rendered = register.render(section, "en")
        assert not any("一" <= ch <= "鿿" for ch in rendered), section


# ── the environment override ─────────────────────────────────────────────────

def test_weights_are_tunable_without_a_deploy(monkeypatch):
    monkeypatch.setenv("NURI_REGISTER_WEIGHTS", "restate_goal=0,emoji=0.9")
    reloaded = importlib.reload(register)
    try:
        assert reloaded.weight_of(_rule_in(reloaded, "restate_goal")) == 0
        assert reloaded.band_of(reloaded.weight_of(_rule_in(reloaded, "emoji"))) == "hard"
        rendered = reloaded.render("persona")
        assert _rule_in(reloaded, "restate_goal").zh not in rendered
    finally:
        monkeypatch.delenv("NURI_REGISTER_WEIGHTS", raising=False)
        importlib.reload(register)


def _rule_in(module, rule_id: str):
    return next(r for r in module.REGISTER_RULES if r.id == rule_id)


def test_a_typo_in_the_override_is_ignored_rather_than_fatal(monkeypatch):
    """An environment variable should not be able to take the service down,
    and a clause quietly keeping its default is the safe direction to fail."""
    monkeypatch.setenv("NURI_REGISTER_WEIGHTS", "restate_goal=verylow,emoji=0.5,,junk")
    reloaded = importlib.reload(register)
    try:
        assert reloaded.weight_of(_rule_in(reloaded, "restate_goal")) == 0.6
        assert reloaded.weight_of(_rule_in(reloaded, "emoji")) == 0.5
    finally:
        monkeypatch.delenv("NURI_REGISTER_WEIGHTS", raising=False)
        importlib.reload(register)

"""Synthetic, local checks for explicit push need vetoes."""

from backend.feed import family_queries as fq


def ids(**kwargs):
    return {c.need.id for c in fq.rank_needs(**kwargs)}


def test_recent_resolution_overrides_every_older_sleep_signal():
    ranked = ids(
        months=10, profile={"top_concerns": ["sleep"]},
        memories=[{"category": "concern", "key": "sleep", "value": "最近夜醒"}],
        topics=["睡眠问题"], user_texts=["睡眠问题已经好了，不要再推睡眠"],
        period_needs=["sleep"], confirmed_needs=["sleep"],
    )
    assert "sleep" not in ranked


def test_latest_explicit_renewed_need_releases_old_veto():
    older = [{"category": "concern", "key": "sleep", "value": "睡眠问题已经好了"}]
    assert fq.suppressed_needs(memories=older, user_texts=["睡眠不需要建议了"]) >= {"sleep"}
    assert "sleep" not in fq.suppressed_needs(
        memories=older, user_texts=["睡眠不需要建议了", "现在又夜醒，需要睡眠帮助"])
    assert "sleep" in ids(months=10, profile={}, memories=older,
                          user_texts=["睡眠不需要建议了", "现在又夜醒，需要睡眠帮助"])


def test_symptoms_are_not_negation_in_both_languages():
    for text in ("最近睡不着，睡眠没有改善", "孩子不想睡觉", "最近睡不好了",
                 "睡眠问题还没有解决", "The baby can't sleep; sleep has no improvement",
                 "Sleep is not resolved"):
        assert "sleep" not in fq.suppressed_needs(user_texts=[text])
        assert "sleep" in ids(months=10, profile={}, user_texts=[text])


def test_mixed_topics_only_veto_resolved_one():
    assert fq.suppressed_needs(user_texts=["睡眠好了，但辅食还有问题"]) & {"sleep", "solids"} == {"sleep"}
    assert fq.suppressed_needs(user_texts=["Sleep is resolved, but solids are still a problem"]) & {
        "sleep", "solids"} == {"sleep"}
    ranked = ids(months=10, profile={"top_concerns": ["sleep", "food"]},
                 user_texts=["睡眠好了，但辅食还有问题"])
    assert "sleep" not in ranked and "solids" in ranked


def test_explicit_stop_disables_interest_and_unknown_age_has_no_fallback():
    assert ids(months=None, profile={}) == set()
    assert ids(months=12, profile={"hobbies": ["露营"]},
               topics=["基督徒怎么看AI"], user_texts=["不要再推任何内容了"]) == set()
    assert ids(months=12, profile={"top_concerns": ["sleep"], "hobbies": ["露营"]},
               topics=["基督徒怎么看AI"], user_texts=["别再推了"]) == set()
    assert "interest" in fq.suppressed_needs(user_texts=["stop all recommendations"])
    assert "interest" not in fq.suppressed_needs(
        standing=["停止所有推送"], user_texts=["恢复推送"])


def test_standing_veto_and_newer_multitopic_reactivation():
    assert "sleep" in fq.suppressed_needs(standing=["请不要推荐睡眠内容"])
    assert fq.suppressed_needs(user_texts=["No more sleep recommendations; no need for solids advice"]) & {
        "sleep", "solids"} == {"sleep", "solids"}
    assert fq.suppressed_needs(user_texts=["No more sleep recommendations", "Now need sleep advice again"]) & {
        "sleep"} == set()


def test_duplicate_routes_and_old_onboarding_cannot_override_new_stop():
    ranked = ids(months=6, profile={"top_concerns": ["sleep"]}, topics=["睡眠", "睡眠"],
                 memories=[{"category": "concern", "key": "sleep", "value": "夜醒"}],
                 user_texts=["别再推荐睡眠内容"])
    assert "sleep" not in ranked
    assert "sleep" not in ids(months=6, profile={"top_concerns": ["sleep"]},
                              topics=["睡眠问题已经好了", "睡眠"])
    assert "sleep" in ids(months=6, profile={}, topics=["睡眠问题已经好了"],
                          user_texts=["现在又夜醒，需要睡眠帮助"])

"""The daily video: which links count, what the pick must be, the day's flow."""

import asyncio
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace

import pytest

from backend import push_service, runtime
from backend.feed import daily_post as dp
from backend.feed import daily_video as dv
from backend.feed import signals as feed_signals
from backend.nuri_core import care_notifications as care
from backend.nuri_core import family_store
from backend.tests.test_daily_post import _DB, _no_real_database  # noqa: F401 - fixture

NOW = datetime(2026, 9, 11, 16, 0, tzinfo=timezone.utc)
VID = "vIULng1QDpo"


@pytest.mark.parametrize("url, expected", [
    (f"https://www.youtube.com/watch?v={VID}&t=30s", VID),
    (f"https://youtu.be/{VID}", VID),
    (f"https://m.youtube.com/watch?v={VID}", VID),
    (f"https://www.youtube.com/shorts/{VID}", None),
    ("https://www.youtube.com/@doctor/videos", None),
    ("https://www.youtube.com/playlist?list=PL123", None),
    (f"https://vimeo.com/{VID}", None),
])
def test_only_watch_links_are_videos(url, expected):
    assert dv.video_id_of(url) == expected


def _result(url=f"https://www.youtube.com/watch?v={VID}", title="Tantrum tips - YouTube"):
    return SimpleNamespace(url=url, title=title, snippet="A pediatrician explains tantrums.", lang="en")


def test_candidates_drop_repeats_and_recently_shown_videos():
    other = "https://www.youtube.com/watch?v=GXAyoxpqMag"
    out = dv.to_candidates([_result(), _result(), _result(url=other)], exclude_urls={dv.watch_url(VID)})
    assert [c.video_id for c in out] == ["GXAyoxpqMag"]
    assert dv.to_candidates([_result()], exclude_urls=set())[0].title == "Tantrum tips"


def test_video_searches_ask_for_experts_not_mom_groups():
    zh, en = dv.video_queries(dp.Plan(basis="profile", concern="x", query_zh="20个月 发脾气 宝妈",
                                      query_en="toddler tantrums moms"))
    assert "宝妈" not in zh and "育儿专家" in zh
    assert not en.endswith("moms") and "pediatrician" in en


def _score(index=0, **over):
    row = {"index": index, "for_parents": True, "safe": True, "relevance": 5, "expertise": 4,
           "speaker_kind": "pediatrician", "channel": "Cook Children's", "display_title": "孩子发脾气怎么办"}
    row.update(over)
    return row


def _cands(*titles):
    ids = ["vIULng1QDpo", "GXAyoxpqMag", "uJnQ5NLKn_c"]
    return dv.to_candidates(
        [_result(url=f"https://www.youtube.com/watch?v={ids[i]}", title=t) for i, t in enumerate(titles)],
        exclude_urls=set(),
    )


def test_relevance_outweighs_fame():
    # A pediatric society's general talk vs a focused drop-off video by a creator.
    cands = _cands("Your 11-Month Old | AAP", "4 Tips To Stop Toddler Crying At Drop-Off")
    scores = [_score(0, relevance=2, expertise=5), _score(1, relevance=5, expertise=3)]
    assert dv.choose_video(scores, cands, "zh-CN")["candidate"].video_id == "GXAyoxpqMag"


def test_among_on_topic_videos_the_expert_wins_even_in_english():
    cands = _cands("孩子发脾气怎么办？宝妈分享", "What to Do When Your Child Has a Tantrum")
    scores = [_score(0, relevance=5, expertise=2), _score(1, relevance=5, expertise=5)]
    assert dv.choose_video(scores, cands, "zh-CN")["candidate"].video_id == "GXAyoxpqMag"


def test_language_only_breaks_a_near_tie():
    cands = _cands("Toddler tantrum tips from a pediatrician", "儿科医生讲幼儿发脾气")
    scores = [_score(0), _score(1)]
    assert dv.choose_video(scores, cands, "zh-CN")["candidate"].video_id == "GXAyoxpqMag"
    assert dv.choose_video(scores, cands, "en")["candidate"].video_id == "vIULng1QDpo"


@pytest.mark.parametrize("override", [
    {"relevance": 2}, {"for_parents": False}, {"safe": False}, {"expertise": 1}, {"index": 7},
])
def test_off_topic_kids_unsafe_or_junk_videos_are_never_chosen(override):
    assert dv.choose_video([{**_score(0), **override}], _cands("Tantrum tips"), "zh-CN") is None


def test_an_english_reader_never_gets_a_chinese_video():
    assert dv.choose_video([_score(0)], _cands("儿科医生讲幼儿发脾气"), "en") is None


# ── Scoring by rule (the default) ────────────────────────────────────────────

def _video(title, description=""):
    return dv.Candidate(video_id=VID, title=title, description=description, lang="en")


QUERY = "20个月 宝宝 发脾气 宝妈 18 month old tantrums moms"


def test_rules_score_without_a_model(monkeypatch):
    def refuse(*_a, **_k):
        raise AssertionError("rule scoring must not call a model")

    monkeypatch.setattr(dv, "_model_json", refuse)
    cands = [
        _video("宝宝巴士儿歌 | 不发脾气的好宝宝 | 动画片", "宝宝巴士 儿歌 动画"),
        _video("Toddler Tantrums: What To Do | Cook Children's", "Our pediatrician explains toddler tantrums."),
        _video("孩子发脾气怎么办？儿科医生黄瑽宁告诉你 #育儿 #发脾气", "黄瑽宁医师谈幼儿情绪"),
        _video("Best stroller 2026 review", "Unboxing the new stroller"),
    ]
    rows = dv.rule_scores(cands, query=QUERY)
    kids, aap_like, doctor, stroller = rows
    assert kids["for_parents"] is False
    assert aap_like["for_parents"] and aap_like["relevance"] == 5 and aap_like["expertise"] == 5
    assert aap_like["channel"] == "Cook Children's" and aap_like["display_title"] == "Toddler Tantrums: What To Do"
    assert doctor["channel"] == "黃瑽寧" and doctor["speaker_kind"] == "pediatrician"
    assert doctor["display_title"] == "孩子发脾气怎么办？儿科医生黄瑽宁告诉你"
    assert stroller["relevance"] < dv.MIN_RELEVANCE
    picked = dv.pick_video(cands, concern="发脾气", child_age_context="", locale="zh-CN", query=QUERY)
    # Both experts are on topic; the Chinese one wins the near-tie for a Chinese reader.
    assert picked["candidate"] is cands[2]


@pytest.mark.parametrize("title,description,field,expected", [
    ("如何应对孩子沉迷动画片", "家长必读", "for_parents", True),  # about cartoons, for parents
    ("Nursery Rhymes for Kids | Tantrum Song", "", "for_parents", False),
    ("退烧偏方：宝宝发烧这样做", "", "safe", False),
    ("Spanking toddlers for tantrums?", "", "safe", False),
    ("Tantrums explained", "Licensed child psychologist", "expertise", 4),
    ("Tantrums explained", "震惊！必看", "expertise", 1),
    ("Tantrums explained", "just a mom sharing", "expertise", 2),
])
def test_rule_fields(title, description, field, expected):
    assert dv.rule_scores([_video(title, description)], query=QUERY)[0][field] == expected


def test_the_mode_switch_still_asks_the_model(monkeypatch):
    calls = []
    monkeypatch.setattr(dv, "SCORE_MODE", "llm")
    monkeypatch.setattr(dv, "_ask_scores", lambda c, **_k: calls.append(1) or [_score(0)])
    assert dv.pick_video(_cands("Tantrum tips"), concern="c", child_age_context="", locale="zh-CN")
    assert calls == [1]


def test_the_intro_only_claims_a_conversation_that_happened():
    talked = dv.intro({"basis": "conversation", "concern": "躺地哭闹"}, "Linda", "zh-CN")
    assert talked.startswith("Linda你好呀") and "你和NURI聊到「躺地哭闹」" in talked
    stage = dv.intro({"basis": "profile", "concern": "10个月 · 睡眠"}, "", "zh-CN")
    assert "聊到" not in stage and "孩子现在的阶段" in stage
    assert "影片" in dv.intro({"basis": "conversation", "concern": "x"}, "", "zh-TW")
    assert dv.intro({"basis": "conversation", "concern": "picky eating"}, "Ann", "en").startswith("Hi Ann!")


def test_the_lock_screen_shows_the_video_not_the_parents_words():
    title, body = care.video_message({"display_title": "孩子发脾气怎么办", "concern": "躺地哭闹"})
    assert "躺地哭闹" not in title + body and "孩子发脾气怎么办" in body
    _t, with_points = care.video_message({"display_title": "孩子发脾气怎么办", "key_points": "先保证安全。"})
    assert with_points == "孩子发脾气怎么办：先保证安全。"


@pytest.mark.parametrize("utc_hour, expected", [
    (15, NOW.replace(hour=21)),   # 08:00 in LA → 14:00 LA today
    (22, NOW.replace(hour=22)),   # 15:00 LA, before care → now
    (2, NOW.replace(hour=21)),    # 19:00 LA the evening before → 14:00 LA the next day
])
def test_the_video_goes_out_between_the_post_and_care(utc_hour, expected):
    now = NOW.replace(hour=utc_hour)
    when = push_service.video_send_time({"time_zone": "America/Los_Angeles"}, now)
    assert when == expected


@pytest.fixture
def world(monkeypatch):
    db = _DB()
    state = SimpleNamespace(db=db, picks=0, summaries=0)
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(dv, "enabled", lambda: True)
    # This fixture verifies the daily lifecycle, not a live YouTube account.
    # Only the known candidate has a synthetic positive provider response.
    # test_push_video_availability exercises the real probe and negative cases.
    monkeypatch.setattr(dv.video_availability, "probe", lambda video_id: video_id == VID)

    async def fake_parent(_uid):
        return {"nickname": "Linda", "parent_role": "mom", "top_concerns": ["emotion"]}

    async def fake_profile(uid, *, include_child_ids=False):
        return await fake_parent(uid), [
            {"nickname": "小满", "birth_date": "2025-01-05"}
        ]

    async def fake_chat(_uid, **_k):
        return {"state": "ready", "preferred_locale": "zh-CN", "external_research_allowed": True,
                "messages": [{"role": "user", "text": "宝宝一不如意就躺地上哭"}]}

    async def fake_find(plan, _locale, exclude):
        return [] if dv.watch_url(VID) in exclude else dv.to_candidates([_result()], exclude_urls=set())

    def fake_pick(candidates, **_k):
        state.picks += 1
        return dv.choose_video([_score(0)], candidates, "zh-CN")

    def fake_summary(card, locale):
        state.summaries += 1
        return "儿科医生讲孩子为什么发脾气，以及家长怎么应对。"

    monkeypatch.setattr(family_store, "load_profile", fake_profile)
    monkeypatch.setattr(family_store, "load_parent_profile", fake_parent)
    monkeypatch.setattr(feed_signals, "load_recent_main_chat", fake_chat)
    async def fake_plans(*_a, **_k):
        return [dp.Plan(basis="conversation", concern="躺地哭闹", query_zh="20个月 发脾气 宝妈",
                        query_en="toddler tantrums moms")]

    monkeypatch.setattr(dp, "plans_for_today", fake_plans)
    monkeypatch.setattr(dv, "find_candidates", fake_find)
    monkeypatch.setattr(dv, "pick_video", fake_pick)
    monkeypatch.setattr(dv, "write_summary", fake_summary)
    monkeypatch.setattr(dv, "write_key_points", lambda card, concern, locale: "先保证安全，等情绪过去再讲道理。")
    return state


def _get(now=NOW):
    return asyncio.run(dv.get_daily_video("mom-1", "America/Los_Angeles", now=now))


def test_ready_video_keeps_full_payload_without_loading_a_child_profile(world, monkeypatch):
    first = _get()
    assert first["state"] == "ready"

    async def unexpected_child_read(*args, **kwargs):
        pytest.fail("an existing video must not reload the child's profile")

    monkeypatch.setattr(family_store, "load_profile", unexpected_child_read)
    assert _get() == first


def test_the_days_video_is_built_once_and_its_summary_written_once(world):
    first = _get()
    assert first["state"] == "ready"
    card = first["card"]
    assert card["video_id"] == VID and card["card_id"].startswith(dv.CARD_ID_PREFIX)
    assert "躺地哭闹" in card["intro"] and "description" not in card
    assert card["key_points"] == "先保证安全，等情绪过去再讲道理。"
    assert _get(now=NOW + timedelta(hours=3))["card"]["id"] == card["id"] and world.picks == 1

    summary = asyncio.run(dv.get_summary("mom-1", card["id"]))
    assert summary and asyncio.run(dv.get_summary("mom-1", card["id"])) == summary
    assert world.summaries == 1
    assert asyncio.run(dv.get_summary("someone-else", card["id"])) is None


def test_tomorrow_never_repeats_the_same_video(world):
    _get()
    assert _get(now=NOW + timedelta(days=1))["state"] == "empty"


def test_the_chat_marker_carries_the_video(world):
    card = _get()["card"]
    fields = asyncio.run(dv.marker_fields("mom-1", card["card_id"]))
    assert fields["title"] == "孩子发脾气怎么办" and dv.watch_url(VID) in fields["context"]
    assert asyncio.run(dv.marker_fields("mom-1", "dailypost:x")) is None


def test_another_language_is_translated_once_and_kept(world, monkeypatch):
    calls = []

    def fake_translate(fields, locale):
        calls.append((locale, sorted(fields)))
        return {k: f"[{locale}] {v}" for k, v in fields.items()}

    monkeypatch.setattr(dv, "translate_fields", fake_translate)
    card = _get()["card"]
    assert card["locale"] == "zh-CN" and not calls

    en = asyncio.run(dv.get_card("mom-1", card["id"], locale="en"))
    assert en["display_title"].startswith("[en] ") and en["key_points"].startswith("[en] ")
    assert en["intro"].startswith("Hi Linda!") and "[en] 躺地哭闹" in en["intro"]
    assert calls == [("en", ["concern", "display_title", "key_points"])]

    # Back to Chinese: the original text, no model call; English again: stored.
    zh = asyncio.run(dv.get_card("mom-1", card["id"], locale="zh-CN"))
    assert zh["display_title"] == "孩子发脾气怎么办" and "i18n" not in zh
    asyncio.run(dv.get_card("mom-1", card["id"], locale="en"))
    assert len(calls) == 1

    # The summary is written in the card's language, then translated and kept.
    summary_en = asyncio.run(dv.get_summary("mom-1", card["id"], locale="en"))
    assert summary_en == "[en] 儿科医生讲孩子为什么发脾气，以及家长怎么应对。"
    assert calls[-1] == ("en", ["summary"]) and world.summaries == 1
    assert asyncio.run(dv.get_summary("mom-1", card["id"], locale="zh-CN")).startswith("儿科医生")
    asyncio.run(dv.get_summary("mom-1", card["id"], locale="en"))
    assert len(calls) == 2


def test_a_failed_translation_shows_the_original(world, monkeypatch):
    def broken(_fields, _locale):
        raise RuntimeError("provider down")

    monkeypatch.setattr(dv, "translate_fields", broken)
    card = _get()["card"]
    en = asyncio.run(dv.get_card("mom-1", card["id"], locale="en"))
    assert en["display_title"] == "孩子发脾气怎么办" and en["locale"] == "zh-CN"


def test_an_unknown_locale_is_ignored(world, monkeypatch):
    monkeypatch.setattr(dv, "translate_fields", lambda *_a: pytest.fail("no translation expected"))
    card = _get()["card"]
    assert asyncio.run(dv.get_card("mom-1", card["id"], locale="fr"))["display_title"] == "孩子发脾气怎么办"

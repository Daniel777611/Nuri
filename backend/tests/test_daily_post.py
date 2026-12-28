"""The daily post card: one real post from another parent, per parent, per day.

No network: the search provider and the model are replaced, and the database
is an in-memory stand-in.
"""

from __future__ import annotations

import asyncio
import copy
import json
import threading
from datetime import date, datetime, timedelta, timezone
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from backend import main, push_service, runtime, stores
from backend.feed import daily_post as dp
from backend.feed import search_budget
from backend.feed import signals as feed_signals
from backend.nuri_core import family_store
from backend.search_tavily import SearchUnavailable

NOW = datetime(2026, 9, 11, 16, 0, tzinfo=timezone.utc)  # 09:00 in Los Angeles
#: The `world` fixture replaces dp.find_candidates; these tests need the real one.
REAL_FIND_CANDIDATES = dp.find_candidates


# ── Post URLs ────────────────────────────────────────────────────────────────

@pytest.mark.parametrize("url,expected", [
    ("https://www.facebook.com/groups/babysleep/posts/1092869635799664",
     "https://www.facebook.com/groups/babysleep/posts/1092869635799664"),
    ("https://m.facebook.com/kids.eat.in.color/posts/some-slug/1426389592189492?locale=en_GB",
     "https://www.facebook.com/kids.eat.in.color/posts/some-slug/1426389592189492"),
    ("https://www.facebook.com/permalink.php?story_fbid=123&id=456&ref=x",
     "https://www.facebook.com/permalink.php?story_fbid=123&id=456"),
    ("https://www.instagram.com/reel/DN8GWlYDlzO/toddler-moms-try-this?hl=en",
     "https://www.instagram.com/reel/DN8GWlYDlzO"),
    ("https://www.instagram.com/p/CfJ60mPOBfM", "https://www.instagram.com/p/CfJ60mPOBfM"),
    ("https://www.threads.com/@dr_jaden777/post/DVhp9m2AUoH/slug",
     "https://www.threads.com/@dr_jaden777/post/DVhp9m2AUoH"),
    # Not posts: a page, a group's front page, a login wall, a profile, another site.
    ("https://www.facebook.com/mummyworldmalaysia", None),
    ("https://www.facebook.com/groups/babysleep", None),
    ("https://www.facebook.com/login/?next=%2Fgroups%2Fx%2Fposts%2F1", None),
    ("https://www.instagram.com/some.mom/", None),
    ("https://www.zhihu.com/question/565758002/answer/125012601944", None),
    ("javascript:alert(1)", None),
])
def test_only_post_urls_on_the_three_platforms_survive(url, expected):
    assert dp.canonical_post_url(url) == expected


def test_facebook_markup_and_login_walls_are_stripped():
    text, ai = dp.clean_post_text(
        "Mom group | My 8 month old wakes up | Facebook",
        "Title: Mom group | My 8 month old wakes up | Facebook Never miss a post from x. "
        "Sign up for Instagram to stay in the loop. What I did was white noise and an earlier bedtime. "
        "'/%3E%3Cpath d='M16.0001 7.9996c0 4.418' fill='url(%23paint2)'",
    )
    assert "What I did was white noise and an earlier bedtime." in text
    assert "%3E" not in text and "Never miss" not in text and "Title:" not in text
    assert ai is False


def test_facebook_ai_summaries_are_flagged():
    _text, ai = dp.clean_post_text("G | Q | Facebook", "Summarized by AI from the post below. Parents suggest…")
    assert ai is True


def test_a_snippet_that_was_only_markup_is_too_short_to_use():
    results = [SimpleNamespace(
        url="https://www.facebook.com/OppaSharing/posts/x/1052674312883607",
        title="宝宝辅食", snippet="'/%3E%3Cpath d='M16.0001 7.9996c0 4.418-3.5815 7.9996'", lang="zh",
        published_at="",
    )]
    assert dp.to_candidates(results, exclude_urls=set()) == []


# ── Source labels ────────────────────────────────────────────────────────────

def test_a_group_is_named_only_when_its_url_spells_the_name():
    url = "https://www.facebook.com/groups/babysleeptrainingtipshelp/posts/1"
    assert dp.source_label("facebook", url, "My 10 month old wakes | Baby Sleep Training Tips & Help | Facebook") \
        == "Facebook 群组「Baby Sleep Training Tips & Help」"
    assert dp.source_label("facebook", url, "How to help an 11-month-old sleep? - Facebook",
                           "Baby Sleep Training Tips & Help · my 11 month old") \
        == "Facebook 群组「Baby Sleep Training Tips & Help」"
    # A numeric group id can't vouch for any title part.
    assert dp.source_label("facebook", "https://www.facebook.com/groups/298595937871497/posts/2",
                           "Anyone else have a picky eater | Stately Maine Coons | Facebook") == "Facebook 家长群"


def test_page_threads_and_instagram_labels():
    assert dp.source_label("facebook", "https://www.facebook.com/drshanetan/posts/x/5",
                           "Dr. Shane Tan - 这位妈咪处理孩子的情绪", "Dr. Shane Tan's Post. Dr. Shane Tan") \
        .startswith("Facebook ")
    assert dp.source_label("threads", "https://www.threads.com/@s228587sarah/post/Da_x", "") == "Threads @s228587sarah"
    assert dp.source_label("instagram", "https://www.instagram.com/p/X", 'Set on Instagram: "hi"') == "Instagram Set"


# ── Excerpts and picks ───────────────────────────────────────────────────────

def test_excerpts_stop_where_the_author_stopped():
    assert dp.clean_excerpt("He needs to learn to fall asleep on his own a… Asked heal family") \
        == "He needs to learn to fall asleep on his own a"
    assert dp.clean_excerpt("Too short…") == ""
    long = "First sentence is here. " * 10
    cut = dp.clean_excerpt(long.strip())
    assert cut.endswith(".") and len(cut) <= dp.MAX_EXCERPT_CHARS


def _cand(url="https://www.facebook.com/groups/momsgroup123/posts/1", text=None, ai=False):
    return dp.Candidate(
        url=url, platform="facebook", title="t",
        text=text or "My son refused veggies. What I did was blend spinach into pancakes and he ate them all.",
        ai_summary=ai, lang="en", label="Facebook 家长群",
    )


def _pick(**over):
    data = {
        "choice": 0, "author_kind": "parent", "fit": "strong", "headline": "把菠菜打进松饼",
        "takeaways": ["把蔬菜打碎做进松饼"], "excerpt": "What I did was blend spinach into pancakes",
        "why_this": "同样是不吃菜", "caution": "",
    }
    data.update(over)
    return data


def test_long_english_is_cut_at_a_word_not_mid_word():
    long = "Your child's tantrums around screens match this parent's experience of more irritability " * 3
    cut = dp.validate_pick(_pick(why_this=long), [_cand()])["why_this"]
    assert cut.endswith("…") and len(cut) <= 201
    assert not cut[:-1].endswith(("irritabil", "experien"))


def test_a_parents_post_with_a_verbatim_quote_is_kept():
    picked = dp.validate_pick(_pick(), [_cand()])
    assert picked and picked["excerpt"] == "What I did was blend spinach into pancakes"


def test_the_question_and_background_reach_the_card_and_the_chat():
    picked = dp.validate_pick(
        _pick(post_topic="挑食", question="2岁孩子不吃蔬菜，怎么办？", situation="孩子2岁，一看到青菜就推开。"),
        [_cand()],
    )
    plan = dp.Plan(basis="profile", concern="挑食")
    card = dp.build_card(picked, plan, locale="zh-CN")
    assert card["question"] == "2岁孩子不吃蔬菜，怎么办？"
    assert card["situation"] == "孩子2岁，一看到青菜就推开。"
    context = dp.chat_context(card)
    assert "帖子里的问题：2岁孩子不吃蔬菜" in context and "帖子里的背景：" in context


def test_a_pick_without_a_question_is_still_kept():
    picked = dp.validate_pick(_pick(), [_cand()])
    assert picked and picked["question"] == "" and picked["situation"] == ""


def test_a_quote_that_is_not_in_the_post_is_dropped_not_trusted():
    picked = dp.validate_pick(_pick(excerpt="I blended spinach and broccoli into pancakes"), [_cand()])
    assert picked and picked["excerpt"] == ""


def test_a_facebook_summary_is_never_quoted():
    picked = dp.validate_pick(_pick(), [_cand(ai=True)])
    assert picked["excerpt"] == ""


@pytest.mark.parametrize("override", [
    {"author_kind": "professional"},
    {"author_kind": "organization"},
    {"fit": "weak"},
    {"fit": ""},
    {"choice": -1},
    {"choice": 5},
    {"headline": ""},
    {"takeaways": []},
])
def test_non_parent_or_empty_picks_are_refused(override):
    assert dp.validate_pick(_pick(**override), [_cand()]) is None


def test_group_answers_must_actually_come_from_a_group():
    page = _cand(url="https://www.facebook.com/mummyworldmalaysia/posts/x/2")
    assert dp.validate_pick(_pick(author_kind="parent_group_answers"), [page]) is None
    assert dp.validate_pick(_pick(author_kind="parent_group_answers"), [_cand()]) is not None


def test_a_rejected_choice_is_struck_and_the_model_asked_again(monkeypatch):
    calls = []
    answers = [_pick(author_kind="professional"), _pick(choice=0)]

    def fake_ask(candidates, **_k):
        calls.append([c.url for c in candidates])
        return answers[len(calls) - 1]

    monkeypatch.setattr(dp, "PICK_MODE", "llm")
    monkeypatch.setattr(dp, "_ask_pick", fake_ask)
    first, second = _cand(url="https://www.facebook.com/groups/aaaaaaaa/posts/1"), _cand()
    picked = dp.pick_post([first, second], concern="c", child_age_context="", locale="zh-CN")
    assert picked["candidate"].url == second.url
    assert calls == [[first.url, second.url], [second.url]]


def test_ranked_mode_shows_the_model_one_post_at_a_time_best_first(monkeypatch):
    calls = []

    def fake_ask(candidates, **_k):
        calls.append([c.url for c in candidates])
        return _pick(author_kind="professional") if len(calls) == 1 else _pick()

    monkeypatch.setattr(dp, "_ask_pick", fake_ask)
    off_topic = _cand(url="https://www.facebook.com/groups/a1/posts/1",
                      text="Anyone know a good pediatric dentist near Irvine? Looking for recommendations please.")
    on_topic = _cand(url="https://www.facebook.com/groups/a2/posts/2",
                     text="My son is 18 months and a picky eater, refuses veggies. What worked for us was blending them.")
    also = _cand(url="https://www.facebook.com/groups/a3/posts/3",
                 text="Picky eater toddler here too. We tried hiding spinach in pancakes and it helped us a lot.")
    picked = dp.pick_post([off_topic, on_topic, also], concern="挑食", child_age_context="", locale="en",
                          query="18 month old picky eating moms", months=18)
    assert calls[0] == [on_topic.url]          # the best-ranked post, alone
    assert picked["candidate"].url == also.url  # rejected → the next one, alone
    assert len(calls) == 2


def test_ads_and_pets_never_reach_the_model(monkeypatch):
    calls = []
    monkeypatch.setattr(dp, "_ask_pick", lambda c, **_k: calls.append(c) or _pick())
    ad = _cand(text="Picky eater? Our toddler snack box helps! Use code MOM20 for 20% off, link in bio.")
    pet = _cand(text="My puppy is such a picky eater, won't touch his kibble unless I add chicken on top.")
    assert dp.pick_post([ad, pet], concern="挑食", child_age_context="", locale="en", query="picky eating") is None
    assert calls == []
    # 躲猫猫 is peekaboo, not a cat.
    assert not dp.is_unusable(_cand(text="我家宝宝18个月，最喜欢玩躲猫猫，每次都笑个不停，分享给大家参考一下。"))


@pytest.mark.parametrize("text,months,expected", [
    ("我家宝宝18个月了，晚上总是夜醒", 18, 1.0),
    ("My 2 year old won't sleep", 24, 1.0),
    ("孩子5岁了还尿床", 12, 0.0),
    ("no age at all here", 12, 0.5),
    ("我家宝宝18个月了", None, 0.5),
])
def test_the_age_a_post_names_is_compared_with_the_childs(text, months, expected):
    assert dp.age_fit(text, months) == pytest.approx(expected)


def test_relevance_counts_the_search_subject_in_either_language():
    query = "18个月 宝宝 入园分离焦虑 宝妈 18 month old daycare drop off crying moms"
    assert dp.relevance("我家孩子入园分离焦虑特别严重，每天哭", query) > 0.9
    assert dp.relevance("Daycare drop off crying every morning, any tips?", query) > 0.9
    assert dp.relevance("Best stroller for travel?", query) == 0.0


def test_nothing_usable_stops_after_one_question(monkeypatch):
    calls = []
    monkeypatch.setattr(dp, "_ask_pick", lambda c, **_k: calls.append(1) or _pick(choice=-1))
    assert dp.pick_post([_cand()], concern="c", child_age_context="", locale="zh-CN") is None
    assert len(calls) == 1


# ── What to look for ─────────────────────────────────────────────────────────

def test_the_profile_plan_uses_only_age_band_and_a_concern_rotated_by_day():
    children = [{"birth_date": (date.today() - timedelta(days=548)).isoformat()}]
    a = dp.profile_plan(children, ["sleep", "food"], date(2026, 9, 11))
    b = dp.profile_plan(children, ["sleep", "food"], date(2026, 9, 12))
    assert a.basis == "profile"
    assert {a.concern.split(" · ")[1], b.concern.split(" · ")[1]} == {"睡眠", "饮食"}
    assert "个月" in a.query_zh and "month old" in a.query_en


def test_the_profile_label_reads_in_the_parents_language():
    children = [{"birth_date": (date.today() - timedelta(days=548)).isoformat()}]
    assert dp.profile_plan(children, ["emotion"], date(2026, 9, 11), "zh-TW").concern.endswith("情緒")
    assert "個月" in dp.profile_plan(children, ["emotion"], date(2026, 9, 11), "zh-TW").concern
    assert dp.profile_plan(children, ["emotion"], date(2026, 9, 11), "en").concern.endswith("tantrums")


def test_the_profile_plan_without_anything_still_searches_something_concrete():
    plan = dp.profile_plan([], [], date(2026, 9, 11))
    assert plan.query_zh and plan.query_en
    # "带娃 / parenting tips" found no post every time it was measured.
    assert "带娃" not in plan.query_zh and "parenting tips" not in plan.query_en


def _months_old(months):
    return [{"birth_date": (date.today() - timedelta(days=int(months * 30.44) + 3)).isoformat()}]


@pytest.mark.parametrize("concerns", [[], ["unknown"], ["unknown", "other"]])
def test_no_usable_concern_searches_the_childs_stage(concerns):
    """The new-account case: nothing chosen, or only "我不知道从哪开始"."""
    plans = dp.profile_plans(_months_old(8), concerns, date(2026, 9, 11))
    assert plans[0].query_zh == "8个月 宝宝 辅食 添加 宝妈"
    # The age band first, then what parents of any young child ask.
    assert [p.query_en for p in plans] == [
        "8 month old starting solids moms", "8 month old sleep moms", "8 month old tantrums moms",
    ]


def test_with_no_child_on_file_it_still_searches_for_a_baby():
    plans = dp.profile_plans([], [], date(2026, 9, 11))
    assert [p.query_en for p in plans] == ["baby sleep moms", "toddler tantrums moms"]
    assert all("宝宝" in p.query_zh for p in plans)


def test_a_failed_concern_falls_back_to_the_others_and_then_the_stage():
    plans = dp.profile_plans(_months_old(18), ["sleep", "food"], date(2026, 9, 11))
    topics = [p.query_en for p in plans]
    assert len(plans) == 3
    assert {topics[0], topics[1]} == {"18 month old sleep moms", "18 month old picky eating moms"}
    assert topics[2] == "18 month old tantrums moms"


def test_the_stage_is_not_repeated_when_a_concern_already_covers_it():
    plans = dp.profile_plans(_months_old(18), ["emotion"], date(2026, 9, 11))
    assert [p.query_en for p in plans] == ["18 month old tantrums moms", "18 month old sleep moms"]


def test_plans_are_capped():
    every = ["sleep", "food", "emotion", "development", "parenting", "health"]
    assert len(dp.profile_plans(_months_old(18), every, date(2026, 9, 11))) == dp.PROFILE_PLANS


def test_a_newborn_is_not_zero_months():
    plan = dp.profile_plan(_months_old(0), ["sleep"], date(2026, 9, 11))
    assert "0个月" not in plan.query_zh and plan.query_zh.startswith("1个月")


def test_eating_under_one_is_starting_solids():
    plan = dp.profile_plan(_months_old(6), ["food"], date(2026, 9, 11))
    assert "辅食" in plan.query_zh and "starting solids" in plan.query_en
    assert "饮食" in plan.concern


def test_family_searches_what_onboarding_asked_about():
    """Onboarding shows "family" as 家人教养观念不同, not as siblings."""
    plan = dp.profile_plan(_months_old(18), ["family"], date(2026, 9, 11))
    assert "吃醋" not in plan.query_zh and "sibling" not in plan.query_en


def test_search_words_leave_without_the_childs_name(monkeypatch):
    monkeypatch.setattr(dp, "QUERY_MODE", "llm")
    monkeypatch.setattr(dp, "_model_json", lambda *_a, **_k: {
        "concern": "小满挑食", "query_zh": "小满 18个月 挑食 妈妈经验", "query_en": "Xiaoman picky eater",
    })
    plan = dp.conversation_plan(["小满最近不吃菜"], "孩子当前年龄：18个月", [{"nickname": "小满", "birth_date": "2025-03-05"}])
    assert "小满" not in plan.query_zh


def _no_model(monkeypatch):
    def refuse(*_a, **_k):
        raise AssertionError("the template plan must not call a model")
    monkeypatch.setattr(dp, "_model_json", refuse)


def test_the_routers_topic_becomes_the_search_without_a_model(monkeypatch):
    _no_model(monkeypatch)
    plan = dp.conversation_plan(["随便说说"], "", _months_old(18), topics=["入园分离焦虑", "睡眠倒退"])
    assert plan.basis == "conversation" and plan.concern == "入园分离焦虑"
    assert plan.query_zh == "18个月 宝宝 入园分离焦虑 宝妈"
    assert plan.query_en == "18 month old daycare drop off crying moms"


def test_an_english_parent_sees_the_concern_in_english(monkeypatch):
    _no_model(monkeypatch)
    plan = dp.conversation_plan([], "", _months_old(18), "en", topics=["夜醒"])
    assert plan.concern == "sleep" and plan.query_en == "18 month old sleep moms"
    # A topic the keyword table cannot put into English is skipped for an English reader.
    assert dp.conversation_plan([], "", _months_old(18), "en", topics=["产后抑郁"]) is None


def test_without_a_topic_the_messages_are_matched_by_keyword(monkeypatch):
    _no_model(monkeypatch)
    plan = dp.conversation_plan(["你好", "宝宝最近晚上总是夜醒好几次"], "", _months_old(8))
    assert plan.concern == "睡眠" and plan.query_zh == "9个月 宝宝 睡眠 夜醒 宝妈"
    assert dp.conversation_plan(["你好", "谢谢"], "", _months_old(8)) is None


def test_the_routers_topic_leaves_without_the_childs_name(monkeypatch):
    _no_model(monkeypatch)
    children = [{"nickname": "小满", "birth_date": "2025-03-05"}]
    plan = dp.conversation_plan([], "", children, topics=["小满挑食"])
    assert "小满" not in plan.query_zh and "挑食" in plan.query_zh


def test_generic_router_topics_are_skipped(monkeypatch):
    db = _DB()
    db.tables["chat_turn_logs"] = [
        {"user_id": "mom-1", "route_topic": "寒暄/继续追问", "created_at": "2026-09-11T15:00:00+00:00"},
        {"user_id": "mom-1", "route_topic": "辅食添加", "created_at": "2026-09-11T14:00:00+00:00"},
        {"user_id": "mom-2", "route_topic": "睡眠倒退", "created_at": "2026-09-11T14:00:00+00:00"},
        {"user_id": "mom-1", "route_topic": "长牙", "created_at": "2026-08-01T14:00:00+00:00"},
    ]
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)
    assert asyncio.run(dp.recent_route_topics("mom-1", now=NOW)) == ["辅食添加"]


# ── The daily row ────────────────────────────────────────────────────────────

class _Query:
    def __init__(self, db, table):
        self._db, self._table = db, table
        self._filters, self._op, self._payload, self._limit = [], "select", None, None

    def select(self, *_a, **_k): return self
    def insert(self, row): self._op, self._payload = "insert", row; return self
    def update(self, patch): self._op, self._payload = "update", patch; return self
    def eq(self, c, v):
        if c == "card":
            expected = json.loads(v) if isinstance(v, str) else v
            self._filters.append(lambda row: row.get(c) == expected)
        else:
            self._filters.append(lambda row: str(row.get(c)) == str(v))
        return self
    def gte(self, c, v): self._filters.append(lambda r: str(r.get(c)) >= str(v)); return self
    def lt(self, c, v): self._filters.append(lambda r: str(r.get(c)) < str(v)); return self
    def is_(self, c, _v): self._filters.append(lambda r: r.get(c) is None); return self
    def limit(self, n, **_k): self._limit = n; return self
    def order(self, *_a, **_k): return self

    def execute(self):
        with self._db.lock:
            rows = self._db.tables.setdefault(self._table, [])
            if self._op == "insert":
                if any((r["key"] == self._payload["key"] if self._table == "app_settings"
                        else r["user_id"] == self._payload["user_id"] and r["day"] == self._payload["day"])
                       for r in rows):
                    raise RuntimeError("23505 duplicate key value violates unique constraint")
                rows.append(dict(self._payload))
                return SimpleNamespace(data=[dict(self._payload)])
            hits = [r for r in rows if all(f(r) for f in self._filters)]
            if self._op == "update":
                for r in hits:
                    r.update(self._payload)
                return SimpleNamespace(data=[dict(r) for r in hits])
            return SimpleNamespace(data=[dict(r) for r in hits[: self._limit or None]])


class _DB:
    def __init__(self):
        self.tables, self.lock = {}, threading.Lock()

    def table(self, name):
        return _Query(self, name)


@pytest.fixture(autouse=True)
def _one_post_format(monkeypatch):
    """These tests are about the one-post card; the summary card has its own
    (test_daily_summary.py)."""
    from backend.feed import daily_summary

    monkeypatch.setattr(daily_summary, "FORMAT", "single")


@pytest.fixture(autouse=True)
def _no_real_database(monkeypatch):
    attempts: list = []

    def refuse(*args, **_k):
        attempts.append(args)
        raise RuntimeError("real Supabase client requested in a unit test")

    monkeypatch.setattr(runtime, "supabase_client", None)
    monkeypatch.setattr(runtime, "create_client", refuse)
    yield
    assert not attempts, "a test tried to open a real Supabase client"


@pytest.fixture
def world(monkeypatch):
    db = _DB()
    state = SimpleNamespace(db=db, generated=0, external=True, conversation_calls=0,
                            searched=[], card_url="https://www.facebook.com/groups/momsgroup123/posts/1")
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)
    monkeypatch.setattr(dp, "enabled", lambda: True)

    async def fake_parent(_uid):
        return {"nickname": "Momo", "parent_role": "mom", "top_concerns": ["food"]}

    async def fake_profile(uid, *, include_child_ids=False):
        return await fake_parent(uid), [
            {"nickname": "小满", "birth_date": "2025-03-05"}
        ]

    async def fake_chat(_uid, **_k):
        return {
            "state": "ready", "preferred_locale": "zh-CN",
            "external_research_allowed": state.external,
            "messages": [{"role": "user", "text": "小满最近只吃白米饭"}],
        }

    def fake_conversation_plan(texts, _age, _children, _locale="zh-CN", _standing=(), **_k):
        state.conversation_calls += 1
        return dp.Plan(basis="conversation", concern="挑食", query_zh="18个月 挑食", query_en="picky")

    async def fake_find(plan, _locale, exclude):
        state.searched.append((plan.basis, set(exclude)))
        return [] if state.card_url in exclude else [_cand(url=state.card_url)]

    def fake_pick(candidates, **_k):
        state.generated += 1
        return dp.validate_pick(_pick(), candidates)

    monkeypatch.setattr(family_store, "load_profile", fake_profile)
    monkeypatch.setattr(family_store, "load_parent_profile", fake_parent)
    monkeypatch.setattr(feed_signals, "load_recent_main_chat", fake_chat)
    monkeypatch.setattr(dp, "conversation_plan", fake_conversation_plan)
    monkeypatch.setattr(dp, "find_candidates", fake_find)
    monkeypatch.setattr(dp, "pick_post", fake_pick)
    return state


def _get(now=NOW, tz="America/Los_Angeles"):
    return asyncio.run(dp.get_daily_post("mom-1", tz, now=now))


def test_ready_card_keeps_full_payload_without_loading_a_child_profile(world, monkeypatch):
    first = _get()
    assert first["state"] == "ready"

    async def unexpected_child_read(*args, **kwargs):
        pytest.fail("an existing card must not reload the child's profile")

    monkeypatch.setattr(family_store, "load_profile", unexpected_child_read)
    assert _get() == first


def test_the_first_visit_of_the_day_builds_the_card_and_later_visits_reuse_it(world):
    first = _get()
    assert first["state"] == "ready"
    card = first["card"]
    assert card["card_id"].startswith("dailypost:")
    assert card["nickname"] == "Momo" and card["audience"] == "mom"
    assert card["source_url"] == world.card_url and card["basis"] == "conversation"
    again = _get(now=NOW + timedelta(hours=5))
    assert again["card"]["card_id"] == card["card_id"]
    assert world.generated == 1


def test_the_day_follows_the_parents_timezone(world):
    _get()  # 09:00 on the 11th in Los Angeles
    late_utc = NOW + timedelta(hours=10)  # 02:00 UTC on the 12th, still the 11th in LA
    assert _get(now=late_utc)["day"] == "2026-09-11"
    assert _get(now=late_utc, tz="Asia/Shanghai")["day"] == "2026-09-12"


def test_a_new_day_is_a_new_card_and_never_the_same_post_twice(world):
    _get()
    tomorrow = _get(now=NOW + timedelta(days=1))
    # The only post the fake search knows was shown yesterday.
    assert tomorrow["state"] == "empty"
    assert world.card_url in world.searched[-1][1]


def test_without_the_research_switch_the_conversation_never_leaves(world):
    world.external = False
    out = _get()
    assert out["state"] == "ready"
    assert world.conversation_calls == 0
    assert out["card"]["basis"] == "profile"


def test_a_plan_that_finds_nothing_hands_over_to_the_next(world, monkeypatch):
    world.external = False
    tried = []

    async def only_the_stage(plan, _locale, _exclude):
        tried.append(plan.query_en)
        return [_cand(url=world.card_url)] if "month old" in plan.query_en and "picky" not in plan.query_en else []

    monkeypatch.setattr(dp, "find_candidates", only_the_stage)
    out = _get()
    assert out["state"] == "ready"
    # The day's concern (food, at 18 months: picky eating) first, then the stage.
    assert "picky eating" in tried[0] and len(tried) == 2


def test_fallback_plans_stop_once_the_wait_is_long(world, monkeypatch):
    world.external = False
    tried = []

    async def nothing(plan, _locale, _exclude):
        tried.append(plan)
        return []

    monkeypatch.setattr(dp, "find_candidates", nothing)
    monkeypatch.setattr(dp, "GENERATION_BUDGET_S", -1)
    assert _get()["state"] == "empty"
    assert len(tried) == 1


def test_an_empty_day_is_retried_hours_later_not_every_visit(world, monkeypatch):
    searches = []

    async def empty(*_a, **_k):
        searches.append(1)
        return []

    monkeypatch.setattr(dp, "find_candidates", empty)
    assert _get()["state"] == "empty"
    tried = len(searches)
    assert _get(now=NOW + timedelta(minutes=30))["state"] == "empty"
    assert len(searches) == tried  # no new search inside the retry window
    rows = world.db.tables["daily_post_cards"]
    assert len(rows) == 1 and rows[0]["status"] == "empty"
    assert _get(now=NOW + timedelta(hours=3, minutes=1))["state"] == "empty"
    assert len(searches) > tried


def test_a_second_request_while_one_generates_waits_instead_of_doubling(world):
    world.db.tables["daily_post_cards"] = [{
        "id": "row-1", "user_id": "mom-1", "day": "2026-09-11", "status": "pending",
        "created_at": NOW.isoformat(), "updated_at": (NOW - timedelta(seconds=20)).isoformat(),
    }]
    out = _get()
    assert out["state"] == "pending" and out["retry_after_s"] == 5
    assert world.generated == 0


def test_a_crashed_generation_is_taken_over(world):
    world.db.tables["daily_post_cards"] = [{
        "id": "row-1", "user_id": "mom-1", "day": "2026-09-11", "status": "pending",
        "created_at": NOW.isoformat(), "updated_at": (NOW - timedelta(minutes=10)).isoformat(),
    }]
    out = _get()
    assert out["state"] == "ready" and out["card"]["id"] == "row-1"


async def _found(world):
    return [_cand(url=world.card_url)]


def test_generation_overlaps_three_independent_reads(world, monkeypatch):
    original_chat = feed_signals.load_recent_main_chat
    original_recent_urls = dp.DailyPostStore.recent_urls

    async def request():
        loop = asyncio.get_running_loop()
        chat_started = asyncio.Event()
        recent_urls_started = asyncio.Event()

        async def budget(kind):
            assert kind == "post"
            await asyncio.wait_for(chat_started.wait(), timeout=3)
            await asyncio.wait_for(recent_urls_started.wait(), timeout=3)
            return True

        async def chat(user_id):
            chat_started.set()
            return await original_chat(user_id)

        def recent_urls(store, user_id, now):
            loop.call_soon_threadsafe(recent_urls_started.set)
            return original_recent_urls(store, user_id, now)

        monkeypatch.setattr(dp, "has_search_budget", budget)
        monkeypatch.setattr(feed_signals, "load_recent_main_chat", chat)
        monkeypatch.setattr(dp.DailyPostStore, "recent_urls", recent_urls)
        return await dp.get_daily_post("mom-1", "America/Los_Angeles", now=NOW)

    response = asyncio.run(request())
    assert response["state"] == "ready"
    assert response["card"]["source_url"] == world.card_url
    assert world.generated == 1


def test_a_generation_failure_is_recorded_and_retried_soon(world, monkeypatch):
    def boom(*_a, **_k):
        raise RuntimeError("provider down")

    monkeypatch.setattr(dp, "pick_post", boom)
    assert _get()["state"] == "empty"
    assert world.db.tables["daily_post_cards"][0]["status"] == "failed"
    monkeypatch.setattr(dp, "pick_post", lambda c, **_k: dp.validate_pick(_pick(), c))
    assert _get(now=NOW + timedelta(minutes=11))["state"] == "ready"


def test_a_refused_search_is_recorded_as_an_outage_not_an_empty_day(world, monkeypatch):
    calls = []

    async def refused(query, lang, **_kwargs):
        calls.append(query)
        raise SearchUnavailable("tavily HTTP 432: usage limit")

    monkeypatch.setattr(dp, "find_candidates", REAL_FIND_CANDIDATES)
    monkeypatch.setattr(dp, "search_meta", refused)
    world.external = False
    assert _get()["state"] == "empty"
    row = world.db.tables["daily_post_cards"][0]
    assert row["status"] == "failed" and "432" in row["error"]
    # One plan's two searches: the next plan would only be refused as well.
    assert len(calls) == 2
    # Recovery does not wait the three hours an empty day does.
    monkeypatch.setattr(dp, "find_candidates", lambda *_a: _found(world))
    assert _get(now=NOW + timedelta(minutes=11))["state"] == "ready"


def _budget_spent(monkeypatch):
    async def spent(_kind):
        raise search_budget.SearchBudgetSpent("daily post search limit of 10 reached")

    monkeypatch.setattr(search_budget, "require_some_left", spent)
    monkeypatch.setattr(search_budget, "spend", spent)


def test_a_spent_search_budget_is_recorded_before_any_model_call(world, monkeypatch):
    _budget_spent(monkeypatch)

    async def no_pooled_card(plan, _locale, _exclude):
        world.searched.append(plan.concern)
        assert not plan.child_id
        assert plan.shared_search
        raise search_budget.SearchBudgetSpent("daily post search limit of 10 reached")

    monkeypatch.setattr(dp, "find_candidates", no_pooled_card)
    assert _get()["state"] == "empty"
    row = world.db.tables["daily_post_cards"][0]
    assert row["status"] == "failed" and "search limit" in row["error"]
    assert row["query"] == {"searches": 0}
    # No words written from the chat: they could not be searched for anyway.
    assert world.conversation_calls == 0 and world.generated == 0
    # Every plan was asked, in case the pool held one of them — no more than
    # the profile plans were before: no extra plan for words nobody can search.
    assert len(world.searched) == dp.PROFILE_PLANS


def test_a_spent_budget_still_makes_a_card_from_the_pool(world, monkeypatch):
    _budget_spent(monkeypatch)
    calls = []

    async def second_plan_pooled(plan, _locale, _exclude):
        calls.append(plan.query_en)
        if len(calls) == 1:
            raise search_budget.SearchBudgetSpent("daily post search limit of 10 reached")
        return [_cand(url=world.card_url)]

    monkeypatch.setattr(dp, "find_candidates", second_plan_pooled)
    assert _get()["state"] == "ready"
    assert len(calls) == 2 and world.conversation_calls == 0


def test_one_language_failing_keeps_the_other_languages_posts(monkeypatch):
    async def half(query, lang):
        if lang == "zh":
            raise SearchUnavailable("tavily search failed: timeout")
        return [SimpleNamespace(
            url="https://www.facebook.com/groups/momsgroup123/posts/1", title="Picky toddler",
            snippet="My toddler only ate rice for a month, and here is what finally helped us at home.",
            lang="en", published_at="",
        )]

    monkeypatch.setattr(dp, "search_meta", half)
    plan = dp.Plan(basis="profile", concern="挑食", query_zh="挑食 宝妈", query_en="picky moms")
    found = asyncio.run(REAL_FIND_CANDIDATES(plan, "zh-CN", set()))
    assert [c.url for c in found] == ["https://www.facebook.com/groups/momsgroup123/posts/1"]


def test_switched_off_answers_disabled(monkeypatch):
    monkeypatch.setattr(dp, "enabled", lambda: False)
    assert _get()["state"] == "disabled"


# ── Routes and chat ──────────────────────────────────────────────────────────

def test_the_route_needs_a_token_and_returns_the_card(world):
    client = TestClient(main.app)
    assert client.get("/api/feed/daily-post").status_code == 401
    res = client.get("/api/feed/daily-post?tz=America/Chicago",
                     headers={"Authorization": f"Bearer {main._make_token('mom-1')}"})
    assert res.status_code == 200
    assert res.json()["state"] == "ready"
    assert res.headers["Cache-Control"] == "private, no-store"


def test_a_daily_card_opens_in_chat_only_for_its_owner_and_carries_its_context(world):
    card = _get()["card"]
    owner = asyncio.run(dp.marker_fields("mom-1", card["card_id"]))
    assert owner["title"] == "把菠菜打进松饼"
    assert "What I did was blend spinach" in owner["context"]
    assert asyncio.run(dp.marker_fields("someone-else", card["card_id"])) is None
    assert asyncio.run(dp.marker_fields("mom-1", "card_food_picky")) is None


def test_card_use_is_stamped_once_and_only_for_the_owner(world):
    card = _get()["card"]
    client = TestClient(main.app)
    owner = {"Authorization": f"Bearer {main._make_token('mom-1')}"}
    other = {"Authorization": f"Bearer {main._make_token('someone-else')}"}
    assert client.post(f"/api/feed/daily-post/{card['id']}/events", json={"event": "open"},
                       headers=other).json() == {"recorded": False}
    assert client.post(f"/api/feed/daily-post/{card['id']}/events", json={"event": "open"},
                       headers=owner).json() == {"recorded": True}
    first = world.db.tables["daily_post_cards"][0]["opened_at"]
    client.post(f"/api/feed/daily-post/{card['id']}/events", json={"event": "open"}, headers=owner)
    assert world.db.tables["daily_post_cards"][0]["opened_at"] == first
    assert client.post(f"/api/feed/daily-post/{card['id']}/events", json={"event": "like"},
                       headers=owner).status_code == 422


def test_the_reply_path_reads_the_card_context_from_the_marker():
    main._MARKER_CARD_CONTEXT.clear()
    turn = SimpleNamespace(
        msgs=[{"role": "ai", "text": "", "transition": {
            "kind": main.CARD_OPENED, "card_id": "dailypost:abc", "title": "t", "context": "帖子上下文",
        }}],
        session={"source_card_id": None},
    )
    assert main._active_card_id(turn) == "dailypost:abc"
    assert main._card_ctx("dailypost:abc", []) == "帖子上下文"


def test_a_pulled_post_is_never_a_candidate(monkeypatch):
    url = "https://www.facebook.com/groups/momsgroup123/posts/1"
    monkeypatch.setenv("DAILY_POST_BLOCKED_URLS", url + "?ref=share")
    result = SimpleNamespace(url=url, title="t", snippet="My son refused veggies. " * 4, lang="en")
    assert dp.to_candidates([result], exclude_urls=set()) == []


def test_a_card_showing_a_pulled_post_is_rebuilt_on_the_next_visit(world, monkeypatch):
    first = _get()
    assert first["card"]["source_url"] == world.card_url
    monkeypatch.setattr(dp, "BLOCKED_POST_URLS", (world.card_url,))
    again = _get(now=NOW + timedelta(hours=1))
    # The only post the fake search knows is the pulled one, so nothing replaces it.
    assert again["state"] == "empty" and world.generated == 1
    assert asyncio.run(dp.get_card("mom-1", first["card"]["id"])) is None


# Requested-language summaries keep the same owned post and original excerpt.
def _fake_summary_translation(fields, locale):
    return {key: [f"{locale}: {item}" for item in value] if isinstance(value, list)
            else f"{locale}: {value}" for key, value in fields.items()}


def test_post_locale_overlay_is_cached_and_preserves_original_identity_and_excerpt(world, monkeypatch):
    original = _get()["card"]
    calls = []
    def translate(fields, locale):
        calls.append((copy.deepcopy(fields), locale))
        return _fake_summary_translation(fields, locale)
    monkeypatch.setattr(dp, "translate_summary_fields", translate)
    first = asyncio.run(dp.get_card("mom-1", original["id"], locale="en", translate=True))
    again = asyncio.run(dp.get_card("mom-1", original["id"], locale="en", translate=True))
    traditional = asyncio.run(dp.get_card("mom-1", original["id"], locale="zh-TW", translate=True))
    assert first == again and len(calls) == 2
    assert first["locale"] == "en" and traditional["locale"] == "zh-TW"
    assert first["headline"] == "en: " + original["headline"]
    for key in ("id", "card_id", "source_url", "excerpt", "excerpt_lang", "summary_source"):
        assert first.get(key) == original.get(key)
    assert "i18n" not in first
    assert all("excerpt" not in fields and "source_url" not in fields for fields, _locale in calls)
    assert asyncio.run(dp.get_card("mom-1", original["id"])) == original


def test_requested_locale_applies_to_first_generation_and_cached_today_card(world, monkeypatch):
    monkeypatch.setattr(dp, "translate_summary_fields", _fake_summary_translation)
    first = asyncio.run(dp.get_daily_post("mom-1", "America/Chicago", now=NOW, locale="en"))
    again = asyncio.run(dp.get_daily_post("mom-1", "America/Chicago", now=NOW, locale="en"))
    assert first["card"]["locale"] == "en" and again["card"] == first["card"]
    assert world.generated == 1


@pytest.mark.parametrize("translation_available", [True, False])
def test_scheduled_post_prepares_saved_locale_but_survives_translation_failure(
    world, monkeypatch, translation_available,
):
    calls = []

    async def privacy(user_id, fail_closed=False):
        assert user_id == "mom-1" and fail_closed
        return {"language": "en"}

    def translate(fields, locale):
        calls.append(locale)
        if not translation_available:
            raise dp.PostLocaleUnavailable("translator unavailable")
        return _fake_summary_translation(fields, locale)

    monkeypatch.setattr(stores, "get_privacy", privacy)
    monkeypatch.setattr(dp, "translate_summary_fields", translate)
    monkeypatch.setattr(push_service, "_now", lambda: NOW)
    monkeypatch.setattr(push_service, "_preferences", lambda *_: {"time_zone": "America/Los_Angeles"})
    scheduled = asyncio.run(push_service._featured_post(world.db, "mom-1"))
    assert scheduled["source_url"] == world.card_url
    assert calls == ["en"]
    if translation_available:
        request = asyncio.run(dp.get_daily_post("mom-1", "America/Los_Angeles", now=NOW, locale="en"))
        assert request["card"] == scheduled
        assert calls == ["en"]
    else:
        assert scheduled == _get()["card"]
    assert world.generated == 1


def test_simultaneous_locale_cache_writes_preserve_both_languages(world, monkeypatch):
    original = _get()["card"]
    barrier = threading.Barrier(2)
    def translate(fields, locale):
        barrier.wait(timeout=3)
        return _fake_summary_translation(fields, locale)
    monkeypatch.setattr(dp, "translate_summary_fields", translate)
    async def both():
        return await asyncio.gather(dp.get_card("mom-1", original["id"], locale="en", translate=True),
                                   dp.get_card("mom-1", original["id"], locale="zh-TW", translate=True))
    results = asyncio.run(both())
    assert {result["locale"] for result in results} == {"en", "zh-TW"}
    stored = world.db.tables["daily_post_cards"][0]["card"]
    assert set(stored["i18n"]) == {"en", "zh-TW"}
    assert stored["headline"] == original["headline"]


def test_translation_of_changed_summary_retries_against_latest_source(world, monkeypatch):
    original = _get()["card"]
    save = dp.DailyPostStore.save_translation
    calls = []
    def translate(fields, locale):
        calls.append(fields["headline"])
        return _fake_summary_translation(fields, locale)
    def conflict(store, uid, row_id, expected, card):
        if len(calls) == 1:
            world.db.tables["daily_post_cards"][0]["card"] = {**expected, "headline": "Updated original summary"}
            return False
        return save(store, uid, row_id, expected, card)
    monkeypatch.setattr(dp, "translate_summary_fields", translate)
    monkeypatch.setattr(dp.DailyPostStore, "save_translation", conflict)
    result = asyncio.run(dp.get_card("mom-1", original["id"], locale="en", translate=True))
    assert calls == [original["headline"], "Updated original summary"]
    assert result["headline"] == "en: Updated original summary"


def test_post_translation_failure_is_explicit_and_can_be_retried(world, monkeypatch):
    original = _get()["card"]
    def fail(*_args):
        raise RuntimeError("mock provider unavailable")
    monkeypatch.setattr(dp, "translate_summary_fields", fail)
    with pytest.raises(dp.PostLocaleUnavailable):
        asyncio.run(dp.get_card("mom-1", original["id"], locale="en", translate=True))
    assert "i18n" not in world.db.tables["daily_post_cards"][0]["card"]
    monkeypatch.setattr(dp, "translate_summary_fields", _fake_summary_translation)
    assert asyncio.run(dp.get_card("mom-1", original["id"], locale="en", translate=True))["locale"] == "en"


def test_post_translation_validates_every_generated_field_and_keeps_takeaway_order(monkeypatch):
    fields = {"headline": "Original heading", "takeaways": ["First step", "Second step"]}
    calls = []
    def model(site, messages, response_format):
        calls.append((site, messages, response_format))
        return {"headline": "Translated heading", "takeaways": ["First translated step", "Second translated step"]}
    monkeypatch.setattr(dp, "_model_json", model)
    assert dp.translate_summary_fields(fields, "en")["takeaways"] == ["First translated step", "Second translated step"]
    assert calls[0][0] == "feed.daily_post_translate"
    assert calls[0][2]["json_schema"]["schema"]["properties"]["takeaways"]["type"] == "array"
    for malformed in ({"headline": "Translated"}, {"headline": "Translated", "takeaways": ["one"]}, {"headline": "", "takeaways": ["a", "b"]}):
        monkeypatch.setattr(dp, "_model_json", lambda *_args: malformed)
        with pytest.raises(dp.PostLocaleUnavailable):
            dp.translate_summary_fields(fields, "en")


def test_post_locale_routes_use_same_owned_id_and_return_retryable_error(world, monkeypatch):
    original = _get()["card"]
    monkeypatch.setattr(dp, "translate_summary_fields", _fake_summary_translation)
    client = TestClient(main.app)
    owner = {"Authorization": f"Bearer {main._make_token('mom-1')}"}
    other = {"Authorization": f"Bearer {main._make_token('someone-else')}"}
    path = f"/api/feed/daily-post/{original['id']}"
    localized = client.get(path + "?locale=en&translate=1", headers=owner)
    assert localized.status_code == 200 and localized.json()["card"]["locale"] == "en"
    assert client.get(path + "?locale=en", headers=other).status_code == 404
    assert client.get(path + "?locale=fr", headers=owner).status_code == 422
    monkeypatch.setattr(dp, "translate_summary_fields", lambda *_args: (_ for _ in ()).throw(RuntimeError("unavailable")))
    failure = client.get(path + "?locale=zh-TW&translate=1", headers=owner)
    assert failure.status_code == 503 and "retry" in failure.json()["detail"].lower()
    assert "把菠菜" not in json.dumps(failure.json(), ensure_ascii=False)


def test_saved_post_locale_reads_do_not_invoke_ai_without_explicit_opt_in(world, monkeypatch):
    original = _get()["card"]
    calls = []
    monkeypatch.setattr(dp, "translate_summary_fields", lambda *args: calls.append(args) or _fake_summary_translation(*args))
    uncached = asyncio.run(dp.get_card("mom-1", original["id"], locale="en"))
    assert uncached == original and calls == []
    translated = asyncio.run(dp.get_card("mom-1", original["id"], locale="en", translate=True))
    assert translated["locale"] == "en" and len(calls) == 1
    cached = asyncio.run(dp.get_card("mom-1", original["id"], locale="en"))
    assert cached == translated and len(calls) == 1

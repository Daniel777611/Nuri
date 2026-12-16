import json
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace

import pytest

from backend import alpha_community_bots as bots, community, runtime
from backend.tests.community_fakes import FakeDB


NOW = datetime(2026, 11, 25, 18, 0, tzinfo=timezone.utc)
PERSONAS = {
    "active": {"slug": "active", "activity": "high", "language": "en", "timeZone": "America/Chicago"},
    "quiet": {"slug": "quiet", "activity": "low", "language": "en", "timeZone": "America/Chicago"},
}


def test_scheduler_uses_simulated_availability_and_per_person_spacing(monkeypatch):
    monkeypatch.setattr(bots.routines, "participates", lambda *_args, **_kwargs: True)
    previous = int((NOW - timedelta(minutes=30)).timestamp())
    recent = {uid: previous for uid in PERSONAS}
    awake = {uid: object() for uid in PERSONAS}
    assert bots.eligible_parents(PERSONAS, recent, awake, NOW, action="replies") == ["active"]
    assert bots.eligible_parents(PERSONAS, {}, {"quiet": awake["quiet"]}, NOW, action="replies") == ["quiet"]
    assert bots.eligible_parents(PERSONAS, {}, {}, NOW, action="replies") == []


@pytest.mark.anyio
async def test_publish_respects_personal_and_community_caps_without_a_global_posting_slot(monkeypatch):
    db = FakeDB()
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)
    calls = []

    async def write_as(uid, *_args, **_kwargs):
        calls.append(("write", uid))
        return "What's a quick game you play on a rainy afternoon?"

    async def create(uid, question, *, verified_bot_ids):
        calls.append(("publish", uid, set(verified_bot_ids), question.original_language))
        return {"created": True}

    monkeypatch.setattr(bots, "write_as", write_as)
    monkeypatch.setattr(community, "create_question", create)
    questions = db.rows("community_questions")
    questions.extend([
        {"id": "older", "author_id": "active", "created_at": (NOW - timedelta(hours=2)).isoformat()},
        {"id": "newest", "author_id": "active", "created_at": (NOW - timedelta(minutes=10)).isoformat()},
    ])
    assert await bots.publish_question(list(PERSONAS), PERSONAS, NOW) == "quiet"
    assert calls == [("write", "quiet"), ("publish", "quiet", set(PERSONAS), "en")]

    questions.extend([
        {"id": f"older-{i}", "author_id": "active", "created_at": (NOW - timedelta(hours=3)).isoformat()}
        for i in range(bots.DAILY_QUESTION_LIMIT)
    ])
    assert await bots.publish_question(list(PERSONAS), PERSONAS, NOW) is None
    assert len(calls) == 2


@pytest.mark.anyio
async def test_tick_reports_reply_cohort_and_leaves_one_slot_for_bot_threads(monkeypatch):
    db = FakeDB()
    db.rows(bots.TABLE).append({
        "id": 1, "enabled": True, "last_started_at": (NOW - timedelta(minutes=10)).isoformat(),
        "last_activity": {},
    })
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)

    class Clock(datetime):
        instant = NOW

        @classmethod
        def now(cls, tz=None):
            return cls.instant.astimezone(tz)

    monkeypatch.setattr(bots, "datetime", Clock)

    async def authorize(_authorization):
        return dict(db.rows(bots.TABLE)[0])

    async def personas():
        return PERSONAS

    priorities = []

    async def reply(_eligible, _personas, _now, *, human_first):
        priorities.append(human_first)
        return "active", human_first

    async def skip(*_args):
        return None

    monkeypatch.setattr(bots, "authorize_scheduler", authorize)
    monkeypatch.setattr(bots, "verified_personas", personas)
    monkeypatch.setattr(bots.routines, "load_routines", lambda: {uid: object() for uid in PERSONAS})
    monkeypatch.setattr(bots.routines, "current_scene", lambda *_args: object())
    monkeypatch.setattr(bots.routines, "participates", lambda *_args, **_kwargs: True)
    monkeypatch.setattr(bots, "reply_to_delivery", reply)
    monkeypatch.setattr(bots, "publish_question", skip)
    monkeypatch.setattr(bots, "continue_thread", skip)

    results = []
    for offset in (0, 10, 20):
        Clock.instant = NOW + timedelta(minutes=offset)
        results.append(await bots.tick(None))
    assert priorities.count(True) == 2
    assert priorities.count(False) == 1
    assert sum(result["human_replies"] for result in results) == 2
    assert sum(result["bot_replies"] for result in results) == 1
    assert all(result["replies"] == 1 and result["errors"] == 0 for result in results)
    assert all(result["routine_profiles"] == 2 and result["available_scenes"] == 2 for result in results)


@pytest.mark.anyio
async def test_writer_gets_an_individual_local_scene_and_can_pass(monkeypatch):
    calls = []
    scene = SimpleNamespace(
        story="The family shares daycare pickup and the parents alternate early shifts.",
        local_date="2026-11-25", weekday="Wednesday", local_hour=12, kind="transition",
        description="Morning shift is over and school pickup is an hour away.",
        moment="Wondering what to take to the park after pickup.",
    )
    monkeypatch.setattr(bots.routines, "load_routines", lambda: {"active": object()})
    monkeypatch.setattr(bots.routines, "current_scene", lambda *_args: scene)

    async def complete(_site, _uid, system, payload):
        calls.append((system, json.loads(payload)))
        return "[SKIP]"

    monkeypatch.setattr(community, "_complete", complete)
    assert await bots.write_as("active", PERSONAS["active"], "Reply", now=NOW, question="A sample") is None
    system, payload = calls[0]
    assert "[SKIP]" in system
    assert payload["local_moment"]["family_story"] == scene.story
    assert payload["local_moment"]["current_activity"] == scene.description
    assert payload["local_moment"]["something_on_their_mind"] == scene.moment
    assert payload["question"] == "A sample"

    monkeypatch.setattr(bots.routines, "current_scene", lambda *_args: None)
    assert await bots.write_as("active", PERSONAS["active"], "Reply", now=NOW) is None
    assert len(calls) == 1


@pytest.mark.anyio
async def test_trial_leases_cadence_human_queue_and_expiry(monkeypatch):
    from backend import alpha_community_chat_activity as chats
    db = FakeDB()
    db.rows(bots.TABLE).append({
        "id": 1, "enabled": True, "last_started_at": None, "last_activity": {},
        "boost_until": (NOW + timedelta(hours=1)).isoformat(),
    })
    state = db.rows(bots.TABLE)[0]
    monkeypatch.setattr(runtime, "get_supabase", lambda: db)

    class Clock(datetime):
        instant = NOW

        @classmethod
        def now(cls, tz=None):
            return cls.instant.astimezone(tz)

    async def authorize(_authorization):
        return dict(state)

    async def personas():
        return PERSONAS

    slots = []

    async def reply(eligible, personas, now, **kwargs):
        slots.append((now, kwargs.get("human_only")))
        if now == NOW + timedelta(minutes=2):
            return "active", True
        if not kwargs.get("human_only"):
            return "quiet", False

    async def post(*args, **kwargs):
        return "active"

    async def chat(*args, **kwargs):
        return None

    monkeypatch.setattr(bots, "datetime", Clock)
    monkeypatch.setattr(bots, "authorize_scheduler", authorize)
    monkeypatch.setattr(bots, "verified_personas", personas)
    monkeypatch.setattr(bots.routines, "load_routines", lambda: dict(PERSONAS))
    monkeypatch.setattr(bots.routines, "current_scene", lambda *args: object())
    monkeypatch.setattr(bots, "reply_to_delivery", reply)
    monkeypatch.setattr(bots, "publish_question", post)
    monkeypatch.setattr(bots, "continue_thread", post)
    monkeypatch.setattr(chats, "chat_once", chat)
    first = await bots.tick(None)
    assert first["boosted"] and first["questions"] == first["bot_replies"] == first["follow_ups"] == 1
    assert (await bots.tick(None))["skipped"] == "recent_tick"
    Clock.instant += timedelta(minutes=2)
    second = await bots.tick(None)
    assert second["human_replies"] == 1 and not second["questions"] and not second["follow_ups"]
    assert second["next_due"]["replies"] == first["next_due"]["replies"]
    Clock.instant = NOW + timedelta(minutes=bots.BOOST_INTERVALS["replies"])
    assert (await bots.tick(None))["bot_replies"] == 1
    assert [slot[1] for slot in slots] == [False, True, False]
    state["last_finished_at"] = None
    Clock.instant += timedelta(minutes=2)
    assert (await bots.tick(None))["skipped"] == "recent_tick"
    Clock.instant = NOW + timedelta(hours=1)
    normal = await bots.tick(None)
    assert normal["boosted"] is False and "next_due" not in normal
    Clock.instant += timedelta(minutes=2)
    assert (await bots.tick(None))["skipped"] == "recent_tick"


def test_trial_keeps_round_the_clock_coverage_and_normal_hours_intact():
    routines = bots.routines.load_routines()
    parents = bots.registered_personas()
    for hour in range(24):
        now = NOW + timedelta(hours=hour)
        scenes = {uid: bots.activity_scene(p, routines[p["slug"]], now, boosted=True)
                  for uid, p in parents.items()}
        assert len(bots.eligible_parents(parents, {}, scenes, now, action="questions", boosted=True)) == len(parents)
        for uid, p in parents.items():
            routine = routines[p["slug"]]
            assert scenes[uid].story == routine.story
            assert bots.activity_scene(p, routine, now, boosted=False) == bots.routines.current_scene(p, routine, now)


@pytest.mark.anyio
async def test_alpha_parent_model_only_in_alpha(monkeypatch):
    calls = []

    async def create(**kwargs):
        calls.append(kwargs)
        return SimpleNamespace(choices=[SimpleNamespace(message=SimpleNamespace(content="sample"))])

    monkeypatch.setattr(runtime, "aoai", SimpleNamespace(chat=SimpleNamespace(completions=SimpleNamespace(create=create))))
    monkeypatch.setattr(community.llm_usage, "record", lambda *args, **kwargs: None)
    monkeypatch.setattr(community, "AI_MODEL", "base")
    monkeypatch.setattr(community, "ALPHA_PARENT_MODEL", "trial")
    monkeypatch.setattr(community, "TRANSLATION_MODEL", "translation")
    for alpha in (False, True):
        monkeypatch.setattr(runtime, "alpha_features_available", lambda: alpha)
        for site in ("community.alpha_parent", "community.match", "community.translate"):
            assert await community._complete(site, "virtual", "system", "sample") == "sample"
    assert [c["model"] for c in calls] == ["base"] * 3 + ["trial", "trial", "translation"]
    assert all(c["store"] is False for c in calls[3:])

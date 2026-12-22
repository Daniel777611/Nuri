"""Brain V2 P0 checks with synthetic families and an in-memory follow-up table."""
import asyncio
import unittest
from datetime import datetime, timedelta, timezone
from unittest.mock import patch

from backend.nuri_core import brain_v2, dialogue, family, family_store
from backend.nuri_core.contracts import EvidenceDecision, FamilyState, LearnedPolicy
from backend.nuri_core.safety import SafetyVerdict


CHILDREN = [
    {"id": "older", "nickname": "小满", "birth_date": "2022-01-01"},
    {"id": "younger", "nickname": "小乐", "birth_date": "2025-01-01"},
]


class _Result:
    def __init__(self, data):
        self.data = data


class _Query:
    def __init__(self, rows):
        self.rows = rows
        self.filters = []
        self.after = []
        self.patch = None
        self.max_rows = None

    def select(self, *_):
        return self

    def eq(self, key, value):
        self.filters.append((key, value))
        return self

    def is_(self, key, _null):
        self.filters.append((key, None))
        return self

    def in_(self, key, values):
        self.rows = [row for row in self.rows if row.get(key) in values]
        return self

    def lte(self, *_):
        return self

    def lt(self, *_):
        return self

    def gt(self, key, value):
        self.after.append((key, value))
        return self

    def order(self, *_a, **_kw):
        return self

    def limit(self, count):
        self.max_rows = count
        return self

    def maybe_single(self):
        self.max_rows = 1
        return self

    def update(self, values):
        self.patch = values
        return self

    def insert(self, values):
        self.rows.append(values)
        return self

    def execute(self):
        matched = [r for r in self.rows if all(r.get(k) == v for k, v in self.filters)
                   and all(str(r.get(k) or "") > str(v) for k, v in self.after)]
        if self.patch is not None:
            for row in matched:
                row.update(self.patch)
        result = matched[:self.max_rows] if self.max_rows is not None else matched
        return _Result((result[0] if result else None) if self.max_rows == 1 else result)


class MessageQuery(_Query):
    """In-memory message/session join shared by the check-in tests."""

    def __init__(self, db):
        super().__init__(db.messages)
        self.owners = {s["id"]: s["user_id"] for s in db.sessions}

    def select(self, columns, *, count=None):
        if "chat_sessions!inner(user_id)" in columns:
            self.rows = [
                {**m, "chat_sessions": {"user_id": self.owners[m["session_id"]]},
                 "chat_sessions.user_id": self.owners[m["session_id"]]}
                for m in self.rows if m["session_id"] in self.owners
            ]
        self.exact = count == "exact"
        return self

    def gte(self, key, value):
        self.rows = [m for m in self.rows if m[key] >= value]
        return self

    def order(self, key, *, desc=False):
        self.rows = sorted(self.rows, key=lambda m: m[key], reverse=desc)
        return self

    def execute(self):
        limit, self.max_rows = self.max_rows, None
        rows = super().execute().data
        result = _Result(rows[:limit])
        result.count = len(rows) if getattr(self, "exact", False) else None
        return result


class _DB:
    def __init__(self, rows=None, sessions=None, messages=None):
        self.rows = list(rows or [])
        self.sessions = list(sessions or [])
        self.messages = list(messages or [])

    def table(self, name):
        if name == "chat_messages":
            return MessageQuery(self)
        return _Query({"follow_ups": self.rows, "chat_sessions": self.sessions}[name])


class BrainCoreV2Tests(unittest.IsolatedAsyncioTestCase):
    async def test_final_context_uses_local_identity_and_excludes_sibling(self):
        from backend.nuri_core.orchestrator import run_turn_context
        from backend.tests.test_nuri_core import _ports, _route_turn

        hints = {"children": [{**CHILDREN[0], "allergies": ["芝麻"]},
                              {**CHILDREN[1], "allergies": ["花生"]}]}
        async def memory(uid, *, target_child_id=None):
            assert target_child_id == "older"
            return "只属于大宝的记录"
        ports = _ports(profile_ctx=family_store.profile_ctx, memory_context=memory)
        async def run(text):
            return await run_turn_context(
                history=[{"role": "user", "text": "孩子最近睡不好"}],
                identity_history=[{"role": "user", "text": "小满最近睡不好"}],
                user_text=text, context_hints=hints,
                uid="synthetic-parent", ports=ports, route_turn=_route_turn,
            )
        selected = await run("他今天怎么样")
        prompt = selected.plan.system_prompt("NURI")
        self.assertIn("芝麻", prompt)
        self.assertIn("只属于大宝的记录", prompt)
        self.assertNotIn("花生", prompt)
        self.assertNotIn("小乐", prompt)
        unsure = await run("不是小满")
        ambiguous_prompt = unsure.plan.system_prompt("NURI")
        for detail in ("小满", "小乐", "芝麻", "花生", "只属于大宝的记录"):
            self.assertNotIn(detail, ambiguous_prompt)
        self.assertIsNone(unsure.family.age_months)
        family.invalidate("synthetic-parent")

    def test_rejected_child_does_not_become_target(self):
        for text in ("不是小满", "我说的不是小乐。", "Not 小乐"):
            result = brain_v2.ground_turn([], text, CHILDREN)
            self.assertIsNone(result.child)
            self.assertTrue(result.ambiguous)
        self.assertFalse(brain_v2.ground_turn([], "Tell me the plan", CHILDREN).ambiguous)
        history = [{"role": "user", "text": "说的是小满，不是小乐"}]
        self.assertEqual(brain_v2.ground_turn(history, "他呢", CHILDREN).child["id"], "older")

    async def test_resolution_is_limited_to_the_affirmed_topic(self):
        for text in ("睡眠还没有解决", "睡眠已经好几天了", "睡眠是不是已经好了？", "sleep is not resolved"):
            self.assertFalse(family_store.is_explicit_resolution(text))
        db = _DB([{"id": name, "topic": name, "user_id": "p", "child_id": "older",
                   "status": "pending"} for name in ("睡眠", "吃饭")])
        with patch.object(family_store.runtime, "get_supabase", return_value=db):
            await family_store.close_resolved_follow_ups("p", "小满睡眠好了，但吃饭还没好", CHILDREN)
            await family_store.mark_follow_up_asked("睡眠", user_id="p")
            await family_store.mark_follow_up_asked("吃饭", user_id="someone-else")
        self.assertEqual([x["status"] for x in db.rows], ["done", "pending"])

    def test_current_correction_selects_right_sibling(self):
        grounding = brain_v2.ground_turn([], "不是小满，是小乐。请给我今晚的步骤", CHILDREN)
        self.assertEqual(grounding.child["id"], "younger")
        self.assertTrue(grounding.corrected)
        self.assertIn("小乐", grounding.instruction())

    def test_pronoun_uses_recent_single_child_and_ambiguous_case_asks(self):
        history = [{"role": "user", "text": "小满最近睡不好"}]
        self.assertEqual(brain_v2.ground_turn(history, "他今晚又醒了", CHILDREN).child["id"], "older")
        ambiguous = brain_v2.ground_turn(
            [{"role": "user", "text": "小满和小乐都睡不好"}], "他今晚又醒了", CHILDREN,
        )
        self.assertTrue(ambiguous.ambiguous)
        self.assertIn("只问一个", ambiguous.instruction())

    def test_clear_task_suppresses_unrelated_proactive_prompt(self):
        base = dict(
            family=FamilyState(follow_up_block="- 托婴适应：想问问孩子"),
            evidence=EvidenceDecision(), policy=LearnedPolicy(),
            verdict=SafetyVerdict(), directives=[],
        )
        plan = dialogue.plan(**base, turn_instruction="先直接回答", suppress_proactive=True)
        self.assertEqual(plan.proactive, "")
        self.assertNotIn("托婴适应", plan.system_prompt("NURI"))
        self.assertIn("先直接回答", plan.system_prompt("NURI"))

    def test_emergency_keeps_safety_only(self):
        plan = dialogue.plan(
            family=FamilyState(follow_up_block="- 托婴适应"),
            evidence=EvidenceDecision(), policy=LearnedPolicy(),
            verdict=SafetyVerdict(tier="emergency", minimal_context=True),
            directives=[], turn_instruction="先直接回答",
        )
        self.assertEqual(plan.proactive, "")
        self.assertNotIn("先直接回答", plan.system_prompt("NURI"))

    async def test_same_topic_is_scoped_to_each_child(self):
        db = _DB()
        with patch.object(family_store.runtime, "get_supabase", return_value=db):
            await family_store.upsert_follow_ups(
                [{"topic": "托婴适应", "note": "小满适应如何", "child_id": "older"}],
                user_id="parent", source_id="m1", children=CHILDREN,
            )
            await family_store.upsert_follow_ups(
                [{"topic": "托婴适应", "note": "小乐适应如何", "child_id": "younger"}],
                user_id="parent", source_id="m2", children=CHILDREN,
            )
            self.assertEqual({r["child_id"] for r in db.rows}, {"older", "younger"})
            await family_store.close_resolved_follow_ups(
                "parent", "小满的托婴适应已经好了", CHILDREN,
            )
        self.assertEqual({r["child_id"]: r["status"] for r in db.rows},
                         {"older": "done", "younger": "pending"})

    async def test_extraction_binds_pronoun_follow_up_to_recent_named_child(self):
        captured = []

        async def known(_uid):
            return []

        async def children(_uid):
            return CHILDREN

        async def upsert(items, **_kwargs):
            captured.extend(items)

        extracted = {"memories": [], "retire": [], "follow_ups": [
            {"topic": "托婴适应", "note": "再问小乐适应如何", "due_date": "",
             "child_evidence": "", "scope": "child"},
        ]}
        with (patch.object(family_store, "worth_extracting", return_value=True),
              patch.object(family_store, "load_known_memories", known),
              patch.object(family_store, "load_children", children),
              patch.object(family_store, "extract_memories_sync", return_value=extracted),
              patch.object(family_store, "upsert_follow_ups", upsert)):
            await family.extract_and_upsert_memories([
                {"role": "user", "text": "小乐上托婴了"},
                {"role": "user", "text": "他最近还是不肯去托婴"},
            ], "parent", "m2")
        self.assertEqual(captured[0]["child_id"], "younger")

    async def test_pre_send_recheck_suppresses_closed_item(self):
        due = (datetime.now(timezone.utc) - timedelta(days=1)).isoformat()
        item = {"id": "f1", "user_id": "parent", "child_id": "older",
                "topic": "托婴适应", "due_at": due,
                "created_at": (datetime.now(timezone.utc) - timedelta(days=8)).isoformat(),
                "status": "pending"}
        db = _DB([item.copy()])
        async def children(_uid):
            return CHILDREN
        with (patch.object(family_store.runtime, "get_supabase", return_value=db),
              patch.object(family_store, "load_children", children)):
            self.assertTrue(await family_store.follow_up_still_pending("parent", item))
            db.rows[0]["status"] = "done"
            self.assertFalse(await family_store.follow_up_still_pending("parent", item))

    async def test_pre_send_recheck_sees_recent_resolution_before_background_write(self):
        old = (datetime.now(timezone.utc) - timedelta(days=8)).isoformat()
        item = {"id": "f1", "user_id": "parent", "child_id": "older",
                "topic": "托婴适应", "due_at": old, "created_at": old,
                "status": "pending"}
        db = _DB([item.copy()], sessions=[{"id": "s1", "user_id": "parent"}],
                 messages=[{"session_id": "s1", "role": "user",
                            "created_at": datetime.now(timezone.utc).isoformat(),
                            "text": "小满的托婴适应已经好了"}])
        async def children(_uid):
            return CHILDREN
        with (patch.object(family_store.runtime, "get_supabase", return_value=db),
              patch.object(family_store, "load_children", children)):
            self.assertFalse(await family_store.follow_up_still_pending("parent", item))

    async def test_enrichment_cache_never_crosses_children(self):
        calls = []

        async def context(_uid, *, target_child_id=None):
            calls.append(target_child_id)
            return target_child_id or "family"

        class Ports:
            standing_context = staticmethod(context)
            memory_context = staticmethod(context)
            follow_up_context = staticmethod(context)

        state = FamilyState(uid="parent", fingerprint="same")
        family.clear_cache()
        try:
            first = await family.enrich(state, Ports(), target_child_id="older")
            second = await family.enrich(state, Ports(), target_child_id="younger")
            self.assertEqual(first.memory_block, "older")
            self.assertEqual(second.memory_block, "younger")
            self.assertEqual(calls, ["older"] * 3 + ["younger"] * 3)
        finally:
            family.clear_cache()


if __name__ == "__main__":
    unittest.main()

"""Run the Alpha migration against a disposable local PostgreSQL cluster.

Optional QA dependencies are isolated from the API runtime. Never reads a
configured database URL or project data.
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import mkdtemp
from uuid import uuid4

import pytest

from backend.nuri_core.outcome_store import event_from_row
from backend.recommendation_feedback import card_behavior_signal, category_preference_mix

pgserver = pytest.importorskip("pgserver")
psycopg = pytest.importorskip("psycopg")
from psycopg.types.json import Jsonb
from psycopg.rows import dict_row

ROOT = Path(__file__).resolve().parents[2] / "supabase" / "migrations"
REF = {
    "kind": "learning_card", "content_id": "pc_" + "d" * 32, "item_id": "learn_sleep_routine",
    "template": "U2", "title": "private title", "content_category": "authority",
    "content_version": "ver_" + "a" * 32,
}


@pytest.fixture(scope="module")
def postgres():
    server = pgserver.get_server(mkdtemp(prefix="pf-"), cleanup_mode="delete")
    try:
        uri = server.get_uri()
        with psycopg.connect(uri, autocommit=True) as db:
            db.execute("""
                create role anon; create role authenticated; create role service_role bypassrls;
                create table public.users(id text primary key);
                create table public.app_settings(key text primary key, value text);
                insert into public.users values ('A'),('B'),('C'),('D');
            """)
            db.execute((ROOT / "20260829020019_recommendation_events_migration.sql").read_text(encoding="utf-8"))
            db.execute("grant all on public.app_settings, public.recommendation_events to service_role")
            for _ in range(2):  # rollout and safe retry
                db.execute((ROOT / "20261213054934_alpha_push_content_feedback.sql").read_text(encoding="utf-8"))
        yield uri
    finally:
        server.cleanup()


def call(uri, uid, action, *, ref=REF, event=None, revision=None, reasons=None, learn=True):
    if action not in ("save", "dislike"):
        ref = {"content_id": ref["content_id"]}
    with psycopg.connect(uri) as db:
        db.execute("set role service_role")
        return db.execute("select public.nuri_push_feedback(%s,%s,%s,%s,%s,%s,%s,%s)",
                          (uid, event or uuid4(), Jsonb(ref), action, reasons or [], revision, learn,
                           "test-privacy-" + uid)).fetchone()[0]


def signals(uri, uid):
    with psycopg.connect(uri, row_factory=dict_row) as db:
        rows = db.execute("select * from recommendation_events where user_id=%s order by occurred_at", (uid,))
        events = [event_from_row(r) for r in rows]
    assert "private title" not in repr(events)
    return events


def test_lifecycle_idempotency_and_signals(postgres):
    uid, event = "A", uuid4()
    assert call(postgres, uid, "unsave")["status"] == "missing"
    initial = call(postgres, uid, "dislike", event=event, revision=0)
    assert initial["item"]["disliked"] and "user_id" not in initial["item"]
    assert call(postgres, uid, "dislike", event=event, revision=0) == initial
    assert call(postgres, uid, "save", event=event)["status"] == "event_collision"
    assert call(postgres, uid, "save", revision=0)["status"] == "conflict"
    assert len(signals(postgres, uid)) == 1
    assert call(postgres, uid, "set_reasons", reasons=["concern"], revision=1)["item"]["revision"] == 2
    both = call(postgres, uid, "save", revision=2)["item"]
    assert both["saved"] and both["disliked"] and both["reason_ids"] == ["concern"]
    before = card_behavior_signal(REF["item_id"], signals(postgres, uid))
    assert before["affinity"] > 0 and before["content_refresh_reasons"] == ["source_not_useful"]
    assert not before["explicit_negative"]
    cleared = call(postgres, uid, "undo_dislike", revision=3)["item"]
    assert cleared["saved"] and not cleared["disliked"] and not cleared["reason_ids"]
    assert call(postgres, uid, "dislike", event=event, revision=0)["item"] == cleared
    assert call(postgres, uid, "set_reasons", reasons=["concern"])["status"] == "conflict"
    assert not card_behavior_signal(REF["item_id"], signals(postgres, uid))["content_refresh_reasons"]
    final = call(postgres, uid, "unsave", revision=4)["item"]
    assert not (final["saved"] or final["disliked"])
    events = signals(postgres, uid)
    assert len(events) == 5
    assert card_behavior_signal(REF["item_id"], events) == card_behavior_signal(REF["item_id"], [])
    assert category_preference_mix(None, None, events) == category_preference_mix(None, None, [])
    assert call(postgres, "B", "unsave", event=event)["status"] == "missing"


def test_racing_first_writes_and_cascade(postgres):
    with ThreadPoolExecutor(2) as pool:
        results = list(pool.map(lambda a: call(postgres, "B", a, revision=0), ("save", "dislike")))
    assert sorted(r["status"] for r in results) == ["conflict", "ok"]
    assert results[0]["item"] == results[1]["item"]
    with psycopg.connect(postgres) as db:
        db.execute("delete from public.users where id='B'")
        for t in ("push_feedback_receipts", "push_content_states", "recommendation_events"):
            assert db.execute(f"select count(*) from public.{t} where user_id='B'").fetchone()[0] == 0


def test_private_writes_no_learning_and_no_mobile_table_access(postgres):
    with psycopg.connect(postgres) as db:
        db.execute("insert into app_settings values (%s,%s)", ("test-privacy-C", '{"allow_history_training":false}'))
        assert not db.execute("select has_table_privilege('anon','push_content_states','SELECT')").fetchone()[0]
        assert not db.execute("""select has_function_privilege('authenticated',
             'public.nuri_push_feedback(text,uuid,jsonb,text,text[],bigint,boolean,text)','EXECUTE')""").fetchone()[0]
    assert not call(postgres, "C", "save")["signal_recorded"]
    assert not call(postgres, "D", "save", learn=False)["signal_recorded"]
    assert not call(postgres, "D", "dislike", ref={**REF, "template": "U7", "content_id": "pc_"+"f"*32})["signal_recorded"]
    assert not signals(postgres, "C") and not signals(postgres, "D")

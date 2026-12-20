"""Run with pgserver + psycopg[binary]. No app credentials or remote DB used."""
import json
import tempfile
import uuid
from pathlib import Path

import pytest


def test_push_branch_atomic_card_visibility_and_erasure():
    pgserver = pytest.importorskip("pgserver")
    psycopg = pytest.importorskip("psycopg")
    migration = (Path(__file__).resolve().parents[2] / "supabase/migrations/"
                 "20261213054927_alpha_push_chat_branches.sql").read_text(encoding="utf-8")
    with tempfile.TemporaryDirectory() as local:
        with pgserver.get_server(Path(local) / "db", cleanup_mode="delete") as db:
            with psycopg.connect(db.get_uri(), autocommit=True) as conn:
                sql = conn.execute
                sql("""
                    create role anon;
                    create role authenticated;
                    create role service_role bypassrls;
                    create table public.users(id text primary key);
                    create table public.chat_sessions(
                      id text primary key, user_id text references public.users(id) on delete cascade
                    );
                    create table public.chat_messages(
                      id text primary key, session_id text references public.chat_sessions(id) on delete cascade,
                      role text not null, text text not null, transition jsonb, created_at timestamptz
                    );
                    grant all on all tables in schema public to service_role;
                    insert into public.users values ('p1'), ('p2');
                    insert into public.chat_sessions values ('s1','p1'), ('s2','p2');
                """)
                sql(migration)
                sql(migration)
                sql("set role anon")
                with pytest.raises(psycopg.errors.InsufficientPrivilege):
                    sql("select * from public.push_chat_turns")
                sql("set role service_role")
                branch_id = str(uuid.uuid4())

                def branch(key, user):
                    sql("""insert into public.push_chat_branches
                          (id,session_id,user_id,content_id,reference,title,origin_version,evidence)
                          values (%s,'s1',%s,%s,'{}','Card','v1','{}')""", (key, user, user))

                def turn(key, question):
                    sql("""insert into public.push_chat_turns
                          (id,branch_id,client_message_id,question,image_base64,state,generation_id,claim_token,answer_id)
                          values (gen_random_uuid(),%s,%s,%s,'image','generating','a', gen_random_uuid(),gen_random_uuid())""",
                        (key, question, question))

                def count(name):
                    return sql("select count(*) from " + name).fetchone()[0]

                branch(branch_id, "p1")
                assert count("chat_messages") == 0
                with pytest.raises(psycopg.errors.UniqueViolation):
                    branch(str(uuid.uuid4()), "p1")
                wrong_owner = str(uuid.uuid4())
                branch(wrong_owner, "p2")
                with pytest.raises(psycopg.errors.NoDataFound):
                    turn(wrong_owner, "cross-owner")
                assert count("push_chat_turns") == 0
                assert count("chat_messages") == 0
                turn(branch_id, "private question")
                assert count("chat_messages") == 1
                with pytest.raises(psycopg.errors.UniqueViolation):
                    turn(branch_id, "overlap")
                sql("update public.push_chat_turns set state='stopped'")
                with pytest.raises(psycopg.errors.UniqueViolation):
                    turn(branch_id, "private question")
                turn(branch_id, "follow-up")
                assert count("push_chat_turns") == 2
                assert count("chat_messages") == 1
                text, marker = sql("select text,transition from public.chat_messages").fetchone()
                assert not text and marker["kind"] == "push_branch" and marker["branch_id"] == branch_id
                assert "private" not in json.dumps(marker)
                sql("delete from public.push_chat_branches where id=%s", (branch_id,))
                assert count("chat_messages") == count("push_chat_turns") == 0
                branch(branch_id, "p1")
                turn(branch_id, "new")
                sql("delete from public.chat_sessions where id='s1'")
                assert count("push_chat_branches") == count("push_chat_turns") == count("chat_messages") == 0

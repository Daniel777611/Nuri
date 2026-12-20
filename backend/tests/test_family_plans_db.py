"""Validate Brain V2 storage in a disposable PostgreSQL; never load an app URL."""
import tempfile
from pathlib import Path
from uuid import uuid4

import pytest


def test_family_plan_access_revision_chain_and_deletion():
    pgserver = pytest.importorskip("pgserver")
    psycopg = pytest.importorskip("psycopg")
    schema = (Path(__file__).resolve().parents[1] / "docs" / "brain_v2_family_plans.sql").read_text(
        encoding="utf-8"
    )
    with tempfile.TemporaryDirectory() as local:
        with pgserver.get_server(Path(local) / "db", cleanup_mode="delete") as server:
            with psycopg.connect(server.get_uri(), autocommit=True) as db:
                sql = db.execute
                sql("""
                    create role anon;
                    create role authenticated;
                    create role service_role bypassrls;
                    create table public.users(id text primary key);
                    insert into public.users values ('a'), ('b');
                """)
                sql(schema)
                for client in ("anon", "authenticated"):
                    sql("set role " + client)
                    for obj in ("alpha_family_plan_versions", "alpha_family_plans"):
                        with pytest.raises(psycopg.errors.InsufficientPrivilege):
                            sql("select * from public." + obj)
                    sql("reset role")

                sql("set role service_role")
                plan, request = uuid4(), uuid4()

                def insert(owner, version, request_id):
                    sql("""insert into public.alpha_family_plan_versions
                        (user_id, id, version, request_id, plan)
                        values (%s, %s, %s, %s, '{}'::jsonb)""",
                        (owner, plan, version, request_id))

                insert("a", 1, request)
                insert("b", 1, request)
                insert("a", 2, uuid4())
                with pytest.raises(psycopg.errors.UniqueViolation):
                    insert("a", 3, request)
                with pytest.raises(psycopg.errors.UniqueViolation):
                    insert("a", 2, uuid4())
                with pytest.raises(psycopg.errors.InsufficientPrivilege):
                    sql("update public.alpha_family_plan_versions set version=4")
                assert sql("select user_id,version from public.alpha_family_plans order by 1").fetchall() == [
                    ("a", 2), ("b", 1)
                ]
                sql("delete from public.alpha_family_plan_versions where user_id='a'")
                with pytest.raises(psycopg.errors.ForeignKeyViolation):
                    insert("a", 3, uuid4())  # late edit after deletion
                assert sql("select user_id from public.alpha_family_plan_versions").fetchall() == [("b",)]
                sql("reset role")
                sql("delete from public.users where id='b'")
                assert sql("select count(*) from public.alpha_family_plan_versions").fetchone() == (0,)

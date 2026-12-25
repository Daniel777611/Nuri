"""Local-only PostgreSQL contract; NURI_POOL_BASE_SQL is a SQL file, never a live DSN."""
import os
from pathlib import Path
from tempfile import mkdtemp

import pytest
import psycopg
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

from backend.feed import reader_delivery as rd
from backend.tests.test_reader_v2 import _u1


def test_pool_rights_review_and_withdrawal(monkeypatch):
    base = os.getenv("NURI_POOL_BASE_SQL")
    if not base:
        pytest.skip("Point NURI_POOL_BASE_SQL to the private V1 create_pool.sql")
    pgserver = pytest.importorskip("pgserver")
    server = pgserver.get_server(mkdtemp(prefix="nuri-reader-pg-"), cleanup_mode="delete")
    try:
        uri = server.get_uri()
        monkeypatch.setattr(rd, "enabled", lambda: True)
        monkeypatch.setenv("NURI_REVIEWED_CONTENT_DATABASE_URL", "local-test")
        monkeypatch.setattr(rd.pool, "_connect", lambda _: psycopg.connect(uri, row_factory=dict_row))
        with psycopg.connect(uri, autocommit=True) as db:
            db.execute("create role anon; create role authenticated; create role service_role bypassrls")
            db.execute(Path(base).read_text(encoding="utf-8-sig"))
            ext = Path(__file__).resolve().parents[1] / "scripts/alpha_reader_editions.sql"
            db.execute(ext.read_text(encoding="utf-8-sig"))
            db.execute("set search_path to nuri_content_pool,public")
            for role in ("anon", "authenticated"):
                assert not db.execute("select has_table_privilege(%s,'available_reader_editions','select')",(role,)).fetchone()[0]
            assert not db.execute("select has_table_privilege('service_role','reader_editions','insert')").fetchone()[0]
            for rights in ("owned","link_only"):
                key, url = "fixture:"+rights, "https://example.org/"+rights
                sid = db.execute("""insert into sources(platform,source_type,original_url,canonical_url,title,publisher_name,language_code)
                    values ('fixture','article',%s,%s,'Four actions','Fixture','zh-CN') returning source_id""",(url,url)).fetchone()[0]
                db.execute("insert into source_approvals(source_id,reviewer_ref,approval_scope,evidence_ref) values (%s,'editor','test','proof')",(sid,))
                db.execute("insert into contents(content_id) values (%s)", (key,))
                db.execute("""insert into content_versions(content_id,version_no,source_id,content_type,title_zh,summary_zh,why_fit_zh,
                    language_code,rights_status,rights_evidence_ref,risk_level)
                    values (%s,1,%s,'U1','Four actions','Summary','Why','zh-CN',%s,'proof','low')""",(key,sid,rights))
                vf = db.execute("""insert into verifications(content_id,version_no,outcome,link_works,age_region_match,rights_checked,
                    quality_pass,safety_pass,evidence_ref,checker_ref) values (%s,1,'verified',true,true,true,true,true,'proof','checker')
                    returning verification_id""",(key,)).fetchone()[0]
                rv = db.execute("""insert into reviews(verification_id,decision,reviewer_ref,evidence_ref,rationale)
                    values (%s,'approved','editor','proof','Test') returning review_id""",(vf,)).fetchone()[0]
                ref = dict(content_id=key,version_no=1,review_id=rv)
                assert rd._lookup(ref,None) is None
                db.execute("""insert into reader_editions(content_id,version_no,review_id,release_evidence_ref,
                    specialist_evidence_ref,bundle) values (%s,1,%s,'proof','review-receipt',%s)""",(key,rv,Jsonb(_u1())))
                record = rd._lookup(ref,None)
                if rights == "link_only":
                    assert record is None
                else:
                    assert rd.projection(record,key,"U1","zh-CN")["publishable"]
                    db.execute("""insert into content_withdrawals(content_id,actor_ref,reason,evidence_ref)
                                  values (%s,'editor','test','proof')""",(key,))
                    assert rd._lookup(ref,None) is None
    finally:
        server.cleanup()

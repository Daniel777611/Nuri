"""Offline reviewed-pool expiry and activity counterexamples."""

from datetime import datetime, timedelta, timezone

from backend.nuri_core import reviewed_content


NOW = datetime(2030, 1, 1, 12, tzinfo=timezone.utc)
QUERY = "芝加哥亲子活动"


def activity(**changes):
    row = dict(
        content_id="event-chicago-001", version_no=1, content_type="U6",
        topic_key="local_activity", title_zh="芝加哥亲子活动",
        summary_zh="在芝加哥参加亲子活动。", why_fit_zh="适合幼儿家庭。",
        scenario="周末活动", language_code="zh-CN", audio_language_code=None,
        subtitle_language_code=None, age_min_months=12, age_max_months=36,
        region_code="US-IL", risk_level="low", valid_from=NOW - timedelta(days=1),
        valid_until=NOW + timedelta(days=1), activity_city="Chicago",
        activity_timezone="America/Chicago",
        activity_start_at=NOW + timedelta(hours=2),
        activity_end_at=NOW + timedelta(hours=4), activity_fee="free",
        registration_status="open", registration_closes_at=NOW + timedelta(hours=1),
        canonical_url="https://example.org/events/chicago-001", publisher_name="Example Venue",
        verification_id=12, verified_at=NOW - timedelta(hours=2),
        review_id=13, reviewed_at=NOW - timedelta(hours=1),
    )
    row.update(changes)
    return row


def selected(rows, now=NOW):
    return reviewed_content.select(rows, QUERY, age_months=24, language="zh-CN",
                                   region="US-IL", now=now)


def test_verified_future_activity_renders_only_its_original_link():
    rows = selected([activity()])
    assert [row["content_id"] for row in rows] == ["event-chicago-001"]
    block = reviewed_content.render(rows)
    assert "event-chicago-001" in block
    assert "https://example.org/events/chicago-001" in block


def test_activity_missing_or_invalid_time_and_timezone_cannot_render():
    variants = [
        activity(activity_start_at=None),
        activity(activity_start_at=NOW.replace(tzinfo=None)),
        activity(activity_timezone=None),
        activity(activity_timezone=""),
        activity(activity_timezone="Mars/Olympus"),
        activity(activity_start_at=NOW),
        activity(activity_end_at=NOW),
        activity(activity_end_at=None),
        activity(activity_end_at=NOW + timedelta(hours=1)),
    ]
    for row in variants:
        assert selected([row]) == [], row
        assert reviewed_content.render(selected([row])) == ""


def test_activity_registration_and_end_boundaries_are_exclusive():
    for row in (
        activity(registration_status="closed"),
        activity(registration_status="waitlist"),
        activity(registration_status=None),
        activity(registration_closes_at=NOW),
        activity(activity_end_at=NOW),
        activity(valid_until=NOW),
    ):
        assert selected([row]) == []
    assert selected([activity(registration_closes_at=NOW + timedelta(microseconds=1))])


def test_activity_prompt_has_real_local_times_including_date_and_offset():
    # The hour repeats in Chicago. The UTC instants are different.
    start = datetime(2026, 11, 1, 6, 30, tzinfo=timezone.utc)
    now = start - timedelta(hours=3)
    row = activity(
        verified_at=now - timedelta(hours=2), reviewed_at=now - timedelta(hours=1),
        valid_from=now, valid_until=start + timedelta(days=1),
        activity_start_at=start, activity_end_at=start + timedelta(hours=1),
        registration_closes_at=start - timedelta(hours=1),
    )
    block = reviewed_content.render(selected([row], now=now))
    assert "Chicago" in block and "America/Chicago" in block
    assert "2026-11-01 01:30-05:00" in block and "2026-11-01 01:30-06:00" in block
    assert "2026-11-01 00:30-05:00" in block


def test_latest_review_must_follow_verification_and_validity_is_exact():
    assert selected([activity(reviewed_at=NOW - timedelta(hours=3))]) == []
    assert selected([activity(valid_from=NOW + timedelta(microseconds=1))]) == []
    assert selected([activity(valid_until=NOW)]) == []
    assert selected([activity(valid_from=NOW)])


def test_withdrawn_or_unapproved_view_empty_means_no_fallback_or_source(monkeypatch):
    # V1 excludes withdrawn/unapproved rows in available_contents. The view has
    # no withdrawal flag to infer from a row, so model that contract with []
    # rather than inventing a client-side field or falling back to an old row.
    monkeypatch.setattr(reviewed_content, "enabled", lambda: True)
    monkeypatch.setattr(reviewed_content, "fetch_available", lambda **_kw: [])
    assert reviewed_content.retrieve(QUERY, age_months=24, language="zh-CN",
                                     region="US-IL") == ""
    assert "from nuri_content_pool.available_contents" in reviewed_content._SELECT

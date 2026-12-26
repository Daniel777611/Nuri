"""Offline trace contract for one generated and one dispatched notification."""

from types import SimpleNamespace

import pytest

from backend import execution_trace as xt, push_service as ps


@pytest.fixture
def anyio_backend():
    return "asyncio"


@pytest.fixture
def traces(monkeypatch):
    saved = []
    monkeypatch.setattr(xt, "_enabled", True)
    monkeypatch.setattr(xt, "_ref", lambda prefix, value: prefix + "synthetic")
    monkeypatch.setattr(xt._Trace, "save", lambda self, revision, row: saved.append(row))
    return saved


class FakeDb:
    def __init__(self, event):
        self.event = event
        self.current = ""

    def rpc(self, *args, **kwargs):
        self.current = "rpc"
        return self

    def table(self, name):
        self.current = name
        return self

    def execute(self):
        if self.current == "rpc":
            return SimpleNamespace(data=[self.event.copy()])
        if self.current == "push_devices":
            return SimpleNamespace(data=[{
                "id": "device-synthetic", "platform": "ios", "apns_token": "synthetic",
                "apns_environment": "production", "permission_status": "authorized",
                "bundle_id": "com.example.synthetic",
            }])
        return SimpleNamespace(data=[])

    def __getattr__(self, name):
        return lambda *args, **kwargs: self


class FakeSender:
    def __init__(self, configured, mode="accepted"):
        self.ready = configured
        self.mode = mode

    def configured(self):
        return self.ready

    async def send_alert(self, **kwargs):
        return SimpleNamespace(
            accepted=self.mode == "accepted", retryable=self.mode == "retryable",
            deactivate_token=False,
            apns_id="synthetic", http_status=200, reason="", latency_ms=12,
        )


@pytest.mark.anyio
async def test_generation_records_candidate_and_links_queued_event(monkeypatch, traces):
    async def present(*args, **kwargs):
        return {"id": "event-synthetic"}

    async def absent(*args, **kwargs):
        return None

    for name, entry in (
        ("_generate_care_event_impl", ps.generate_care_event),
        ("_generate_post_event_impl", ps.generate_post_event),
        ("_generate_video_event_impl", ps.generate_video_event),
        ("_generate_local_activity_event_impl", ps.generate_local_activity_event),
    ):
        monkeypatch.setattr(ps, name, present)
        assert (await entry(None, "user-synthetic"))["id"] == "event-synthetic"
        monkeypatch.setattr(ps, name, absent)
        assert await entry(None, "user-synthetic") is None

    assert [row["facts"]["status"] for row in traces] == ["ok", "skipped"] * 4
    assert all(row["facts"]["link"] == "r-synthetic" for row in traces[::2])
    assert all(not row["facts"]["link"] for row in traces[1::2])


@pytest.mark.anyio
@pytest.mark.parametrize("ready, mode, expected_status, expected_reason", [
    (False, "accepted", "partial", "push_not_configured"),
    (True, "accepted", "ok", "sent"),
    (True, "retryable", "partial", "retryable_apns_error"),
    (True, "rejected", "error", "all_devices_rejected"),
])
async def test_dispatch_records_delay_or_provider_acceptance(
    monkeypatch, traces, ready, mode, expected_status, expected_reason,
):
    event = {"id": "event-synthetic", "user_id": "user-synthetic", "type": "follow_up",
             "title": "synthetic", "body": "synthetic", "data": {}, "attempt_count": 2}
    db = FakeDb(event)
    monkeypatch.setattr(ps, "_SENDERS", {"ios": FakeSender(ready, mode)})
    monkeypatch.setattr(ps.push_policy, "enabled", lambda: False)
    monkeypatch.setattr(ps, "_preferences", lambda *args, **kwargs: {"enabled": True, "max_per_day": 0})
    monkeypatch.setattr(ps, "in_quiet_hours", lambda *args: False)

    counts = await ps.dispatch_due_notifications(db)
    assert counts["claimed"] == 1
    assert counts["sent"] == (1 if ready and mode == "accepted" else 0)
    assert len(traces) == 1
    row = traces[0]
    assert row["facts"]["status"] == expected_status
    assert row["facts"]["link"] == "r-synthetic"
    steps = row["contributions"]["steps"]
    assert any(step["reason"] == expected_reason for step in steps)
    if ready:
        assert any(step["stage"] == "服务商响应" and step["reason"] == mode for step in steps)
        assert {"偏好校验", "通知类型校验", "静默时段校验", "频控校验", "设备筛选"}.issubset(
            {step["stage"] for step in steps}
        )


def test_dispatch_reason_never_passes_arbitrary_error_text():
    assert ps._trace_dispatch_reason("private text", "other") == "other"


@pytest.mark.anyio
async def test_dispatch_exception_closes_the_event_trace(monkeypatch, traces):
    event = {"id": "event-synthetic", "user_id": "user-synthetic", "type": "follow_up",
             "title": "synthetic", "body": "synthetic", "data": {}, "attempt_count": 1}
    monkeypatch.setattr(ps, "_SENDERS", {"ios": FakeSender(True)})
    monkeypatch.setattr(ps, "_preferences", lambda *args, **kwargs: {"enabled": True, "max_per_day": 0})
    monkeypatch.setattr(ps, "in_quiet_hours", lambda *args: (_ for _ in ()).throw(RuntimeError()))
    monkeypatch.setattr(ps.push_policy, "enabled", lambda: False)
    with pytest.raises(RuntimeError):
        await ps.dispatch_due_notifications(FakeDb(event))
    assert len(traces) == 1
    assert traces[0]["facts"]["status"] == "error"

@pytest.mark.anyio
async def test_compose_only_has_no_unsaved_event_link(monkeypatch, traces):
    async def prepared(*args, **kwargs):
        return {"title": "synthetic"}

    monkeypatch.setattr(ps, "_generate_care_event_impl", prepared)
    assert await ps.generate_care_event(None, "user-synthetic", compose_only=True)
    assert traces[0]["facts"]["status"] == "ok"
    assert not traces[0]["facts"]["link"]

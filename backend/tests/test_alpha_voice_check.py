import base64
import json
from pathlib import Path

import pytest

from backend.scripts import alpha_voice_check as probe


def test_vercel_accepts_build_command_length():
    config = Path(__file__).resolve().parents[2] / "vercel.json"
    command = json.loads(config.read_text(encoding="utf-8"))["buildCommand"]
    assert len(command) <= 256


@pytest.fixture
def isolated(monkeypatch):
    calls = []

    class Fake:
        status = 200

        def __init__(self, host, timeout):
            assert host == "api.elevenlabs.io" and timeout == 20

        def request(self, method, path, body, headers):
            self.text = json.loads(body)["text"]
            assert method == "POST" and headers["xi-api-key"] == "synthetic-not-secret"
            calls.append(path)

        def getresponse(self):
            return self

        def read(self, limit):
            return json.dumps({
                "alignment": {"characters": list(self.text)},
                "audio_base64": base64.b64encode(b"\x01\x00" * 24000).decode()
            }).encode()

        def close(self):
            pass

    monkeypatch.setattr(probe.http.client, "HTTPSConnection", Fake)
    return {"VERCEL_ENV": "preview", "VERCEL_GIT_COMMIT_REF": "Testing-Backend-Alpha",
            "VERCEL_GIT_REPO_OWNER": "Daniel777611", "VERCEL_GIT_REPO_SLUG": "Nuri",
            "NURI_VOICE_CHECK_SHA": "a" * 40, "VERCEL_GIT_COMMIT_SHA": "a" * 40,
            "NURI_ALPHA_FEATURES": "1", "ELEVENLABS_API_KEY": "synthetic-not-secret",
            "SUPABASE_URL": "https://kyxnnrmyzmdutqylsxpw.supabase.co"}, Fake, calls


def test_checks_only_on_requested_commit(isolated, capsys):
    env, _, calls = isolated
    probe.check({})
    probe.check({**env, "VERCEL_GIT_COMMIT_SHA": "b" * 40})
    assert not calls
    probe.check(env)
    assert calls == ["/v1/text-to-speech/r6qgCCGI7RWKXCagm158/with-timestamps?output_format=pcm_24000"]
    log = capsys.readouterr().out
    assert "frames=24000" in log and "synthetic" not in log and "你好" not in log


@pytest.mark.parametrize("key", ["VERCEL_ENV", "VERCEL_GIT_COMMIT_REF", "VERCEL_GIT_REPO_OWNER",
                                "VERCEL_GIT_REPO_SLUG", "NURI_ALPHA_FEATURES", "SUPABASE_URL",
                                "ELEVENLABS_API_KEY"])
def test_rejects_unverified_target(isolated, key):
    env, _, calls = isolated
    env[key] = ""
    with pytest.raises(SystemExit, match="configuration mismatch"):
        probe.check(env)
    assert not calls


def test_git_checkout_fallback_and_missing_revision(isolated, monkeypatch):
    env, _, calls = isolated
    sha = env.pop("VERCEL_GIT_COMMIT_SHA")
    monkeypatch.setattr(probe, "checked_out_sha", lambda: "")
    with pytest.raises(SystemExit, match="missing Git revision"):
        probe.check(env)
    assert not calls
    monkeypatch.setattr(probe, "checked_out_sha", lambda: sha)
    probe.check(env)
    assert len(calls) == 1


def test_no_redirect_or_retry(isolated):
    env, fake, calls = isolated
    fake.status = 302
    with pytest.raises(SystemExit, match="HTTP 302"):
        probe.check(env)
    assert len(calls) == 1


def test_explicit_preview_selector_requires_matching_checkout_and_isolated_settings(isolated, monkeypatch):
    env, _, calls = isolated
    sha = env["VERCEL_GIT_COMMIT_SHA"]
    env = {k: v for k, v in env.items() if not k.startswith("VERCEL_")}
    env.update(NURI_ALPHA_VOICE="anna_su", NURI_VOICE_CHECK_SHA=probe.PREVIEW_SCOPE + sha)
    monkeypatch.setattr(probe, "checked_out_sha", lambda: "c" * 40)
    probe.check(env)
    monkeypatch.setattr(probe, "checked_out_sha", lambda: sha)
    for k, v in {
        "VERCEL_ENV": "production", "VERCEL_GIT_REPO_OWNER": "other",
        "VERCEL_GIT_REPO_SLUG": "other", "VERCEL_GIT_COMMIT_REF": "main",
        "VERCEL_GIT_COMMIT_SHA": "b" * 40, "NURI_ALPHA_FEATURES": "0",
        "NURI_ALPHA_VOICE": "", "SUPABASE_URL": "https://else.invalid",
        "NURI_VOICE_CHECK_SHA": "other:" + sha,
    }.items():
        with pytest.raises(SystemExit):
            probe.check({**env, k: v})
    assert not calls
    probe.check(env)
    assert len(calls) == 1

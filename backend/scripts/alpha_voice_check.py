"""Optional preflight. One fixed utterance per explicitly selected Alpha build."""
import http.client
import io
import json
import os
import re
import subprocess
import time
import wave
from urllib.parse import urlsplit

from backend import eleven_wire as wire


# The dashboard may scope a selector to this exact Preview branch even when
# its builder does not inject VERCEL_GIT_*. Only that explicit selector format
# authorizes using the checkout as independent proof of the reviewed commit.
PREVIEW_SCOPE = "ordashtech/nuri:preview:Testing-Backend-Alpha:"


def checked_out_sha():
    try:
        return subprocess.check_output(
            ["git", "rev-parse", "--verify", "HEAD"], stderr=subprocess.DEVNULL,
            timeout=3, text=True,
        ).strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def check(env):
    selection = env.get("NURI_VOICE_CHECK_SHA", "").strip()
    if not selection:
        print("Alpha voice preflight: not selected")
        return
    scoped = selection.startswith(PREVIEW_SCOPE)
    sha = selection[len(PREVIEW_SCOPE):] if scoped else selection
    if not re.fullmatch("[0-9a-f]{40}", sha):
        raise SystemExit("Alpha voice preflight: invalid selector")
    injected = env.get("VERCEL_GIT_COMMIT_SHA", "").strip()
    actual = checked_out_sha() if scoped or not injected else injected
    if not re.fullmatch("[0-9a-f]{40}", actual):
        raise SystemExit("Alpha voice preflight: missing Git revision")
    if sha != actual:
        print("Alpha voice preflight: another revision selected")
        return
    def matches(name, expected):
        value = env.get(name, "")
        return (scoped and not value) or value == expected

    checks = {
        "revision": not injected or injected == actual,
        "preview": matches("VERCEL_ENV", "preview"),
        "branch": matches("VERCEL_GIT_COMMIT_REF", "Testing-Backend-Alpha"),
        "owner": matches("VERCEL_GIT_REPO_OWNER", "Daniel777611"),
        "repository": matches("VERCEL_GIT_REPO_SLUG", "Nuri"),
        "provider": not scoped or env.get("NURI_ALPHA_VOICE") == "anna_su",
        "alpha": env.get("NURI_ALPHA_FEATURES") == "1",
        "database": env.get("SUPABASE_URL", "").rstrip("/") == "https://kyxnnrmyzmdutqylsxpw.supabase.co",
        "voice": bool(env.get("ELEVENLABS_API_KEY", "").strip()),
    }
    missing = ", ".join(name for name, ok in checks.items() if not ok)
    if missing:
        raise SystemExit("Alpha voice preflight: configuration mismatch: " + missing)
    text = "你好，我是 Nuri。今天过得怎么样？"
    dest = urlsplit(wire.URL)
    if dest.scheme != "https" or dest.netloc != "api.elevenlabs.io":
        raise SystemExit("Alpha voice preflight: invalid destination")
    start = time.monotonic()
    conn = http.client.HTTPSConnection(dest.hostname, timeout=20)
    try:
        conn.request("POST", dest.path + "?output_format=" + wire.FORMAT,
                     body=json.dumps(wire.request_body(text)).encode(),
                     headers={"Content-Type": "application/json",
                              "xi-api-key": env["ELEVENLABS_API_KEY"].strip()})
        res = conn.getresponse()
        if res.status != 200:
            raise SystemExit(f"Alpha voice preflight: HTTP {res.status}")
        data = res.read(4_000_001)
        if len(data) > 4_000_000:
            raise ValueError
        with wave.open(io.BytesIO(wire._wav(json.loads(data), text))) as wav:
            frames = wav.getnframes()
            if frames < wire.PCM_RATE // 2 or not any(wav.readframes(frames)):
                raise ValueError
    except Exception:
        raise SystemExit("Alpha voice preflight: invalid response or connection") from None
    finally:
        conn.close()
    print(f"Alpha voice preflight: OK anna_su {wire.FORMAT} frames={frames} "
          f"elapsed_ms={round((time.monotonic() - start) * 1000)}")


if __name__ == "__main__":
    check(os.environ)

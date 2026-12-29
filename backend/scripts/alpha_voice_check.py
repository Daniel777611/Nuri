"""Optional preflight. One fixed utterance per explicitly selected Alpha build."""
import http.client
import io
import json
import os
import re
import time
import wave
from urllib.parse import urlsplit

from backend import eleven_wire as wire


def check(env):
    sha = env.get("NURI_VOICE_CHECK_SHA", "")
    if not sha or sha != env.get("VERCEL_GIT_COMMIT_SHA"):
        return
    if not (re.fullmatch("[0-9a-f]{40}", sha)
            and env.get("VERCEL_ENV") == "preview"
            and env.get("VERCEL_GIT_COMMIT_REF") == "Testing-Backend-Alpha"
            and env.get("VERCEL_GIT_REPO_OWNER", "").lower() == "daniel777611"
            and env.get("VERCEL_GIT_REPO_SLUG", "").lower() == "nuri"
            and env.get("NURI_ALPHA_FEATURES") == "1"
            and env.get("SUPABASE_URL", "").rstrip("/") == "https://kyxnnrmyzmdutqylsxpw.supabase.co"
            and env.get("ELEVENLABS_API_KEY", "").strip()):
        raise SystemExit("Alpha voice preflight: configuration mismatch")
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

"""Fail-closed YouTube metadata probe for an already identified video.

The request contains only a validated video ID. It never includes a user,
household context, search phrase, or a URL supplied by an external result.
An oEmbed response is a reachability signal, not proof of playback in every
country or on every device; a failed or ambiguous response is unavailable.
"""

from __future__ import annotations

import json
import re
from urllib.parse import quote
from urllib.request import HTTPRedirectHandler, Request, build_opener

import anyio


_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, request, fp, code, msg, headers, newurl):
        return None


def probe(video_id: str, *, opener=None) -> bool:
    """Check a specific YouTube work without following redirects or URLs in data."""
    if not isinstance(video_id, str) or not _ID.fullmatch(video_id):
        return False
    watch = f"https://www.youtube.com/watch?v={video_id}"
    endpoint = "https://www.youtube.com/oembed?format=json&url=" + quote(watch, safe="")
    try:
        client = opener or build_opener(_NoRedirect())
        with client.open(Request(endpoint, headers={"Accept": "application/json"}), timeout=3) as response:
            if response.status != 200:
                return False
            raw = response.read(32769)
        if len(raw) > 32768:
            return False
        data = json.loads(raw)
        return (isinstance(data, dict) and data.get("provider_name") == "YouTube"
                and data.get("type") == "video" and bool(str(data.get("title") or "").strip())
                and video_id in str(data.get("html") or ""))
    except (OSError, ValueError, TypeError, KeyError):
        return False


async def available(video_id: str) -> bool:
    """Always probe on use: a prior success never certifies today's video."""
    try:
        return await anyio.to_thread.run_sync(lambda: probe(video_id))
    except Exception:
        return False

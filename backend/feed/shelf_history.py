"""Bounded owner-only learning receipts. No text, images, or account details.

Stored under the same encrypted snapshot namespace and deletion rule. A receipt
is a pointer and an exclusion list, never authority to read the pointed content.
"""
from __future__ import annotations

import json
from datetime import date, datetime, timezone
from hashlib import sha256

import anyio

from backend import runtime, stores
from backend.recommendation_snapshots import snapshot_storage_prefix, _snapshot_cipher


def fingerprint(value):
    return sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()[:32]


def _key(uid):
    return snapshot_storage_prefix(uid) + "shelf-days-v1"


def _cipher(uid):
    if not stores.RECOMMENDATION_SNAPSHOT_SECRET:
        raise ValueError("snapshot storage unavailable")
    return _snapshot_cipher(stores.RECOMMENDATION_SNAPSHOT_SECRET + ":" + _key(uid))


async def load(uid):
    sb = runtime.get_supabase()
    if not sb:
        return {}, None
    rows = await anyio.to_thread.run_sync(lambda: sb.table("app_settings").select("value,updated_at")
        .eq("key", _key(uid)).limit(1).execute().data)
    if not rows:
        return {}, None
    row = rows[0]
    return json.loads(_cipher(uid).decrypt(row["value"].encode())), row["updated_at"]


async def freeze(uid, day, receipts, prior):
    sb = runtime.get_supabase()
    if not sb:
        return receipts
    history, revision = prior
    stamp = day.isoformat()
    if stamp in history:
        return history[stamp]
    if not receipts:
        return []
    # No stale concurrent write when two devices open the first shelf together.
    history = {k: v for k, v in history.items() if abs((day - date.fromisoformat(k)).days) <= 14}
    history[stamp] = receipts
    payload = dict(value=_cipher(uid).encrypt(json.dumps(history).encode()).decode(),
                   updated_at=datetime.now(timezone.utc).isoformat())

    def write():
        table = sb.table("app_settings")
        if revision:
            return table.update(payload).eq("key", _key(uid)).eq("updated_at", revision).execute().data
        try:
            return table.insert(dict(payload, key=_key(uid))).execute().data
        except Exception as exc:
            if "23505" not in str(exc):
                raise
            return []

    if await anyio.to_thread.run_sync(write):
        return receipts
    latest, _ = await load(uid)
    return latest.get(stamp, [])

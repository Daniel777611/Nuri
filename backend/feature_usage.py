"""Server-observed product actions shared by admin usage reports."""

import logging
import uuid

import anyio

from . import runtime

logger = logging.getLogger(__name__)


async def record(user_id: str, feature: str, action: str = "use", *,
                 event_key: str | None = None, target_id: str | None = None) -> bool:
    """Record only the event metadata after the feature's authorization and success."""
    sb = runtime.get_supabase()
    if sb is None:
        return False
    row = {"user_id": user_id, "feature": feature, "action": action, "target_id": target_id}
    if event_key:
        row["client_event_id"] = str(uuid.uuid5(uuid.NAMESPACE_URL, f"nuri-usage:{feature}:{action}:{event_key}"))

    def save():
        table = sb.table("user_feature_events")
        query = (table.upsert(row, on_conflict="user_id,client_event_id", ignore_duplicates=True)
                 if event_key else table.insert(row))
        return bool(query.execute().data)

    try:
        with anyio.move_on_after(0.8):
            return await anyio.to_thread.run_sync(save, abandon_on_cancel=True)
    except Exception as exc:
        logger.warning("feature_event_write_failed", extra={"feature": feature, "error_type": type(exc).__name__})
    return False


async def record_chat_input(user_id: str, message_id: str, *, typed: bool, recognized_image: bool) -> None:
    if typed:
        await record(user_id, "chat_typed_input", event_key=message_id, target_id=message_id)
    if recognized_image:
        await record(user_id, "chat_image_recognition", event_key=message_id, target_id=message_id)

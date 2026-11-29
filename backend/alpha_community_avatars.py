"""Resolve the generated portrait catalog for verified Alpha Community seed profiles."""

from functools import lru_cache
import logging
from pathlib import Path

from backend import runtime
from backend.alpha_community_seed import ABOUT_PREFIX, PERSONAS_PATH, bot_user_id, load_personas


PORTRAIT_VERSION = "20261129"
PORTRAIT_ROUTE = f"/generated-avatars/{PORTRAIT_VERSION}"
PORTRAIT_ROOT = PERSONAS_PATH.parent / "alpha-community-avatars" / PORTRAIT_VERSION

logger = logging.getLogger(__name__)


@lru_cache(maxsize=1)
def _catalog() -> dict[str, str]:
    try:
        return {
            bot_user_id(persona["slug"]): f"{persona['slug']}.jpg"
            for persona in load_personas()
        }
    except (OSError, ValueError):
        # Community still works if an optional portrait fixture is unavailable.
        logger.warning("Alpha Community portrait identity fixture is unavailable")
        return {}


def portrait_filename(profile: dict) -> str | None:
    about = profile.get("about")
    if not isinstance(about, str) or not about.startswith(ABOUT_PREFIX):
        return None
    if not runtime.alpha_features_available():
        return None
    # The row's account ID is assigned by the database, never profile input.
    return _catalog().get(str(profile.get("user_id")))


def portrait_file(filename: str) -> Path | None:
    if not runtime.alpha_features_available() or filename not in _catalog().values():
        return None
    path = PORTRAIT_ROOT / filename
    return path if path.is_file() else None

"""International Alpha manual intake. Preview only; never write or fetch a link.

V1's service role cannot approve a source or sign a version review. An admin
key is not an identified reviewer, and a creator is not a V1 source item.
"""
from __future__ import annotations

import os
import re
from typing import Literal
from urllib.parse import parse_qsl, urlsplit

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.exceptions import RequestValidationError
from fastapi.routing import APIRoute
from pydantic import BaseModel, ConfigDict, Field, model_validator

from backend import runtime
from backend.feed import daily_post, daily_video

_HOSTS = {
    "youtube": {"youtube.com", "www.youtube.com", "m.youtube.com", "youtu.be"},
    "instagram": {"instagram.com", "www.instagram.com"},
    "facebook": {"facebook.com", "www.facebook.com", "m.facebook.com"},
    "xiaohongshu": {"xiaohongshu.com", "www.xiaohongshu.com"},
}
_PRIVATE = {"Cache-Control": "private, no-store", "Vary": "X-Admin-Key, X-Nuri-Dashboard-Source"}
_DISABLED = "当前仅可预览。尚未接入受控收录、博主范围和实名审核写入。"
_INVALID = "请核对平台、收录范围和公开原链接。请勿使用短链、搜索页或登录链接。"


class _PrivateRoute(APIRoute):
    """Do not reflect submitted URLs or Pydantic's rejected input in errors."""

    def get_route_handler(self):
        handle = super().get_route_handler()

        async def private(request: Request):
            try:
                response = await handle(request)
            except RequestValidationError:
                raise HTTPException(422, "请核对必填项、月龄区间、审核范围和依据。", headers=_PRIVATE) from None
            except HTTPException as exc:
                exc.headers = {**(exc.headers or {}), **_PRIVATE}
                raise
            response.headers.update(_PRIVATE)
            return response

        return private


def _only_alpha(request: Request):
    ref = os.getenv("VERCEL_GIT_COMMIT_REF")
    if (ref and ref != "Testing-Backend-Alpha") or not runtime.alpha_features_available():
        raise HTTPException(404, "Not found")
    if request.headers.getlist("x-nuri-dashboard-source") not in ([], ["testing"]):
        raise HTTPException(403, "内容池仅限国际 Alpha 测试库。")


class Candidate(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True, strict=True)

    platform: Literal["xiaohongshu", "facebook", "instagram", "youtube"]
    scope: Literal["item", "creator"]
    url: str = Field(min_length=1, max_length=2048)
    title: str = Field(min_length=1, max_length=180)
    topic: str = Field(min_length=1, max_length=80)
    stage: str = Field(min_length=1, max_length=80)
    age_min_months: int | None = Field(default=None, ge=0, le=999)
    age_max_months: int | None = Field(default=None, ge=0, le=999)

    @model_validator(mode="after")
    def check_range(self):
        lo, hi = self.age_min_months, self.age_max_months
        if (lo is None) != (hi is None) or (lo is not None and hi is not None and lo > hi):
            raise ValueError("invalid month range")
        return self


class ReviewPreview(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True, strict=True)

    candidate: Candidate
    proposal: Literal["item", "creator_all", "reject"]
    evidence_ref: str = Field(min_length=1, max_length=160)
    rationale: str = Field(min_length=1, max_length=500)

    @model_validator(mode="after")
    def check_scope(self):
        expected = "item" if self.candidate.scope == "item" else "creator_all"
        if self.proposal not in ("reject", expected):
            raise ValueError("review scope mismatch")
        return self


def _creator(platform: str, path: str, query: dict) -> str | None:
    if platform == "youtube":
        if re.fullmatch(r"/(?:@[\w.-]{1,50}|channel/UC[\w-]{22}|(?:user|c)/[\w.-]{1,80})", path):
            return "https://www.youtube.com" + path
    elif platform == "xiaohongshu":
        if re.fullmatch(r"/user/profile/[A-Fa-f0-9]{24}", path):
            return "https://www.xiaohongshu.com" + path
    elif platform == "facebook" and path == "/profile.php":
        if re.fullmatch(r"[0-9]+", query.get("id", "")):
            return "https://www.facebook.com/profile.php?id=" + query["id"]
    elif (re.fullmatch(r"/[A-Za-z0-9_][A-Za-z0-9_.]{0,79}", path)
          and path[1:].lower() not in {
              "explore", "accounts", "login", "signup", "groups", "marketplace", "home",
              "pages", "watch", "videos", "search", "share", "reel", "reels", "stories",
              "posts", "p", "tv", "events", "help", "settings", "direct", "about",
          } and ".php" not in path.lower()):
        return f"https://www.{platform}.com" + path
    return None


def _item(platform: str, host: str, path: str, query: dict) -> str | None:
    if platform == "youtube":
        if host == "youtu.be" and re.fullmatch(r"/[a-zA-Z0-9_-]{11}", path):
            return daily_video.watch_url(path[1:])
        if host != "youtu.be" and path == "/watch" and re.fullmatch(r"[a-zA-Z0-9_-]{11}", query.get("v", "")):
            return daily_video.watch_url(query["v"])
    elif platform == "xiaohongshu":
        match = re.fullmatch(r"/(?:explore|discovery/item)/([A-Fa-f0-9]{24})", path)
        if match:
            return "https://www.xiaohongshu.com/explore/" + match[1].lower()
    elif platform == "instagram":
        match = re.fullmatch(r"/(?:[a-zA-Z0-9_.]+/)?(p|reel|reels|tv)/([a-zA-Z0-9_-]{5,})(?:/[\w-]+)?", path)
        if match:
            return daily_post.canonical_post_url(f"https://www.instagram.com/{match[1]}/{match[2]}")
    elif platform == "facebook":
        base = "https://www.facebook.com" + path
        if re.fullmatch(
            r"/(?:groups/[\w.-]+/(?:posts|permalink)/[0-9]+|reel/[0-9]+|"
            r"[\w.-]+/(?:posts|videos)/(?:[a-zA-Z0-9_-]+|[\w-]+/[0-9]+))", path
        ):
            return daily_post.canonical_post_url(base)
        if path in ("/story.php", "/permalink.php") and all(
            re.fullmatch(r"[0-9]+", query.get(key, "")) for key in ("story_fbid", "id")
        ):
            return f"{base}?story_fbid={query['story_fbid']}&id={query['id']}"
        if path == "/watch" and re.fullmatch(r"[0-9]+", query.get("v", "")):
            return base + "?v=" + query["v"]
    return None


def _normalize(candidate: Candidate) -> str:
    raw = candidate.url
    try:
        parsed = urlsplit(raw)
        pairs = parse_qsl(parsed.query, keep_blank_values=True, max_num_fields=32)
    except ValueError:
        raise HTTPException(422, _INVALID) from None
    host = parsed.netloc.lower()
    query = dict(pairs)
    if (parsed.scheme != "https" or host not in _HOSTS[candidate.platform]
            or re.search(r"[\s\\\x00-\x1f\x7f]", raw) or parsed.fragment
            or any(segment in (".", "..") for segment in parsed.path.split("/"))
            or len(query) != len(pairs)
            or any(k.lower() in {"access_token", "refresh_token", "password", "jwt", "authorization", "api_key"}
                   for k in query)):
        raise HTTPException(422, _INVALID)
    path = parsed.path.removesuffix("/")
    if candidate.scope == "creator":
        if host == "youtu.be" or set(query) & {"v", "fbid", "story_fbid"}:
            raise HTTPException(422, _INVALID)
        url = _creator(candidate.platform, path, query)
    else:
        url = _item(candidate.platform, host, path, query)
    if not url or daily_post.is_blocked(url):
        raise HTTPException(422, _INVALID)
    return url


def _preview(candidate: Candidate):
    return {
        "candidate": {**candidate.model_dump(), "url": _normalize(candidate)},
        "mode": "preview_only", "saved": False, "verified": False, "approved": False, "eligible": False,
    }


def make_router(require_admin) -> APIRouter:
    router = APIRouter(
        prefix="/admin/content-pool", route_class=_PrivateRoute,
        dependencies=[Depends(require_admin), Depends(_only_alpha)],
    )

    @router.get("")
    async def capabilities():
        return {"mode": "preview_only", "can_submit": False, "can_approve": False, "reason": _DISABLED}

    @router.post("/preview")
    async def preview(candidate: Candidate):
        return _preview(candidate)

    @router.post("/review-preview")
    async def review_preview(review: ReviewPreview):
        # Normalize again. Nothing reported by the browser establishes verification.
        return {**_preview(review.candidate), "proposal": review.proposal}

    @router.post("")
    @router.post("/review")
    async def write_disabled():
        raise HTTPException(409, _DISABLED)

    return router

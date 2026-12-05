"""The /admin usage dashboard: testers, presence, conversation, and topics.

Four sources, joined in Python rather than in SQL views so there is nothing
extra to keep migrated:

* `users` — who exists, when they joined, and whether they count as a tester
  (`is_internal` false, email verified).
* `chat_messages` (role = user) through `chat_sessions` — whether and how much
  a parent talked each day. Only timestamps are read, never text.
* `user_visits` — presence: one row per visit, extended by the app's heartbeat.
  Only exists from the day it shipped.
* `chat_turn_logs.route_topic` — the router's short topic label per turn,
  bucketed here into a handful of categories.

`build_overview` is pure and does all the arithmetic; `fetch_sources` is the
only part that talks to Supabase.
"""

from __future__ import annotations

import re
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone
from typing import Optional, Sequence
from zoneinfo import ZoneInfo

#: Beats arrive every 60s; a visit survives one lost beat plus some slack.
VISIT_GAP_S = 180
MAX_DAYS = 90
PAGE_SIZE = 1000
#: Upper bound on rows read per source, so a window can't turn one admin page
#: load into an unbounded scan. Hitting it is reported as `truncated`.
ROW_CAP = 50_000

# ── Accounts ─────────────────────────────────────────────────────────────────

_PLACEHOLDER = re.compile(
    r"(@example\.(com|org|net)$|@x\.com$|^automated_test_|^test_)", re.IGNORECASE,
)


def looks_internal(email: str) -> bool:
    """The same rule the migration backfilled with, for a database that
    hasn't run it yet."""
    return bool(_PLACEHOLDER.search(email or ""))


def is_internal(user: dict) -> bool:
    if "is_internal" in user and user["is_internal"] is not None:
        return bool(user["is_internal"])
    return looks_internal(str(user.get("email") or ""))


def is_verified(user: dict) -> bool:
    # A database without the verification column predates the requirement:
    # everyone there was able to use the app.
    return "email_verified_at" not in user or bool(user.get("email_verified_at"))


# ── Topics ───────────────────────────────────────────────────────────────────
# First match wins, so the more specific buckets come first: "夜奶" is a sleep
# question before it is a feeding one, "发烧不吃" is health before food. This is
# a keyword heuristic over a 40-character label — good for proportions, not
# for auditing a single turn.

TOPIC_CATEGORIES: list[tuple[str, str, tuple[str, ...]]] = [
    ("health", "健康就医", (
        "发烧", "发热", "咳", "感冒", "生病", "疫苗", "湿疹", "过敏", "便秘", "腹泻",
        "拉肚子", "呕吐", "吐奶", "用药", "药", "医院", "医生", "疹", "黄疸", "牙",
        "受伤", "摔", "体温", "长牙", "鼻塞", "流鼻涕", "中耳炎", "结膜炎",
    )),
    # Before the child-facing buckets: "产后情绪" is about the parent, not a
    # tantrum. Only phrases that can't describe the child.
    ("parent", "家长自身", (
        "产后", "妈妈自己", "爸爸自己", "家长自己", "我自己", "育儿压力", "疲惫",
        "崩溃", "内疚", "返岗", "自我照顾",
    )),
    ("sleep", "睡眠作息", (
        "睡", "夜醒", "夜奶", "哄睡", "入睡", "午觉", "作息", "早醒", "安抚奶嘴",
    )),
    ("food", "喂养饮食", (
        "吃", "奶", "辅食", "喂", "饮食", "挑食", "进食", "营养", "断奶", "母乳",
        "零食", "餐", "饭", "喝水", "食",
    )),
    ("emotion", "情绪行为", (
        "情绪", "哭", "脾气", "发火", "行为", "打人", "咬人", "焦虑", "害怕", "安抚",
        "管教", "规则", "屏幕", "手机", "电视", "黏人", "分离", "闹", "叛逆", "说谎",
    )),
    ("development", "成长发育", (
        "发育", "语言", "说话", "开口", "运动", "爬", "走路", "学步", "站", "精细", "认知",
        "身高", "体重", "里程碑", "如厕", "尿布", "自理", "专注",
    )),
    ("learning", "早教学习", (
        "学", "阅读", "绘本", "双语", "英语", "中文", "学校", "幼儿园", "早教",
        "游戏", "玩具", "玩", "兴趣", "数学", "托育", "daycare",
    )),
    ("family", "家庭关系", (
        "家庭", "伴侣", "老公", "丈夫", "爸爸", "老人", "婆婆", "奶奶", "外婆",
        "夫妻", "二胎", "兄弟", "姐妹", "同伴", "社交", "朋友",
    )),
]
OTHER_KEY, OTHER_LABEL = "other", "其他"
CATEGORY_LABELS = {key: label for key, label, _ in TOPIC_CATEGORIES} | {OTHER_KEY: OTHER_LABEL}


def categorize_topic(topic: str) -> str:
    text = (topic or "").lower()
    for key, _label, words in TOPIC_CATEGORIES:
        if any(word in text for word in words):
            return key
    return OTHER_KEY


# ── Time ─────────────────────────────────────────────────────────────────────

def parse_ts(value) -> Optional[datetime]:
    if not value:
        return None
    try:
        parsed = datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)


def window_days(days: int, tz: ZoneInfo, now: datetime) -> list[date]:
    """The last `days` calendar days in `tz`, oldest first, today included."""
    today = now.astimezone(tz).date()
    return [today - timedelta(days=offset) for offset in range(days - 1, -1, -1)]


def window_start_utc(first_day: date, tz: ZoneInfo) -> datetime:
    return datetime.combine(first_day, datetime.min.time(), tzinfo=tz).astimezone(timezone.utc)


# ── Aggregation ──────────────────────────────────────────────────────────────

@dataclass
class _Cell:
    turns: int = 0
    online_seconds: int = 0
    visits: int = 0
    first_seen: Optional[datetime] = None
    last_seen: Optional[datetime] = None
    features: dict[str, Counter] = field(default_factory=lambda: defaultdict(Counter))

    def touch(self, moment: datetime) -> None:
        if self.first_seen is None or moment < self.first_seen:
            self.first_seen = moment
        if self.last_seen is None or moment > self.last_seen:
            self.last_seen = moment

    def as_dict(self, tz: ZoneInfo, *, include_features: bool = False) -> dict:
        def clock(moment: Optional[datetime]) -> Optional[str]:
            return moment.astimezone(tz).strftime("%H:%M") if moment else None

        result = {
            "turns": self.turns,
            "online_seconds": self.online_seconds,
            "visits": self.visits,
            "first_seen": clock(self.first_seen),
            "last_seen": clock(self.last_seen),
        }
        if include_features:
            result["features"] = {feature: dict(actions) for feature, actions in sorted(self.features.items())}
        return result


@dataclass
class Sources:
    users: list[dict]
    sessions: list[dict]
    user_messages: list[dict]
    visits: list[dict]
    turn_topics: list[dict]
    visits_available: bool = True
    #: started_at of the earliest visit ever recorded, window or not.
    tracking_since: Optional[str] = None
    truncated: list[str] = field(default_factory=list)
    #: daily_post_cards rows in the window; None when the table doesn't exist.
    daily_posts: Optional[list[dict]] = None
    #: daily_video_cards rows in the window; None when the table doesn't exist.
    daily_videos: Optional[list[dict]] = None
    #: chat_turn_logs rows in the window where the router asked for a search.
    search_turns: list[dict] = field(default_factory=list)
    #: Authenticated, server-timestamped screen and content actions. None if
    #: the migration is not installed; [] means installed but no observations.
    feature_events: Optional[list[dict]] = None
    #: Notification events and transport attempts. None if unavailable.
    notification_events: Optional[list[dict]] = None
    notification_deliveries: Optional[list[dict]] = None
    push_devices: Optional[list[dict]] = None


def build_overview(
    src: Sources, *, days: int, tz: ZoneInfo, now: datetime, include_internal: bool = False,
    test_emails: Sequence[str] = (),
) -> dict:
    day_list = window_days(days, tz, now)
    day_keys = [d.isoformat() for d in day_list]
    in_window = set(day_keys)
    today_key = day_keys[-1]
    since = window_start_utc(day_list[0], tz)

    def day_of(moment: datetime) -> str:
        return moment.astimezone(tz).date().isoformat()

    counted = {
        u["id"]: u for u in src.users
        if (include_internal or not is_internal(u)) and is_verified(u)
    }
    owner_of_session = {s["id"]: s.get("user_id") for s in src.sessions}

    cells: dict[str, dict[str, _Cell]] = defaultdict(lambda: defaultdict(_Cell))
    hours_turns = [0] * 24
    hours_visits = [0] * 24

    identified_messages = {
        (event.get("user_id"), event.get("target_id"))
        for event in src.feature_events or []
        if observed_chat_input(event) and event.get("target_id")
    }
    for message in src.user_messages:
        uid = owner_of_session.get(message.get("session_id"))
        moment = parse_ts(message.get("created_at"))
        if uid not in counted or not moment or moment < since:
            continue
        key = day_of(moment)
        if key not in in_window:
            continue
        cell = cells[uid][key]
        cell.turns += 1
        if (uid, message.get("id")) not in identified_messages:
            cell.features["chat"]["send"] += 1
        cell.touch(moment)
        hours_turns[moment.astimezone(tz).hour] += 1

    tracking_since = parse_ts(src.tracking_since)
    for visit in src.visits:
        uid = visit.get("user_id")
        started = parse_ts(visit.get("started_at"))
        last = parse_ts(visit.get("last_seen_at")) or started
        if not started:
            continue
        if tracking_since is None or started < tracking_since:
            tracking_since = started
        if uid not in counted or last < since:
            continue
        # A visit belongs to the day it began; one that runs past midnight is
        # rare enough that splitting it would add more confusion than accuracy.
        key = day_of(started)
        if key not in in_window:
            continue
        cell = cells[uid][key]
        cell.visits += 1
        cell.online_seconds += max(0, int((last - started).total_seconds()))
        cell.touch(started)
        cell.touch(last)
        hours_visits[started.astimezone(tz).hour] += 1

    if src.feature_events is not None:
        for event in src.feature_events:
            uid = event.get("user_id")
            moment = parse_ts(event.get("occurred_at"))
            feature, action = str(event.get("feature") or ""), str(event.get("action") or "")
            if (uid not in counted or not moment or moment < since or not feature or not action
                    or not reportable_feature_action(feature, action)):
                continue
            key = day_of(moment)
            if key in in_window:
                cell = cells[uid][key]
                cell.features[feature][action] += 1
                cell.touch(moment)

    # A notification open is a distinct server-observed action. It is not the
    # same as tapping its article/video card or merely viewing the inbox.
    for event in src.notification_events or []:
        uid = event.get("user_id")
        moment = parse_ts(event.get("opened_at"))
        if uid in counted and moment and moment >= since:
            key = day_of(moment)
            if key in in_window:
                cell = cells[uid][key]
                cell.features["notifications"]["open"] += 1
                cell.touch(moment)
        system_moment = parse_ts(event.get("system_push_opened_at"))
        if uid in counted and system_moment and system_moment >= since:
            key = day_of(system_moment)
            if key in in_window:
                cell = cells[uid][key]
                cell.features["notifications"]["system_push_open"] += 1
                cell.touch(system_moment)

        if uid in counted:
            for observed in push_open_actions(event):
                moment = parse_ts(observed["occurred_at"])
                if moment and moment >= since and (key := day_of(moment)) in in_window:
                    cell = cells[uid][key]
                    cell.features[observed["feature"]][observed["action"]] += 1
                    cell.touch(moment)

    registrations = {key: {"day": key, "users": []} for key in day_keys}
    for user in src.users:
        if not include_internal and is_internal(user):
            continue
        joined = parse_ts(user.get("created_at"))
        if not joined:
            continue
        key = day_of(joined)
        if key in registrations:
            registrations[key]["users"].append({
                "id": user["id"], "email": user.get("email") or "",
                "nickname": user.get("nickname") or "",
                "created_at": joined.isoformat(), "verified": is_verified(user),
            })
    for row in registrations.values():
        row["users"].sort(key=lambda u: u["created_at"], reverse=True)

    daily = []
    for key in day_keys:
        day_cells = [(uid, by_day[key]) for uid, by_day in cells.items() if key in by_day]
        daily.append({
            "day": key,
            "active_users": sum(1 for _uid, c in day_cells if c.turns or c.visits or c.features),
            "chatting_users": sum(1 for _uid, c in day_cells if c.turns),
            "turns": sum(c.turns for _uid, c in day_cells),
            "online_seconds": sum(c.online_seconds for _uid, c in day_cells),
            "visits": sum(c.visits for _uid, c in day_cells),
            "new_users": sum(
                1 for u in counted.values()
                if (joined := parse_ts(u.get("created_at"))) and day_of(joined) == key
            ),
        })

    users_out = []
    for uid, user in counted.items():
        by_day = cells.get(uid, {})
        active_days = [k for k, c in by_day.items() if c.turns or c.visits or c.features]
        last_seen = max((c.last_seen for c in by_day.values() if c.last_seen), default=None)
        users_out.append({
            "id": uid,
            "email": user.get("email"),
            "nickname": user.get("nickname") or "",
            "created_at": user.get("created_at"),
            "is_internal": is_internal(user),
            "days_active": len(active_days),
            "days_chatted": sum(1 for c in by_day.values() if c.turns),
            "turns": sum(c.turns for c in by_day.values()),
            "online_seconds": sum(c.online_seconds for c in by_day.values()),
            "visits": sum(c.visits for c in by_day.values()),
            "last_seen_at": last_seen.isoformat() if last_seen else None,
            "by_day": {k: c.as_dict(
                tz, include_features=src.feature_events is not None or src.notification_events is not None,
            )
                       for k, c in sorted(by_day.items())},
        })
    users_out.sort(key=lambda u: (-u["days_active"], -u["turns"], -u["online_seconds"], u["email"] or ""))

    topic_counts: Counter = Counter()
    category_counts: Counter = Counter()
    unlabelled = 0
    for row in src.turn_topics:
        moment = parse_ts(row.get("created_at"))
        if row.get("user_id") not in counted or not moment or moment < since:
            continue
        if day_of(moment) not in in_window:
            continue
        topic = (row.get("route_topic") or "").strip()
        if not topic:
            unlabelled += 1
            continue
        topic_counts[topic] += 1
        category_counts[categorize_topic(topic)] += 1
    labelled = sum(category_counts.values())
    categories = [
        {
            "key": key,
            "label": CATEGORY_LABELS[key],
            "turns": count,
            "share": round(count / labelled, 4) if labelled else 0.0,
        }
        for key, count in category_counts.most_common()
    ]

    all_testers = [
        u for u in src.users if (include_internal or not is_internal(u))
    ]
    today = daily[-1]
    return {
        "registrations": list(registrations.values()),
        "feature_tracking_since": min(
            (str(e["occurred_at"]) for e in src.feature_events or [] if e.get("occurred_at")),
            default=None,
        ),
        "push_tracking_since": min(
            (str(e["opened_at"]) for e in src.notification_events or [] if e.get("opened_at")),
            default=None,
        ),
        "pushes_available": src.notification_events is not None,
        "pushes": build_push_rows(src, counted),
        "daily_posts": summarize_daily_posts(src.daily_posts, counted, day_keys),
        "search_usage": summarize_search_usage(src, day_keys, day_of, test_emails),
        "tz": str(tz.key),
        "days": day_keys,
        "generated_at": now.isoformat(),
        "tracking_since": tracking_since.isoformat() if tracking_since else None,
        "visits_available": src.visits_available,
        "truncated": src.truncated,
        "testers": {
            "total": len(counted),
            "unverified": sum(1 for u in all_testers if not is_verified(u)),
            "internal": sum(1 for u in src.users if is_internal(u)),
            "active_today": today["active_users"],
            "chatted_today": today["chatting_users"],
            "active_in_window": sum(1 for u in users_out if u["days_active"]),
            "new_in_window": sum(d["new_users"] for d in daily),
        },
        "daily": daily,
        "hours": {"turns": hours_turns, "visits": hours_visits},
        "users": users_out,
        "topics": {
            "categories": categories,
            "top": [{"topic": t, "turns": n} for t, n in topic_counts.most_common(15)],
            "labelled_turns": labelled,
            "unlabelled_turns": unlabelled,
        },
    }


# ── Push attempts and observed opens ─────────────────────────────────────────

def _push_category(event: dict) -> str:
    data = event.get("data") or {}
    kind = str(data.get("kind") or "")
    if kind == "daily_post" or data.get("daily_post_id"):
        return "article"
    if kind == "daily_video" or data.get("daily_video_id"):
        return "youtube_video"
    if kind in {"nearby_activity", "local_activity"}:
        return "nearby_activity"
    if kind.startswith("community_"):
        return "community"
    if kind == "care":
        return "care"
    return "other"


def push_open_actions(event: dict) -> list[dict]:
    """Preserve independently observed app opens and system notification taps."""
    opened = parse_ts(event.get("opened_at"))
    system_opened = parse_ts(event.get("system_push_opened_at"))
    data = event.get("data") or {}
    target_id = data.get("daily_post_id") or data.get("daily_video_id") or data.get("local_activity_id")
    source = event.get("open_source")
    system_first = source == "system_push" or (system_opened is not None and opened == system_opened)
    actions = [("system_push_open", system_opened or (opened if system_first else None))]
    if not system_first:
        actions.append(("open", opened))
    return [
        {"feature": f"push_{_push_category(event)}", "action": action,
         "target_id": target_id if isinstance(target_id, str) else None, "occurred_at": moment.isoformat()}
        for action, moment in actions if moment
    ]


def fetch_feature_activity(sb, user_id: str, since: datetime, until: datetime, limit: int) -> dict:
    """Read one account's observed actions including saved historical messages."""
    since_iso, until_iso = since.isoformat(), until.isoformat()
    size = limit + 1

    def recent(table: str, projection: str, stamp: str):
        return (sb.table(table).select(projection).eq("user_id", user_id)
                .gte(stamp, since_iso).lt(stamp, until_iso).order(stamp, desc=True).limit(size))

    feature_rows = recent(
        "user_feature_events", "feature,action,target_id,platform,occurred_at", "occurred_at",
    ).execute().data or []
    push_columns = "id,data,opened_at,system_push_opened_at,open_source"
    push_rows = []
    for stamp in ("opened_at", "system_push_opened_at"):
        push_rows.extend(recent("notification_events", push_columns, stamp).execute().data or [])

    messages = (sb.table("chat_messages").select("id,created_at,chat_sessions!inner(user_id)")
                .eq("chat_sessions.user_id", user_id).eq("role", "user")
                .gte("created_at", since_iso).lt("created_at", until_iso)
                .order("created_at", desc=True).order("id", desc=True).limit(size).execute().data or [])
    identified = {row.get("target_id") for row in feature_rows if observed_chat_input(row)}
    actions = list(feature_rows)
    for row in {item["id"]: item for item in push_rows}.values():
        actions.extend(event for event in push_open_actions(row)
                       if since <= parse_ts(event["occurred_at"]) < until)
    actions.extend(
        {"feature": "chat", "action": "send", "target_id": m["id"], "occurred_at": m["created_at"]}
        for m in messages if m["id"] not in identified
    )
    actions = [a for a in actions if reportable_feature_action(a["feature"], a["action"])]
    actions.sort(key=lambda event: parse_ts(event["occurred_at"]), reverse=True)
    has_more = len(actions) > limit or len(feature_rows) == size or len(push_rows) >= size or len(messages) == size
    page = actions[:limit]
    if len(actions) > limit and page:
        # Defer the tied boundary group so the next request does not skip it.
        boundary = parse_ts(page[-1]["occurred_at"])
        if boundary == parse_ts(actions[limit]["occurred_at"]):
            trimmed = [event for event in page if parse_ts(event["occurred_at"]) > boundary]
            if trimmed:
                page = trimmed
    return {"events": page, "has_more": has_more,
            "next_before": page[-1]["occurred_at"] if page and has_more else None}


def observed_chat_input(row: dict) -> bool:
    return row.get("feature") == "chat_typed_input" or (
        row.get("feature") == "alpha_live_voice" and row.get("action") == "send"
    )


def reportable_feature_action(feature: str, action: str) -> bool:
    # Historical Alpha sends/replies also have durable community rows. The DB
    # migration materializes those rows, preserving one count per saved send.
    return not (feature == "alpha_drift_bottle" and action in {"send", "reply"})


def build_push_rows(src: Sources, counted: dict) -> list[dict]:
    """One notification per row, not one device attempt per row.

    APNs/FCM `accepted` proves the provider accepted a request, not delivery to
    the phone. `opened_at` is written only by the authenticated open route;
    absence is unknown, especially for notifications sent before tracking.
    """
    if src.notification_events is None:
        return []
    devices = {d.get("id"): d.get("platform") for d in src.push_devices or []}
    deliveries: dict[str, list[dict]] = defaultdict(list)
    for delivery in src.notification_deliveries or []:
        deliveries[str(delivery.get("event_id"))].append(delivery)
    result = []
    for event in src.notification_events:
        uid = event.get("user_id")
        if uid not in counted:
            continue
        attempts = deliveries.get(str(event.get("id")), [])
        accepted = [d for d in attempts if d.get("status") == "accepted"]
        if accepted and event.get("status") == "partial":
            # A device transport can fail before a delivery row is written.
            # The event's final partial state is stronger evidence than the
            # incomplete set of recorded attempts.
            delivery_status = "partial"
        elif accepted and len(accepted) == len(attempts):
            delivery_status = "accepted"
        elif accepted:
            delivery_status = "partial"
        elif attempts:
            delivery_status = "rejected"
        else:
            delivery_status = "not_attempted"
        sent_times = [d["sent_at"] for d in accepted if d.get("sent_at")]
        user = counted[uid]
        result.append({
            "id": event.get("id"), "user_id": uid,
            "user": user.get("nickname") or user.get("email") or "",
            "email": user.get("email") or "",
            "category": _push_category(event),
            "title": event.get("title") or "", "body": event.get("body") or "",
            "scheduled_at": event.get("scheduled_at"),
            "sent_at": min(sent_times) if sent_times else None,
            "last_sent_at": max(sent_times) if sent_times else None,
            "opened_at": event.get("opened_at"),
            "open_source": event.get("open_source"),
            "system_push_opened_at": event.get("system_push_opened_at"),
            "status": event.get("status") or "",
            "delivery_status": delivery_status,
            "platforms": sorted({str(devices.get(d.get("device_id"))) for d in accepted
                                 if devices.get(d.get("device_id"))}),
        })
    result.sort(key=lambda row: max((moment for moment in (
        row.get("last_sent_at"), row.get("system_push_opened_at"),
        row.get("opened_at"), row.get("scheduled_at"),
    ) if moment), default=""), reverse=True)
    return result


# ── Daily post cards ─────────────────────────────────────────────────────────

def summarize_daily_posts(rows: Optional[list[dict]], counted: dict, day_keys: list[str]) -> Optional[dict]:
    """Was today's card built, and was it used? Per day, plus the latest
    cards themselves so the team can read what testers were actually shown."""
    if rows is None:
        return None
    in_window = set(day_keys)
    kept = [r for r in rows if r.get("user_id") in counted and str(r.get("day")) in in_window]
    per_day = {key: {"day": key, "ready": 0, "empty": 0, "failed": 0, "opened": 0,
                     "source_clicks": 0, "chats": 0} for key in day_keys}
    for row in kept:
        bucket = per_day[str(row["day"])]
        status = row.get("status")
        if status in ("ready", "empty", "failed"):
            bucket[status] += 1
        bucket["opened"] += 1 if row.get("opened_at") else 0
        bucket["source_clicks"] += 1 if row.get("source_clicked_at") else 0
        bucket["chats"] += 1 if row.get("chat_started_at") else 0
    ready = [r for r in kept if r.get("status") == "ready"]
    recent = sorted(ready, key=lambda r: (str(r.get("day")), str(r.get("updated_at") or "")), reverse=True)[:30]

    def row_out(r: dict) -> dict:
        card = r.get("card") or {}
        user = counted.get(r.get("user_id"), {})
        return {
            "day": str(r.get("day")),
            "user": user.get("nickname") or user.get("email") or "",
            "email": user.get("email") or "",
            "headline": card.get("headline") or "",
            "source_label": card.get("source_label") or "",
            "source_url": card.get("source_url") or "",
            "platform": card.get("platform") or r.get("platform") or "",
            "author_kind": card.get("author_kind") or "",
            "basis": r.get("basis") or card.get("basis") or "",
            "has_excerpt": bool(card.get("excerpt")),
            "opened": bool(r.get("opened_at")),
            "source_clicked": bool(r.get("source_clicked_at")),
            "chat": bool(r.get("chat_started_at")),
        }

    totals = {k: sum(d[k] for d in per_day.values()) for k in
              ("ready", "empty", "failed", "opened", "source_clicks", "chats")}
    return {
        "days": [per_day[k] for k in day_keys],
        "totals": totals,
        "recent": [row_out(r) for r in recent],
        "basis": dict(Counter(str(r.get("basis") or "") for r in ready)),
        "platforms": dict(Counter(str((r.get("card") or {}).get("platform") or "") for r in ready)),
    }


# ── Tavily searches ──────────────────────────────────────────────────────────

#: Tavily refused every call on these days because the quota was spent, and the
#: cards were saved as plain `empty` before refusals were told apart (a refusal
#: now saves `failed`). They used no searches.
_REFUSED_DAYS = ("2026-10-27", "2026-10-31")


def card_searches(row: dict) -> int:
    """Tavily requests behind one card, at the fewest: one plan, one request per
    language. Fallback plans and same-day retries leave no trace in the row, so
    the real number can only be higher.

    Rows made since the shared search pool record the exact count in
    `query.searches` (0 when every search came from the pool), which wins."""
    recorded = (row.get("query") or {}).get("searches")
    if isinstance(recorded, int) and not isinstance(recorded, bool):
        return recorded
    if row.get("status") == "failed":
        return 0
    if row.get("status") == "empty" and _REFUSED_DAYS[0] <= str(row.get("day")) <= _REFUSED_DAYS[1]:
        return 0
    if (row.get("card") or {}).get("locale") == "en":
        return 1
    query = row.get("query") or {}
    return sum(1 for lang in ("zh", "en") if query.get(lang)) or 2


def summarize_search_usage(src: Sources, day_keys: list[str], day_of, test_emails: Sequence[str]) -> Optional[dict]:
    """Tavily requests per account. Every account counts, internal or not: the
    quota doesn't care who is a tester, so these add up to what was spent."""
    if src.daily_posts is None and src.daily_videos is None:
        return None
    in_window = set(day_keys)
    counts: dict[str, Counter] = defaultdict(Counter)
    for rows, column in ((src.daily_posts, "posts"), (src.daily_videos, "videos")):
        for row in rows or []:
            if str(row.get("day")) in in_window and row.get("user_id"):
                counts[row["user_id"]][column] += card_searches(row)
    for turn in src.search_turns:
        moment = parse_ts(turn.get("created_at"))
        if not turn.get("user_id") or turn.get("search_provider") != "tavily":
            continue
        if moment and day_of(moment) in in_window:
            counts[turn["user_id"]]["chats"] += 2 if turn.get("search_scope") == "both" else 1

    users = {u["id"]: u for u in src.users}
    testers = {e.lower() for e in test_emails}
    accounts = []
    for uid, count in counts.items():
        total = count["posts"] + count["videos"] + count["chats"]
        if not total:
            continue
        user = users.get(uid, {})
        email = user.get("email") or ""
        accounts.append({
            "id": uid,
            "email": email,
            "nickname": user.get("nickname") or "",
            "is_test": is_internal(user) or email.lower() in testers,
            "posts": count["posts"],
            "videos": count["videos"],
            "chats": count["chats"],
            "total": total,
        })
    accounts.sort(key=lambda a: (-a["total"], a["email"]))
    return {
        "accounts": accounts,
        "totals": {k: sum(a[k] for a in accounts) for k in ("posts", "videos", "chats", "total")},
    }


# ── Reading ──────────────────────────────────────────────────────────────────

def _page_through(build, label: str, truncated: list[str]) -> list[dict]:
    """Every row a query matches, a page at a time. PostgREST caps a single
    response (1000 rows on Supabase) without saying so, which is how a
    `.limit(5000)` quietly becomes 1000."""
    rows: list[dict] = []
    start = 0
    while True:
        chunk = build().range(start, start + PAGE_SIZE - 1).execute().data or []
        rows.extend(chunk)
        if len(chunk) < PAGE_SIZE:
            return rows
        if len(rows) >= ROW_CAP:
            truncated.append(label)
            return rows
        start += PAGE_SIZE


def _table_missing(exc: Exception) -> bool:
    code = str(getattr(exc, "code", "") or "").upper()
    text = str(exc).lower()
    return (
        code in {"42P01", "PGRST205"}
        or "pgrst205" in text or "42p01" in text
        or "could not find the table" in text
        or ("relation" in text and "does not exist" in text)
    )


def record_feature_event(sb, *, user_id: str, feature: str, action: str,
                         platform: Optional[str] = None,
                         target_id: Optional[str] = None) -> bool:
    """Record one authenticated action at server time; never store payload text.

    The caller checks ownership of a target before invoking this function.
    False means telemetry is unavailable and must not be shown as a measured
    zero in the admin view.
    """
    row = {"user_id": user_id, "feature": feature, "action": action,
           "platform": platform, "target_id": target_id}
    return bool(sb.table("user_feature_events").insert(row).execute().data)


def _fetch_by_event_ids(sb, table: str, columns: str, event_ids: list[str],
                        truncated: list[str], *, id_column: str = "event_id",
                        order_column: str = "created_at") -> list[dict]:
    """Fetch child rows for the actual window's events, not an unrelated day.

    Small ID batches keep PostgREST URLs bounded; one shared cap still applies
    to the whole source, not to each batch individually.
    """
    rows: list[dict] = []
    for start in range(0, len(event_ids), 100):
        batch = event_ids[start:start + 100]
        chunk = _page_through(
            lambda: sb.table(table).select(columns).in_(id_column, batch).order(order_column),
            table, truncated,
        )
        rows.extend(chunk)
        if len(rows) >= ROW_CAP:
            if table not in truncated:
                truncated.append(table)
            return rows[:ROW_CAP]
    return rows


def fetch_sources(sb, since: datetime) -> Sources:
    """Read everything the overview needs for activity at or after `since`.

    Synchronous; call it through anyio.to_thread.
    """
    truncated: list[str] = []
    since_iso = since.isoformat()

    try:
        users = _page_through(
            lambda: sb.table("users")
            .select("id,email,nickname,created_at,email_verified_at,is_internal")
            .order("created_at"),
            "users", truncated,
        )
    except Exception:
        # Before the dashboard migration: no is_internal, and possibly no
        # email_verified_at either. The Python fallbacks cover both.
        try:
            users = _page_through(
                lambda: sb.table("users")
                .select("id,email,nickname,created_at,email_verified_at")
                .order("created_at"),
                "users", truncated,
            )
        except Exception:
            users = _page_through(
                lambda: sb.table("users").select("id,email,nickname,created_at").order("created_at"),
                "users", truncated,
            )

    sessions = _page_through(
        lambda: sb.table("chat_sessions").select("id,user_id").order("created_at"),
        "chat_sessions", truncated,
    )
    user_messages = _page_through(
        lambda: sb.table("chat_messages").select("id,session_id,created_at")
        .eq("role", "user").gte("created_at", since_iso).order("created_at"),
        "chat_messages", truncated,
    )

    visits_available = True
    try:
        visits = _page_through(
            lambda: sb.table("user_visits").select("user_id,started_at,last_seen_at")
            .gte("last_seen_at", since_iso).order("last_seen_at"),
            "user_visits", truncated,
        )
        # The earliest visit ever, so the page can say when presence began.
        first = sb.table("user_visits").select("started_at") \
            .order("started_at").limit(1).execute().data or []
        tracking_since = first[0]["started_at"] if first else None
    except Exception as exc:
        if not _table_missing(exc):
            raise
        visits, visits_available, tracking_since = [], False, None

    try:
        turn_topics = _page_through(
            lambda: sb.table("chat_turn_logs").select("user_id,route_topic,created_at")
            .gte("created_at", since_iso).order("created_at"),
            "chat_turn_logs", truncated,
        )
    except Exception as exc:
        if not _table_missing(exc) and "route_topic" not in str(exc):
            raise
        turn_topics = []

    try:
        daily_posts: Optional[list[dict]] = _page_through(
            lambda: sb.table("daily_post_cards")
            .select("user_id,day,status,basis,platform,card,query,opened_at,source_clicked_at,"
                    "chat_started_at,updated_at")
            .gte("day", since.date().isoformat()).order("day"),
            "daily_post_cards", truncated,
        )
    except Exception as exc:
        if not _table_missing(exc):
            raise
        daily_posts = None

    try:
        daily_videos: Optional[list[dict]] = _page_through(
            lambda: sb.table("daily_video_cards").select("user_id,day,status,card,query")
            .gte("day", since.date().isoformat()).order("day"),
            "daily_video_cards", truncated,
        )
    except Exception as exc:
        if not _table_missing(exc):
            raise
        daily_videos = None

    try:
        search_turns = _page_through(
            lambda: sb.table("chat_turn_logs").select("user_id,created_at,search_scope,search_provider")
            .eq("needs_search", True).gte("created_at", since_iso).order("created_at"),
            "chat_turn_logs", truncated,
        )
    except Exception as exc:
        if not _table_missing(exc) and "needs_search" not in str(exc):
            raise
        search_turns = []

    try:
        feature_events: Optional[list[dict]] = _page_through(
            lambda: sb.table("user_feature_events")
            .select("user_id,feature,action,target_id,platform,occurred_at")
            .gte("occurred_at", since_iso).order("occurred_at"),
            "user_feature_events", truncated,
        )
    except Exception as exc:
        if not _table_missing(exc):
            raise
        feature_events = None

    notification_columns = (
        "id,user_id,title,body,data,scheduled_at,status,opened_at,"
        "open_source,system_push_opened_at"
    )
    has_opened_column = True
    try:
        scheduled_events: Optional[list[dict]] = _page_through(
            lambda: sb.table("notification_events")
            .select(notification_columns)
            .gte("scheduled_at", since_iso).order("scheduled_at"),
            "notification_events", truncated,
        )
    except Exception as exc:
        if _table_missing(exc):
            scheduled_events = None
        elif "open_source" in str(exc).lower() or "system_push_opened_at" in str(exc).lower():
            # The second, additive entrypoint migration may land after the
            # first. Preserve reliable content opens in that short interval.
            notification_columns = "id,user_id,title,body,data,scheduled_at,status,opened_at"
            scheduled_events = _page_through(
                lambda: sb.table("notification_events").select(notification_columns)
                .gte("scheduled_at", since_iso).order("scheduled_at"),
                "notification_events", truncated,
            )
        elif "opened_at" in str(exc).lower() or "42703" in str(exc):
            # While the migration is being rolled out, dispatch history still
            # renders; unknown opens must not be displayed as confirmed zero.
            has_opened_column = False
            notification_columns = "id,user_id,title,body,data,scheduled_at,status"
            scheduled_events = _page_through(
                lambda: sb.table("notification_events")
                .select(notification_columns)
                .gte("scheduled_at", since_iso).order("scheduled_at"),
                "notification_events", truncated,
            )
        else:
            raise

    notification_deliveries: Optional[list[dict]] = None
    push_devices: Optional[list[dict]] = None
    notification_events: Optional[list[dict]] = scheduled_events
    if scheduled_events is not None:
        # An older push may be opened today, or retried today after being
        # scheduled in a previous window. Include those original messages in
        # the ledger, instead of silently losing today's actual activity.
        opened_events = _page_through(
            lambda: sb.table("notification_events").select(notification_columns)
            .gte("opened_at", since_iso).order("opened_at"),
            "notification_events", truncated,
        ) if has_opened_column else []
        system_opened_events = _page_through(
            lambda: sb.table("notification_events").select(notification_columns)
            .gte("system_push_opened_at", since_iso).order("system_push_opened_at"),
            "notification_events", truncated,
        ) if "system_push_opened_at" in notification_columns else []
        recent_attempts = _page_through(
            lambda: sb.table("notification_deliveries").select("event_id,created_at")
            .gte("created_at", since_iso).order("created_at"),
            "notification_deliveries", truncated,
        )
        known = {str(e["id"]) for e in [*scheduled_events, *opened_events, *system_opened_events] if e.get("id")}
        retry_ids = list(dict.fromkeys(
            str(d["event_id"]) for d in recent_attempts
            if d.get("event_id") and str(d["event_id"]) not in known
        ))
        retried_events = _fetch_by_event_ids(
            sb, "notification_events", notification_columns, retry_ids, truncated,
            id_column="id", order_column="scheduled_at",
        ) if retry_ids else []
        notification_events = list({str(e["id"]): e for e in
                                    [*scheduled_events, *opened_events, *system_opened_events, *retried_events]
                                    if e.get("id")}.values())
        ids = [str(e["id"]) for e in notification_events if e.get("id")]
        notification_deliveries = _fetch_by_event_ids(
            sb, "notification_deliveries", "event_id,device_id,status,sent_at,created_at",
            ids, truncated,
        ) if ids else []
        try:
            push_devices = _page_through(
                lambda: sb.table("push_devices").select("id,platform").order("created_at"),
                "push_devices", truncated,
            )
        except Exception as exc:
            if not _table_missing(exc):
                raise
            push_devices = []

    return Sources(
        users=users, sessions=sessions, user_messages=user_messages,
        visits=visits, turn_topics=turn_topics,
        visits_available=visits_available, tracking_since=tracking_since,
        truncated=truncated, daily_posts=daily_posts, daily_videos=daily_videos,
        search_turns=search_turns, feature_events=feature_events,
        notification_events=notification_events,
        notification_deliveries=notification_deliveries, push_devices=push_devices,
    )


# ── OpenAI quota incidents ───────────────────────────────────────────────────
# "How many turns does one top-up buy, and who spends it" — reconstructed from
# the logs that already exist. A failed reply is logged with OpenAI's own error
# text in both chat_turn_logs.error and llm_call_logs.error; an exhausted
# account says `insufficient_quota` / "exceeded your current quota". A plain
# 429 rate limit (`rate_limit_exceeded`) is a per-minute ceiling, not an empty
# account, and is deliberately not matched.

_QUOTA_ERROR = re.compile(
    r"insufficient_quota|exceeded your current quota|billing_hard_limit|billing hard limit",
    re.IGNORECASE,
)

#: Who spent the tokens. Conversation is everything a chat turn fans out into
#: (reply, router, memory, summary, title, #fix, task cards); knowledge cards
#: are the feed and its research passes.
SPEND_GROUPS = (
    ("chat", "对话", ("chat.", "task_card.")),
    ("cards", "知识卡片", ("content_research.", "feed.")),
)
OTHER_SPEND = ("other", "其他")


def is_quota_error(text) -> bool:
    return bool(text) and bool(_QUOTA_ERROR.search(str(text)))


def spend_group(call_site: str) -> str:
    site = call_site or ""
    for key, _label, prefixes in SPEND_GROUPS:
        if site.startswith(prefixes):
            return key
    return OTHER_SPEND[0]


def _row_tokens(row: dict) -> int:
    total = row.get("total_tokens")
    if isinstance(total, (int, float)) and total:
        return int(total)
    return int(row.get("prompt_tokens") or 0) + int(row.get("completion_tokens") or 0)


def build_quota_incidents(
    turn_logs: list[dict], call_logs: list[dict], *, since: datetime, now: datetime,
    truncated: Optional[list[str]] = None,
) -> dict:
    """Split the timeline into periods that each end in an exhaustion.

    Walking turns and failures in time order: the first quota failure after a
    working turn opens an incident; later quota failures belong to it; the next
    turn that worked closes it (someone topped up). Each incident is credited
    with the turns and tokens spent between the previous recovery — or the
    start of the data — and its own first failure. Whatever has been spent
    since the last recovery is reported as the open, current period.
    """
    # Kinds: a turn that worked ("ok"), a turn that failed for another reason
    # ("other" — still a turn the parent had, but proof of nothing), a turn
    # killed by the quota ("quota_turn"), and any other call killed by it
    # ("quota_call" — card research can hit the wall before chat does). One
    # failed reply is logged in both tables, so only turns are counted as
    # failed attempts; calls only ever open an incident.
    events: list[tuple[datetime, str]] = []
    for row in turn_logs:
        moment = parse_ts(row.get("created_at"))
        if not moment:
            continue
        if is_quota_error(row.get("error")):
            events.append((moment, "quota_turn"))
        elif (row.get("status") or "ok") == "ok":
            events.append((moment, "ok"))
        else:
            events.append((moment, "other"))
    for row in call_logs:
        moment = parse_ts(row.get("created_at"))
        if moment and row.get("status") == "error" and is_quota_error(row.get("error")):
            events.append((moment, "quota_call"))
    # At one instant, failures sort before the turn that worked, so a top-up
    # between them reads as recovery rather than a zero-length period.
    events.sort(key=lambda e: (e[0], not e[1].startswith("quota")))

    spend = sorted(
        (
            (moment, spend_group(str(row.get("call_site") or "")), _row_tokens(row))
            for row in call_logs
            if (moment := parse_ts(row.get("created_at")))
        ),
        key=lambda s: s[0],
    )

    def period_summary(start: datetime, end: datetime, turns: int) -> dict:
        totals = {key: 0 for key, _l, _p in SPEND_GROUPS}
        totals[OTHER_SPEND[0]] = 0
        for moment, group, tokens in spend:
            if start <= moment < end:
                totals[group] += tokens
        grand = sum(totals.values())
        labels = {key: label for key, label, _p in SPEND_GROUPS} | {OTHER_SPEND[0]: OTHER_SPEND[1]}
        return {
            "period_start": start.isoformat(),
            "turns": turns,
            "tokens": grand,
            "split": [
                {
                    "key": key,
                    "label": labels[key],
                    "tokens": totals[key],
                    "share": round(totals[key] / grand, 4) if grand else 0.0,
                }
                for key in [k for k, _l, _p in SPEND_GROUPS] + [OTHER_SPEND[0]]
            ],
        }

    incidents: list[dict] = []
    period_start = since
    turns_in_period = 0
    open_incident: Optional[dict] = None
    for moment, kind in events:
        if kind.startswith("quota"):
            if open_incident is None:
                open_incident = {
                    **period_summary(period_start, moment, turns_in_period),
                    "exhausted_at": moment.isoformat(),
                    "last_failure_at": moment.isoformat(),
                    "failed_turns": 0,
                    "recovered_at": None,
                }
                incidents.append(open_incident)
            open_incident["last_failure_at"] = moment.isoformat()
            if kind == "quota_turn":
                open_incident["failed_turns"] += 1
        elif kind == "ok":
            if open_incident is not None:
                open_incident["recovered_at"] = moment.isoformat()
                open_incident = None
                period_start = moment
                turns_in_period = 0
            turns_in_period += 1
        elif open_incident is None:
            turns_in_period += 1

    current = None if open_incident is not None else period_summary(period_start, now, turns_in_period)
    return {
        "since": since.isoformat(),
        "incidents": list(reversed(incidents)),  # newest first
        "current": current,
        "truncated": truncated or [],
    }


def fetch_quota_sources(sb, since: datetime) -> tuple[list[dict], list[dict], list[str]]:
    truncated: list[str] = []
    since_iso = since.isoformat()
    turn_logs = _page_through(
        lambda: sb.table("chat_turn_logs").select("created_at,status,error")
        .gte("created_at", since_iso).order("created_at"),
        "chat_turn_logs", truncated,
    )
    try:
        call_logs = _page_through(
            lambda: sb.table("llm_call_logs")
            .select("created_at,call_site,status,error,total_tokens,prompt_tokens,completion_tokens")
            .gte("created_at", since_iso).order("created_at"),
            "llm_call_logs", truncated,
        )
    except Exception as exc:
        if not _table_missing(exc):
            raise
        call_logs = []
        truncated.append("llm_call_logs 表不存在")
    return turn_logs, call_logs, truncated


# ── Heartbeat ────────────────────────────────────────────────────────────────

def record_heartbeat(
    sb, *, user_id: str, visit_id: Optional[str], platform: Optional[str], now: datetime,
    new_id: str,
) -> str:
    """Extend the caller's visit, or start one. Returns the visit id to send
    with the next beat.

    The server decides what counts as the same visit: an id that belongs to
    someone else, or whose last beat is older than VISIT_GAP_S, starts a new
    row rather than stretching the old one over time nobody was present.
    """
    now_iso = now.isoformat()
    if visit_id:
        rows = sb.table("user_visits").select("id,user_id,last_seen_at") \
            .eq("id", visit_id).limit(1).execute().data or []
        if rows and rows[0].get("user_id") == user_id:
            last = parse_ts(rows[0].get("last_seen_at"))
            if last and 0 <= (now - last).total_seconds() <= VISIT_GAP_S:
                sb.table("user_visits").update({"last_seen_at": now_iso}) \
                    .eq("id", visit_id).eq("user_id", user_id).execute()
                return visit_id
    sb.table("user_visits").insert({
        "id": new_id,
        "user_id": user_id,
        "started_at": now_iso,
        "last_seen_at": now_iso,
        "platform": platform,
    }).execute()
    return new_id

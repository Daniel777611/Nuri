"""Precisely resolve a dashboard row. Never join messages by time, text or position."""
from fastapi import HTTPException

from backend import execution_trace as trace, usage_dashboard

_MAX_RUNS = 20


def owned(db, table, fields, **identity):
    query = db.table(table).select(fields)
    for column, value in identity.items():
        query = query.eq(column, value)
    rows = query.limit(1).execute().data
    if not rows or any(rows[0].get(k) != v for k, v in identity.items()):
        raise HTTPException(404, "Record not found")
    return rows[0]


def _question(db, uid, rid, session, reply_id, history):
    if not session:
        raise HTTPException(400, "Missing session")
    owned(db, "chat_sessions", "id,user_id", user_id=uid, id=session)
    row = owned(db, "chat_messages", "id,session_id,role,created_at", session_id=session, id=rid)
    role = row["role"]
    if role not in {"user", "ai", "assistant"}:
        raise HTTPException(404, "Record not found")
    history.append({"at": row.get("created_at"), "label": "问题已保存" if role == "user" else "回复已保存",
                    "detail": "对话记录时间，不代表模型调用时间"})
    if role == "user":
        return rid
    # Generation uses UUIDv5(session, question). Scan only IDs for this session,
    # independently of the operator's current day, time zone and visible page.
    cursor = None
    while True:
        query = (db.table("chat_messages").select("id,session_id,role")
                 .eq("session_id", session).eq("role", "user").order("id", desc=True))
        if cursor:
            query = query.lt("id", cursor)
        batch = query.limit(250).execute().data
        if not batch:
            return None
        for question in batch:
            if question["session_id"] != session or question["role"] != "user":
                raise ValueError
            if reply_id(session, question["id"]) == rid:
                return question["id"]
        if len(batch) < 250:
            return None
        if cursor == batch[-1]["id"]:
            raise ValueError
        cursor = batch[-1]["id"]


def _push(db, uid, rid, history):
    event = owned(db, "notification_events", "id,user_id,scheduled_at,status,opened_at,open_source,system_push_opened_at",
                  user_id=uid, id=rid)
    def step(label, at, detail):
        history.append({"label": label, "at": at, "detail": detail})

    if event.get("scheduled_at"):
        step("计划发送", event["scheduled_at"], "排程时间，并非实际发送时间")
    attempts = (db.table("notification_deliveries").select("event_id,status,sent_at,created_at")
                .eq("event_id", rid).order("created_at").limit(101).execute().data)
    for attempt in attempts[:100]:
        if attempt["event_id"] != rid:
            raise ValueError
        accepted = attempt["status"] == "accepted"
        step("服务商受理" if accepted else "投递尝试", attempt.get("sent_at") or attempt.get("created_at"),
             "不能据此判断设备是否收到" if accepted else
             {"failed": "发送失败", "skipped": "已跳过", "pending": "待处理"}.get(attempt["status"], "未确认受理"))
    if len(attempts) > 100:
        step("记录过多", None, "仅列出前 100 次投递尝试")
    if not attempts:
        status = {"partial": "部分受理", "sent": "已发送，设备是否收到未知", "cancelled": "已取消",
                  "queued": "已排队", "failed": "失败", "processing": "处理中"}
        step("通知状态", None, status.get(event.get("status"), "未知"))
    for action in usage_dashboard.push_open_actions(event):
        system = action["action"] == "system_push_open"
        step("系统通知" if system else "内容打开", action["occurred_at"],
             "已点击通知" if system else "已记录打开")
    return rid


def lookup(db, kind, uid, rid, session, secondary, reply_id, project):
    history = []
    key = (_question(db, uid, rid, session, reply_id, history) if kind == "chat"
           else _push(db, uid, rid, history))
    result = {"items": [], "history_events": history, "truncated": False}
    if not key:
        return result
    # The testing gateway derives/validates both aliases with its own project key.
    if secondary:
        actor, link = "uid:" + uid, "rid:" + key
    else:
        actor, link = trace._ref("u-", uid), trace._ref("r-", key)
        if not actor or not link:
            raise ValueError
    rows = (db.table(trace.TABLE).select("id,created_at,total_ms,facts,contributions")
            .eq("pipeline", trace.PIPELINES[kind]).eq("pipeline_version", "execution_v1")
            .eq("facts->>actor", actor).eq("facts->>link", link)
            .order("created_at", desc=True).order("id", desc=True)
            .limit(_MAX_RUNS + 1).execute().data)
    result["truncated"] = len(rows) > _MAX_RUNS
    for row in rows[:_MAX_RUNS]:
        data = project(row, kind, True)
        if (not data["actor"] or not data["link"] or
                (not secondary and (actor != data["actor"] or link != data["link"]))):
            raise ValueError
        result["items"].append(data)
    return result

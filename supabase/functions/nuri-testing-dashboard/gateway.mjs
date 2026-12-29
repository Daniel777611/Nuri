const columns = {
  nuri_turn_traces: "id,created_at,total_ms,facts,contributions",
  users: "id,email,nickname,created_at,email_verified_at,is_internal,allow_history_training",
  chat_sessions: "id,user_id,title,created_at",
  chat_messages: "id,session_id,role,text,transition,created_at,image_base64",
  chat_message_feedback: "id,user_id,session_id,message_id,source_user_message_id,rating,training_eligible,review_status,updated_at,created_at",
  user_visits: "user_id,started_at,last_seen_at",
  chat_turn_logs: "user_id,route_topic,created_at,search_scope,search_provider,status,error",
  llm_call_logs: "created_at,call_site,model,prompt_tokens,completion_tokens,total_tokens,status,error",
  daily_post_cards: "user_id,day,status,basis,platform,card,query,opened_at,source_clicked_at,chat_started_at,updated_at",
  daily_video_cards: "user_id,day,status,card,query",
  user_feature_events: "user_id,feature,action,target_id,platform,occurred_at",
  notification_events: "id,user_id,title,body,data,scheduled_at,status,opened_at,open_source,system_push_opened_at",
  notification_deliveries: "event_id,device_id,status,sent_at,created_at",
  push_devices: "id,platform",
};
const permittedColumns = new Map(Object.entries(columns).map(([table, list]) => [table, new Set(list.split(","))]));
const timelineJoin = ",chat_sessions!inner(user_id)";
const tokenFormat = /^[0-9a-f]{64}$/;
const noStore = "private, no-store";

async function authorized(candidate, expected) {
  if (!tokenFormat.test(candidate) || !tokenFormat.test(expected)) return false;
  const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(candidate)));
  let difference = 0;
  for (let i = 0; i < hash.length; i++) difference |= hash[i] ^ parseInt(expected.slice(i * 2, i * 2 + 2), 16);
  return difference === 0;
}

function goodSelection(table, selection) {
  const allowed = permittedColumns.get(table);
  if (!allowed || !selection) return false;
  const projection = table === "chat_messages" && selection.endsWith(timelineJoin)
    ? selection.slice(0, -timelineJoin.length) : selection;
  return projection.split(",").every((column) => allowed.has(column));
}

// Only a single, already owned record can request expanded rows. Neither
// project needs the other's signing key or a reusable alias-lookup endpoint.
const exact = /^eq\.[A-Za-z0-9_-]{1,128}$/;
function single(p, column) {
  return p.getAll(column).length === 1 && exact.test(p.get(column));
}

async function recordScope(p, key) {
  const actor = "facts->>actor", link = "facts->>link";
  if (p.getAll(actor).length !== 1 || p.getAll(link).length !== 1 ||
      !/^eq\.uid:[A-Za-z0-9_-]{1,128}$/.test(p.get(actor)) ||
      !/^eq\.rid:[A-Za-z0-9_-]{1,128}$/.test(p.get(link)) ||
      p.get("limit") !== "21" || p.get("order") !== "created_at.desc,id.desc" ||
      p.has("id") || p.has("or") || p.has("facts->>status")) return null;
  const enc = new TextEncoder();
  const hmac = await crypto.subtle.importKey("raw", enc.encode(key),
    { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const derive = async (field, prefix) => {
    const input = enc.encode("trace:" + prefix + ":" + p.get(field).slice(7));
    const bytes = new Uint8Array(await crypto.subtle.sign("HMAC", hmac, input));
    const ref = prefix + Array.from(bytes.slice(0, 6), b => b.toString(16).padStart(2, "0")).join("");
    p.set(field, "eq." + ref);
    return ref;
  };
  return { actor: await derive(actor, "u-"), link: await derive(link, "r-") };
}

function readerSelection(table, value, p) {
  const exactProjection = table === "notification_events"
    ? "id,user_id,title,body,full_content,type,data,scheduled_at,status,created_at"
    : ["daily_video_cards", "daily_post_cards"].includes(table)
      ? "id,user_id,status,card,source_url,created_at,updated_at" : null;
  return value === exactProjection && p.size === 4 && single(p, "user_id") &&
    single(p, "id") && p.get("limit") === "1";
}

function goodFilters(table, params, scoped) {
  if (table === "nuri_turn_traces") {
    const patterns = {
      select: /^id,created_at,total_ms,facts(,contributions)?$/,
      pipeline: /^eq\.admin_(chat|push)_v1$/,
      pipeline_version: /^eq\.execution_v1$/,
      order: /^created_at\.desc,id\.desc$/,
      limit: /^(?:[1-9]|[1-4]\d|5[01])$/,
      id: /^eq\.[a-f0-9-]{36}$/,
      "facts->>actor": /^eq\.u-[a-f0-9]{12}$/,
      "facts->>link": /^eq\.r-[a-f0-9]{12}$/,
      "facts->>status": /^eq\.(ok|skipped|partial|error|running)$/,
      or: /^\(created_at\.lt\.([0-9T:+.-]{19,32}),and\(created_at\.eq\.\1,id\.lt\.[a-f0-9-]{36}\)\)$/,
    };
    if (!params.has("pipeline") || !params.has("pipeline_version") || !params.has("limit")) return false;
    if (!scoped && params.get("select")?.endsWith(",contributions") && (!params.has("id") || params.get("limit") !== "1")) return false;
    for (const [key, value] of params) {
      if (!Object.hasOwn(patterns, key) || params.getAll(key).length !== 1 || !patterns[key].test(value)) return false;
    }
    return true;
  }
  const allowed = permittedColumns.get(table);
  for (const [key, value] of params) {
    if (key === "order") {
      if (!value.split(",").every((order) => {
        const column = order.split(".")[0];
        return allowed.has(column) || (table === "push_devices" && column === "created_at");
      })) return false;
    } else if (["select", "limit", "offset"].includes(key) || allowed.has(key)) {
      continue;
    } else if (table === "chat_messages" && ["or", "chat_sessions.user_id"].includes(key)) {
      continue;
    } else if (table !== "chat_turn_logs" || key !== "needs_search") {
      return false;
    }
  }
  return true;
}

// The metrics reader has no arbitrary projection, account, ordering or range.
function productionQuery(table, p) {
  const trace = table === "nuri_turn_traces";
  if (!trace && table !== "notification_events") return false;
  const stamp = trace ? "created_at" : "scheduled_at";
  const limit = trace ? 800 : 1000;
  const fixed = {
    select: trace ? "created_at,event_count:facts->>event_count,steps:contributions->steps" : "scheduled_at,status,type,kind:data->>kind,idea:data->idea,opened_at,system_push_opened_at",
    order: stamp + ".desc,id.desc", limit: String(limit),
  };
  if (trace) Object.assign(fixed, {
    pipeline: "eq.admin_push_v1", pipeline_version: "eq.execution_v1",
    "facts->>operation": "in.(每日五时段选材,每日内容预备,生成文章通知,生成视频通知,请求每日图文,请求每日视频,生成个性化推荐,生成推荐卡片,准备推荐资料)",
  });
  if (Array.from(p).length !== Object.keys(fixed).length + 3 ||
      !Object.entries(fixed).every(([k, v]) => p.getAll(k).length === 1 && p.get(k) === v)) return false;
  const [a, b] = p.getAll(stamp);
  const offset = p.get("offset");
  if (!/^gte\.\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\+00:00$/.test(a) ||
      !/^lte\.\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?\+00:00$/.test(b) ||
      !/^(0|[1-9]\d{0,4})$/.test(offset)) return false;
  const span = Date.parse(b.slice(4)) - Date.parse(a.slice(4));
  return span >= 0 && span <= 15 * 86400000 && Number(offset) % limit === 0 &&
    Number(offset) < limit * (trace ? 24 : 4);
}

function productionRow(row, trace) {
  if (!trace) {
    const { scheduled_at, status, type, kind, opened_at, system_push_opened_at } = row;
    return { scheduled_at, status, type, kind, opened_at, system_push_opened_at,
      ...(Object.hasOwn(row, "idea") ? { idea: Boolean(row.idea) } : {}) };
  }
  const { created_at, event_count } = row;
  if (!Array.isArray(row.steps)) return { created_at, event_count };
  const steps = row.steps.slice(0, 160).map(step => {
    if (!step || typeof step !== "object") return null;
    const { stage, status, reason, elapsed_ms } = step;
    const { call_site, kind, mode, external, count, result, status: state } = step.details || {};
    return { stage, status, reason, elapsed_ms,
      details: { call_site, kind, mode, external, count, result, status: state } };
  });
  return { created_at, event_count, steps };
}

export function createGateway({ expectedDigest, projectUrl, serviceKey, send = fetch }) {
  return async function handle(request) {
    const deny = (status) => new Response(null, { status, headers: { "Cache-Control": noStore } });
    if (!await authorized(request.headers.get("X-Nuri-Testing-Read-Token") ?? "", expectedDigest)) return deny(401);
    if (request.method !== "GET" && request.method !== "HEAD") return deny(405);

    const url = new URL(request.url);
    const match = url.pathname.match(/^\/(?:functions\/v1\/)?nuri-testing-dashboard\/rest\/v1\/([a-z_]+)$/);
    const table = match?.[1];
    if (!table || !permittedColumns.has(table)) return deny(404);
    const select = url.searchParams.getAll("select");
    if (select.length !== 1) return deny(400);
    const projection = select[0] === "*" && (table === "chat_sessions" || table === "chat_message_feedback")
      ? columns[table] : select[0];
    if (!/^https:\/\/[a-z0-9]+\.supabase\.co\/?$/.test(projectUrl) || !serviceKey) return deny(503);
    const scoped = table === "nuri_turn_traces" && projection.endsWith(",contributions")
      ? await recordScope(url.searchParams, serviceKey) : null;
    const production = request.method === "GET" && productionQuery(table, url.searchParams);
    if (!production && !readerSelection(table, projection, url.searchParams) &&
        (!goodSelection(table, projection) || !goodFilters(table, url.searchParams, scoped))) return deny(400);

    const upstream = new URL(`/rest/v1/${table}`, projectUrl);
    upstream.search = url.search;
    upstream.searchParams.set("select", projection);
    const requestHeaders = new Headers({ apikey: serviceKey, Authorization: `Bearer ${serviceKey}` });
    for (const name of production ? [] : ["Accept", "Range", "Range-Unit", "Prefer"]) {
      const value = request.headers.get(name);
      if (value) requestHeaders.set(name, value);
    }
    try {
      const response = await send(upstream, { method: request.method, headers: requestHeaders, redirect: "error" });
      const headers = new Headers({ "Cache-Control": noStore });
      for (const name of ["Content-Type", "Content-Range", "Range-Unit"]) {
        const value = response.headers.get(name);
        if (value) headers.set(name, value);
      }
      if (production) {
        if (!response.ok) return deny(502);
        const rows = await response.json();
        if (!Array.isArray(rows)) return deny(502);
        headers.set("Content-Type", "application/json");
        return new Response(JSON.stringify(rows.map(row => productionRow(row, table === "nuri_turn_traces"))),
          { status: response.status, headers });
      }
      if (scoped && request.method === "GET" && response.ok) {
        const rows = await response.json();
        if (!Array.isArray(rows) || rows.some(row => row?.facts?.actor !== scoped.actor ||
            row?.facts?.link !== scoped.link)) return deny(502);
        return new Response(JSON.stringify(rows), { status: response.status, headers });
      }
      return new Response(request.method === "HEAD" ? null : response.body, { status: response.status, headers });
    } catch {
      return deny(502);
    }
  };
}

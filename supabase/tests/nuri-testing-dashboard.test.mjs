import assert from "node:assert/strict";
import { createHash, createHmac } from "node:crypto";
import { test } from "node:test";
import { createGateway } from "../functions/nuri-testing-dashboard/gateway.mjs";

test("the test dashboard relays only permitted reads", async () => {
  const token = "01".repeat(32);
  const calls = [];
  const handle = createGateway({
    expectedDigest: createHash("sha256").update(token).digest("hex"),
    projectUrl: "https://synthetic.supabase.co",
    serviceKey: "synthetic-test-project-key",
    send: async (url, options) => {
      calls.push({ url, options });
      return new Response(options.method === "HEAD" ? null : "[]", {
        headers: { "Content-Type": "application/json", "Content-Range": "*/0" },
      });
    },
  });
  const request = (path, method = "GET", value = token) => new Request(
    "https://synthetic.supabase.co/functions/v1/nuri-testing-dashboard/rest/v1/" + path,
    { method, headers: { "X-Nuri-Testing-Read-Token": value, apikey: "ignored", Prefer: "count=exact" } },
  );
  assert.equal((await handle(request("users?select=id", "GET", "wrong"))).status, 401);
  assert.equal((await handle(request("users?select=id", "POST"))).status, 405);
  assert.equal((await handle(request("rpc/anything?select=id"))).status, 404);
  assert.equal((await handle(request("users?select=*"))).status, 400);
  assert.equal((await handle(request("users?select=password_hash"))).status, 400);
  assert.equal((await handle(request("users?select=id&hashed_password=neq.x"))).status, 400);
  assert.equal((await handle(request("users?select=id&order=hashed_password.desc"))).status, 400);
  assert.equal((await handle(request("chat_messages?select=id,users(*)"))).status, 400);
  assert.equal(calls.length, 0);

  const response = await handle(request("chat_messages?select=id,text,chat_sessions!inner(user_id)", "HEAD"));
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("content-range"), "*/0");
  assert.equal(response.headers.get("cache-control"), "private, no-store");
  assert.equal(calls[0].url.pathname, "/rest/v1/chat_messages");
  assert.equal(calls[0].options.headers.get("apikey"), "synthetic-test-project-key");
  assert.equal(calls[0].options.headers.has("X-Nuri-Testing-Read-Token"), false);
  assert.equal(calls[0].options.headers.get("prefer"), "count=exact");

  assert.equal((await handle(request("chat_sessions?select=*"))).status, 200);
  assert.match(calls[1].url.searchParams.get("select"), /^id,user_id,/);

  const base = "nuri_turn_traces?select=id,created_at,total_ms,facts";
  const scope = "&pipeline=eq.admin_chat_v1&pipeline_version=eq.execution_v1";
  const id = "5ec15b45-6056-40d4-ae9b-429d34173f11";
  const stamp = "2026-12-01T00:00:00.123456%2B00:00";
  const cursor = "&or=(created_at.lt." + stamp + ",and(created_at.eq." + stamp + ",id.lt." + id + "))";
  const list = base + scope + "&limit=21&order=created_at.desc,id.desc";
  const detail = base + ",contributions" + scope + "&id=eq." + id + "&limit=1";
  assert.equal((await handle(request(list + cursor))).status, 200);
  const scoped = base + ",contributions" + scope + "&limit=21&order=created_at.desc,id.desc" +
    "&facts->>actor=eq.uid:user-1&facts->>link=eq.rid:record-1";
  assert.equal((await handle(request(scoped))).status, 200);
  const upstream = calls.at(-1).url;
  for (const [field, prefix, value] of [["actor","u-","user-1"],["link","r-","record-1"]]) {
    const digest = createHmac("sha256", "synthetic-test-project-key")
      .update("trace:" + prefix + ":" + value).digest("hex").slice(0, 12);
    assert.equal(upstream.searchParams.get("facts->>" + field), "eq." + prefix + digest);
    assert.ok(!upstream.href.includes(value));
  }
  for (const bad of [scoped.split("&facts->>link")[0],scoped+"&limit=51", scoped+cursor,
    scoped.replace("user-1","*"),scoped.replace("record-1","r,or"),scoped+"&facts->>link=eq.rid:x"]) {
    assert.equal((await handle(request(bad))).status,400);
  }
  for (const path of ["notification_events?select=id,user_id,title,body,full_content,type,data,scheduled_at,status,created_at",
    ...["daily_post_cards", "daily_video_cards"].map(name =>
      name + "?select=id,user_id,status,card,source_url,created_at,updated_at")]) {
    const query = path + "&user_id=eq.user-1&id=eq.r1&limit=1";
    assert.equal((await handle(request(query))).status, 200);
    for (const bad of [path, query.replace("eq.user-1", "neq.user-1"), query.replace("limit=1","limit=2"),
      query + "&id=eq.r2",query + "&offset=1"]) assert.equal((await handle(request(bad))).status, 400);
  }
  assert.equal((await handle(request(detail.replace("admin_chat", "admin_push")))).status, 200);
  for (const bad of [list.replace(scope, ""), list + "&pipeline=neq.x", list + "&or=(id.neq.x)",
    list.replace("admin_chat_v1", "four_model"), list.replace("total_ms", "user_id"),
    detail.replace("&id=eq." + id, ""), detail.replace("limit=1", "limit=2")]) {
    assert.equal((await handle(request(bad))).status, 400);
  }
});

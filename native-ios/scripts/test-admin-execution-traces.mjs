// Run with node --test scripts/test-admin-execution-traces.mjs after a Web export.
// All navigation, assets and API calls are intercepted. Never use a real admin key.
import assert from "node:assert/strict";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { resolve, sep } from "node:path";
import { chromium, expect } from "@playwright/test";

const origin = "https://trace-fixture.invalid";
const path = "/admin/execution-traces";
const key = "offline-admin";
const actor = "u-0123456789ab";
const link = "r-123456789abc";
const cursor = "2026-12-24T08:04:06.100900+00:00|00000000-0000-4000-8000-000000000001";
const id = n => "00000000-0000-4000-8000-" + String(n).padStart(12, "0");
const started = "2026-12-24T08:04:06.100900Z";

function row(n, kind, source) {
  return {
    id: id(n), actor, link, started_at: started, status: n === 1 ? "error" : "ok", elapsed_ms: 1400,
    kind, operation: kind === "chat" ? "处理对话" : "推送派发",
    event_count: 22, summary: (source === "testing" ? "测试日志" : "用户库日志") + " " + n,
    private_text: "PRIVATE_FIXTURE",
  };
}

function detail(item) {
  const events = Array.from({ length: 21 }, (_, i) => ({
    seq: i + 1, at: started, stage: "读取来源 " + (i + 1), status: "ok", reason: "完成",
    elapsed_ms: i === 0 ? null : i, details: { count: 1 },
  }));
  events[0].details = { "关联号": link, source: "catalog", raw: "PRIVATE_FIXTURE", prompt: "PRIVATE_FIXTURE" };
  events[1].details = { model: "synthetic-ai", api: "responses", search: true, body: { text: "PRIVATE_FIXTURE" } };
  if (item.status === "error") {
    Object.assign(events[16], { stage: "推送服务请求", status: "timeout", reason: "调用超时" });
    Object.assign(events[18], { stage: "模板备用", status: "fallback", reason: "template_used" });
    Object.assign(events[20], { stage: "投递结束", status: "error", reason: "transport_error",
      details: { error: "PRIVATE_FIXTURE raw details" } });
  }
  return { ...item, events: events.reverse() };
}

async function asset(route, pathname) {
  const dist = resolve(process.env.NURI_ADMIN_TEST_DIST || fileURLToPath(new URL("../dist/", import.meta.url)));
  const file = resolve(dist, pathname === "/admin" ? "index.html" : "." + decodeURIComponent(pathname));
  assert.ok(file.startsWith(dist + sep));
  await route.fulfill({ path: file });
}

// Supplying an in-memory export lets isolated runners use the same browser checks.
export function registerTraceTests(serveAsset = asset) {
  for (const width of [1366, 360]) {
    test("admin execution traces at " + width + "px", { timeout: 50_000 }, async t => {
      const browser = await chromium.launch({ channel: process.env.NURI_E2E_BROWSER_CHANNEL || "chrome" });
      t.after(() => browser.close());
      const context = await browser.newContext({
        viewport: { width, height: 900 }, hasTouch: width < 600, serviceWorkers: "block",
      });
      const page = await context.newPage();
      const errors = [], calls = [];
      let hold, fault, defaultSource = false;
      page.on("pageerror", err => errors.push(err.message));
      await page.clock.install();
      await page.addInitScript(k => {
        sessionStorage.setItem("admin_key", k);
        Object.defineProperty(navigator, "clipboard", { value: {
          writeText: async text => { window.fixtureCopy = text; },
        } });
        document.execCommand = () => false;
      }, key);
      await context.route("**/*", async route => {
        const request = route.request();
        const { origin: site, pathname, searchParams } = new URL(request.url());
        try {
          if (site !== origin) {
            if (site !== "https://cdn.jsdelivr.net" || !pathname.endsWith(".ttf")) errors.push("non-fixture network");
            return route.abort();
          }
          if (!pathname.startsWith("/admin/")) return await serveAsset(route, pathname);
          const headers = request.headers();
          assert.equal(headers["x-admin-key"], key);
          assert.equal(request.method(), "GET");
          if (pathname === "/admin/usage/data-sources") {
            if (defaultSource) return route.fulfill({ json: { primary: null, available: [] } });
            return route.fulfill({ json: { primary: "user", available: ["user", "testing"] } });
          }
          if (!pathname.startsWith(path)) {
            // Ancillary dashboard data is deliberately unavailable.
            return route.fulfill({ status: pathname === "/admin/session" ? 200 : 503, json: {} });
          }
          const source = headers["x-nuri-dashboard-source"];
          const args = Object.fromEntries(searchParams);
          const kind = args.kind;
          if (defaultSource) assert.equal(source, undefined);
          else assert.ok(["user", "testing"].includes(source));
          assert.ok(["chat", "push"].includes(kind));
          calls.push({ pathname, args, source });
          if (pathname === path) {
            assert.equal(args.limit, "20");
            if (fault === "store") return route.fulfill({ status: 503, body: "PRIVATE_FIXTURE" });
            if (args.cursor) assert.equal(args.cursor, cursor);
            let items = (args.cursor ? [3] : [1, 2]).map(n => row(n, kind, source));
            if (args.status) items = items.filter(item => item.status === args.status);
            if (args.q) items = items.filter(item => [item.actor, item.id, item.link].includes(args.q));
            return route.fulfill({ json: { items, next_cursor: !args.cursor && !args.status && !args.q ? cursor : null } });
          }
          assert.deepEqual(args, { kind });
          const n = [1, 2, 3].find(i => pathname === path + "/" + id(i));
          assert.ok(n);
          if (hold) {
            const waiting = hold;
            hold = null;
            waiting.entered.resolve();
            await waiting.resume.promise;
          }
          if (fault === "denied") return route.fulfill({ status: 403, body: "PRIVATE_FIXTURE" });
          return route.fulfill({ json: detail(row(fault === "mismatch" ? 999 : n, kind, source)) });
        } catch (e) {
          errors.push(String(e));
          await route.abort();
        }
      });
      await page.goto(origin + "/admin");
      const panel = page.getByTestId("execution-traces");
      const sources = page.getByTestId("usage-data-sources");
      const terminal = panel.getByTestId("trace-terminal");
      const button = name => panel.getByRole("button", { name, exact: true });
      const toggle = panel.getByRole("button", { name: /执行追踪/ });
      const search = panel.getByRole("textbox", { name: "搜索执行追踪" });
      await expect(toggle).toBeVisible();
      assert.equal(calls.length, 0);
      await toggle.click();
      await expect(terminal).toContainText("用户库日志 1");
      await expect(terminal).toContainText("model=synthetic-ai");
      await expect(terminal).toContainText("source=catalog");
      await expect(terminal).toContainText(link);
      await expect(terminal).toContainText("已省略");
      await expect(terminal).not.toContainText("PRIVATE_FIXTURE");
      // On a phone the terminal follows the controls and list in the page.
      await terminal.scrollIntoViewIfNeeded();
      await expect(terminal.getByTestId("trace-event-1")).toBeInViewport();
      assert.deepEqual(calls[0].args, { kind: "chat", limit: "20" });
      assert.equal(calls[0].source, "user");
      await button("复制追踪号").click();
      await expect(terminal).toContainText("已复制追踪号");
      assert.equal(await page.evaluate(() => window.fixtureCopy), id(1));
      await button("定位异常 (3)").click();
      await expect(terminal.getByTestId("trace-event-17")).toBeInViewport();
      await button("下一处异常 1/3").click();
      await expect(terminal.getByTestId("trace-event-19")).toBeInViewport();
      for (const target of [panel, search, terminal, terminal.getByTestId("trace-id")]) {
        const box = await target.boundingBox();
        assert.ok(box && box.x >= 0 && box.x + box.width <= width + 1);
        const size = await target.evaluate(el => [el.scrollWidth, el.clientWidth]);
        assert.ok(size[0] <= size[1] + 1, target + " overflow " + size.join("/"));
      }
      const side = await panel.getByTestId("trace-records").boundingBox();
      const right = await terminal.boundingBox();
      assert.ok(width < 600 ? side.y + side.height <= right.y : side.x + side.width <= right.x);
      await button("查看追踪 " + id(2)).click();
      await expect(terminal).toContainText("用户库日志 2");
      await button("下一页").click();
      await expect(terminal).toContainText("用户库日志 3");
      assert.equal(calls.at(-2).args.cursor, cursor);
      await expect(button("下一页")).toBeDisabled();
      await button("上一页").click();
      await expect(terminal).toContainText("用户库日志 1");
      await button("推送 Push").click();
      await expect(terminal).toContainText("推送派发");
      await button("失败").click();
      await expect(panel.getByTestId("trace-record")).toHaveCount(1);
      await search.fill("private@example.invalid");
      await expect(button("查询")).toBeDisabled();
      await search.fill(actor);
      await button("查询").click();
      await expect(terminal).toContainText("推送派发");
      assert.deepEqual(calls.at(-2).args, { kind: "push", status: "error", q: actor, limit: "20" });
      await search.fill(id(2));
      await button("查询").click();
      await expect(panel).toContainText("暂无追踪记录");
      await expect(terminal).toHaveCount(0);
      await button("清除").click();
      await expect(terminal).toContainText("推送派发");

      const pending = hold = { entered: Promise.withResolvers(), resume: Promise.withResolvers() };
      await button("刷新").click();
      await pending.entered.promise;
      await sources.getByRole("button", { name: "测试库", exact: true }).click();
      await expect(terminal).toContainText("测试日志 1");
      pending.resume.resolve();
      await expect(terminal).not.toContainText("用户库日志");
      assert.equal(calls.at(-1).source, "testing");
      assert.equal(calls.at(-2).source, "testing");
      assert.deepEqual(calls.at(-2).args, { kind: "chat", limit: "20" });
      await expect(search).toHaveValue("");
      await search.fill(link);
      await search.press("Enter");
      await expect(terminal).toContainText("测试日志 1");
      assert.equal(calls.at(-2).args.q, link);
      await button("清除").click();
      await expect(terminal).toContainText("测试日志 1");
      await button("跟随最新 · 10s").click();
      await expect(terminal).toContainText("测试日志 1");
      const live = calls.length;
      await page.clock.fastForward(11_000);
      await expect.poll(() => calls.length).toBeGreaterThanOrEqual(live + 2);
      await button("暂停跟随").click();
      const paused = calls.length;
      await page.clock.fastForward(20_000);
      assert.equal(calls.length, paused);
      fault = "mismatch";
      await button("刷新").click();
      await expect(panel).toContainText("无法读取追踪记录");
      await expect(terminal).toHaveCount(0);
      fault = "denied";
      await button("刷新").click();
      await expect(panel).toContainText("无查看权限");
      await expect(panel.getByTestId("trace-record")).toHaveCount(0);
      await expect(panel).not.toContainText("PRIVATE_FIXTURE");
      fault = "store";
      const beforeStoreFailure = calls.length;
      await button("刷新").click();
      await expect(panel).toContainText("所选库的追踪服务暂不可用");
      await expect(panel).not.toContainText("PRIVATE_FIXTURE");
      assert.deepEqual(calls.slice(beforeStoreFailure).map(call => call.source), ["testing"]);
      fault = null;
      await button("刷新").click();
      await expect(terminal).toContainText("测试日志 1");
      await button("跟随最新 · 10s").click();
      await expect(terminal).toBeVisible();
      await toggle.click();
      await expect(terminal).toHaveCount(0);
      const closed = calls.length;
      await page.clock.fastForward(20_000);
      assert.equal(calls.length, closed);
      defaultSource = true;
      await page.reload();
      await toggle.click();
      await expect(terminal).toContainText("用户库日志 1");
      assert.equal(calls.at(-2).source, undefined);
      assert.equal(calls.at(-1).source, undefined);
      assert.deepEqual(errors, []);
    });
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) registerTraceTests();

// After a web export: node --test scripts/test-admin-content-production.mjs
// All requests are intercepted locally. No API, token, external font or database is used.
import assert from "node:assert/strict";
import { test } from "node:test";
import { resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { chromium, expect } from "@playwright/test";

const origin = "https://production-fixture.invalid";
const path = "/admin/content-production";
const auth = "synthetic-fixture-only";
const privateText = "PRIVATE_FIXTURE_ERROR";

async function asset(route, pathname) {
  const dist = resolve(process.env.NURI_ADMIN_TEST_DIST || fileURLToPath(new URL("../dist/", import.meta.url)));
  const file = resolve(dist, pathname === "/admin" ? "index.html" : "." + decodeURIComponent(pathname));
  assert.ok(file.startsWith(dist + sep));
  return route.fulfill({ path: file });
}

function report({ source, days, tz }) {
  const testing = source === "testing";
  const post = { ready: 3, total: 32, pending: 1, empty: 26, failed: 2 };
  const push = { events: 13, accepted: 11, opened: 3, partial: 1, failed: 1, pending: 0, cancelled: 1 };
  const prep = { attempts: 6, ready: 2, pending: 1, empty: 1, skipped: 1, errors: 1, other: 0 };
  const summary = {
    post: testing ? null : post, video: { ...post, ready: 17, empty: 12 }, push, prep_post: prep, prep_video: null,
    writing: { attempts: 11, legacy: 2, legacy_errors: 1, slow_errors: 1 },
    results: { observed: 9, ok: 1, timeout: 6, error: 2, skip: 0 },
    art: { checks: 4, illustrated: 2, images: 5 },
    search: { web: 7, cache: 16, stale: 2, budget: 1, miss: 4, web_empty: 2, offline_miss: 1, unknown_miss: 1, errors: 1 },
  };
  const daily = Array.from({ length: days }, (_, i) => ({
    ...summary, day: "2026-12-" + (29 - i), results: i ? null : summary.results,
  }));
  const complete = { state: "complete", rows: 32 };
  return {
    source, days, tz, today: daily[0].day, as_of: "2026-12-29T14:00:00Z", daily, summary,
    coverage: { post: testing ? { state: "unavailable", rows: null } : complete, video: complete,
      trace: { state: "truncated", rows: 19200 }, push: { state: "partial", rows: 13 } },
    issues: [{ label: testing ? "图文备稿异常" : "来源不足", count: 2 }],
    pushes: [{ label: "预设话题提示", ...push }, { label: "AI关怀", ...push }],
    internal: privateText,
  };
}

export function registerProductionTests(serveAsset = asset) {
  for (const width of [1366, 360]) {
    test("admin content production at " + width + "px", { timeout: 45000 }, async t => {
      const browser = await chromium.launch({ channel: process.env.NURI_E2E_BROWSER_CHANNEL || "chrome" });
      t.after(() => browser.close());
      const context = await browser.newContext({ viewport: { width, height: 900 }, hasTouch: width < 600, serviceWorkers: "block" });
      const page = await context.newPage();
      const calls = [], errors = [];
      let next, deployment = false;
      page.on("pageerror", error => errors.push(error.message));
      await page.addInitScript(key => sessionStorage.setItem("admin_key", key), auth);
      await context.route("**/*", async route => {
        const request = route.request();
        const url = new URL(request.url());
        try {
          if (url.origin !== origin) {
            if (url.origin !== "https://cdn.jsdelivr.net" || !url.pathname.endsWith(".ttf")) errors.push("unexpected network");
            return route.abort();
          }
          if (!url.pathname.startsWith("/admin/")) return await serveAsset(route, url.pathname);
          assert.equal(request.headers()["x-admin-key"], auth);
          assert.equal(request.method(), "GET");
          if (url.pathname === "/admin/usage/data-sources") return route.fulfill({ json: deployment
            ? { primary: null, available: [] } : { primary: "user", available: ["user", "testing"] } });
          if (url.pathname !== path) return route.fulfill({ status: url.pathname === "/admin/session" ? 200 : 503, json: {} });
          assert.deepEqual([...url.searchParams.keys()].sort(), ["days", "tz"]);
          const scope = { days: Number(url.searchParams.get("days")), tz: url.searchParams.get("tz"),
            source: request.headers()["x-nuri-dashboard-source"] ?? null };
          calls.push(scope);
          const action = next;
          next = undefined;
          if (action) return action(route, scope);
          return route.fulfill({ json: report(scope) });
        } catch (error) {
          errors.push(String(error));
          return route.abort();
        }
      });
      await page.goto(origin + "/admin");
      const panel = page.getByTestId("content-production");
      const toggle = panel.getByText("内容生产监控", { exact: true });
      const result = panel.getByTestId("production-report");
      const trend = panel.getByTestId("production-trend");
      const press = name => panel.getByRole("button", { name, exact: true }).click();
      await expect(toggle).toBeVisible();
      assert.equal(calls.length, 0);
      await toggle.click();
      await expect(result).toContainText("3/32");
      assert.deepEqual(calls[0], { source: "user", days: 7, tz: "America/Chicago" });
      await expect(result).toContainText("19200");
      await expect(result).toContainText("通知数据不完整");
      await expect(result).toContainText("合计 5 张");
      await expect(result).toContainText("联网零命中 2");
      await expect(result).toContainText("预设话题提示");
      await expect(result).toContainText("AI关怀");
      await expect(result).not.toContainText(privateText);
      await press("写作");
      await expect(trend).toContainText("12/28");
      await expect(trend).toContainText("—");
      await press("近 14 天");
      await expect(trend).toContainText("12/16");
      await press("今天");
      await expect(trend).toContainText("今天");
      await expect(trend).not.toContainText("12/28");
      await press("北京");
      await expect(result).toContainText("Asia/Shanghai");
      assert.deepEqual(calls.at(-1), { source: "user", days: 1, tz: "Asia/Shanghai" });
      for (const name of ["日卡", "检索", "备稿", "推送"]) {
        await press(name);
        const bounds = await result.evaluate(el => {
          const rect = el.getBoundingClientRect();
          return [rect.left, rect.right, el.scrollWidth - el.clientWidth];
        });
        assert.ok(bounds[0] >= 0 && bounds[1] <= width + 1 && bounds[2] <= 1, "overflow " + bounds);
      }
      next = route => route.fulfill({ status: 403, body: privateText });
      await press("刷新");
      await expect(panel.getByRole("alert")).toContainText("权限");
      await expect(result).toHaveCount(0);
      await expect(panel).not.toContainText(privateText);
      const waiting = Promise.withResolvers();
      next = (route, scope) => waiting.resolve({ route, scope });
      await press("刷新");
      const delayed = await waiting.promise;
      await page.getByTestId("usage-data-sources").getByRole("button", { name: "测试库", exact: true }).click();
      await expect(result).toContainText("图文备稿异常");
      await expect(result).toContainText("图文卡暂不可读");
      await delayed.route.fulfill({ json: report(delayed.scope) });
      await expect(result).not.toContainText("来源不足");
      await expect(result).not.toContainText("3/32");
      next = (route, scope) => route.fulfill({ json: report({ ...scope, source: "user" }) });
      await press("刷新");
      await expect(panel.getByRole("alert")).toContainText("暂不可读");
      await expect(result).toHaveCount(0);
      next = route => route.fulfill({ status: 503, body: privateText });
      await press("刷新");
      await expect(panel.getByRole("alert")).toContainText("暂不可读");
      await expect(panel).not.toContainText(privateText);
      assert.ok(calls.slice(-3).every(c => c.source === "testing"));
      await toggle.click();
      await expect(panel.getByTestId("production-panel")).toHaveCount(0);
      deployment = true;
      await page.reload();
      await toggle.click();
      await expect(result).toContainText("来源不足");
      assert.equal(calls.at(-1).source, null);
      assert.deepEqual(errors, []);
    });
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) registerProductionTests();

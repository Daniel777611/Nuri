import assert from "node:assert/strict";
import { test } from "node:test";
import { chromium, expect as playwrightExpect } from "@playwright/test";

const site = new URL(process.env.NURI_E2E_SITE_URL ?? "https://nurifam.com/");
const app = new URL(process.env.NURI_E2E_BASE_URL ?? "https://nurifam.app/");
const expect = playwrightExpect.configure({ timeout: 15000 });

test("selecting each marketing language carries through to the web welcome, chat, and refresh", { timeout: 110000 }, async () => {
  const browser = await chromium.launch({ channel: "chrome" });
  try {
    // Reuse the same tab, so each official-site choice must beat the previous one.
    const page = await browser.newPage({ locale: "en-US", viewport: { width: 1366, height: 900 } });
    for (const [locale, guestLabel, opening] of [
      ["en", "Continue as a guest", "Roughly how old is your child"],
      ["zh-TW", "以訪客身分體驗", "不想填寫年齡也可以"],
      ["zh-CN", "以访客身份体验", "不想填写年龄也可以"],
    ]) {
      await page.goto(site.href);
      await page.locator("#language-trigger").click();
      await page.locator(`#language-menu [data-language="${locale}"]`).click();
      await expect(page.locator("html")).toHaveAttribute("lang", locale);
      const experience = page.locator(".nw-button-experience");
      const href = new URL(await experience.getAttribute("href"), site);
      assert.equal(href.origin, "https://nurifam.app");
      assert.equal(href.searchParams.get("lang"), locale);
      if (href.origin === app.origin) await experience.click();
      else await page.goto(new URL(href.pathname + href.search, app).href); // Independent local origins.
      await expect(page.getByTestId("welcome-guest")).toHaveText(guestLabel);
      await expect(page.locator("html")).toHaveAttribute("lang", locale);
      await page.getByTestId("welcome-guest").click();
      await page.getByTestId("nuri-tab-chat").click();
      await expect(page.getByTestId("guest-chat")).toContainText(opening);
      await page.reload();
      await expect(page.getByTestId("guest-chat")).toContainText(opening);
      console.log(`${locale}: website link, welcome, chat, and refresh verified`);
    }
  } finally { await browser.close(); }
});

test("account preferences and privacy saves are not overwritten by an incoming website language", { timeout: 60000 }, async () => {
  const browser = await chromium.launch({ channel: "chrome" });
  try {
    const page = await browser.newPage({ locale: "en-US" });
    const writes = [];
    await page.addInitScript(() => {
      if (localStorage.getItem("auth_token")) return;
      localStorage.setItem("auth_token", JSON.stringify("isolated-fixture-token"));
      localStorage.setItem("onboarding_completed", JSON.stringify(true));
      localStorage.setItem("ui_language", JSON.stringify("en"));
    });
    await page.route("**/api/**", async route => {
      const request = route.request();
      const path = new URL(request.url()).pathname;
      if (request.method() === "PUT" && path.endsWith("/privacy")) writes.push(request.postDataJSON());
      const json = path.endsWith("/auth/me")
        ? { id: "fixture", nickname: "Fixture", onboarding_completed: true, language: "en" }
        : /\/(children|favorites|collections)$/.test(path) ? [] : path.endsWith("/privacy")
          ? { language: "en", allow_history_training: false, allow_external_content_research: false }
          : { state: "disabled" };
      await route.fulfill({ json });
    });
    await page.goto(new URL("/?lang=zh-TW", app).href);
    await expect(page.getByTestId("home-screen")).toBeVisible();
    await expect(page.locator("html")).toHaveAttribute("lang", "zh-TW");
    assert.equal(await page.evaluate(() => JSON.parse(localStorage.getItem("ui_language"))), "en");
    assert.deepEqual(writes, []);
    await page.goto(new URL("/profile?section=privacy", app).href);
    await expect(page.locator("html")).toHaveAttribute("lang", "zh-TW");
    await page.getByTestId("privacy-save").click();
    await expect.poll(() => writes.at(-1)?.language).toBe("en");
    await page.goto(new URL("/profile?section=language", app).href);
    await page.getByTestId("profile-language-zh-CN").click();
    await expect(page.locator("html")).toHaveAttribute("lang", "zh-CN");
    assert.equal(await page.evaluate(() => sessionStorage.getItem("nuri.web.entry-locale")), null);
    console.log("signed-in fixture: website display language remains separate from explicit account settings");
  } finally { await browser.close(); }
});

import assert from "node:assert/strict";
import { test } from "node:test";
import { chromium, devices, expect as playwrightExpect } from "@playwright/test";

const baseURL = process.env.NURI_E2E_BASE_URL ?? "http://localhost:8094";
const expect = playwrightExpect.configure({ timeout: 15000 });

test("public web keeps desktop editing and the mobile touch keyboard, without Community", { timeout: 110000 }, async () => {
  const browser = await chromium.launch({ channel: "chrome" });
  try {
    for (const [name, options, mobile] of [
      ["desktop", { viewport: { width: 1440, height: 900 } }, false],
      ["narrow desktop", { viewport: { width: 390, height: 720 } }, false],
      ["iPhone emulation", devices["iPhone 13"], true],
      ["Android emulation", devices["Pixel 7"], true],
    ]) {
      const context = await browser.newContext({ ...options, baseURL, locale: "en-US" });
      try {
        const page = await context.newPage();
        await page.goto("/welcome");
        await page.getByTestId("welcome-guest").click();
        await expect(page.getByTestId("home-daily-post-card")).toBeVisible();
        await expect(page.getByTestId("nuri-tab-bar").getByRole("tab")).toHaveCount(2);
        await expect(page.getByTestId("nuri-tab-community")).toHaveCount(0);
        await page.getByTestId("nuri-tab-chat").click();
        const input = page.getByTestId("chat-input");
        const keyboard = page.getByTestId("app-keyboard");
        if (mobile) {
          await input.tap();
          await expect(keyboard).toBeVisible();
          await page.getByTestId("app-key-q").tap();
          await expect(input).toHaveValue("q");
          await page.getByTestId("app-keyboard-done").tap();
          await expect(keyboard).toHaveCount(0);
        } else {
          await input.click();
          await expect(input).toBeFocused();
          await input.pressSequentially("Testing physical keyboard");
          await page.keyboard.insertText(" · 你好");
          await expect(input).toHaveValue("Testing physical keyboard · 你好");
          await expect(keyboard).toHaveCount(0);
        }
        await page.goto("/guest-community");
        await expect(page).toHaveURL(/\/guest-home$/);
        await expect(page.getByTestId("guest-community")).toHaveCount(0);
        console.log(`${name}: expected keyboard and guest navigation verified`);
      } finally { await context.close(); }
    }

    const context = await browser.newContext({ baseURL, locale: "en-US" });
    try {
      const page = await context.newPage();
      const communityCalls = [];
      await page.addInitScript(() => {
        localStorage.setItem("auth_token", JSON.stringify("isolated-fixture-token"));
        localStorage.setItem("onboarding_completed", JSON.stringify(true));
      });
      await page.route("**/api/**", async route => {
        const path = new URL(route.request().url()).pathname;
        if (path.startsWith("/api/community/")) communityCalls.push(path);
        const json = path.endsWith("/auth/me")
          ? { id: "fixture", nickname: "Fixture", onboarding_completed: true, language: "en" }
          : /\/(children|favorites|collections)$/.test(path) ? [] : { state: "disabled" };
        await route.fulfill({ json });
      });
      await page.goto("/profile");
      await expect(page.getByTestId("profile-card-stack")).toBeVisible();
      await expect(page.getByTestId("profile-community-preferences")).toHaveCount(0);
      await page.goto("/community?uiState=preferences");
      await expect(page).toHaveURL(new URL("/", baseURL).href);
      await expect(page.getByTestId("home-screen")).toBeVisible();
      await expect(page.getByTestId("nuri-tab-bar").getByRole("tab")).toHaveCount(2);
      await expect(page.getByTestId("community-approved-background")).toHaveCount(0);
      assert.deepEqual(communityCalls, []);
      console.log("signed-in fixture: no Community tab, preferences, route, or network calls");
    } finally { await context.close(); }
  } finally { await browser.close(); }
});

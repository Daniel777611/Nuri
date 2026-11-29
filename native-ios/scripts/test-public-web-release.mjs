import assert from "node:assert/strict";
import { test } from "node:test";
import { chromium, devices, expect as playwrightExpect, webkit } from "@playwright/test";

const baseURL = process.env.NURI_E2E_BASE_URL ?? "http://localhost:8094";
const expect = playwrightExpect.configure({ timeout: 15000 });

async function typeWithTouchKeyboard(page) {
  const input = page.getByTestId("chat-input");
  const keyboard = page.getByTestId("app-keyboard");
  const key = id => page.getByTestId(`app-key-${id}`);
  await input.tap();
  await expect(keyboard).toBeVisible();

  // iOS WebKit can still move focus on the mouse event following a touch.
  // Check that specific event as well: desktop engines may otherwise pass
  // the tap even when the mobile Safari workaround is missing.
  assert.equal(await key("symbols").evaluate(el => el.dispatchEvent(new MouseEvent("mousedown", {
    bubbles: true, cancelable: true, button: 0,
  }))), false, "A keyboard key's mousedown must not take focus from the input");

  await key("symbols").tap();
  await expect(key("2")).toBeVisible();
  await key("2").tap();
  await expect(input).toHaveValue("2");
  await key("0").tap();
  await expect(input).toHaveValue("20");
  await expect(input).toBeFocused();
  await expect(keyboard).toBeVisible();
  await key("symbols").tap(); // ABC
  await key("q").tap();
  await expect(input).toHaveValue("20q");
  await page.getByTestId("app-keyboard-done").tap();
  await expect(keyboard).toHaveCount(0);
  await expect(input).toHaveValue("20q");
}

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
          await typeWithTouchKeyboard(page);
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

test("WebKit iPhone emulation keeps focus through 123, multiple digits and ABC", {
  skip: process.env.NURI_E2E_WEBKIT !== "1",
  timeout: 60000,
}, async () => {
  const browser = await webkit.launch();
  try {
    const context = await browser.newContext({ ...devices["iPhone 13"], baseURL, locale: "en-US" });
    const page = await context.newPage();
    await page.goto("/guest-chat");
    await typeWithTouchKeyboard(page);
  } finally { await browser.close(); }
});

import assert from "node:assert/strict";
import { test } from "node:test";
import { chromium, devices, expect as playwrightExpect } from "@playwright/test";

const baseURL = process.env.NURI_E2E_BASE_URL ?? "http://localhost:8094";
const expect = playwrightExpect.configure({ timeout: 12000 });
const question = "Can we try a short bedtime routine?";
const reply = "先选一本短绘本，陪孩子一起读完。然后关小灯，说同一句晚安。👨‍👩‍👧‍👦\nTry the same routine for a few evenings, and adjust it together.";
const characters = Array.from(new Intl.Segmenter(undefined, { granularity: "grapheme" }).segment(reply), item => item.segment);
const expectedFrames = characters.map((_, index) => characters.slice(0, index + 1).join(""));
const session = "reply-browser-fixture";
const sent = { id: "fixture-sent", role: "user", text: question };
const delivered = { id: "fixture-delivered", role: "ai", text: reply };
const sse = event => `data: ${JSON.stringify(event)}\n\n`;

test("Web chat renders every reply grapheme in order, even when transport delivers it all at once", { timeout: 90000 }, async () => {
  const browser = await chromium.launch({ channel: "chrome" });
  try {
    for (const mode of ["guest JSON", "buffered SSE", "signed-in JSON fallback"]) {
      const context = await browser.newContext({ baseURL, locale: "en-US", ...(mode === "guest JSON" ? devices["iPhone 13"] : {}) });
      try {
        const page = await context.newPage();
        let successfulPost = 0;
        const guest = mode === "guest JSON";
        if (!guest) await page.addInitScript(() => {
          const set = (key, value) => localStorage.setItem(key, JSON.stringify(value));
          set("auth_token", "isolated-fixture-token");
          const consentKey = "ai_consent.2026-10-01.1.fixture";
          set(consentKey, JSON.stringify({ userId: "fixture", version: "2026-10-01.1", provider: "OpenAI", allowed: true }));
          set(`${consentKey}.deny`, false);
        });
        await page.route("**/api/**", async route => {
          const request = route.request();
          const path = new URL(request.url()).pathname;
          if (request.method() === "POST" && path.endsWith("/guest/chat")) {
            assert.equal(request.postDataJSON().text, question);
            successfulPost++;
            return route.fulfill({ json: { reply } });
          }
          if (request.method() === "POST" && path.endsWith("/messages/stream")) {
            if (mode === "signed-in JSON fallback") return route.fulfill({ status: 404 });
            assert.equal(request.postDataJSON().text, question);
            successfulPost++;
            return route.fulfill({ contentType: "text/event-stream", body:
              sse({ type: "delta", text: reply.slice(0, 8) }) + sse({ type: "delta", text: reply.slice(8) }) +
              sse({ type: "done", user_message: sent, ai_messages: [delivered] }) });
          }
          if (request.method() === "POST" && path.endsWith("/messages")) {
            assert.equal(request.postDataJSON().text, question);
            successfulPost++;
            return route.fulfill({ json: { user_message: sent, ai_messages: [delivered] } });
          }
          const json = path.endsWith("/auth/me") ? { id: "fixture", language: "en" }
            : path.endsWith("/messages") ? successfulPost ? [sent, delivered] : [] : {};
          return route.fulfill({ json });
        });

        await page.goto(guest ? "/guest-chat" : `/chat/${session}`);
        const input = page.getByTestId("chat-input");
        await expect(input).toBeEditable();
        await page.evaluate(firstCharacter => {
          const frames = [];
          window.replyFixtureFrames = frames;
          const scroll = document.querySelector('[data-testid="chat-scroll"]');
          new MutationObserver(() => {
            const bubble = [...scroll.querySelectorAll('[data-testid="bubble-ai"]')].at(-1);
            const text = bubble?.textContent;
            if (text?.startsWith(firstCharacter) && frames.at(-1) !== text) frames.push(text);
          }).observe(scroll, { subtree: true, childList: true, characterData: true });
        }, characters[0]);
        await input.fill(question);
        await page.getByTestId("chat-send-btn").click();
        if (guest) await page.getByTestId("confirm-ok").click();
        await expect(page.getByTestId("bubble-user")).toHaveText(question);
        await expect(page.getByTestId("bubble-ai").last()).toHaveText(reply);
        assert.deepEqual(await page.evaluate(() => window.replyFixtureFrames), expectedFrames, mode);
        assert.equal(successfulPost, 1, mode);
        await page.reload();
        await expect(page.getByTestId("bubble-ai").last()).toHaveText(reply);
        console.log(`${mode}: ${characters.length} individual reveal steps, complete reply, no duplicate turn`);
      } finally { await context.close(); }
    }
  } finally { await browser.close(); }
});

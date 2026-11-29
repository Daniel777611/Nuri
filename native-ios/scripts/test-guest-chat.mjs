import assert from "node:assert/strict";
import test from "node:test";
import { clearGuestChat, emptyGuestChat, guestAgeFromAnswer, guestPayload, readGuestChat, saveGuestChat } from "../src/guestChat.ts";
import { webHomeSceneFit } from "../src/uiux48/sceneGeometry.ts";

function storage() {
  const data = new Map();
  return { getItem: key => data.get(key) ?? null, setItem: (key, value) => data.set(key, value), removeItem: key => data.delete(key) };
}

test("history belongs to this browser, requires consent, and can be cleared", () => {
  const here = storage();
  const state = { ...emptyGuestChat(10_000), age: 20, messages: [{ role: "user", text: "We like picture books" }] };
  saveGuestChat(state, here, 10_000);
  assert.deepEqual(readGuestChat(here, 11_000).messages, []);
  saveGuestChat({ ...state, consent: true }, here, 10_000);
  assert.deepEqual(readGuestChat(here, 11_000).messages, state.messages);
  assert.equal(readGuestChat(here, 11_000).age, 20);
  assert.deepEqual(readGuestChat(storage(), 11_000).messages, []);
  assert.deepEqual(clearGuestChat(here).messages, []);
  assert.deepEqual(readGuestChat(here, 11_000).messages, []);
});

test("display memory expires and AI context is much smaller than the transcript", () => {
  const here = storage();
  const messages = Array.from({ length: 85 }, (_, i) => ({ role: i % 2 ? "user" : "assistant", text: `message ${i}` }));
  saveGuestChat({ ...emptyGuestChat(1), consent: true, age: 20, messages }, here, 1);
  const state = readGuestChat(here, 2);
  assert.equal(state.messages.length, 60);
  const payload = guestPayload(state, "zh-TW", "想看繪本");
  assert.equal(payload.history.length, 8);
  assert.equal(payload.history.at(-1).text, "message 84");
  assert.equal(payload.age_months, 20);
  assert.equal(payload.consent_version, 1);
  assert.equal(readGuestChat(here, 31 * 86400_000).consent, false);
});

test("guest can share approximate age directly in the chat without a setup form", () => {
  assert.equal(guestAgeFromAnswer("孩子现在20个月大。"), 20);
  assert.equal(guestAgeFromAnswer("寶寶 2 歲"), 24);
  assert.equal(guestAgeFromAnswer("My toddler is 20 months old."), 20);
  assert.equal(guestAgeFromAnswer("0 months"), 0);
  assert.equal(guestAgeFromAnswer("20"), null);
  assert.equal(guestAgeFromAnswer("Two children, 20 months and 5 years"), null);
  assert.equal(guestAgeFromAnswer("40 years"), null);
});

test("home uses the approved native-size composition and fits the mascot on web", () => {
  assert.equal(webHomeSceneFit(402, 874), null);
  for (const [width,height] of [[390,640],[1280,800]]) {
    const fit = webHomeSceneFit(width,height);
    assert.ok(fit);
    const top = fit.actor.top*fit.scale, bottom = top + fit.actor.height*fit.scale;
    assert.ok(top>=250 && top<=height-273-80);
    assert.ok(bottom<=height-273+19);
    assert.ok((fit.actor.left + fit.actor.width)*fit.scale<width);
  }
});

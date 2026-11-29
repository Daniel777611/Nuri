import assert from "node:assert/strict";
import test from "node:test";
import { clearGuestChat, emptyGuestChat, guestPayload, readGuestChat, saveGuestChat } from "../src/guestChat.ts";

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

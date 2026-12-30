import {translate as _translateForI18nFixture} from './i18n-test-utils.mjs';
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import ts from "typescript";

function load(path, dependencies = {}, jsx = false) {
  dependencies={...dependencies,"@/src/uiuxfinal/ButtonMaterial":{FrostedPressable:dependencies["react-native"]?.Pressable??"Pressable",ButtonBackdrop:"ButtonBackdrop"}};
  const output = ts.transpileModule(readFileSync(new URL(path, import.meta.url), "utf8"), {
    compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS, jsx: jsx ? ts.JsxEmit.ReactJSX : undefined },
  }).outputText;
  const loaded = { exports: {} };
  new Function("require", "module", "exports", output)((name) => {
    if(name==="@/src/keyboard/AppKeyboard")return {NuriTextInput:dependencies["react-native"]?.TextInput??"TextInput",useAppKeyboardVisible:()=>false,useAppKeyboard:()=>({visible:false,height:0,activeHostId:null,dismiss:()=>{}}),AppKeyboardScope:({children})=>children,AppKeyboardHost:"AppKeyboardHost"};
    // Presentation-only UIUX48 dependencies are shallow; API/ownership assertions stay real.
    if(name==="@/src/uiux48/Primitives")return Object.fromEntries(["AuthFrame","NuriKeyboardFrame","CardList","CenteredCard","NuriButton","NuriText","NuriField","IconAction"].map(n=>[n,n]));
    if(name==="@/src/uiux48/Scene")return {NuriAvatar:"NuriAvatar"};
    if(name==="@/src/uiux48/StateCard")return {StateCard:"StateCard"};
    if(name==="@/src/uiuxfinal/UserAvatar")return {CurrentUserAvatarAction:"UserAvatarAction"};
   assert.ok(name in dependencies, "unexpected dependency " + name);
    return dependencies[name];
  }, loaded, loaded.exports);
  return loaded.exports;
}
const policy = load("../src/aiConsent.ts");
const copy = load("../src/aiConsentCopy.ts");
const navigation = load("../src/aiPermissionNavigation.ts");
const failureCopy = load("../src/requestFailure.ts");
const tick = () => new Promise((resolve) => setImmediate(resolve));
function deferred() { let resolve; const promise = new Promise((done) => { resolve = done; }); return { promise, resolve }; }
const nativeResponse = globalThis.Response;

function fixture({ nativeXHR = false, values = new Map(), ordinary = new Map() } = {}) {
  const calls = [];
  const secureReads = [];
  const writes = [];
  const removals = [];
  const meStatuses = new Map();
  let meBarrier = null;
  let readBarrier = null;
  let writeBarrier = null;
  let failSecureWrite = false;
  let failOrdinaryRead = false;
  let failSecureRead = false;
  const storage = {
    secureGet: async (key, fallback) => {
      if (key.startsWith("ai_consent.")) {
        secureReads.push(key);
        const value = values.get(key) ?? fallback;
        if (readBarrier) await readBarrier.promise;
        return failSecureRead ? fallback : value;
      }
      return values.get(key) ?? fallback;
    },
    secureSet: async (key, value) => {
      if (key.startsWith("ai_consent.")) {
        writes.push([key, value]);
        if (writeBarrier) await writeBarrier.promise;
        if (failSecureWrite) return false;
      }
      values.set(key, value); return true;
    },
    secureRemove: async (key) => { removals.push(key); values.delete(key); return true; },
    getItem: async (key, fallback) => failOrdinaryRead && key.startsWith("ai_consent.") ? fallback : ordinary.get(key) ?? fallback,
    setItem: async (key, value) => { ordinary.set(key, value); return true; },
    removeItem: async (key) => { ordinary.delete(key); return true; },
  };
  const oldResponse = globalThis.Response;
  if (nativeXHR) globalThis.Response = class { constructor() { throw new Error("native has no fetch stream"); } };
  const client = load("../src/api.ts", {
    "./theme": { API: "https://nuri.invalid/api" }, "./preview-api": { isPreviewMode: false },
    "./utils/storage": { storage }, "./aiConsent": policy,
    "./sessionBoundary": load("../src/sessionBoundary.ts"),
  });
  globalThis.Response = oldResponse;
  const response = async (url, init = {}) => {
    const path = url.replace("https://nuri.invalid/api", "");
    calls.push({ path, method: init.method || "GET", body: init.body, owner: init.headers?.Authorization });
    if (path === "/auth/me") {
      const owner = init.headers?.Authorization;
      const status = meStatuses.get(owner) ?? 200;
      const barrier = meBarrier?.owner === owner ? meBarrier : null;
      if (barrier) await barrier.promise;
      if (status !== 200) return { ok: false, status, text: async () => JSON.stringify({ detail: "mock-private-response-body" }) };
      return { ok: true, status, json: async () => ({ id: owner === "Bearer account-B" ? "user-B" : "user-A" }) };
    }
    if (path.endsWith("/stream")) return new nativeResponse('data: {"type":"done","user_message":{"id":"u"},"ai_messages":[]}\n\n', { headers: { "content-type": "text/event-stream" } });
    return { ok: true, status: 200, json: async () => ({ id: "session", text: "mock transcript", items: [] }) };
  };
  globalThis.fetch = response;
  globalThis.XMLHttpRequest = class {
    HEADERS_RECEIVED = 2;
    readyState = 4;
    status = 200;
    responseText = 'data: {"type":"done","user_message":{"id":"u"},"ai_messages":[]}\n\n';
    open(method, url) { this.method = method; this.url = url; }
    setRequestHeader() {}
    getResponseHeader() { return "text/event-stream"; }
    send(body) { calls.push({ path: this.url.replace("https://nuri.invalid/api", ""), method: this.method, body, xhr: true }); this.onload(); }
  };
  const permit = async () => {
    await client.aiConsent.refresh();
    assert.equal(await client.aiConsent.setAllowed(true, client.aiConsent.getState()), true);
  };
  return { ...client, permit, calls, values, ordinary, secureReads, writes, removals,
    setMeStatus: (token, status) => meStatuses.set(`Bearer ${token}`, status),
    pauseMe: (token) => meBarrier = { ...deferred(), owner: `Bearer ${token}` },
    releaseMe: () => { const barrier = meBarrier; meBarrier = null; barrier.resolve(); },
    pauseReads: () => readBarrier = deferred(), releaseReads: () => { const b = readBarrier; readBarrier = null; b.resolve(); },
    pauseWrites: () => writeBarrier = deferred(), releaseWrites: () => { const b = writeBarrier; writeBarrier = null; b.resolve(); },
    failSecureWrites: () => { failSecureWrite = true; },
    failSecureReads: () => { failSecureRead = true; },
    failOrdinaryReads: () => { failOrdinaryRead = true; },
  };
}
const aiCalls = (f) => f.calls.filter((call) => call.path !== "/auth/me" || call.method !== "GET");
const blocked = (error) => error.aiConsentRequired === true;

test("fresh/restored account has no assumed permission; auto greeting and home effects never reach network", async () => {
  const f = fixture(); await f.auth.setToken("account-A");
  for (const run of [() => f.api.getOrStartMainSession(), () => f.api.startSession({ child_id: "child" }), () => f.api.getDailyPost(), () => f.api.getPersonalizedFeed()]) await assert.rejects(run(), blocked);
  assert.deepEqual(aiCalls(f), []);
  assert.ok(f.calls.every((call) => call.path === "/auth/me"));
  assert.equal(f.aiConsent.getState().status, "not_allowed");
});

test("every actual AI text/audio/image/context adapter is fail-closed, not only composer UI", async () => {
  const f = fixture(); await f.auth.setToken("account-A");
  const operations = [
    () => f.api.sendMessage("session", { text: "mock" }), () => f.api.sendMessage("session", { text: "", image_base64: "data:image/jpeg;base64,bW9jaw==" }),
    () => f.api.streamMessage("session", { text: "mock" }, () => {}), () => f.api.transcribeVoice("bW9jaw==", "en"),
    () => f.api.generateCards({ keywords: ["mock"] }), () => f.api.preparePersonalizedFeed([]), () => f.api.getCardResearch("card"),
    () => f.api.taskInsights(), () => f.api.createTask({ text: "mock" }), () => f.api.updateTask("task", { mood: "mock" }),
    () => f.api.openNotification("notification"), () => f.api.setPrivacy({ daily_push: true }), () => f.api.setPrivacy({ allow_external_content_research: true }), () => f.api.setPrivacy({ allow_history_training: true }),
  ];
  for (const run of operations) await assert.rejects(run(), blocked);
  assert.deepEqual(aiCalls(f), []);
});

test("pure account/child persistence works without AI permission and never grants it", async () => {
  const f=fixture(); await f.auth.setToken("account-A");
  await f.api.addChild({nickname:"isolated fixture",birth_date:"2017-01-18",gender:"other",allergies:[],notes:""});
  await f.api.updateChild("fixture-child",{birth_date:"2010-01-01"});
  await f.api.updateMe({onboarding_completed:true});
  assert.deepEqual(f.calls.map(c=>[c.method,c.path]),[["POST","/children"],["PUT","/children/fixture-child"],["PUT","/auth/me"]]);
  assert.equal(f.writes.length,0,"profile storage cannot record AI consent");
  assert.notEqual(f.aiConsent.getState().status,"allowed");
  await assert.rejects(f.api.sendMessage("session",{text:"fixture"}),blocked);
  await assert.rejects(f.api.transcribeVoice("bW9jaw==","en"),blocked);
  await assert.rejects(f.api.getDailyPost(),blocked);
  assert.equal(f.calls.filter(c=>c.path.startsWith('/chat')||c.path.startsWith('/feed')).length,0);
  assert.equal(policy.requiresAIConsent('/children/fixture/generate',{method:'POST'}),true,"no broad child-prefix exemption");
});

test("exact GET read allowlist permits actual preview/feed/search/detail/saved-daily adapters without asking for AI permission", async () => {
  const f = fixture(); await f.auth.setToken("account-A");
  await f.api.getMainConversationPreview(); await f.api.getFeed(); await f.api.getFeed(true);
  await f.api.searchCards("mock/query", "article"); await f.api.getAltCard("mock-card");
  await f.api.getCardDetail("mock-card", "session-A", "mock-context", "recommendation-A", "article", "prepared-A");
  await f.api.getDailyPostById("mock-daily-id");
  assert.deepEqual(f.calls.map(({ path }) => path.split("?")[0]), ["/chat/main/preview", "/feed", "/feed", "/feed/search", "/feed/alt", "/feed/mock-card/detail", "/feed/daily-post/mock-daily-id"]);
  assert.ok(f.calls.every(({ method, owner }) => method === "GET" && owner === "Bearer account-A"));
  assert.equal(f.secureReads.length, 0);
  assert.equal(f.aiConsent.getState().status, "unknown", "reading existing data must not silently grant AI permission");
  f.calls.length = 0;
  for (const run of [() => f.api.getDailyPost(), () => f.api.getPersonalizedFeed(), () => f.api.getOrStartMainSession(), () => f.api.sendMessage("session-A", { text: "mock" }), () => f.api.generateCards({ keywords: ["mock"] })]) {
    await assert.rejects(run(), blocked);
  }
  assert.deepEqual(aiCalls(f), []);
});

test("read exceptions are exact GET routes, not a blanket GET/feed or chat-preview write exemption", () => {
  for (const path of ["/feed", "/feed?shuffle=true", "/feed/search?q=mock", "/feed/alt?exclude=mock", "/feed/card-A/detail?session_id=mock", "/chat/main/preview", "/feed/daily-post/mock?existing=true"]) {
    assert.equal(policy.requiresAIConsent(path), false, path);
    assert.equal(policy.requiresAIConsent(path, { method: "get" }), false, path);
    assert.equal(policy.requiresAIConsent(path, { method: "POST" }), true, path);
  }
  for (const path of ["/feed/personalized?count=3", "/feed/daily-post?tz=UTC", "/feed/daily-post/mock/events", "/feed/card-A/research", "/feed/searching", "/feed/card-A/detail/extra"]) {
    assert.equal(policy.requiresAIConsent(path), true, path);
  }
});

test("login/privacy/deletion and existing non-AI reads remain usable without AI permission", async () => {
  const f = fixture(); await f.auth.setToken("account-A");
  await f.api.login({ email: "mock@example.invalid", password: "mock" });
  await f.api.getPrivacy(); await f.api.setPrivacy({ daily_push: false, allow_external_content_research: false, allow_history_training: false });
  await f.api.listChildren(); await f.api.listTasks(); await f.api.listSessions(); await f.api.getMessages("session"); await f.api.wipe(); await f.api.deleteChild("child"); await f.api.billingStatus();
  assert.equal(f.calls.length, 10);
  assert.equal(policy.requiresAIConsent("/auth/account", { method: "DELETE" }), false);
  assert.equal(policy.requiresAIConsent("/chat/sessions/s/messages/m/report", { method: "POST" }), false, "reporting an AI reply never needs AI permission");
  assert.equal(policy.requiresAIConsent("/chat/sessions/s/messages/m/feedback", { method: "PUT" }), true);
  assert.equal(f.secureReads.length, 0);
});

test("explicit permission allows real adapters, including SSE, voice payload and selected image", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.permit(); f.calls.length = 0;
  await f.api.addChild({ nickname: "mock" }); await f.api.updateMe({ city: "mock" });
  await f.api.getOrStartMainSession(); await f.api.sendMessage("session", { text: "mock" });
  const image = "data:image/jpeg;base64,bW9jaw=="; await f.api.sendMessage("session", { image_base64: image });
  await f.api.transcribeVoice("bW9jaw==", "en"); await f.api.streamMessage("session", { text: "mock" }, () => {});
  assert.equal(aiCalls(f).length, 7);
  assert.ok(aiCalls(f).every((call) => call.owner === "Bearer account-A"));
  assert.ok(f.calls.some((call) => call.path === "/chat/transcribe" && JSON.parse(call.body).audio_base64 === "bW9jaw=="));
  assert.ok(f.calls.some((call) => JSON.parse(call.body || "{}").image_base64 === image));
  const [key, raw] = f.writes.at(-1); const record = JSON.parse(raw);
  assert.equal(key, `ai_consent.${policy.AI_CONSENT_VERSION}.user-A`);
  assert.deepEqual([record.allowed, record.provider, record.userId, record.version], [true, "OpenAI", "user-A", policy.AI_CONSENT_VERSION]);
  assert.ok(!raw.includes("account-A"));
});

test("native XHR path is denied before send, then allowed only after explicit permission", async () => {
  const f = fixture({ nativeXHR: true }); await f.auth.setToken("account-A");
  await assert.rejects(f.api.streamMessage("session", { text: "mock" }, () => {}), blocked);
  assert.deepEqual(aiCalls(f), []); await f.permit();
  await f.api.streamMessage("session", { text: "mock" }, () => {});
  assert.equal(aiCalls(f).length, 1); assert.equal(aiCalls(f)[0].xhr, true);
});

test("user switch and token refresh bind verified me.id; stale UI cannot grant B", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.permit(); const old = f.aiConsent.getState();
  await f.auth.setToken("account-B");
  assert.equal(await f.aiConsent.setAllowed(true, old), false);
  await assert.rejects(f.api.getOrStartMainSession(), blocked);
  assert.equal(f.aiConsent.getState().userId, "user-B");
  await f.auth.setToken("account-A"); await f.api.getOrStartMainSession();
  assert.equal(f.aiConsent.getState().userId, "user-A");
});

test("old version/corrupt approval and privacy training/research switches are not AI permission", async () => {
  const f = fixture(); await f.auth.setToken("account-A");
  const key = `ai_consent.${policy.AI_CONSENT_VERSION}.user-A`;
  f.values.set(key, JSON.stringify({ allowed: true, userId: "user-A", provider: "OpenAI", version: "old" })); f.ordinary.set(key + ".deny", false);
  await assert.rejects(f.api.transcribeVoice("mock"), blocked);
  f.values.set(key, "corrupt"); await assert.rejects(f.api.getDailyPost(), blocked);
  assert.deepEqual(aiCalls(f), []);
});

test("withdrawal invalidates a granted lease immediately and blocks the next voice/image/auto-session request", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.permit();
  const lease = await f.aiConsent.authorize("account-A");
  const withdrawing = f.aiConsent.setAllowed(false, f.aiConsent.getState());
  assert.throws(() => f.aiConsent.assertCurrent(lease), blocked);
  await withdrawing; f.calls.length = 0;
  for (const run of [() => f.api.transcribeVoice("mock"), () => f.api.sendMessage("session", { image_base64: "mock" }), () => f.api.getOrStartMainSession()]) await assert.rejects(run(), blocked);
  assert.deepEqual(aiCalls(f), []);
});

test("restore read paused for A cannot apply to B or send an old automatic request", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.permit();
  f.calls.length = 0; f.pauseReads();
  const pending = f.api.getOrStartMainSession(); const rejection = assert.rejects(pending, blocked); await tick();
  await f.auth.setToken("account-B"); f.releaseReads(); await rejection;
  assert.deepEqual(aiCalls(f), []);
});

test("read in flight across withdrawal cannot send audio even if it captured the old saved grant", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.permit(); f.calls.length = 0; f.pauseReads();
  const pending = f.api.transcribeVoice("mock"); const rejection = assert.rejects(pending, blocked); await tick();
  await f.aiConsent.setAllowed(false, f.aiConsent.getState()); f.releaseReads(); await rejection;
  assert.deepEqual(aiCalls(f), []);
});

test("slow grant followed by withdrawal is serialized and cannot restore true", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh(); const snapshot = f.aiConsent.getState();
  f.pauseWrites(); const grant = f.aiConsent.setAllowed(true, snapshot); await tick();
  const revoke = f.aiConsent.setAllowed(false, snapshot); f.releaseWrites();
  assert.equal(await grant, false); assert.equal(await revoke, true);
  const record = JSON.parse(f.values.get(`ai_consent.${policy.AI_CONSENT_VERSION}.user-A`));
  assert.equal(record.allowed, false); await assert.rejects(f.api.getOrStartMainSession(), blocked);
});

test("slow A grant cannot enable B or silently become durable after switching away", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh();
  f.pauseWrites(); const grant = f.aiConsent.setAllowed(true, f.aiConsent.getState()); const rejection = assert.rejects(grant, blocked); await tick();
  await f.auth.setToken("account-B"); f.releaseWrites(); await rejection;
  await assert.rejects(f.api.getOrStartMainSession(), blocked);
  await f.auth.setToken("account-A"); await assert.rejects(f.api.getOrStartMainSession(), blocked);
});

test("failed secure withdrawal remains denied after restore through the deny-only journal", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.permit(); f.failSecureWrites();
  await assert.rejects(f.aiConsent.setAllowed(false, f.aiConsent.getState()), (error) => error.code === "AI_CONSENT_STORAGE_FAILED");
  await assert.rejects(f.api.getOrStartMainSession(), blocked);
  const restored = fixture({ values: f.values, ordinary: f.ordinary });
  await assert.rejects(restored.api.getOrStartMainSession(), blocked);
  assert.deepEqual(aiCalls(restored), []);
});

test("either unreadable permission medium fails closed instead of trusting a cached grant", async () => {
  for (const fail of ["failSecureReads", "failOrdinaryReads"]) {
    const f = fixture(); await f.auth.setToken("account-A"); await f.permit(); f[fail](); f.calls.length = 0;
    await assert.rejects(f.api.getDailyPost(), blocked); assert.deepEqual(aiCalls(f), []);
  }
});

test("sign-out invalidates permission leases while preserving per-user saved choice", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.permit(); const lease = await f.aiConsent.authorize("account-A");
  await f.auth.clearToken({ forceLocal: true, expectedToken: "account-A" });
  assert.throws(() => f.aiConsent.assertCurrent(lease), blocked);
  await assert.rejects(f.api.getOrStartMainSession(), blocked);
  assert.ok(f.values.has(`ai_consent.${policy.AI_CONSENT_VERSION}.user-A`));
});

test("withdrawal after authorization resolves but before actual fetch/XHR send still prevents upload", async () => {
  for (const nativeXHR of [false, true]) {
    const f = fixture({ nativeXHR }); await f.auth.setToken("account-A"); await f.permit(); f.calls.length = 0;
    const authorize = f.aiConsent.authorize;
    f.aiConsent.authorize = async (token) => {
      const lease = await authorize(token);
      await f.aiConsent.setAllowed(false, f.aiConsent.getState());
      return lease;
    };
    await assert.rejects(f.api.streamMessage("session", { image_base64: "mock" }, () => {}), blocked);
    assert.deepEqual(aiCalls(f), []);
  }
});

test("old refresh completing after a choice cannot overwrite the current permission state", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.permit(); f.pauseReads();
  const refresh = f.aiConsent.refresh(); await tick();
  await f.aiConsent.setAllowed(false, f.aiConsent.getState()); f.releaseReads(); await refresh;
  assert.equal(f.aiConsent.getState().status, "not_allowed");
  await assert.rejects(f.api.getOrStartMainSession(), blocked);
});

function uiFixture(f, locale, { returnTo, canGoBack = false } = {}) {
  let cursor = 0; const hooks = []; const effects = []; const links = []; const routes = [];
  const dependencies = {
    react: {
      useState: (initial) => { const n = cursor++; if (!(n in hooks)) hooks[n] = { value: typeof initial === "function" ? initial() : initial }; return [hooks[n].value, (value) => { hooks[n].value = typeof value === "function" ? value(hooks[n].value) : value; }]; },
      useRef: (initial) => { const n = cursor++; if (!(n in hooks)) hooks[n] = { current: initial }; return hooks[n]; },
      useEffect: (callback, deps) => {
        const n = cursor++; const previous = hooks[n];
        if (!previous || !deps || deps.some((value, index) => value !== previous.deps?.[index])) {
          effects.push(() => { previous?.cleanup?.(); hooks[n] = { deps, cleanup: callback() }; });
        }
      },
    },
    "react/jsx-runtime": { jsx: (type, props) => ({ type, props }), jsxs: (type, props) => ({ type, props }), Fragment: "Fragment" },
    "react-native": { ActivityIndicator: "ActivityIndicator", Linking: { openURL: async (url) => links.push(url) }, Pressable: "Pressable", ScrollView: "ScrollView", Text: "Text", View: "View", StyleSheet: { create: (styles) => styles } },
    "expo-router": { useLocalSearchParams: () => ({ returnTo }), useRouter: () => ({ replace: (route) => routes.push(route), canGoBack: () => canGoBack, back: () => routes.push("back") }) },
    "@/src/api": f, "@/src/aiConsent": policy, "@/src/aiConsentCopy": copy, "@/src/useAIConsent": { useAIConsent: () => ({ state: f.aiConsent.getState(), refresh: f.aiConsent.refresh }) },
    "@/src/aiPermissionNavigation": navigation,
    "@/src/requestFailure": failureCopy,
    "@/src/i18n": {translate:_translateForI18nFixture, useT: () => ({ locale }) }, "@/src/components/NativeSafeAreaView": { SafeAreaView: "SafeAreaView" }, "@/src/theme": { colors: {} },
  };
  const page = load("../app/ai-permission.tsx", dependencies, true).default;
  const render = () => { cursor = 0; const tree = page(); effects.splice(0).forEach((run) => run()); return tree; };
  const find = (node, id) => {
    if (!node || typeof node !== "object") return null;
    if (node.props?.testID === id) return node;
    for (const child of Array.isArray(node.props?.children) ? node.props.children.flat(Infinity) : [node.props?.children]) { const found = find(child, id); if (found) return found; }
    return null;
  };
  return { render, find, links, routes, unmount: () => hooks.forEach((hook) => hook?.cleanup?.()) };
}

function headerFixture(f, locale) {
  const routes = [];
  const Controls = load("../src/components/NativePageControls.tsx", {
    "@/src/localActivities": { localActivityTitle: () => "Local activities" },
    "react/jsx-runtime": { jsx: (type, props) => ({ type, props }), jsxs: (type, props) => ({ type, props }) },
    "react-native": { Pressable: "Pressable", Text: "Text", View: "View", StyleSheet: { create: (styles) => styles } },
    "@expo/vector-icons": { Ionicons: "Icon" },
    "expo-router": { usePathname: () => "/knowledge", useGlobalSearchParams: () => ({}), useRouter: () => ({ push: (route) => routes.push(route) }) },
    "@/src/i18n": {translate:_translateForI18nFixture, useT: () => ({ locale, t: (text) => text }) }, "@/src/theme": { colors: {} },
    "@/src/useAIConsent": { useAIConsent: () => ({ state: f.aiConsent.getState() }) },
    "@/src/uiuxfinal/Primitives": { FinalText: "FinalText" },
    "@/src/aiConsentCopy": copy, "@/src/aiPermissionNavigation": navigation, "@/src/requestFailure": failureCopy,
    "@/src/liveCommunityGate": { isLiveCommunityEnabled: () => false },
    "./nativeNavigation": { requestGuardedNativeNavigation: () => false },
  }, true).default;
  const tree = Controls();
  const banner = tree.props.children.find((node) => node?.props?.testID === "native-ai-permission-blocked");
  return { tree, banner, routes };
}

for (const status of [401, 503]) test(`actual permission refresh ${status} is classified without clearing credentials; page/header route honestly`, async () => {
  const f = fixture(); await f.auth.setToken("account-A"); f.setMeStatus("account-A", status);
  const sessionEvents = []; const unsubscribe = f.auth.subscribeSessionChange((token) => sessionEvents.push(token));
  await assert.rejects(f.aiConsent.refresh(), (error) => error.status === status);
  const state = f.aiConsent.getState();
  assert.equal(state.status, "error"); assert.equal(state.failure, status === 401 ? "session" : "unavailable");
  assert.equal(state.userId, null);
  assert.deepEqual(Object.keys(state).sort(), ["failure", "session", "status", "userId", "version"]);
  assert.ok(!JSON.stringify(state).includes("mock-private-response-body"));
  for (const locale of ["zh-CN", "zh-TW", "en"]) {
    const expected = status === 401 ? failureCopy.requestFailureCopy(locale, "session").detail : copy.aiConsentCopy(locale).loadError;
    const ui = uiFixture(f, locale); const tree = ui.render();
    assert.equal(ui.find(tree, "ai-permission-allow"), null, "unverified identity cannot grant permission");
    assert.equal(ui.find(tree, "ai-permission-status").props.children[1].props.children, expected);
    const notice=copy.aiConsentCopy(locale);for(const[index,paragraph]of [notice.intro,notice.data,notice.provider,notice.separate,notice.withdraw].entries())assert.equal(ui.find(tree,`ai-permission-explanation-${index}`).props.children,paragraph);
    assert.doesNotMatch(JSON.stringify(tree),new RegExp(`${notice.version}:`),"Only the version display is removed; substantive permission explanations remain");assert.ok(!JSON.stringify(tree).includes(policy.AI_CONSENT_VERSION));assert.doesNotMatch(notice.separate,/下方|shown below/);assert.ok(ui.find(tree,"ai-permission-privacy"));assert.ok(ui.find(tree,"ai-permission-provider"));
    ui.find(tree, "ai-permission-non-ai").props.onPress();
    assert.deepEqual(ui.routes, [status === 401 ? "/login" : "/(tabs)/profile"]);
    const header = headerFixture(f, locale);
    assert.equal(header.banner.props.children.props.children, expected);
    header.banner.props.onPress();
    assert.deepEqual(header.routes, [{ pathname: "/ai-permission", params: { returnTo: "/knowledge" } }]);
    assert.ok(!JSON.stringify(header.tree).includes("mock-private-response-body"));
  }
  assert.equal(await f.auth.getToken(), "account-A"); assert.deepEqual(f.removals, []); assert.deepEqual(sessionEvents, []);
  f.setMeStatus("account-A", 200); await f.aiConsent.refresh();
  assert.equal(f.aiConsent.getState().status, "not_allowed"); assert.equal(f.aiConsent.getState().failure, undefined);
  assert.equal(await f.auth.getToken(), "account-A"); unsubscribe();
});

test("late A permission identity response cannot overwrite B with A's 401/503/success or clear B's token", async () => {
  for (const status of [401, 503, 200]) {
    const f = fixture(); await f.auth.setToken("account-A"); f.setMeStatus("account-A", status); f.pauseMe("account-A");
    const sessionEvents = []; const unsubscribe = f.auth.subscribeSessionChange((token) => sessionEvents.push(token));
    const pending = f.aiConsent.refresh(); const rejected = assert.rejects(pending, (error) => error.name === "SessionChangedError");
    await tick(); await f.auth.setToken("account-B"); await f.aiConsent.refresh();
    const ownerB = f.aiConsent.getState(); assert.equal(ownerB.status, "not_allowed"); assert.equal(ownerB.userId, "user-B");
    f.releaseMe(); await rejected;
    assert.deepEqual(f.aiConsent.getState(), ownerB);
    assert.equal(await f.auth.getToken(), "account-B"); assert.deepEqual(f.removals, []); assert.deepEqual(sessionEvents, ["account-B"]);
    assert.equal(f.aiConsent.getState().failure, undefined); unsubscribe();
  }
});

for (const locale of ["zh-CN", "zh-TW", "en"]) test("actual " + locale + " page has explicit allow/decline, verified links and non-AI route", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh(); const ui = uiFixture(f, locale); let tree = ui.render();
  const allow = ui.find(tree, "ai-permission-allow"); assert.ok(allow);
  ui.find(tree, "ai-permission-privacy").props.onPress(); ui.find(tree, "ai-permission-provider").props.onPress();
  assert.deepEqual(ui.links, [policy.AI_PRIVACY_URL, policy.AI_PROVIDER_DATA_URL]);
  ui.find(tree, "ai-permission-decline").props.onPress(); await tick();
  await assert.rejects(f.api.getOrStartMainSession(), blocked);
  tree = ui.render(); ui.find(tree, "ai-permission-non-ai").props.onPress(); assert.deepEqual(ui.routes, ["/(tabs)/profile"]);
  ui.find(tree, "ai-permission-allow").props.onPress(); await tick();
  await f.api.getOrStartMainSession();
  tree = ui.render(); assert.equal(ui.find(tree, "ai-permission-allow"), null);
  ui.find(tree, "ai-permission-decline").props.onPress(); await tick();
  assert.equal(f.aiConsent.getState().status,"allowed","navigation/rendering withdrawal confirmation must not mutate consent");
  const confirm=ui.find(ui.render(),"ai-withdraw-card");assert.ok(confirm);confirm.props.primary.onPress();await tick();await assert.rejects(f.api.transcribeVoice("mock"), blocked);
});

test("late actual page callback from A cannot grant a newly signed-in B", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh(); const ui = uiFixture(f, "en");
  const stale = ui.find(ui.render(), "ai-permission-allow").props.onPress;
  await f.auth.setToken("account-B"); await f.aiConsent.refresh(); stale(); await tick();
  await assert.rejects(f.api.getOrStartMainSession(), blocked);
  assert.equal(f.writes.length, 0);
});

test("actual button callback after page unmount cannot grant permission", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh(); const ui = uiFixture(f, "en");
  const callback = ui.find(ui.render(), "ai-permission-allow").props.onPress;
  ui.unmount(); callback(); await tick();
  assert.equal(f.writes.length, 0);
  await assert.rejects(f.api.getOrStartMainSession(), blocked);
});

test("actual allow button returns only after the user's permission has been durably saved", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh();
  const ui = uiFixture(f, "en", { returnTo: "/knowledge" });
  const allow = ui.find(ui.render(), "ai-permission-allow").props.onPress;
  f.pauseWrites(); allow(); allow(); await tick();
  assert.deepEqual(ui.routes, []); assert.equal(f.writes.length, 1, "double click must not duplicate the grant");
  f.releaseWrites(); await tick();
  assert.equal(f.aiConsent.getState().status, "allowed");
  assert.deepEqual(ui.routes, ["/knowledge"]);
});

test("actual permitted return uses history back to preserve original detail parameters", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh();
  const ui = uiFixture(f, "zh-CN", { returnTo: "/detail/card-A", canGoBack: true });
  ui.find(ui.render(), "ai-permission-allow").props.onPress(); await tick();
  assert.deepEqual(ui.routes, ["back"]);
});

test("actual decline never returns to a generating screen or silently grants permission", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh();
  const ui = uiFixture(f, "en", { returnTo: "/daily-post", canGoBack: true });
  ui.find(ui.render(), "ai-permission-decline").props.onPress(); await tick();
  assert.deepEqual(ui.routes, []); assert.equal(f.aiConsent.getState().status, "not_allowed");
  await assert.rejects(f.api.getDailyPost(), blocked);
});

test("actual page rejects external/array returnTo and only its explicit continue action uses safe home fallback", async () => {
  for (const returnTo of ["https://outside.invalid/", "//outside.invalid/", ["/knowledge"]]) {
    const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh();
    const ui = uiFixture(f, "en", { returnTo, canGoBack: true });
    ui.find(ui.render(), "ai-permission-allow").props.onPress(); await tick();
    assert.deepEqual(ui.routes, []);
    ui.find(ui.render(), "ai-permission-continue").props.onPress();
    assert.deepEqual(ui.routes, ["/(tabs)"]);
  }
});

test("failed permission persistence must not navigate back or report the user allowed", async () => {
  const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh(); f.failSecureWrites();
  const ui = uiFixture(f, "en", { returnTo: "/knowledge" });
  ui.find(ui.render(), "ai-permission-allow").props.onPress(); await tick();
  assert.deepEqual(ui.routes, []); assert.notEqual(f.aiConsent.getState().status, "allowed");
  assert.ok(ui.find(ui.render(), "ai-permission-error"));
});

test("in-flight allow cannot navigate an unmounted page or a different signed-in account", async () => {
  for (const end of ["unmount", "switch"]) {
    const f = fixture(); await f.auth.setToken("account-A"); await f.aiConsent.refresh();
    const ui = uiFixture(f, "en", { returnTo: "/knowledge" });
    f.pauseWrites(); ui.find(ui.render(), "ai-permission-allow").props.onPress(); await tick();
    if (end === "unmount") ui.unmount(); else await f.auth.setToken("account-B");
    f.releaseWrites(); await tick();
    assert.deepEqual(ui.routes, []);
    if (end === "switch") { await assert.rejects(f.api.getOrStartMainSession(), blocked); assert.equal(f.aiConsent.getState().userId, "user-B"); }
  }
});

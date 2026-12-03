import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";

const ts = createRequire(import.meta.url)("typescript");
const tick = () => new Promise((resolve) => setImmediate(resolve));

function load(path, dependencies = {}, globals = {}) {
  const output = ts.transpileModule(readFileSync(new URL(path, import.meta.url), "utf8"), {
    compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS },
  }).outputText;
  const module = { exports: {} };
  new Function("require", "module", "exports", ...Object.keys(globals), output)((name) => {
    assert.ok(name in dependencies, `unexpected dependency ${name}`);
    return dependencies[name];
  }, module, module.exports, ...Object.values(globals));
  return module.exports;
}

function harness({ platform = "ios", shellPlatform = null, preview = false, token = "fixture-session", generation = 1 } = {}) {
  let pathname = "";
  let cursor = 0;
  let pending = [];
  const slots = [], views = [], heartbeats = [];
  const listenerTarget = { addEventListener() {}, removeEventListener() {} };
  const react = {
    useRef(initial) {
      return (slots[cursor++] ??= { current: initial });
    },
    useEffect(effect, deps) {
      const i = cursor++;
      const previous = slots[i];
      if (previous && deps.every((value, j) => Object.is(value, previous.deps[j]))) return;
      pending.push(() => {
        previous?.cleanup?.();
        slots[i] = { effect, deps, cleanup: effect() };
      });
    },
  };
  const auth = {
    getToken: async () => token,
    getSessionGeneration: () => generation,
  };
  const hook = load("../src/useActivityHeartbeat.ts", {
    react,
    "react-native": { Platform: { OS: platform }, AppState: {
      currentState: "active", addEventListener: () => ({ remove() {} }),
    } },
    "expo-router": { usePathname: () => pathname },
    "./preview-api": { isPreviewMode: preview },
    "./nativeShell": { shellKind: () => shellPlatform },
    "./api": { auth, api: {
      heartbeat: async (body) => { heartbeats.push(body); return { visit_id: "fixture-visit" }; },
      featureScreenView: async (...args) => { views.push(args); },
    } },
  }, { window: listenerTarget, document: { ...listenerTarget, visibilityState: "visible" },
    setInterval: () => 1, clearInterval() {} });

  return {
    ...hook, views, heartbeats,
    navigate(next) {
      pathname = next;
      cursor = 0;
      pending = [];
      hook.useActivityHeartbeat();
      pending.forEach((effect) => effect());
    },
    replayEffects() {
      for (const slot of slots) slot.cleanup?.();
      for (const slot of slots) if (slot.effect) slot.cleanup = slot.effect();
    },
    replaceSession(value) { token = value; generation += 1; },
  };
}

test("categories are allowlisted and do not treat source previews or nearby parent preferences as activity", () => {
  const { featureForPathname } = harness();
  for (const [path, feature] of Object.entries({
    "/": "home", "/chat/private-id": "chat", "/chats": "chat", "/daily-post": "daily_article",
    "/daily-video": "daily_video", "/community": "community", "/community/nearby": "community",
    "/nearby-activities/event-id": "nearby_activity", "/tasks": "tasks", "/task/private-id": "tasks",
    "/knowledge": "library", "/saved/private-id": "library", "/detail/private-id": "library",
    "/growth-calendar": "family", "/child/private-id": "family", "/profile": "profile",
    "/notifications/private-id": "notifications", "/notification-settings": "notifications",
    "/billing": "other",
  })) assert.equal(featureForPathname(path), feature, path);
  for (const path of ["", "/admin", "/admin/logs", "/login", "/onboarding", "/register", "/verify-email",
    "/forgot-password", "/welcome", "/guest-chat", "/preview", "/source-preview", "/uiux48-gallery"])
    assert.equal(featureForPathname(path), null, path);
});

test("each pathname change counts once on Web, iOS and Android, independent of heartbeat", async () => {
  for (const platform of ["web", "ios", "android"]) {
    const f = harness({ platform });
    f.navigate("/");
    f.replayEffects();
    f.navigate("/");
    f.navigate("/chat/id-one");
    f.navigate("/chat/id-two");
    f.navigate("/chat/id-two/");
    f.navigate("/admin/logs");
    f.navigate("/chat/id-two");
    f.navigate("/daily-video");
    f.navigate("/");
    await tick();
    assert.deepEqual(f.views, ["home", "chat", "chat", "chat", "daily_video", "home"]
      .map((feature) => [feature, platform, "fixture-session"]));
    assert.ok(f.heartbeats.some((beat) => beat.platform === platform));
  }
});

test("WebView shells report their actual iOS or Android platform", async () => {
  for (const shellPlatform of ["ios", "android"]) {
    const f = harness({ platform: "web", shellPlatform });
    f.navigate("/daily-post");
    await tick();
    assert.deepEqual(f.views, [["daily_article", shellPlatform, "fixture-session"]]);
    assert.equal(f.heartbeats[0]?.platform, shellPlatform);
  }
});

test("preview, unsupported platforms, signed-out users and stale session reads are excluded", async () => {
  const preview = harness({ preview: true });
  const unknown = harness({ platform: "windows" });
  const signedOut = harness({ token: null });
  for (const f of [preview, unknown, signedOut]) f.navigate("/daily-post");
  const switching = harness();
  switching.navigate("/chat/owned-by-original-session");
  switching.replaceSession("fixture-next-session");
  switching.navigate("/profile");
  await tick();
  for (const f of [preview, unknown, signedOut]) assert.deepEqual(f.views, []);
  assert.deepEqual(preview.heartbeats, []);
  assert.deepEqual(switching.views, [["profile", "ios", "fixture-next-session"]]);
});

test("real transport sends only feature, action and platform with the owning session, and stays quiet on failure", async () => {
  const requests = [], warnings = [];
  let responseStatus = 204;
  const { api } = load("../src/api.ts", {
    "./theme": { API: "https://features.invalid/api" },
    "./utils/storage": { storage: {} },
    "./preview-api": { isPreviewMode: false },
    "./aiConsent": load("../src/aiConsent.ts"),
    "./sessionBoundary": load("../src/sessionBoundary.ts"),
  }, {
    fetch: async (url, init) => {
      requests.push({ url, method: init.method, headers: init.headers, body: JSON.parse(init.body) });
      return { ok: responseStatus === 204, status: responseStatus, text: async () => "unavailable" };
    },
    console: { warn: (...args) => warnings.push(args) },
  });

  await api.featureScreenView("daily_article", "android", "fixture-session");
  assert.deepEqual(requests, [{
    url: "https://features.invalid/api/activity/feature-event", method: "POST",
    headers: { "Content-Type": "application/json", Authorization: "Bearer fixture-session" },
    body: { feature: "daily_article", action: "screen_view", platform: "android" },
  }]);
  responseStatus = 404;
  await assert.rejects(api.featureScreenView("home", "web", "fixture-session"), { status: 404 });
  assert.deepEqual(warnings, []);
});

// Exercise the actual panel with in-memory React hooks and a synthetic transport.
// No installation, session, platform request or database is needed at runtime.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import ts from "typescript";

const source = readFileSync(new URL("../src/admin/ContentPoolPanel.tsx", import.meta.url), "utf8");
const compiled = ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS, jsx: ts.JsxEmit.ReactJSX },
  fileName: "ContentPoolPanel.tsx", reportDiagnostics: true,
});
assert.deepEqual(compiled.diagnostics, []);
const tick = () => new Promise(resolve => setImmediate(resolve));
const capabilities = { mode: "preview_only", can_submit: false, can_approve: false };
const preview = { mode: "preview_only", saved: false, verified: false, approved: false, eligible: false };
const response = (data, status = 200) => ({ status, ok: status === 200, json: async () => data });

function fixture(reply) {
  const state = [], calls = [], effects = [];
  let index = 0;
  function useState(initial) {
    const i = index++;
    if (!(i in state)) state[i] = initial;
    return [state[i], next => { state[i] = typeof next === "function" ? next(state[i]) : next; }];
  }
  function useRef(initial) { return useState({ current: initial })[0]; }
  function useEffect(fn, deps) {
    const effect = useRef({});
    if (!effect.current.deps || deps.some((dep, i) => dep !== effect.current.deps[i])) {
      effect.current.deps = deps;
      effects.push(() => { effect.current.cleanup?.(); effect.current.cleanup = fn(); });
    }
  }
  function jsx(type, props) { return { type, props }; }
  const mocks = {
    "react/jsx-runtime": { jsx, jsxs: jsx },
    react: { useState, useRef, useEffect },
    "react-native": { View: "View", Pressable: "Button", Text: "Text", ActivityIndicator: "Loading",
      StyleSheet: { create: x => x } },
    "@/src/keyboard/AppKeyboard": { NuriTextInput: "Field" },
    "@/src/theme": { colors: {}, radius: {}, spacing: {} },
    "./AdminParts": { Collapsible: "Collapsible" },
  };
  async function fetch(url, options) {
    const body = options.body ? JSON.parse(options.body) : undefined;
    calls.push({ url, ...options, body });
    const synthetic = reply?.(calls.at(-1));
    if (synthetic) return synthetic;
    if (options.method === "GET") return response(capabilities);
    return response({ ...preview, candidate: body.candidate || body, proposal: body.proposal });
  }
  const exports = {};
  new Function("require", "exports", "fetch", compiled.outputText)(name => {
    assert.ok(name in mocks, name);
    return mocks[name];
  }, exports, fetch);
  let nodes;
  function visit(node) {
    if (Array.isArray(node)) return node.forEach(visit);
    if (!node || typeof node !== "object") return;
    if (typeof node.type === "function") return visit(node.type(node.props));
    nodes.push(node);
    visit(node.props.children);
  }
  function render() {
    index = 0;
    nodes = [];
    visit(exports.default({ backend: "https://alpha.invalid", adminKey: "offline" }));
    effects.splice(0).forEach(run => run());
  }
  function button(label) {
    const node = nodes.find(n => n.type === "Button" && n.props.children.props.children === label);
    return node?.props;
  }
  function click(label) {
    const props = button(label);
    assert.ok(props && !props.disabled, "missing or disabled " + label);
    props.onPress();
    render();
  }
  function fill(label, value) {
    const field = nodes.find(n => n.type === "Field" && n.props.accessibilityLabel === label);
    assert.ok(field, label);
    field.props.onChangeText(value);
    render();
  }
  function draft(creator = false) {
    if (creator) click("整位博主");
    click("YouTube");
    fill(creator ? "博主主页链接" : "作品原链接", creator
      ? "https://www.youtube.com/@fixture" : "https://www.youtube.com/watch?v=Abc_123-XYZ");
    fill(creator ? "博主名称" : "作品题目", "Fixture");
    fill("适用阶段", "幼儿");
    fill("主题", "睡眠");
  }
  render();
  return { calls, click, fill, draft, button, settle: async () => { await tick(); render(); },
    has: id => nodes.some(n => n.props.testID === id), alert: () => nodes.some(n => n.props.accessibilityRole === "alert") };
}

for (const creator of [false, true]) {
  test("manual preview and review are scoped to " + (creator ? "one creator" : "one item"), async () => {
    const f = fixture();
    await f.settle();
    assert.ok(f.has("admin-content-pool"));
    assert.ok(f.button("预览收录内容").disabled);
    f.draft(creator);
    f.fill("最小月龄（可选）", "12");
    f.click("预览收录内容");
    assert.equal(f.calls.length, 1);
    assert.ok(f.alert());
    f.fill("最大月龄（可选）", "35");
    f.click("预览收录内容");
    await f.settle();
    assert.ok(f.has("content-pool-review"));
    assert.equal(f.calls[1].body.age_min_months, 12);
    assert.equal(f.calls[1].body.scope, creator ? "creator" : "item");
    assert.equal(f.button(creator ? "仅此作品" : "该博主全部作品供选"), undefined);
    assert.ok(f.button("预览审核意见").disabled);
    f.click(creator ? "该博主全部作品供选" : "仅此作品");
    f.fill("审核依据编号", "sample-42");
    f.fill("审核意见", "内容与主题一致");
    f.click("预览审核意见");
    await f.settle();
    assert.ok(f.has("content-pool-proposal"));
    assert.ok(f.button("手动入池（未开放）").disabled);
    assert.equal(f.button("手动入池（未开放）").onPress, undefined);
    assert.equal(f.calls[2].body.proposal, creator ? "creator_all" : "item");
    assert.deepEqual(f.calls[2].body.candidate, f.calls[1].body);
    assert.deepEqual(f.calls.map(c => c.url), ["", "/preview", "/review-preview"]
      .map(s => "https://alpha.invalid/admin/content-pool" + s));
    for (const call of f.calls) {
      assert.equal(call.headers["x-admin-key"], "offline");
      assert.equal(call.headers["x-nuri-dashboard-source"], "testing");
      assert.equal(call.cache, "no-store");
      assert.equal(call.redirect, "error");
    }
    f.fill("审核意见", "修订");
    assert.ok(!f.has("content-pool-proposal"));
    f.fill("主题", "新主题");
    assert.ok(!f.has("content-pool-review"));
  });
}

test("clearing a draft cancels a slow response and repeated presses do not resubmit", async () => {
  let resolve;
  const delayed = new Promise(done => { resolve = done; });
  const f = fixture(call => call.method === "POST" ? delayed : null);
  await f.settle();
  f.draft();
  const submit = f.button("预览收录内容");
  submit.onPress();
  submit.onPress();
  assert.equal(f.calls.length, 2);
  f.click("清空草稿");
  assert.equal(f.calls[1].signal.aborted, true);
  resolve(response({ ...preview, candidate: f.calls[1].body }));
  await f.settle();
  assert.ok(!f.has("content-pool-review"));
  assert.ok(f.button("预览收录内容").disabled);
});

test("outside Alpha, bad capabilities and failed previews cannot enable approval", async () => {
  for (const result of [response({}, 404), response({}, 403), response({ ...capabilities, can_submit: true })]) {
    const f = fixture(() => result);
    await f.settle();
    assert.ok(!f.has("content-pool-intake"));
    if (result.status === 404) assert.ok(!f.has("admin-content-pool"));
  }
  for (const status of [200, 403, 422]) {
    const f = fixture(call => call.method === "POST"
      ? response({ ...preview, candidate: call.body, approved: true }, status) : null);
    await f.settle();
    f.draft();
    f.click("预览收录内容");
    await f.settle();
    assert.ok(f.alert() && !f.has("content-pool-review"));
  }
});

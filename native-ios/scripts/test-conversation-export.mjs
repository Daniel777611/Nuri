import assert from "node:assert/strict";
import { Buffer } from "node:buffer";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { crc32 } from "node:zlib";
import ts from "typescript";

function load(name, dependencies = {}) {
  const source = readFileSync(new URL("../src/admin/" + name + ".ts", import.meta.url), "utf8");
  const { outputText } = ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS },
  });
  const exports = {};
  new Function("exports", "require", outputText)(exports, (id) => {
    assert.ok(Object.hasOwn(dependencies, id), "unmocked dependency: " + id);
    return dependencies[id];
  });
  return exports;
}
const { createConversationExport } = load("ConversationExport", { "./ConversationDocx": load("ConversationDocx") });
const snapshot = "2026-12-02T13:00:00.000123+00:00";
const scope = {
  backend: "https://fixture.invalid", userId: "hidden-user", tz: "America/Los_Angeles",
  headers: { "x-nuri-dashboard-source": "testing", "x-admin-key": "mock-only" },
};
const message = (n) => ({
  id: "hidden-id-" + n, session_id: "hidden-session", role: n % 2 ? "ai" : "user",
  created_at: new Date(Date.parse("2026-12-02T00:00:00Z") + n * 1000).toISOString(),
  text: "message " + n + ".", image_available: n === 0, rating: "dislike",
  photo: "https://photo.invalid/", email: "hidden@example.invalid",
});

function run({ count = 201, day, format = "txt", change, initial = snapshot, controller = new AbortController() } = {}) {
  const calls = [], progress = [];
  const rows = Array.from({ length: count }, (_, i) => message(i)).reverse();
  const result = createConversationExport({ ...scope, day }, format, { total: count, snapshot: initial ?? undefined },
    controller.signal, (n) => progress.push(n), async (input, options) => {
      const url = new URL(input);
      assert.equal(url.origin + url.pathname, scope.backend + "/admin/usage/conversations");
      assert.equal(options.signal, controller.signal);
      assert.equal(options.cache, "no-store");
      assert.deepEqual(options.headers, scope.headers);
      const params = Object.fromEntries(url.searchParams);
      calls.push(params);
      const page = Number(params.page);
      const data = { items: rows.slice((page - 1) * 200, page * 200), total: count, page, page_size: 200, snapshot };
      return change?.(data) ?? Response.json(data);
    });
  return { result, calls, progress };
}

test("TXT includes all numbered pages, frozen snapshot, selected day, original text and local times only", async () => {
  const day = "2026-12-01";
  const { result, calls, progress } = run({ count: 401, day, change(data) {
    if (data.page === 3) data.items[0].text = "  你好 & <Nuri> 🌱\r\n\n第二行  ";
  } });
  const { filename, blob } = await result;
  assert.deepEqual(calls, ["1", "2", "3"].map((page) => ({
    timeline: "true", user_id: scope.userId, day, tz: scope.tz, page, page_size: "200", snapshot,
  })));
  assert.deepEqual(progress, [200, 400, 401]);
  assert.match(filename, /2026-12-01\.txt$/);
  assert.match(blob.type, /text\/plain;charset=utf-8/);
  const text = await blob.text();
  assert.match(text, /2026-12-01.*America\/Los_Angeles.*401 条/);
  assert.ok(text.includes("家长 · 2026-12-01 16:00:00\n  你好 & <Nuri> 🌱\n\n第二行  \n[图片]\n\nNuri · 2026-12-01 16:00:01"));
  assert.deepEqual([...text.matchAll(/message (\d+)\./g)].map((m) => Number(m[1])),
    Array.from({ length: 400 }, (_, i) => i + 1));
  assert.doesNotMatch(filename + text, /hidden|mock-only|https:|@|dislike|testing/);
});

test("all-history cursor view establishes a numbered snapshot and retains it for later pages", async () => {
  const { result, calls } = run({ initial: null, count: 400 });
  const { blob } = await result;
  assert.equal(calls.length, 2);
  assert.deepEqual(calls[0], { user_id: scope.userId, timeline: "true", page: "1", page_size: "200" });
  assert.deepEqual(calls[1], { ...calls[0], page: "2", snapshot });
  assert.match(await blob.text(), /全部对话.*400 条/);
});

// Read the ZIP central directory independently of the writer and verify each part.
function parts(bytes) {
  const end = bytes.length - 22;
  assert.equal(bytes.readUInt32LE(end), 0x06054b50);
  assert.equal(bytes.readUInt16LE(end + 10), 3);
  const result = {};
  let pos = bytes.readUInt32LE(end + 16);
  while (pos < end) {
    assert.equal(bytes.readUInt32LE(pos), 0x02014b50);
    assert.equal(bytes.readUInt16LE(pos + 10), 0);
    const length = bytes.readUInt16LE(pos + 28);
    const name = bytes.toString("ascii", pos + 46, pos + 46 + length);
    const local = bytes.readUInt32LE(pos + 42);
    assert.equal(bytes.readUInt32LE(local), 0x04034b50);
    const start = local + 30 + length;
    const content = bytes.subarray(start, start + bytes.readUInt32LE(pos + 24));
    assert.equal(crc32(content), bytes.readUInt32LE(pos + 16));
    result[name] = content.toString();
    pos += 46 + length;
  }
  assert.equal(pos, end);
  return result;
}
test("Word is an OOXML package with escaped text, tabs, line breaks, Unicode and no photo relationships", async () => {
  const { result } = run({ format: "docx", change(data) {
    if (data.page === 2) data.items[0].text = "  <标题> & 🌱\tA\nB\u0000  ";
  } });
  const { blob, filename } = await result;
  assert.match(filename, /\.docx$/);
  assert.match(blob.type, /wordprocessingml.document$/);
  const files = parts(Buffer.from(await blob.arrayBuffer()));
  assert.match(files["[Content_Types].xml"], /wordprocessingml.document.main\+xml/);
  assert.match(files["_rels/.rels"], /Target="word\/document.xml"/);
  const xml = files["word/document.xml"];
  assert.match(xml, /全部对话.*America\/Los_Angeles.*201 条/);
  assert.match(xml, /家长 · 2026-12-01 16:00:00.*  &lt;标题&gt; &amp; 🌱.*<w:tab\/>.*<w:br\/>.*B�  .*\[图片\].*message 1\..*message 200\./);
  assert.doesNotMatch(filename + JSON.stringify(files), /hidden|mock-only|photo\.invalid|@|dislike|testing|TargetMode/);
});

for (const [name, mutate] of Object.entries({
  "page repeated": (data) => { data.page = 1; },
  "page size changed": (data) => { data.page_size = 30; },
  "total changed": (data) => { data.total++; },
  "snapshot changed": (data) => { data.snapshot = "2026-12-02T14:00:00Z"; },
  "snapshot missing": (data) => { delete data.snapshot; },
  "duplicate across pages": (data) => { data.items[0] = message(1); },
  "missing row": (data) => { data.items = []; },
  "unexpected row": (data) => { data.items.push(message(999)); },
  "invalid timestamp": (data) => { data.items[0].created_at = "invalid"; },
  "wrong day": (data) => { data.items[0].created_at = "2026-12-01T01:00:00Z"; },
  "permission revoked": () => new Response(null, { status: 403 }),
  "network failure": () => { throw new Error("offline"); },
})) {
  test("no partial file on page two: " + name, async () => {
    const { result, progress } = run({ day: "2026-12-01", change: (data) => data.page === 2 ? mutate(data) : undefined });
    await assert.rejects(result, /不完整|无权|offline/);
    assert.deepEqual(progress, [200]);
  });
}

test("an aborted request cannot finish an export even if the transport returns a final page", async () => {
  const controller = new AbortController();
  const { result, progress } = run({ controller, change(data) { if (data.page === 2) controller.abort(); } });
  await assert.rejects(result, { name: "AbortError" });
  assert.deepEqual(progress, [200]);
});

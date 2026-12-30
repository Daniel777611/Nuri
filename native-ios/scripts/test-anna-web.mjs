// Test the exported site in an isolated browser; never pass requests to a real server.
import assert from "node:assert/strict";
import { Buffer } from "node:buffer";
import { test } from "node:test";
import { resolve, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { chromium, expect } from "@playwright/test";

const origin = "https://nuri-git-testing-backend-alpha-ordashtech.vercel.app";
const dist = resolve(process.env.NURI_ANNA_DIST || fileURLToPath(new URL("../dist", import.meta.url)));
const wav = Buffer.alloc(44 + 4800);
wav.write("RIFF"); wav.writeUInt32LE(wav.length - 8, 4); wav.write("WAVEfmt ", 8);
wav.writeUInt32LE(16, 16); wav.writeUInt16LE(1, 20); wav.writeUInt16LE(1, 22);
wav.writeUInt32LE(24000, 24); wav.writeUInt32LE(48000, 28); wav.writeUInt16LE(2, 32);
wav.writeUInt16LE(16, 34); wav.write("data", 36); wav.writeUInt32LE(4800, 40); wav.writeUInt16LE(7, 50);
const edition = { id: "synthetic-post", card_id: "daily", source_url: "https://example.com/guide", locale: "en",
  headline: "Family routines", situation: "A short excerpt.", takeaways: ["Prepare together."],
  content_version: "fixture-2", read_aloud_text: "The complete text.", podcast_script: "The complete podcast." };

test("Alpha voice: real web bundle, synthetic session, no external requests", { timeout: 50000 }, async t => {
  const browser = await chromium.launch({ channel: "chrome" });
  t.after(() => browser.close());
  const context = await browser.newContext({serviceWorkers:"block",viewport:{width:390,height:844},locale:"en-US"});
  const page = await context.newPage();
  page.setDefaultTimeout(5000);
  const errors = [], posts = [];
  page.on("pageerror", e => errors.push(e.message.slice(0,100)));
  await page.addInitScript(() => {
    const version = "2026-10-01.1", userId = "fixture";
    const set = (key, value) => localStorage.setItem(key, JSON.stringify(value));
    set("auth_token", "synthetic-session");
    set("onboarding_completed", true);
    const key = "ai_consent." + version + "." + userId;
    set(key, JSON.stringify({ version, userId, provider: "OpenAI", allowed: true }));
    set(key + ".deny", false);
    window.started = 0;
    const start = AudioBufferSourceNode.prototype.start;
    AudioBufferSourceNode.prototype.start = function (...args) { window.started++; return start.apply(this,args); };
  });
  let mode = "ok", release;
  await context.route("**/*", async route => {
    const req = route.request();
    const url = new URL(req.url()), path = url.pathname;
    if (url.origin !== origin) return route.abort();
    if (!path.startsWith("/api/")) {
      const asset = resolve(dist, req.resourceType() === "document" ? "index.html" : "." + decodeURIComponent(path));
      assert.ok(asset.startsWith(dist + sep));
      return route.fulfill({path: asset}).catch(() => route.abort());
    }
    if (path === "/api/auth/me") return route.fulfill({json:{id:"fixture",nickname:"Demo",onboarding_completed:true}});
    if (path === "/api/privacy") return route.fulfill({json:{language:"en"}});
    if (path==="/api/chat/sessions/thread1/messages") return route.fulfill({json:[
      {id:"answer1",session_id:"thread1",role:"ai",text:"A synthetic reply.",created_at:"2026-12-28T00:00:00Z"},
    ]});
    if (path==="/api/chat/sessions/thread1/messages/answer1/audio") {
      assert.equal(req.headers().authorization,"Bearer synthetic-session");
      assert.equal(req.headers()["x-nuri-voice-consent"],"elevenlabs-v1");
      assert.equal(url.searchParams.get("voice"),"anna_su");
      assert.equal(req.method(),"POST");
      const more=url.searchParams.get("part")==="0";
      return route.fulfill({headers:{"X-Nuri-Voice":"anna_su"},json:{
        voice:"anna_su",audio_base64:wav.toString("base64"),has_more:more}});
    }
    if (path.startsWith("/api/feed/daily-post") && req.method()==="GET")
      return route.fulfill({json:{state:"ready",card:edition}});
    if (["/api/voice/config","/api/voice/preview","/api/push/narration"].includes(path)) {
      assert.equal(req.headers().authorization, "Bearer synthetic-session");
      if (path === "/api/voice/config") return route.fulfill({json:{
        provider:"elevenlabs",voice:mode==="old"?"marin":"anna_su",consent_version:"elevenlabs-v1"}});
      const body=req.postDataJSON();
      posts.push(body);
      assert.equal(req.headers()["x-nuri-voice-consent"],"elevenlabs-v1");
      assert.equal(body.voice,"anna_su");
      assert.equal(body.ai_consent_version,"2026-10-01.1");
      if (mode==="late") await new Promise(resolve=>{release=resolve;});
      const headers = { "X-Nuri-Voice": mode==="wrong"?"marin":"anna_su",
        "X-Nuri-Narration-Part-Count": "2", "X-Nuri-Narration-Has-More": String(body.part===0) };
      const bytes = Buffer.from(wav);
      if(mode==="silent") bytes.fill(0,44);
      return route.fulfill({contentType:"audio/wav",headers,body:bytes}).catch(()=>{});
    }
    return route.fulfill({json:[]});
  });
  const click = name => page.getByTestId("anna-"+name).click();
  const panel = page.getByTestId("anna-panel");
  const completed = () => expect(panel).toContainText(/Played|已播放/);
  const failed = () => expect(panel).toContainText(/unavailable|暂时无法/);
  const started = () => page.evaluate(()=>window.started);
  await page.goto(origin+"/profile");
  try {
    await click("allow");
    assert.equal(posts.length,0);
    await click("preview");
    await completed();
    assert.equal(await started(),1);
    for(mode of ["old","wrong","silent"]){
      await click("preview");
      await failed();
      assert.equal(await started(),1);
    }
    assert.equal(posts.length,3);
    mode="late";
    await click("preview");
    await expect.poll(()=>!!release).toBe(true);
    await click("revoke");
    release();
    await expect(page.getByTestId("anna-allow")).toBeVisible();
    assert.equal(await started(),1);
    mode="ok";
    await page.goto(origin+"/daily-post?id=synthetic-post");
    await click("allow");
    for(const kind of ["article","podcast"]){
      await click(kind==="article"?"read":"podcast");
      await completed();
      assert.deepEqual(posts.slice(-2).map(x=>x.part),[0,1]);
      for(const part of posts.slice(-2)){
        assert.equal(part.text,kind==="article"?edition.read_aloud_text:edition.podcast_script);
        assert.equal(part.content_version,edition.content_version);
        assert.equal(part.daily_post_id,edition.id);
        assert.equal(part.narration_mode,kind);
      }
    }
    assert.equal(await started(),4);
    await page.goto(origin+"/chat/thread1");
    page.once("dialog",dialog=>dialog.dismiss());
    await page.getByTestId("chat-speech-answer1").click();
    assert.equal(await started(),0);
    page.once("dialog",dialog=>dialog.accept());
    await page.getByTestId("chat-speech-answer1").click();
    await expect.poll(started).toBe(2);
    assert.deepEqual(errors,[]);
  } catch (err) {
    console.error(errors,await page.locator("body").innerText().then(s=>s.slice(0,420)));
    throw err;
  }
});

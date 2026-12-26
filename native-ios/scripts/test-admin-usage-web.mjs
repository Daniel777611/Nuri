// Run after `npx expo export --platform web`: node --test scripts/test-admin-usage-web.mjs
// Optional NURI_ADMIN_TEST_SCREENSHOTS is a directory for synthetic evidence images.
import assert from 'node:assert/strict';
import { mkdir, readdir, readFile, stat } from 'node:fs/promises';
import { createServer } from 'node:http';
import { extname, resolve, sep } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { chromium, expect } from '@playwright/test';
import { checkReader } from './admin-reader-checks.mjs';

const dist = process.env.NURI_ADMIN_TEST_DIST || fileURLToPath(new URL('../dist/', import.meta.url));
const key = 'synthetic-admin-key';
const recordPath = '/admin/execution-traces/record';
const day = '2026-12-01';
const previousDay = '2026-11-30';
const timestamp = (date) => `${date}T16:00:00Z`;
const fixturePhoto = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a3ioAAAAASUVORK5CYII=';

function conversationFixture(params) {
  if (params.get('user_id') !== 'fixture-1' || params.get('timeline') !== 'true' || params.has('session_id')) return null;
  const pageSize = Number(params.get('page_size'));
  const current = [
    { id: 'reply', session_id: 'review-session', role: 'ai', text: 'Fixture reply', created_at: day + 'T16:01:00Z', rating: 'like', image_available: false },
    { id: 'parent-photo', session_id: 'review-session', role: 'user', text: 'Fixture question', created_at: timestamp(day), rating: null, image_available: true },
  ];
  const earliest = { id: 'earliest', session_id: 'legacy-session', role: 'user', text: 'Fixture earlier question\n中文 & <测试> 🌱', created_at: timestamp(previousDay), rating: null, image_available: false };
  if (params.has('day')) {
    if (params.get('day') !== previousDay || params.get('tz') !== 'America/Los_Angeles'
      || params.get('page') !== '1' || ![30, 200].includes(pageSize)) return null;
    return { items: [earliest], total: 1, page: 1, page_size: pageSize, snapshot: timestamp(day) };
  }
  const items = [...current, ...Array.from({ length: 268 }, (_, index) => ({
    ...earliest,
    id: 'old-' + index,
    role: index === 0 ? 'ai' : 'user',
    text: 'Fixture old message ' + index,
    created_at: new Date(Date.parse(timestamp(day)) - (index + 1) * 60_000).toISOString(),
  })), earliest];
  if (!params.has('page')) {
    const start = Number(params.get('cursor') || 0);
    if (pageSize !== 100 || ![0, 100, 200].includes(start)) return null;
    const next = start + pageSize;
    return { items: items.slice(start, next), next_cursor: next < items.length ? String(next) : null };
  }
  const page = Number(params.get('page'));
  if (!Number.isInteger(page) || page < 1 || ![30, 200].includes(pageSize)) return null;
  const start = (page - 1) * pageSize;
  return { items: items.slice(start, start + pageSize), total: items.length, page, page_size: pageSize, snapshot: timestamp(day) };
}
const person = (n, date = day) => ({
  id: `fixture-${n}`, email: `fixture-${n}@example.invalid`, nickname: `Fixture ${n}`,
  created_at: timestamp(date), verified: n % 2 === 1,
});
const push = (id, category, date, delivery_status, title, opened_at = null) => ({
  id, user_id: 'fixture-1', user: 'Fixture 1', email: 'fixture-1@example.invalid',
  category, title, body: `${title} synthetic body.`, scheduled_at: timestamp(date),
  sent_at: ['accepted', 'partial'].includes(delivery_status) ? timestamp(date) : null,
  opened_at, open_source: opened_at ? 'system_push' : null,
  system_push_opened_at: opened_at,
  status: delivery_status === 'rejected' ? 'failed' : 'sent',
  delivery_status, platforms: delivery_status === 'rejected' ? [] : [id === 'video' ? 'fcm' : 'apns'],
});

function overview(params) {
  const count = Number(params.get('days'));
  const days = Array.from({ length: count }, (_, i) =>
    new Date(Date.parse(day) - (count - 1 - i) * 86_400_000).toISOString().slice(0, 10));
  return {
    tz: params.get('tz'), days, tracking_since: timestamp(previousDay),
    visits_available: true, truncated: [],
    testers: { total: 22, unverified: 10, internal: 0, active_today: 1, chatted_today: 0, active_in_window: 1, new_in_window: 22 },
    daily: days.map((d) => ({ day: d, active_users: Number(d === day), chatting_users: 0,
      turns: 0, online_seconds: 0, visits: 0, new_users: d === day ? 11 : Number(d === previousDay) })),
    hours: { turns: Array(24).fill(0), visits: Array(24).fill(0) },
    users: [{ ...person(1), is_internal: false, days_active: 2, days_chatted: 1, turns: 2,
      online_seconds: 0, visits: 0, last_seen_at: null,
      by_day: { [previousDay]: { turns: 2, online_seconds: 0, visits: 0, first_seen: null, last_seen: null },
        [day]: { turns: 0, online_seconds: 0, visits: 0, first_seen: null, last_seen: null,
        features: { daily_article: { open: 2, source_click: 1 }, daily_video: { screen_view: 3 }, nearby_activity: { open: 1 }, community: { chat_start: 1 } } } } }],
    registrations: [
      { day, users: Array.from({ length: 21 }, (_, i) => person(i + 1)) },
      { day: previousDay, users: [person(22, previousDay)] },
    ],
    feature_tracking_since: timestamp(previousDay),
    pushes_available: true,
    push_tracking_since: timestamp(day),
    pushes: [
      push('article', 'article', day, 'accepted', 'Fixture article', timestamp(day)),
      push('video', 'youtube_video', day, 'partial', 'Fixture video'),
      push('nearby', 'nearby_activity', previousDay, 'accepted', 'Fixture nearby activity'),
      push('rejected', 'other', previousDay, 'rejected', 'Fixture rejected push'),
    ],
    topics: { categories: [], top: [], labelled_turns: 0, unlabelled_turns: 0 },
  };
}

function historyFixture(params, source) {
  const limited = source === 'testing';
  const recent = {
    ...push('story', 'article', day, 'accepted', limited ? 'Testing notification' : 'Daily notification', timestamp(day)),
    day, full_content: limited ? '' : 'Full notification\nwith a second line',
    has_card: true, card: limited ? null : { headline: 'Linked article', takeaways: ['First takeaway'],
      sources: [{ title: 'First source', url: 'https://example.invalid/one' },
        { title: 'Second source', url: 'https://example.invalid/two' }, { url: 'javascript:void(0)' }] },
  };
  const earlier = { ...push('early', 'care', previousDay, 'accepted', 'Earlier care'), day: previousDay };
  const failed = { ...push('failed', 'other', previousDay, 'rejected', 'Not delivered'), day: previousDay };
  const all = params.get('user_id') === 'fixture-1' ? [recent, earlier, failed] : [];
  const scope = all.filter(row => !params.get('day') || params.get('day') === row.day);
  const sent = scope.filter(row => row.status === 'sent');
  const items = params.get('sent_only') === 'true' ? sent : scope;
  const page = Number(params.get('page'));
  return {
    items: items.slice(page - 1, page), total: scope.length, sent_count: sent.length,
    page, pages: Math.max(1, items.length), days: all.length ? [day, previousDay] : [], limited, warnings: [],
  };
}

function recordLogs(params, trace) {
  const id = params.get('record_id');
  const session = { reply: 'review-session', 'parent-photo': 'review-session', 'old-0': 'legacy-session', earliest: 'legacy-session' }[id];
  const kind = session ? 'chat' : 'push';
  if (!session && !['story', 'early', 'failed'].includes(id)) return null;
  assert.deepEqual(Object.fromEntries(params), {
    kind, user_id: 'fixture-1', record_id: id, ...(session && { session_id: session }),
  });
  const history_events = [{ label: kind === 'push' ? '通知留存' : '消息留存',
    detail: '历史时间未记录', at: null, private_text: 'not-for-display' }];
  if (id !== 'reply' && id !== 'story') return { items: [], history_events, truncated: false };
  const items = [trace];
  if (id === 'reply') items.push({ ...trace, id: '3d077359-e8b6-47ad-8279-854aca51b050', operation: '重新生成回复',
    status: 'ok', event_count: 1, events: [{ ...trace.events[0], stage: '备用模型完成' }] });
  return { items, history_events, truncated: items.length > 1 };
}

const mockResponses = {
  '/admin/accounts': { accounts: [person(1)] },
  '/admin/session': {}, '/admin/style-rules': { rules: [] }, '/admin/fix-reviewers': { reviewers: [] },
  '/admin/usage/data-sources': { primary: 'user', available: ['user', 'testing'] },
  '/admin/quota': { config: { turns: { basic: 15, plus: 40 }, tokens_per_turn: 1000 }, enforced: false, overrides: [] },
  '/admin/usage/quota': { current: null, incidents: [], truncated: [] },
  '/admin/usage/costs': { configured: false },
  '/admin/chat-feedback': { totals: { all: 0, like: 0, dislike: 0, training_eligible: 0 }, rows: [] },
  '/admin/community-reports': { rows: [] },
};
const mime = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.ttf': 'font/ttf', '.png': 'image/png', '.svg': 'image/svg+xml', '.ico': 'image/x-icon' };

async function serveFixture() {
  await stat(resolve(dist, 'index.html'));
  const failures = [];
  const calls = [];
  const server = createServer(async (request, response) => {
    try {
      const { pathname, searchParams } = new URL(request.url, 'http://127.0.0.1');
      if (pathname.startsWith('/admin/')) {
        const source = request.headers['x-nuri-dashboard-source'];
        calls.push({ pathname, params: Object.fromEntries(searchParams), key: request.headers['x-admin-key'], source });
        let result = mockResponses[pathname];
        if (pathname.startsWith('/admin/execution-traces')) {
          const kind = searchParams.get('kind');
          const push = kind === 'push';
          const id = push ? 'c2681687-98f8-4147-9dc6-e55428635aa4' : '1f33b8c5-b310-498a-a751-27aaa75a65cd';
          const row = { id, kind, actor: 'u-123456789abc', started_at: timestamp(day), event_count: 2,
            operation: push ? '派发单条通知' : '对话回答 · SSE', status: 'partial', elapsed_ms: 125,
            summary: source === 'testing' ? '测试用例' : '已用备用方案' };
          const trace = { ...row, events: [
            { seq: 1, at: timestamp(day), stage: push ? '通知派发' : '读取家庭档案', status: 'ok',
              reason: '', elapsed_ms: 45, details: { count: 2, token: 'not-for-display' } },
            { seq: 2, at: timestamp(day), stage: push ? '服务商请求' : '检索公开来源', status: 'timeout',
              reason: '连接超时', elapsed_ms: 80, details: { error: 'TimeoutError' } },
          ] };
          result = pathname === recordPath ? recordLogs(searchParams, trace)
            : pathname.endsWith('/' + id) ? trace : { items: [row], next_cursor: null };
        }
        if (pathname === '/admin/usage/overview') {
          result = overview(searchParams);
          if (source === 'testing') {
            result.users[0].nickname = 'Testing fixture';
            result.users[0].by_day[day].features.alpha_live_voice = { use: 2 };
            result.users[0].by_day[day].features.alpha_product_comparison = { use: 6 };
            result.users[0].by_day[previousDay].features = { alpha_live_voice: { use: 1 } };
            result.users.push({
              ...result.users[0], id: 'fixture-2', nickname: 'Second tester', email: 'fixture-2@example.invalid',
              by_day: { [day]: { ...result.users[0].by_day[day], features: { alpha_live_voice: { use: 1 } } } },
            });
            result.testers.active_in_window = 2;
          }
        }
        if (pathname === '/admin/usage/feature-activity') {
          result = {
            events: searchParams.get('user_id') === 'fixture-1' ? [
              { feature: 'daily_article', action: 'source_click', target_id: 'card-1', occurred_at: day + 'T16:04:00Z' },
              { feature: 'daily_article', action: 'summary_view', target_id: 'card-1', occurred_at: day + 'T16:03:00Z' },
            ] : [],
            has_more: false,
          };
        }
        if (pathname === '/admin/usage/push-history') result = historyFixture(searchParams, source);
        if (pathname === '/admin/usage/conversations') result = conversationFixture(searchParams);
        if (pathname === '/admin/usage/conversations/photos' && searchParams.get('user_id') === 'fixture-1'
          && searchParams.get('session_id') === 'review-session' && searchParams.get('message_id') === 'parent-photo') {
          result = searchParams.has('index') ? { photo: fixturePhoto } : { thumbnails: [fixturePhoto] };
        }
        if (request.method !== 'GET' || !result) throw new Error(`Unexpected mock request: ${request.method} ${pathname}`);
        const allowed = request.headers['x-admin-key'] === key;
        response.writeHead(allowed ? 200 : 403, { 'content-type': 'application/json' });
        response.end(JSON.stringify(allowed ? result : { detail: 'Invalid synthetic key' }));
      } else {
        const file = resolve(dist, `.${pathname === '/admin' ? '/index.html' : decodeURIComponent(pathname)}`);
        if (!file.startsWith(`${resolve(dist)}${sep}`)) throw new Error(`Outside fixture paths: ${pathname}`);
        const body = await readFile(file);
        response.writeHead(200, { 'content-type': mime[extname(file)] ?? 'application/octet-stream' });
        response.end(body);
      }
    } catch (error) {
      failures.push(String(error));
      response.writeHead(500).end('Synthetic fixture error');
    }
  });
  await new Promise((done, reject) => server.listen(0, '127.0.0.1', done).once('error', reject));
  return { origin: `http://127.0.0.1:${server.address().port}`, calls, failures, close: () => server.close() };
}

const viewports = { desktop: { width: 1440, height: 1000 }, phone: { width: 390, height: 844 } };

for (const [name, viewport] of Object.entries(viewports)) {
  test(`admin analytics with synthetic data at ${name} width`, { timeout: 45_000 }, async (t) => {
    const fixture = await serveFixture();
    t.after(() => fixture.close());
    const browser = await chromium.launch({ channel: process.env.NURI_E2E_BROWSER_CHANNEL || 'chrome' });
    t.after(() => browser.close());
    const context = await browser.newContext({ viewport, timezoneId: 'America/Chicago', hasTouch: name === 'phone', serviceWorkers: 'block' });
    const remote = [];
    const fontDir = resolve(dist, 'assets/node_modules/@expo/vector-icons/build/vendor/react-native-vector-icons/Fonts');
    const fontFiles = await readdir(fontDir);
    await context.route('**/*', async (route) => {
      const url = new URL(route.request().url());
      if (url.origin === fixture.origin) return route.continue();
      // Match Expo's web CDN alias to the identical asset bundled by the local export.
      const font = url.origin === 'https://cdn.jsdelivr.net' &&
        url.pathname.match(/^\/npm\/@expo\/vector-icons@[\d.]+\/build\/vendor\/react-native-vector-icons\/Fonts\/([\w]+)\.ttf$/)?.[1];
      const file = font && fontFiles.find((name) => name.startsWith(`${font}.`) && name.endsWith('.ttf'));
      if (file) return route.fulfill({ path: resolve(fontDir, file), contentType: 'font/ttf', headers: { 'access-control-allow-origin': fixture.origin } });
      remote.push(route.request().url());
      return route.abort();
    });
    const page = await context.newPage();
    const runtimeErrors = [];
    page.on('pageerror', (error) => runtimeErrors.push(error.message));
    const shot = async (target, section) => {
      const dir = process.env.NURI_ADMIN_TEST_SCREENSHOTS;
      if (!dir) return;
      await mkdir(dir, { recursive: true });
      await target.screenshot({ path: resolve(dir, `admin-usage-${name}-${section}.png`), animations: 'disabled' });
    };

    await page.goto(`${fixture.origin}/admin`);
    const dashboard = page.getByTestId('usage-dashboard');
    await expect(dashboard).toHaveCount(0);
    await page.getByPlaceholder('管理员密码').fill('fixture-denied');
    await page.getByText('登录', { exact: true }).click();
    await expect(page.getByText('管理员密码错误')).toBeVisible();
    await page.getByPlaceholder('管理员密码').fill(key);
    await page.getByText('登录', { exact: true }).click();
    const registrations = page.getByTestId('usage-registrations');
    const registration = page.getByTestId('usage-registration-detail');
    const traces = page.getByTestId('execution-traces');
    await traces.getByText('执行追踪', { exact: true }).click();
    const terminal = traces.getByTestId('trace-terminal');
    await expect(terminal).toContainText('读取家庭档案');
    await expect(terminal).not.toContainText('not-for-display');
    await terminal.getByText(/定位异常/).click();
    await expect(terminal).toContainText('TimeoutError');
    await traces.getByText('推送 Push').click();
    await expect(terminal).toContainText('服务商请求');
    await expect(terminal).not.toContainText('读取家庭档案');
    await shot(traces, 'traces');
    await traces.getByText('执行追踪', { exact: true }).click();
    await expect(registration).toContainText('21 位新增注册');
    await expect(registration).toContainText('邮箱已验证');
    await expect(registration).toContainText('邮箱待验证');
    await registration.getByRole('button', { name: '下一页' }).click();
    await expect(registration).toContainText('fixture-21@example.invalid');
    await expect(registration).not.toContainText('fixture-1@example.invalid');
    await registrations.getByRole('button', { name: '11/30 1 人', exact: true }).click();
    await expect(registration).toContainText('fixture-22@example.invalid');
    await shot(registrations, 'registrations');
    const history = page.getByTestId('push-history');
    const pushLog = history.getByRole('button', { name: '查看推送日志', exact: true });
    const recordCalls = () => fixture.calls.filter(call => call.pathname === recordPath);
    const checkRecord = (id, source) => {
      const last = recordCalls().at(-1);
      assert.equal(last.params.record_id, id);
      assert.equal(last.key, key);
      assert.equal(last.source, source);
    };
    await registration.getByRole('button', { name: '查看注册用户推送 Fixture 22' }).click();
    await expect(history).toContainText('该时段暂无推送记录');
    await page.getByTestId('user-detail-dashboard').getByRole('button', { name: '关闭' }).click();

    await dashboard.getByRole('button', { name: '最近 30 天' }).click();
    await expect(dashboard.getByText('近 30 天活跃', { exact: true })).toBeVisible();
    await dashboard.getByRole('button', { name: '北京' }).click();
    await expect.poll(() => fixture.calls.some(({ pathname, params, key: sent }) => pathname === '/admin/usage/overview' &&
      params.days === '30' && params.tz === 'Asia/Shanghai' && params.include_internal === 'false' && sent === key)).toBe(true);
    await expect(registration).toContainText('12/1 00:00');
    await dashboard.getByRole('button', { name: '美西' }).click();
    await expect(registration).toContainText('11/30 08:00');
    await dashboard.getByRole('button', { name: '含内部账号' }).click();
    await expect.poll(() => fixture.calls.some(({ params }) => params.include_internal === 'true')).toBe(true);

    await dashboard.getByRole('button', { name: `Fixture 1 ${day} 记录到功能动作` }).click();
    const detail = page.getByTestId('user-detail-dashboard');
    const activity = detail.getByTestId('usage-feature-accounts');
    await expect(detail).toContainText(day);
    await expect(detail.getByTestId('usage-activity-timeline')).toContainText('文章 · 点击原文');
    await expect(detail.getByTestId('usage-activity-timeline')).toContainText('文章 · 查看摘要');
    await expect(detail.getByTestId('usage-activity-timeline').getByText(/对象 #1/)).toHaveCount(2);
    const pushModule = activity.getByTestId('feature-usage-row-module-push');
    const articles = activity.getByTestId('feature-usage-row-module-push-articles');
    const videos = activity.getByTestId('feature-usage-row-module-push-videos');
    const communityModule = activity.getByTestId('feature-usage-row-module-community');
    await expect(pushModule).toHaveAttribute('aria-expanded', 'false');
    await expect(pushModule).toContainText('7 次');
    await pushModule.click();
    await expect(articles).toContainText('3 次');
    await expect(videos).toContainText('3 次');
    await articles.click();
    await videos.click();
    const articleActions = activity.getByTestId('feature-usage-children-module-push-articles');
    await expect(articleActions.getByTestId('feature-usage-row-daily_article-open')).toContainText('2 次');
    await expect(articleActions.getByTestId('feature-usage-row-daily_article-source_click')).toContainText('1 次');
    await expect(activity.getByTestId('feature-usage-children-module-push-videos')
      .getByTestId('feature-usage-row-daily_video-screen_view')).toContainText('3 次');
    await communityModule.click();
    await expect(activity.getByTestId('feature-usage-children-module-community')
      .getByTestId('feature-usage-row-community-chat_start')).toContainText('1 次');
    await expect(articleActions).toBeVisible();
    await pushModule.click();
    await expect(articleActions).toHaveCount(0);
    await expect(communityModule).toHaveAttribute('aria-expanded', 'true');
    await pushModule.click();
    await expect(articleActions).toBeVisible();
    const articleBounds = await articleActions.boundingBox();
    assert.ok(articleBounds && articleBounds.x >= 0 && articleBounds.x + articleBounds.width <= viewport.width + 1);
    await activity.getByRole('button', { name: '展开全部', exact: true }).click();
    await expect(activity.getByTestId('feature-usage-children-module-community-bottles')).toBeVisible();
    const total = activity.getByTestId('feature-usage-row-total');
    await expect(total).toContainText('8 次');
    await total.click();
    await expect(pushModule).toHaveCount(0);
    await total.click();
    await expect(articleActions).toBeVisible();
    await activity.getByRole('button', { name: '收起全部', exact: true }).click();
    await expect(pushModule).toHaveAttribute('aria-expanded', 'false');
    await expect(communityModule).toHaveAttribute('aria-expanded', 'false');
    await expect(articleActions).toHaveCount(0);
    await shot(detail, 'features');
    await detail.getByRole('button', { name: '推送记录', exact: true }).click();
    const dateSelect = history.getByLabel('推送日期');
    await expect(dateSelect).toHaveValue(day);
    await expect(history).toContainText('Daily notification synthetic body');
    await expect(history).toContainText('Full notification with a second line');
    await expect(history).toContainText('推送服务已受理');
    await expect(history).toContainText('内容打开');
    await expect(history).toContainText('已发送 1 条');
    const linkedCard = history.getByTestId('push-history-card');
    await expect(linkedCard).toContainText('First takeaway');
    await expect(linkedCard.getByRole('link')).toHaveCount(2);
    await expect(linkedCard).toContainText('Second source');
    const cardBox = await linkedCard.boundingBox();
    assert.ok(cardBox && cardBox.x >= 0 && cardBox.x + cardBox.width <= viewport.width + 1);
    await expect(linkedCard).toBeInViewport();
    await shot(detail, 'push-history');
    assert.equal(recordCalls().length, 0, 'record logs are loaded only on demand');
    await expect(history.getByRole('button', { name: '查看原文', exact: true })).toHaveCount(1);
    await checkReader(page, history, 'user', shot);
    await pushLog.click();
    await expect(history.getByTestId('trace-terminal')).toContainText('通知派发');
    await expect(history).toContainText('通知留存');
    await expect(history).not.toContainText('not-for-display');
    checkRecord('story', 'user');
    assert.ok(fixture.calls.some(({ pathname, params, key: auth, source }) => pathname.endsWith('/push-history')
      && params.user_id === 'fixture-1' && params.day === day && params.tz === 'America/Los_Angeles'
      && params.sent_only === 'true' && auth === key && source === 'user'));
    await dateSelect.selectOption(previousDay);
    await expect(history).toContainText('Earlier care');
    await expect(history).not.toContainText('Linked article');
    await expect(history.getByTestId('trace-terminal')).toHaveCount(0);
    await pushLog.click();
    await expect(history).toContainText('仅有留存记录');
    await expect(history).toContainText('历史时间未记录');
    checkRecord('early', 'user');
    await history.getByRole('button', { name: '全部状态' }).click();
    await expect(history).toContainText('共 2 条，已发送 1 条');
    await expect(history).not.toContainText('历史时间未记录');
    await history.getByRole('button', { name: '下一页' }).click();
    await expect(history).toContainText('发送失败');
    await expect(pushLog).toHaveCount(1);
    await dateSelect.selectOption('');
    await expect(history).toContainText('Daily notification');
    await detail.getByRole('button', { name: '关闭' }).click();

    const direct = dashboard.getByTestId('usage-push-user');
    await expect(direct).toContainText('查看推送');
    await page.route('**/admin/usage/push-history?*', route => route.fulfill({ status: 403, json: {} }), { times: 1 });
    await direct.click();
    await expect(history).toContainText('后台权限已失效');
    await expect(history).not.toContainText('Daily notification');
    await history.getByRole('button', { name: '重试' }).click();
    await expect(history).toContainText('已发送 2 条');
    await expect(dateSelect).toHaveValue('');
    const delayedLog = Promise.withResolvers();
    await page.route('**' + recordPath + '?*', route => delayedLog.resolve(route), { times: 1 });
    await pushLog.click();
    const delayedRequest = await delayedLog.promise;
    assert.equal(new URL(delayedRequest.request().url()).searchParams.get('record_id'), 'story');
    await history.getByRole('button', { name: '下一页' }).click();
    await expect(history).toContainText('Earlier care');
    await pushLog.click();
    await expect(history).toContainText('历史时间未记录');
    await delayedRequest.fulfill({ json: { items: [], truncated: false,
      history_events: [{ label: '过期记录', detail: '迟到的上一页', at: timestamp(day) }] } });
    await expect(history).not.toContainText('迟到的上一页');
    await expect(history).toContainText('历史时间未记录');
    await detail.getByRole('button', { name: '关闭' }).click();
    await expect(dashboard.getByTestId('usage-review-user')).toHaveCount(1);
    assert.ok(!fixture.calls.some(({ pathname }) => pathname.startsWith('/admin/usage/conversations')));
    const review = page.getByTestId('conversation-review');
    const exports = review.getByTestId('conversation-export');
    const word = exports.getByRole('button', { name: '导出 Word', exact: true });
    const txt = exports.getByRole('button', { name: '导出 TXT', exact: true });
    const downloads = [];
    page.on('download', (file) => downloads.push(file.suggestedFilename()));
    const download = async (button, extension, scope) => {
      const [file] = await Promise.all([page.waitForEvent('download', { timeout: 6000 }), button.click()]);
      assert.equal(file.suggestedFilename(), 'Nuri-对话记录-' + scope + '.' + extension);
      const bytes = await readFile(await file.path());
      if (process.env.NURI_ADMIN_TEST_EXPORTS) {
        await file.saveAs(resolve(process.env.NURI_ADMIN_TEST_EXPORTS, name + '-' + scope + '.' + extension));
      }
      if (extension === 'docx') {
        assert.equal(bytes.readUInt32LE(), 0x04034b50, 'Word download must be an OOXML archive');
      } else {
        assert.equal(bytes.subarray(0, 3).toString('hex'), 'efbbbf');
        const text = bytes.toString('utf8');
        assert.doesNotMatch(text, /@example\.invalid|synthetic-admin-key|legacy-session|data:image|review-session/);
        return text;
      }
    };
    await dashboard.getByRole('button', { name: 'Fixture 1 ' + previousDay + ' 2 轮', exact: true }).click();
    await expect(review.getByText('Fixture 1 · ' + previousDay, { exact: true })).toBeVisible();
    await expect(review.getByText('Fixture earlier question')).toBeVisible();
    await expect(review.getByText('Fixture reply')).toHaveCount(0);
    await expect.poll(() => fixture.calls.some(({ pathname, params }) => pathname === '/admin/usage/conversations'
      && params.day === previousDay && params.tz === 'America/Los_Angeles')).toBe(true);
    await expect(exports).toContainText('导出当天对话');
    await expect(word).toBeInViewport();
    await expect(txt).toBeInViewport();
    await shot(review, 'export');
    const dailyText = await download(txt, 'txt', previousDay);
    assert.match(dailyText, /2026-11-30.*America\/Los_Angeles.*共 1 条/);
    assert.match(dailyText, /家长 · 2026-11-30 08:00:00\nFixture earlier question\n中文 & <测试> 🌱/);
    assert.doesNotMatch(dailyText, /Fixture reply|Fixture old message|Fixture question/);
    await download(word, 'docx', previousDay);
    await review.getByRole('button', { name: '查看对话日志', exact: true }).click();
    await expect(review).toContainText('未留存当时的 AI 执行步骤');
    checkRecord('earliest', 'user');
    await review.getByRole('button', { name: '查看全部对话' }).click();
    await expect(review.getByText('Fixture reply')).toBeVisible();
    await expect(review).not.toContainText('历史时间未记录');
    await expect(exports).toContainText('导出全部对话');
    const start = fixture.calls.length;
    const allText = await download(txt, 'txt', '全部');
    assert.match(allText, /全部对话.*America\/Los_Angeles.*共 271 条/);
    assert.match(allText, /Fixture earlier question[\s\S]*Fixture question\n\[图片\][\s\S]*Nuri · 2026-12-01 08:01:00\nFixture reply/);
    assert.deepEqual([...allText.matchAll(/Fixture old message (\d+)/g)].map((m) => Number(m[1])),
      Array.from({ length: 268 }, (_, i) => 267 - i));
    assert.deepEqual(fixture.calls.slice(start).filter((c) => c.pathname === '/admin/usage/conversations')
      .map(({ params }) => [params.page, params.page_size, params.snapshot, params.day]),
      [['1', '200', timestamp(day), undefined], ['2', '200', timestamp(day), undefined]]);
    await download(word, 'docx', '全部');
    await page.route('**/admin/usage/conversations?*', (route) => {
      const params = new URL(route.request().url()).searchParams;
      return params.get('page') === '2' ? route.fulfill({ status: 403 }) : route.fallback();
    });
    await word.click();
    await expect(exports.getByRole('alert')).toContainText('无权');
    await page.unroute('**/admin/usage/conversations?*');
    assert.equal(downloads.length, 4, 'never save a partial archive if page 2 is denied');
    await review.getByRole('button', { name: '关闭' }).click();

    await dashboard.getByTestId('usage-review-user').click();
    await expect(review).toBeVisible();
    await expect(review).toContainText(/点赞[\s\S]*Fixture reply[\s\S]*Fixture question/);
    await expect(review.getByRole('button', { name: '查看原图 1' })).toBeVisible();
    assert.ok(!fixture.calls.some(({ pathname, params }) => pathname.endsWith('/conversations/photos') && params.index));
    await review.getByRole('button', { name: '查看原图 1' }).click();
    const viewer = page.getByTestId('conversation-photo-viewer');
    const zoom = viewer.getByTestId('conversation-photo-zoom');
    await expect(viewer.getByLabel('会话照片原图')).toBeVisible();
    await expect(zoom).toHaveText('100%');
    await viewer.getByRole('button', { name: '放大' }).click();
    await expect(zoom).toHaveText('125%');
    const transform = viewer.getByTestId('conversation-photo-transform');
    const originalTransform = await transform.evaluate((element) => getComputedStyle(element).transform);
    const rect = await viewer.getByTestId('conversation-photo-viewport').boundingBox();
    assert.ok(rect, 'The full-sized photo viewport must be displayed');
    const center = { x: Math.round(rect.x + rect.width / 2), y: Math.round(rect.y + rect.height / 2) };
    if (name === 'phone') {
      const cdp = await context.newCDPSession(page);
      await cdp.send('Input.dispatchTouchEvent', { type: 'touchStart', touchPoints: [center] });
      await cdp.send('Input.dispatchTouchEvent', { type: 'touchMove',
        touchPoints: [{ x: center.x + 25, y: center.y + 35 }] });
      await cdp.send('Input.dispatchTouchEvent', { type: 'touchMove',
        touchPoints: [{ x: center.x + 55, y: center.y + 70 }] });
      await cdp.send('Input.dispatchTouchEvent', { type: 'touchEnd', touchPoints: [] });
      await cdp.detach();
    } else {
      await page.mouse.move(center.x, center.y);
      await page.mouse.down();
      await page.mouse.move(center.x + 45, center.y + 65, { steps: 5 });
      await page.mouse.up();
    }
    await expect.poll(() => transform.evaluate((element) => getComputedStyle(element).transform)).not.toBe(originalTransform);
    await viewer.getByRole('button', { name: '缩小' }).click();
    await expect(zoom).toHaveText('100%');
    await viewer.getByRole('button', { name: '放大' }).click();
    await viewer.getByRole('button', { name: '重置缩放' }).click();
    await expect(zoom).toHaveText('100%');
    await expect.poll(() => fixture.calls.some(({ pathname, params, key: sent }) =>
      pathname.endsWith('/conversations/photos') && params.index === '0' && sent === key)).toBe(true);
    if (name === 'desktop') await page.keyboard.press('Escape');
    else await viewer.getByRole('button', { name: '关闭照片预览' }).click();
    await expect(viewer).toHaveCount(0);
    await expect(review.getByRole('button', { name: '查看原图 1' })).toBeVisible();
    const reviewPager = review.getByTestId('conversation-review-pager');
    const messages = review.getByTestId('conversation-review-messages');
    const answers = messages.getByRole('button', { name: '查看生成日志', exact: true });
    await expect(answers).toHaveCount(2);
    await answers.nth(1).click();
    await expect(messages).toContainText('未留存当时的 AI 执行步骤');
    checkRecord('old-0', 'user');
    await messages.getByRole('button', { name: '收起生成日志' }).click();
    await page.route('**' + recordPath + '?*', route => route.fulfill({
      status: 403, json: { detail: 'not-for-display' },
    }), { times: 1 });
    await answers.first().click();
    await expect(messages.getByRole('alert')).toContainText('无查看权限');
    await expect(messages).not.toContainText('not-for-display');
    await expect(messages).not.toContainText('仅有留存记录');
    await messages.getByRole('button', { name: '重试' }).click();
    const inline = messages.getByTestId('trace-terminal');
    await expect(inline).toContainText('读取家庭档案');
    checkRecord('reply', 'user');
    await expect(messages).toContainText('仅显示部分日志');
    await inline.getByText(/定位异常/).click();
    await expect(inline).toContainText('下一处异常');
    await messages.getByRole('button', { name: /^执行 2/ }).click();
    await expect(inline).toContainText('备用模型完成');
    await expect(inline).not.toContainText('读取家庭档案');
    await expect(messages).not.toContainText('not-for-display');
    const inlineBox = await inline.boundingBox();
    assert.ok(inlineBox && inlineBox.x >= 0 && inlineBox.x + inlineBox.width <= viewport.width + 1);
    await shot(detail, 'answer-log');
    await messages.getByRole('button', { name: '收起生成日志' }).click();
    await messages.getByRole('button', { name: '查看对话日志', exact: true }).first().click();
    await expect(messages).toContainText('消息留存');
    checkRecord('parent-photo', 'user');
    const checkLastMessage = async () => {
      await messages.evaluate((node) => { node.scrollTop = node.scrollHeight; });
      await expect(review.getByText('Fixture earlier question')).toBeInViewport({ timeout: 500 });
    };
    await expect(reviewPager).toContainText('共 271 条');
    await reviewPager.getByRole('button', { name: '第 3 页' }).click();
    await expect(review.getByText('Fixture old message 58', { exact: true })).toBeVisible();
    await expect(messages).not.toContainText('消息留存');
    await reviewPager.getByRole('button', { name: '每页条数' }).click();
    await reviewPager.getByRole('button', { name: '200 条/页', exact: true }).click();
    await expect(review.getByText('Fixture question')).toBeVisible();
    await expect(reviewPager.getByRole('button', { name: '第 3 页' })).toHaveCount(0);
    await reviewPager.getByRole('textbox', { name: '跳转页码' }).fill('2');
    await reviewPager.getByRole('button', { name: '跳转', exact: true }).click();
    await expect(checkLastMessage).toPass({ timeout: 10_000 });
    await expect(reviewPager.getByRole('button', { name: '下一页' })).toBeDisabled();
    await expect.poll(() => fixture.calls.some(({ params }) => params.timeline === 'true' &&
      params.page === '2' && params.page_size === '200' && params.snapshot === timestamp(day))).toBe(true);
    await reviewPager.getByRole('button', { name: '上一页' }).click();
    await expect(review.getByText('Fixture question')).toBeVisible();

    await reviewPager.getByRole('button', { name: '每页条数' }).click();
    await reviewPager.getByRole('button', { name: '全部', exact: true }).click();
    await expect(reviewPager).toContainText('共 271 条');
    await expect(reviewPager.getByRole('button', { name: '下一页' })).toHaveCount(0);
    await expect(review.getByText('Fixture reply')).toBeInViewport();
    await expect.poll(() => fixture.calls.filter(({ params }) => params.timeline === 'true' &&
      !params.page && params.page_size === '100').map(({ params }) => params.cursor ?? '')).toEqual(['', '100', '200']);
    await expect(checkLastMessage).toPass({ timeout: 10_000 });
    await reviewPager.getByRole('button', { name: '每页条数' }).click();
    await reviewPager.getByRole('button', { name: '200 条/页', exact: true }).click();
    await expect(review.getByText('Fixture reply')).toBeInViewport();
    await expect(reviewPager.getByRole('button', { name: '第 2 页' })).toBeVisible();
    await review.getByRole('button', { name: '关闭' }).click();
    await expect(review).toHaveCount(0);

    const pushes = page.getByTestId('usage-push-activity');
    await pushes.getByRole('button', { name: /推送通知明细/ }).click();
    const pushRows = pushes.getByTestId('usage-push-row');
    await expect(pushRows).toHaveCount(3);
    const openedPush = pushRows.filter({ hasText: 'Fixture article' });
    await expect(openedPush).toContainText(/synthetic body[\s\S]*iOS \/ APNs[\s\S]*系统推送点开[\s\S]*内容打开/);
    await expect(pushRows.filter({ hasText: 'Fixture video' })).toContainText(/Android \/ FCM[\s\S]*未观察到系统推送点开[\s\S]*未观察到内容打开/);
    await expect(pushRows.filter({ hasText: 'Fixture nearby activity' })).toContainText('附近活动');
    await shot(openedPush, 'opened-push');
    await pushes.getByRole('button', { name: 'YouTube 视频', exact: true }).click();
    await expect(pushRows).toHaveCount(1);
    await expect(pushRows.first()).toContainText('Fixture video');
    await shot(pushes, 'pushes');
    await pushes.getByRole('button', { name: '全部类别' }).click();
    await pushes.getByRole('button', { name: '11/30', exact: true }).click();
    await expect(pushRows).toHaveCount(1);
    await expect(pushRows.first()).toContainText('Fixture nearby activity');
    await pushes.getByRole('button', { name: '含未发送/失败' }).click();
    await expect(pushRows).toHaveCount(2);
    await pushes.getByRole('textbox', { name: '搜索推送用户或内容' }).fill('rejected push synthetic body');
    await expect(pushRows).toHaveCount(1);
    await expect(pushRows.first()).toContainText('推送服务拒绝');

    const bounds = await pushes.boundingBox();
    assert.ok(bounds.x >= 0 && bounds.x + bounds.width <= viewport.width + 1, `Push panel overflows ${viewport.width}px`);

    const sources = page.getByTestId('usage-data-sources');
    await sources.getByRole('button', { name: '测试库', exact: true }).click();
    await expect(dashboard.getByRole('button', { name: '查看问答 Testing fixture' })).toBeVisible();
    await dashboard.getByRole('button', { name: '查看推送 Testing fixture', exact: true }).click();
    await expect(history).toContainText('Testing notification');
    await expect(history).toContainText('测试库列表仅展示摘要，可点查看原文读取已保存的详情，不含邮件。');
    await checkReader(page, history, 'testing', shot);
    await pushLog.click();
    await expect(history.getByTestId('trace-terminal')).toContainText('测试用例');
    checkRecord('story', 'testing');
    await expect(history).not.toContainText('Full notification');
    await expect(linkedCard).toHaveCount(0);
    await detail.getByRole('button', { name: '关闭' }).click();
    await dashboard.getByRole('button', { name: '查看推送 Second tester', exact: true }).click();
    await expect(history).toContainText('该时段暂无推送记录');
    await expect(history).not.toContainText('Testing notification');
    await expect(history.getByTestId('trace-terminal')).toHaveCount(0);
    await detail.getByRole('button', { name: '关闭' }).click();
    const usage = dashboard.getByTestId('usage-feature-frequencies');
    await expect(usage.getByRole('button', { name: 'Alpha 实验功能' })).toBeVisible();
    const comparison = usage.getByTestId('usage-feature-comparison');
    await usage.getByRole('button', { name: 'Alpha 实验功能' }).click();
    await comparison.getByTestId('feature-usage-row-module-chat').click();
    await comparison.getByTestId('feature-usage-row-module-chat-liveVoice').click();
    await expect(comparison.getByTestId('feature-usage-row-module-chat')).toContainText(/10 次\s*2\/2 人/);
    await expect(comparison.getByTestId('feature-usage-row-alpha_product_comparison-use'))
      .toContainText(/育儿用品比较\s*6 次\s*1\/2 人.*使用者人均 6.0 次/);
    const productBar = await comparison.getByTestId('feature-usage-bar-alpha_product_comparison-use').boundingBox();
    const voiceBar = await comparison.getByTestId('feature-usage-bar-module-chat-liveVoice').boundingBox();
    assert.ok(productBar && voiceBar && Math.abs(voiceBar.width / productBar.width - 4 / 6) < 0.02);
    await shot(usage, 'feature-comparison');
    await expect(comparison.getByTestId('feature-usage-row-alpha_live_voice-use')).toContainText(/4 次\s*2\/2 人/);
    await expect(usage.getByTestId('usage-feature-accounts')).toHaveCount(0);
    await expect(usage).not.toContainText('Testing fixture');
    await dashboard.getByRole('button', { name: '查看 Testing fixture 的用户详情' }).click();
    await expect(detail).toContainText('Testing fixture');
    await expect(detail.getByRole('button', { name: '功能用量', exact: true })).toBeVisible();
    await expect(review).toHaveCount(0);
    assert.ok(!fixture.calls.some(({ pathname, source }) => pathname === '/admin/usage/conversations' && source === 'testing'));
    const accountChart = detail.getByTestId('usage-feature-accounts');
    await detail.getByRole('button', { name: 'Alpha 实验功能', exact: true }).click();
    await accountChart.getByTestId('feature-usage-row-module-chat').click();
    await accountChart.getByTestId('feature-usage-row-module-chat-liveVoice').click();
    await expect(accountChart).toContainText(/实时语音 · 发起通话\s*3 次\s*2 天/);
    const accountProductBar = await accountChart.getByTestId('feature-usage-bar-alpha_product_comparison-use').boundingBox();
    const accountVoiceBar = await accountChart.getByTestId('feature-usage-bar-module-chat-liveVoice').boundingBox();
    assert.ok(accountProductBar && accountVoiceBar && Math.abs(accountVoiceBar.width / accountProductBar.width - 0.5) < 0.02);
    await shot(detail, 'feature-account');
    await detail.getByRole('button', { name: '对话记录', exact: true }).click();
    await expect(review.getByText('Fixture question')).toBeVisible();
    await expect(usage.getByTestId('usage-feature-accounts')).toHaveCount(0);
    // Hold the last batch while leaving the user. It must neither leak into
    // another scope nor be offered as a file after the modal is gone.
    const pending = Promise.withResolvers();
    await page.route('**/admin/usage/conversations?*', (route) => {
      const params = new URL(route.request().url()).searchParams;
      if (params.get('page') === '2') return pending.resolve(route);
      return route.fallback();
    });
    await txt.click();
    await expect(exports).toContainText('200 / 271');
    const batch = await pending.promise;
    assert.equal(batch.request().headers()['x-nuri-dashboard-source'], 'testing');
    assert.equal(batch.request().headers()['x-admin-key'], key);
    await expect(word).toBeDisabled();
    await detail.getByRole('button', { name: '关闭', exact: true }).click();
    await batch.fulfill({ json: conversationFixture(new URL(batch.request().url()).searchParams) });
    await page.unroute('**/admin/usage/conversations?*');
    const userSearch = dashboard.getByRole('textbox', { name: '搜索用户', exact: true });
    await userSearch.fill('fixture-2@');
    await expect(dashboard.getByRole('button', { name: '查看 Testing fixture 的用户详情' })).toHaveCount(0);
    await dashboard.getByRole('button', { name: '查看 Second tester 的用户详情' }).click();
    await accountChart.getByTestId('feature-usage-row-module-chat').click();
    await accountChart.getByTestId('feature-usage-row-module-chat-liveVoice').click();
    await expect(accountChart).toContainText(/实时语音 · 发起通话\s*1 次\s*1 天/);
    await expect(accountChart.getByTestId('feature-usage-bar-alpha_product_comparison-use')).toHaveCount(0);
    await detail.getByRole('button', { name: '全部功能', exact: true }).click();
    await expect(accountChart).toContainText('实时语音');
    await accountChart.getByTestId('feature-usage-row-module-push').click();
    await accountChart.getByTestId('feature-usage-row-module-push-articles').click();
    await expect(accountChart).toContainText('文章 · 点击原文');
    await detail.getByRole('button', { name: '关闭', exact: true }).click();
    await userSearch.clear();
    await expect(comparison.getByTestId('feature-usage-row-alpha_live_voice-use')).toContainText('4 次');
    await expect(dashboard.getByRole('button', { name: '查看问答 Fixture 1' })).toHaveCount(0);
    await expect(dashboard.getByText('设为内部', { exact: true })).toHaveCount(0);
    await expect(page.getByTestId('usage-community-reports')).toHaveCount(0);
    await dashboard.getByRole('button', { name: '查看问答 Testing fixture' }).click();
    await answers.first().click();
    await expect(inline).toContainText('测试用例');
    await expect(inline).not.toContainText('已用备用方案');
    checkRecord('reply', 'testing');
    await messages.getByRole('button', { name: '收起生成日志' }).click();
    await expect(review.getByRole('button', { name: '查看原图 1' })).toBeVisible();
    await review.getByRole('button', { name: '查看原图 1' }).click();
    await expect(viewer.getByLabel('会话照片原图')).toBeVisible();
    await viewer.getByRole('button', { name: '关闭照片预览' }).click();
    await review.getByRole('button', { name: '关闭' }).click();
    for (const path of ['/admin/usage/overview', '/admin/chat-feedback', '/admin/usage/quota', '/admin/usage/costs',
      '/admin/usage/conversations', '/admin/usage/conversations/photos', '/admin/usage/push-history']) {
      assert.ok(fixture.calls.some(({ pathname, source, key: sent }) => pathname === path && source === 'testing' && sent === key), path);
    }
    assert.ok(fixture.calls.some(({ pathname, source, params }) => pathname.endsWith('/conversations/photos') &&
      source === 'testing' && params.index === '0'));
    await sources.getByRole('button', { name: '用户库', exact: true }).click();
    await expect(dashboard.getByRole('button', { name: '查看问答 Fixture 1' })).toBeVisible();
    await expect(usage.getByRole('button', { name: 'Alpha 实验功能' })).toHaveCount(0);
    await expect(dashboard.getByRole('button', { name: '查看问答 Testing fixture' })).toHaveCount(0);

    const accounts = page.getByTestId('admin-accounts');
    await accounts.getByRole('button', { name: /账号管理/ }).click();
    await accounts.getByTestId('admin-search-accounts').click();
    await accounts.getByRole('button', { name: '查看当前部署推送 Fixture 1' }).click();
    await expect(history).toContainText('Daily notification');
    await expect(linkedCard).toBeInViewport();
    await pushLog.click();
    await expect(history.getByTestId('trace-terminal')).toContainText('通知派发');
    checkRecord('story', undefined);
    assert.ok(fixture.calls.some(({ pathname, params, source }) => pathname.endsWith('/push-history')
      && params.user_id === 'fixture-1' && !source && params.tz === 'America/Chicago'));
    await page.getByTestId('account-push-dialog').getByRole('button', { name: '关闭' }).click();
    assert.equal(downloads.length, 4, 'closing a review must cancel its pending export');
    assert.deepEqual(runtimeErrors, [], 'Unexpected browser runtime errors');
    assert.deepEqual(fixture.failures, [], 'Unexpected localhost requests');
    assert.deepEqual(remote, [], 'The browser attempted a non-fixture request');
  });
}

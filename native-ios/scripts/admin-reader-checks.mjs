import assert from 'node:assert/strict';
import { expect } from '@playwright/test';

export async function checkReader(page, history, source, shot) {
  const reader = page.getByTestId('push-content-reader');
  const open = history.getByRole('button', { name: '查看原文', exact: true });
  const close = reader.getByRole('button', { name: '返回推送记录' });
  const fromTest = source === 'testing';
  const article = { headline: '如何和宝宝一起读书', situation: '从一本喜欢的绘本开始。', sections: [],
    takeaways: ['让孩子选书', '一起讲故事'], caution: '孩子累了就停下来。',
    sources: [{ title: '阅读来源', url: 'https://example.invalid/reading' }, { url: 'javascript:void(0)' }] };
  const video = { display_title: '亲子阅读的三个方法', title: 'Reading with your child',
    key_points: '先说说图上有什么。', summary: '亲子共读示例', source_url: 'https://youtu.be/abc12345678', sections: [] };
  const data = { id: 'story', view: 'linked_card', title: '推送标题', content: '通知中的文字',
    scheduled_at: '2026-12-26T17:30:00Z', category: fromTest ? 'youtube_video' : 'article', card: fromTest ? video : article };
  const path = '**/admin/usage/push-content?*';
  const requests = [];
  const respond = async (json, status = 200) => page.route(path, route => {
    const req = route.request();
    requests.push([req.method(), req.headers()['x-nuri-dashboard-source'], req.headers()['x-admin-key'],
      Object.fromEntries(new URL(req.url()).searchParams)]);
    return route.fulfill({ json, status });
  }, { times: 1 });
  await respond(data);
  await open.click();
  await expect(reader).toContainText(fromTest ? video.key_points : article.takeaways[1]);
  await expect(reader).toContainText(fromTest ? video.display_title : article.headline);
  await expect(reader.getByRole('link')).toHaveCount(1);
  if (!fromTest) await expect(reader).toContainText('参考 1 篇内容');
  await expect(reader.getByRole('link')).toContainText(fromTest ? '观看原视频' : '阅读来源');
  assert.deepEqual(requests[0], ['GET', source, 'synthetic-admin-key', { user_id: 'fixture-1', record_id: 'story' }]);
  await shot(reader, fromTest ? 'reader-video' : 'reader-article');
  await close.click();
  await expect(reader).toHaveCount(0);
  await expect(history).toBeVisible();
  if (fromTest) return;
  await respond({ ...data, id: 'different' });
  await open.click();
  await expect(reader).toContainText('暂时无法读取');
  await expect(reader).not.toContainText(article.headline);
  await respond({ ...data, view: 'notice_only', card: null });
  await reader.getByRole('button', { name: '重试' }).click();
  await expect(reader).toContainText('仅为这条通知留存');
  await expect(reader).toContainText(data.content);
  await close.click();
  await respond({ detail: 'not-for-display' }, 403);
  await open.click();
  await expect(reader).toContainText('没有查看权限');
  await expect(reader).not.toContainText('not-for-display');
  await close.click();
}

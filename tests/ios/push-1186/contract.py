"""Offline fixture for the Alpha iOS reader. No credentials, storage, or remote requests.
Use Python 3 with Pillow. Run with 'verify' then 'serve'. The application DTOs
are shaped as published articles solely to exercise the real client gates.
"""
from hashlib import sha256
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import io, json, sys, threading
from PIL import Image

BIND = ('127.0.0.1', 8766)
ROOT = '/api/feed/daily-post/'
CASES = {
    'httpIntro': ('U2', 'experience', 'intro', True),
    'httpChapters': ('U2', 'synthesis', 'chapter', False),
    'httpPlain': ('U1', 'quick_tip', None, False),
    'httpPlainLong': ('U2', 'experience', None, False),
    'httpU1': ('U1', 'visual_steps', 'step', True),
    'httpU2': ('U2', 'synthesis', 'chapter', True),
}
SIZE = {'step': (678, 452), 'chapter': (676, 502), 'intro': (676, 502)}
COLORS = ('coral', 'teal', 'gold', 'purple', 'deepskyblue')

def encode(row):
    return json.dumps(row, ensure_ascii=False, sort_keys=True, separators=(',', ':')).encode()

def digest(*xs):
    return sha256(encode(xs)).hexdigest()[:32]

def fixture(case):
    template, subtype, image_slot, has_cover = CASES[case]
    short = template == 'U1'
    rid = 'demo-' + template.lower()
    root = ROOT + rid
    title = template + ' · 仅限合成联调'
    intro = '仅限模拟器'
    sources = []
    for n in range(2 if short else 3):
        url = f'https://example.invalid/{n}'
        sources.append(dict(source_id='src_' + digest(url), url=url, source_version='fixture',
                            title=f'合成资料 {n}', origin='web'))
    assets, citations, blocks, images = [], [], [], {}
    spoken = [title]
    def append(key, kind, text, refs, slot=None, ix=0, heading=''):
        ids, aids = [], []
        for i in refs:
            s = sources[i]
            ident = 'cit_' + digest(s['source_id'], s['source_version'], key)
            ids.append(ident)
            citations.append(dict(**s, citation_id=ident, anchor=s['url'], scope='source', block_id=key))
        if slot:
            size = SIZE[slot]
            buf = io.BytesIO()
            Image.new('RGB', size, COLORS[ix]).save(buf, format='JPEG', quality=82, optimize=True)
            data = buf.getvalue()
            aid = 'ill_' + sha256(data).hexdigest()[:32]
            path = root + '/assets/' + aid
            images[path] = data
            assets.append(dict(asset_id=aid, block_id=key, role=slot+'_illustration',
                               origin='ai_generated', generated=True, license='nuri_generated',
                               requires_auth=True, display_allowed=True, source_id=None, alt=text,
                               url=path, caption='AI 示意图', width=size[0], height=size[1]))
            aids.append(aid)
        blocks.append(dict(block_id=key, kind=kind, text=text, heading=heading,
                           section_id=key if kind=='section' else None,
                           section_title=heading if kind=='section' else None,
                           source_ids=[sources[i]['source_id'] for i in refs], citation_ids=ids,
                           asset_ids=aids, visual_required=bool(aids)))
        if heading:
            spoken.append(heading)
        spoken.append(text)

    append('lead','intro',intro,[0], 'intro' if image_slot=='intro' else None, 4)
    kind = ('tip' if subtype=='quick_tip' else 'step') if short else 'section'
    for i in range(4):
        slot = image_slot if image_slot in ('chapter','step') else None
        heading = ('第 %d 章' % (i+1)) if not short else ''
        append(f'part-{i+1}', kind, f'合成联调 · {COLORS[i]}', [i % len(sources)], slot, i, heading)
    if not short:
        append('end', 'summary', '合成小结', [0,1,2])
    cid = 'pc_' + digest('daily_post', rid, None)
    podcast = '这是一段同版本的合成联调播客稿。'
    cover = assets[0]['asset_id'] if has_cover else None
    version = 'ver_' + digest(cid, blocks, sources, assets, title, intro, podcast, subtype, cover)
    card = dict(id=rid, locale='zh-CN', preview=False, publishable=True, publication_status='published',
                title=title, summary=intro, push_template=template, subtype=subtype, blocks=blocks,
                content_id=cid, content_version=version, cover_asset_id=cover, cover_aspect='7:4' if cover else None,
                sources=sources, source_index=sources, citations=citations, source_status='available',
                assets=assets, read_aloud_text='\n'.join(spoken), podcast_script=podcast)
    return root, encode(dict(state='ready', card=card)), images

ROWS = {case: fixture(case) for case in CASES}

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # Never echo incoming headers or request targets.
    def do_GET(self):
        headers = self.headers
        cases = headers.get_all('X-Case', [])
        status, body, media = 404, b'', 'text/plain'
        if (headers.get_all('X-Fixture') == ['owner'] and 'Authorization' not in headers
                and 'Proxy-Authorization' not in headers and 'Cookie' not in headers
                and len(cases)==1 and cases[0] in ROWS):
            root, card, images = ROWS[cases[0]]
            if self.path == root:
                status, body, media = 200, card, 'application/json'
            elif self.path in images:
                status, body, media = 200, images[self.path], 'image/jpeg'
        self.send_response(status)
        self.send_header('Cache-Control', 'private, no-store')
        self.send_header('Content-Type', media)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

def verify(server):
    if not __debug__:
        raise SystemExit('Assertions required')
    def get(url, headers, code):
        conn = HTTPConnection(*BIND, timeout=5)
        try:
            conn.request('GET', url, headers=headers)
            resp = conn.getresponse()
            data = resp.read()
            assert resp.status==code and resp.getheader('Cache-Control')=='private, no-store'
            assert (code == 200) == bool(data)
            return data
        finally:
            conn.close()
    t=threading.Thread(target=server.serve_forever,daemon=True)
    t.start()
    try:
        versions=set()
        for case,(path,raw,images) in ROWS.items():
            headers={'X-Fixture':'owner','X-Case':case}
            assert get(path, headers, 200)==raw
            card=json.loads(raw)['card']
            versions.add(card['content_version'])
            for u in [path,*images]:
                for bad in ({'X-Case':case}, {'X-Fixture':'owner'}, dict(headers,Authorization='synthetic-only'), dict(headers,**{'X-Fixture':'other'})):
                    get(u,bad,404)
                get(u+'?extra=1',headers,404)
            assert [b['block_id'] for b in card['blocks']][:5]==['lead','part-1','part-2','part-3','part-4']
            refs={c['citation_id']:c for c in card['citations']}
            for b in card['blocks']:
                assert [refs[i]['source_id'] for i in b['citation_ids']]==b['source_ids']
                assert all(refs[i]['block_id']==b['block_id'] for i in b['citation_ids'])
            assert len(images)==len(card['assets'])<=4
            for a in card['assets']:
                blob=get(a['url'], headers, 200)
                assert sha256(blob).hexdigest()[:32]==a['asset_id'][4:]
                assert [b['block_id'] for b in card['blocks'] if a['asset_id'] in b['asset_ids']]==[a['block_id']]
                with Image.open(io.BytesIO(blob)) as im:
                    assert im.size==(a['width'],a['height']) and im.format=='JPEG'
                    im.verify()
            if case.startswith('httpPlain'):
                assert not images and card['cover_asset_id'] is None
            elif case=='httpChapters':
                assert len(images)==4 and card['cover_asset_id'] is None
            else:
                assert card['cover_asset_id']==card['assets'][0]['asset_id']
                if case=='httpIntro':
                    assert len(images)==1 and card['assets'][0]['block_id']=='lead'
            print('PASS',case,card['subtype'],len(images),'images, cover',bool(card['cover_asset_id']))
        assert len(versions)==len(ROWS)
    finally:
        server.shutdown()
        t.join()

if __name__=='__main__':
    if sys.argv[1:] not in (['serve'],['verify']):
        raise SystemExit('Expected serve or verify')
    with ThreadingHTTPServer(BIND,Handler) as service:
        if sys.argv[1]=='verify':
            verify(service)
        else:
            print('READY 127.0.0.1:8766', flush=True)
            service.serve_forever()

"""Run without a backend on a Mac with Xcode. Pass native-ios/Alpha as argument."""
import sys, subprocess, tempfile
from pathlib import Path as P
assert __debug__
root=P(sys.argv[1])
src=(root/'AlphaChatProducts.swift').read_text()
chat=(root/'AlphaChat.swift').read_text()
source='import Foundation\n'+src[src.index('struct AlphaProductPrivacy:'):src.index('struct AlphaProductCards:')]
source+=chat[chat.index('private struct AlphaChatMessage:'):chat.index('private enum AlphaChatOutbox')]
tests=P(__file__).with_name('Cases.swift.in').read_text()
with tempfile.TemporaryDirectory() as s:
 p=P(s)/'main.swift'
 p.write_text(source+'\n'+tests)
 subprocess.run(['xcrun','swift',str(p)],check=True)
assert 'pushID == nil && notificationSessionID == nil && checkinID == nil' in chat
assert 'pending.imageBase64 == nil && pending.reuse_image != true' in chat
assert 'productPrivacy(token: token)' in chat
assert 'URLSession.shared' not in src and 'delegate: AlphaNoRedirects()' in src
print('PASS main-route eligibility and isolated thumbnail session')

import json, re, hashlib
expected=set(re.findall(r'"(AlphaProduct[A-Za-z]+)"',tests))
assert len(expected)==10
assets=root/'Assets.xcassets'
assert {f.stem for f in assets.glob('AlphaProduct*.imageset')} == expected
hashes=set()
for name in expected:
 folder=assets/(name+'.imageset')
 files=[r['filename'] for r in json.loads((folder/'Contents.json').read_bytes())['images'] if r.get('filename')]
 assert files==[name+'.jpg']
 data=(folder/files[0]).read_bytes()
 assert data.startswith(bytes.fromhex('ffd8ff')) and data.endswith(bytes.fromhex('ffd9'))
 hashes.add(hashlib.sha256(data).digest())
assert len(hashes)==10
assert 'let asset = offer.catalogImage' in src and 'allowRemoteThumbnails, let url = offer.remoteThumbnail' in src
assert 'model.hasRemoteProductImages' in chat and '$0.remoteThumbnail != nil' in chat
print('PASS catalog assets, conditional remote loading and history refresh')

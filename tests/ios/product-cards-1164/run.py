"""Run without a backend on a Mac with Xcode. Pass native-ios/Alpha as argument."""
import sys, subprocess, tempfile
from pathlib import Path as P
assert __debug__
root=P(sys.argv[1])
src=(root/'AlphaChatProducts.swift').read_text()
chat=(root/'AlphaChat.swift').read_text()
source='import Foundation\n'+src[src.index('struct AlphaProductPrivacy:'):src.index('struct AlphaProductCards:')]
source+=chat[chat.index('private struct AlphaChatSubmission'):chat.index('private enum AlphaChatOutbox')]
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

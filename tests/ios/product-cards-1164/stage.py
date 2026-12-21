import os,sys,shutil,re,hashlib,subprocess
from pathlib import Path as P
assert __debug__ and len(sys.argv) == 3, "Usage: stage.py native-ios new-scratch-directory"
base=P(sys.argv[1]).resolve()
source=P(sys.argv[2]).resolve()
assert source != base and base not in source.parents and not source.exists()
assert not any(p.is_symlink() for p in base.rglob('*'))
source.mkdir(parents=True)
for name in ['Alpha','Alpha.xcodeproj']:
 shutil.copytree(base/name,source/name)
r=source/'Alpha'
proj=source/'Alpha.xcodeproj'
bid="com.ordashtech.nuri.qa.product1221"
for p in (base/'Alpha').glob('*.swift'):
 (r/p.name).write_bytes(p.read_bytes())
p=proj/'project.pbxproj'
s=(base/'Alpha.xcodeproj/project.pbxproj').read_text()
s=re.sub(r'/\* Begin XCRemoteSwiftPackageReference section \*/.*?/\* End XCSwiftPackageProductDependency section \*/','',s,flags=re.S)
s='\n'.join(l for l in s.splitlines() if not ('GoogleSignIn in Frameworks' in l or '/* GoogleSignIn */' in l or 'XCRemoteSwiftPackageReference' in l))
s=s.replace('PRODUCT_BUNDLE_IDENTIFIER = com.ordashtech.nuri.beta;',f'PRODUCT_BUNDLE_IDENTIFIER = {bid};')
s=re.sub(r'CODE_SIGN_ENTITLEMENTS = .*?;', 'CODE_SIGN_ENTITLEMENTS = "";',s)
assert 'repositoryURL' not in s and s.count(bid)==2
p.write_text(s)
for f in proj.rglob('Package.resolved'): f.unlink()
(r/'AlphaGoogleSignIn.swift').write_bytes(b'import SwiftUI\nenum AlphaGoogleSignIn {\n    static func handle(_ url: URL) -> Bool { false }\n    static func requestCredential() async throws -> String? { throw AlphaAPIError.invalidRequest }\n    static func isEnabled() async -> Bool { false }\n}\nstruct AlphaGoogleButton: View {\n    @ObservedObject var session: AlphaSession\n    let chinese: Bool\n    let disabled: Bool\n    let onBusyChange: (Bool) -> Void\n    var onSignedIn: () -> Void = {}\n    var body: some View { EmptyView() }\n}\n')

p=r/'AlphaUpdate.swift'
s=p.read_text().replace('async -> AlphaUpdate? {','async -> AlphaUpdate? { return nil;')
p.write_text(s)
p=r/'AlphaAPI.swift'
s=re.sub(r'https://[^"]+/api"', 'https://offline.invalid/api"',p.read_text())
p.write_text(s)
p=r/'AlphaApp.swift'
s=p.read_text().replace('AlphaHome()', 'ProductFixtureRoot()')
p.write_text(s)
for name in ['AlphaAPI.swift','AlphaChatProducts.swift']:
 p=r/name
 s=p.read_text().replace('let configuration = URLSessionConfiguration.ephemeral','let configuration = URLSessionConfiguration.ephemeral\n        configuration.protocolClasses = [ProductFixture.self]')
 assert 'ProductFixture.self' in s
 p.write_text(s)
p=r/'AlphaChat.swift'
s=p.read_text()
hook='        .task { if push?.reader == nil { await model.open(aiAllowed: aiAllowed) } }'
assert hook in s
s=s.replace(hook,'''        .task {
            let test = ProductFixture.scenario
            UserDefaults.standard.set(aiAllowed && test != "noConsent", forKey: Alpha0Style.consentKey(userID))
            await model.open(aiAllowed: aiAllowed)
            guard !["history","historyOff","denied"].contains(test) else { return }
            let question = test == "other" ? "普通对话" : "请帮忙比较这套积木。"
            guard model.prepare(text: question, photos: test == "photo" ? ["eA=="] : [], locale: locale) else { return }
            await model.deliver(aiAllowed: aiAllowed)
        }''')
i=s.index('private enum AlphaChatOutbox {')
j=s.index('\n}',i)+2
s=s[:i]+'''private enum AlphaChatOutbox {
    // No Keychain or existing accounts in the unsigned simulator fixture.
    private static var store = [String: Data]()
    static func restore(sessionID: String) async throws -> AlphaChatDraft? { try read(sessionID: sessionID) }
    static func read(sessionID: String) throws -> AlphaChatDraft? {
        guard let bytes = store[sessionID] else { return nil }
        return try JSONDecoder().decode(AlphaChatDraft.self, from: bytes)
    }
    static func save(_ draft: AlphaChatDraft, sessionID: String) throws {
        let bytes = try JSONEncoder().encode(draft)
        precondition(!String(decoding: bytes, as: UTF8.self).contains("compare_products"))
        store[sessionID] = bytes
    }
    static func remove(sessionID: String) throws { store[sessionID] = nil }
}'''+s[j:]
p.write_text(s+'\n'+P(__file__).with_name('ProductFixture.swift.in').read_text())

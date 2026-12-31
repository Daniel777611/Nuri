"""Create a separate, unsigned offline Anna voice iOS Simulator project."""
import hashlib
import json
from pathlib import Path
import plistlib
import re
import shutil
import sys

if not __debug__ or len(sys.argv) != 3:
    raise SystemExit("usage: python3 -B stage.py native-ios new-directory/src")
source = Path(sys.argv[1]).resolve(strict=True)
destination = Path(sys.argv[2]).absolute()
kit = Path(__file__).resolve().parent
bundle = "com.ordashtech.nuri.qa.anna1189"
assert not destination.exists() and not destination.is_symlink()
destination = destination.resolve()
assert source != destination and source not in destination.parents
assert kit != destination and kit not in destination.parents
record = destination.parent / "staged.json"
assert not record.exists() and not record.is_symlink(), "Use a fresh parent directory"


def digest(file):
    return hashlib.sha256(file.read_bytes()).hexdigest()


def snapshot(directory):
    result = {}
    for name in ("Alpha", "Alpha.xcodeproj"):
        folder = directory / name
        assert not folder.is_symlink() and folder.is_dir()
        for file in sorted(folder.rglob("*")):
            assert not file.is_symlink()
            if file.is_file():
                result[file.relative_to(directory).as_posix()] = digest(file)
    return result


inputs = snapshot(source)
templates = {p.name: digest(p) for p in kit.iterdir() if p.is_file()}
destination.mkdir(parents=True)
for name in ("Alpha", "Alpha.xcodeproj"):
    shutil.copytree(source / name, destination / name)
assert inputs == snapshot(destination)
app = destination / "Alpha"
project = destination / "Alpha.xcodeproj"

# Disable the production provider and package resolution, including transitive dependencies.
pbx = project / "project.pbxproj"
contents = re.sub(r'/\* Begin XCRemoteSwiftPackageReference section \*/.*?'
                  r'/\* End XCSwiftPackageProductDependency section \*/', '', pbx.read_text(), flags=re.S)
contents = '\n'.join(line for line in contents.splitlines() if not any(word in line for word in (
    'GoogleSignIn in Frameworks', '/* GoogleSignIn */', 'XCRemoteSwiftPackageReference',
    'CODE_SIGN_ENTITLEMENTS', 'PROVISIONING_PROFILE', 'DEVELOPMENT_TEAM', 'CODE_SIGN_IDENTITY')))
contents = contents.replace('PRODUCT_BUNDLE_IDENTIFIER = com.ordashtech.nuri.beta;',
                            f'PRODUCT_BUNDLE_IDENTIFIER = {bundle};')
builds = re.findall(r"CURRENT_PROJECT_VERSION = ([1-9][0-9]*);", contents)
assert len(builds) == 2 and len(set(builds)) == 1 and int(builds[0]) == 1189
assert contents.count(bundle) == 2 and 'repositoryURL' not in contents
assert 'PBXShellScriptBuildPhase' not in contents
pbx.write_text(contents + '\n')
for path in project.rglob('Package.resolved'):
    path.unlink()

info = app / "Info.plist"
properties = plistlib.loads(info.read_bytes())
for name in ("NuriAPNSEnvironment", "GIDClientID", "GIDServerClientID",
             "CFBundleURLTypes", "UIBackgroundModes"):
    properties.pop(name, None)
properties.pop("NSMicrophoneUsageDescription", None)
info.write_bytes(plistlib.dumps(properties))
(app / "AlphaGoogleSignIn.swift").write_text("""import SwiftUI
enum AlphaGoogleSignIn {
    static func handle(_ url: URL) -> Bool { false }
    static func requestCredential() async throws -> String? { throw AlphaAPIError.invalidRequest }
    static func isEnabled() async -> Bool { false }
}
struct AlphaGoogleButton: View {
    @ObservedObject var session: AlphaSession
    let chinese: Bool
    let disabled: Bool
    let onBusyChange: (Bool) -> Void
    var onSignedIn: () -> Void = {}
    var body: some View { EmptyView() }
}
""")
(app/'AlphaApp.swift').write_bytes((kit/'Fixture.swift.in').read_bytes())
for stem,fixture in [('AlphaForYou','Reader'),('AlphaChat','Chat'),('AlphaRealtimeVoice','Live'),('AlphaVoiceAccess','Consent')]:
    with (app/(stem+'.swift')).open('ab') as f:
        f.write(b'\n'+(kit/(fixture+'.swift.in')).read_bytes())
api=app/'AlphaAPI.swift'
s=api.read_text()
s,n=re.subn(r'static let baseURL = URL\(string: "https://[^"]+"\)!','static let baseURL = URL(string: "https://anna-fixture.invalid/api")!',s)
assert n==3
key='let configuration = URLSessionConfiguration.ephemeral'
assert s.count(key)==1
api.write_text(s.replace(key,key+'\n        configuration.protocolClasses = [AnnaFixture.self]'))
ses=app/'AlphaSession.swift'
s=ses.read_text()
s=s[:s.index('private struct AlphaTokenKeychain')]+'''private struct AlphaTokenKeychain {
    func read() throws -> String? { nil }
    func write(_ token: String) throws { fatalError("Unexpected login") }
    func remove() throws { fatalError("Unexpected logout") }
}
'''
ses.write_text(s)
record.write_text(json.dumps(dict(files=snapshot(destination), inputs=inputs, kit=templates, build=builds[0],bundle=bundle), sort_keys=True))

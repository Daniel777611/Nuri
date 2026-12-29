"""Create a separate, unsigned home, push, community and chat iOS Simulator project."""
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
bundle = "com.ordashtech.nuri.qa.picks1187"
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
templates = {name: digest(kit / name) for name in
             ("cases.txt", "Dynamic.swift.in", "contract.py", "loopback.py", "stage.py", "build.sh", "run.sh", "Fixture.swift.in", "Reader.swift.in", "Home.swift.in", "Route.swift.in")}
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
assert len(builds) == 2 and len(set(builds)) == 1 and int(builds[0]) == 1187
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
properties["NSAppTransportSecurity"] = {"NSAllowsLocalNetworking":True}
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
# Omit the delegate entirely. No auth flow, background push lifecycle or update check.
(app / "AlphaApp.swift").write_text((kit / "Fixture.swift.in").read_text())
# The isolated target never reads a credential. Keep the account equality check.
session = app / "AlphaSession.swift"
text = session.read_text()
guard = "try AlphaTokenKeychain().read() == token"
assert text.count(guard) == 1
text = text.replace(guard, "RouteFixture.authorization == token")
start = text.index("    func restore() async {")
end = text.index("    func signIn(", start)
session.write_text(text[:start] + """
    func restore() async {
        self.user = try! JSONDecoder().decode(AlphaUser.self,
            from: JSONSerialization.data(withJSONObject: RouteFixture.account))
        self.token = RouteFixture.authorization
        self.isRestoring = false
    }

""" + text[end:])

# Keep Chat's real session and transcript handling, but never inspect a
# prior Keychain outbox or a protected retry store in this isolated target.
chat = app / "AlphaChat.swift"
text = chat.read_text()
for declaration, value in (
    ("    static func read(sessionID: String) throws -> AlphaChatDraft? {", "nil"),
    ("    func restore() async -> [AlphaRetryTurn] {", "[]"),
):
    assert text.count(declaration) == 1, declaration
    text = text.replace(declaration, declaration + '\n        if Bundle.main.bundleIdentifier == "' + bundle + '" { return ' + value + ' }')
chat.write_text(text)

home = app / "AlphaHome.swift"
text = home.read_text()
# The real video model validates the video ID. Prevent AsyncImage from fetching its
# derived YouTube thumbnail independently of the API session.
text, n = re.subn(r'AsyncImage\(url: video\.[a-zA-Z]+\)', 'AsyncImage(url: nil)', text)
assert n == 1 and "AsyncImage(url: video." not in text
for route in (".recommendation(post)", ".recommendation(video)", ".nearby"):
    assert "Button { openPush(" + route + ") }" in text, route
hook = '.accessibilityIdentifier("home-screen")'
assert text.count(hook) == 1
text = text.replace(hook, hook + "\n        .task { await runHomeFixture() }")
home.write_text(text + "\n" + (kit / "Home.swift.in").read_text() + "\n")

reader = app / "AlphaForYou.swift"
text = reader.read_text()
# Preserve the app's real publication and licensing checks.
assert 'preview != true && publishable != false' in text
assert 'asset.license == "nuri_generated"' in text
# Observe mounting on the real carousel. Keep selectors and original card logic intact.
header = text[text.index('ForEach(PushFilter.allCases'):text.index('accessibilityIdentifier("push-filter-')]
assert 'selectFilter(option)' in header
assert '.isSelected' in header
assert '暂时没有新的推荐' not in text
pill = '.accessibilityIdentifier("push-filter-" + option.rawValue)'
assert text.count(pill) == 1
text = text.replace(pill, pill + """
                        .onAppear {
                            if RouteFixture.isPicks {
                                _ = RouteFixture.hits("p01-filter-" + option.rawValue, add:true)
                            }
                        }""")
witness = "todayCard(item, index: index, previous: previousIDs.contains(item.id))"
assert text.count(witness) == 1
text = text.replace(witness, witness + """
                                .onAppear {
                                    if RouteFixture.isPicks {
                                        _ = RouteFixture.hits("mounted-" + userID + "-" + filter.rawValue + "-" + item.id, add:true)
                                    }
                                }""")
hub = '.accessibilityIdentifier("alpha-push-hub")'
assert text.count(hub) == 1
text = text.replace(hub, hub + "\n        .task { await runRouteFixture() }")
hook = '.accessibilityIdentifier("alpha-push-reader")'
assert text.count(hook) == 1
text = text.replace(hook, hook + "\n        .task { await runDetailFixture() }")
# Match the reader's media loader alone, including its optional edition and retry inputs.
matches = re.findall(r"^    func image\(primary: URL\?,\s*page: URL\?,\s*purpose: PushMediaPurpose"
                     r"(?:,\s*edition: PushEdition\? = nil)?(?:,\s*retryRequired: Bool = false)?"
                     r"\)\s+async -> UIImage\? \{", text, re.M)
assert len(matches) == 1, "Expected exactly one supported media loader"
media = matches[0]
assert text.count(media) == 1
arguments = "primary"
if "edition:" in media:
    arguments += ", edition: edition"
if "retryRequired:" in media:
    arguments += ", retryRequired: retryRequired"
text = text.replace(media, media + """
        if Bundle.main.bundleIdentifier == "com.ordashtech.nuri.qa.picks1187" {
            return await RouteFixture.artwork(""" + arguments + """)
        }
""")
reader.write_text(text + "\n" + (kit / "Route.swift.in").read_text() + "\n" + (kit / "Reader.swift.in").read_text() + "\n" + (kit / "Dynamic.swift.in").read_text() + "\n")

api = app / "AlphaAPI.swift"
text, replaced = re.subn(r'https://[^"]+/api"', 'https://offline.invalid/api"', api.read_text())
assert replaced == 3
api.write_text(text)
# Keep any per-user fixture state separate from the shipping app.
update = app / "AlphaUpdate.swift"
update.write_text(update.read_text().replace('static let bundleID = "com.ordashtech.nuri.beta"',
                                               f'static let bundleID = "{bundle}"'))
for file in app.glob("*.swift"):
    if file.name == "AlphaApp.swift":
        continue
    text = file.read_text()
    assert "URLSession.shared" not in text
    patched = text.replace("URLSessionConfiguration.ephemeral", "RouteFixture.configuration()")
    patched = patched.replace("URLSession(configuration: .ephemeral,",
                              "URLSession(configuration: RouteFixture.configuration(),")
    if patched != text:
        file.write_text(patched)
assert "RouteFixture.configuration()" in api.read_text()
assert "AlphaCommunity(" in home.read_text() and "AlphaChat(" in home.read_text()
assert "AlphaForYou(" in home.read_text()
assert snapshot(source) == inputs
manifest = {"bundle": bundle, "build": builds[0], "source": inputs, "files": snapshot(destination), "kit": templates}
with record.open("x") as handle:
    json.dump(manifest, handle, indent=2, sort_keys=True)
    handle.write("\n")
print("Staged", len(inputs), "input files for the offline push reader simulator")

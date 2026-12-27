"""Create an isolated simulator copy. Never operate on a connected checkout in place."""
import hashlib
import json
import plistlib
import re
import shutil
import sys
from pathlib import Path

if not __debug__:
    raise RuntimeError("Enable assertions")
kit = Path(__file__).resolve().parent
base, work = (Path(x).resolve() for x in sys.argv[1:])
assert (base / "Alpha" / "AlphaHome.swift").is_file()
for parent in (base, kit):
    assert parent != work and parent not in work.parents
work.mkdir(parents=True, exist_ok=True)
assert not any(work.iterdir()), "Choose a fresh, empty directory"
source = work / "src"
app = source / "Alpha"
project = source / "Alpha.xcodeproj"
bundle = "com.ordashtech.nuri.qa.notice1181"
assert not any(p.is_symlink() for p in (base / "Alpha").rglob("*"))
shutil.copytree(base / "Alpha", app)
shutil.copytree(base / "Alpha.xcodeproj", project, ignore=shutil.ignore_patterns(
    "xcuserdata", "project.xcworkspace", "Package.resolved"))
ui = work / "ui"
shutil.copytree(kit / "Acceptance.xcodeproj", ui / "Acceptance.xcodeproj")
shutil.copyfile(kit / "Acceptance.swift", ui / "Acceptance.swift")

def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()

def snapshot(folder):
    return {p.name: sha(p) for p in sorted(folder.glob("*.swift"))}

inputs = snapshot(base / "Alpha")
assert inputs == snapshot(app)
pbx = project / "project.pbxproj"
s = re.sub(r"/\* Begin XCRemoteSwiftPackageReference section \*/.*?/\* End XCSwiftPackageProductDependency section \*/",
           "", pbx.read_text(), flags=re.S)
s = "\n".join(line for line in s.splitlines() if not any(x in line for x in (
    "GoogleSignIn in Frameworks", "/* GoogleSignIn */", "XCRemoteSwiftPackageReference",
    "CODE_SIGN_ENTITLEMENTS", "PROVISIONING_PROFILE", "DEVELOPMENT_TEAM", "CODE_SIGN_IDENTITY")))
s = s.replace("PRODUCT_BUNDLE_IDENTIFIER = com.ordashtech.nuri.beta;", f"PRODUCT_BUNDLE_IDENTIFIER = {bundle};")
versions = re.findall(r"CURRENT_PROJECT_VERSION = ([0-9]+);", s)
assert len(versions) == 2 and len(set(versions)) == 1 and int(versions[0]) >= 1180
assert s.count(bundle) == 2 and "repositoryURL" not in s and "PBXShellScriptBuildPhase" not in s
pbx.write_text(s + "\n")
info = app / "Info.plist"
props = plistlib.loads(info.read_bytes())
for key in ("NuriAPNSEnvironment", "GIDClientID", "GIDServerClientID", "CFBundleURLTypes", "UIBackgroundModes"):
    props.pop(key, None)
info.write_bytes(plistlib.dumps(props))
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

def once(text, before, after):
    assert text.count(before) == 1, before
    return text.replace(before, after)

p = app / "AlphaAPI.swift"
s, n = re.subn(r'https://[^"]+/api"', 'https://offline.invalid/api"', p.read_text())
assert n >= 1 and 'static let baseURL = URL(string: "https://offline.invalid/api")' in s
hook = "let configuration = URLSessionConfiguration.ephemeral"
s = once(s, hook, hook + "\n        configuration.protocolClasses = [NoticeFixture.self]")
p.write_text(s + (kit / "Fixture.swift.in").read_text())
p = app / "AlphaUpdate.swift"
s = p.read_text()
assert "async -> AlphaUpdate? {" in s
p.write_text(s.replace("async -> AlphaUpdate? {", "async -> AlphaUpdate? { return nil;"))
p = app / "AlphaSession.swift"
s = once(p.read_text(), "try AlphaTokenKeychain().read() == token", "NoticeFixture.auth == token")
s = once(s, "guard let saved = try keychain.read() else { return }", """let saved = NoticeFixture.auth
            UserDefaults.standard.set(!NoticeFixture.noAI, forKey: Alpha0Style.consentKey("qa"))
            if CommandLine.arguments.contains("-fixture-permission") {
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            }""")
hook = "AlphaPush.shared.setSession(userID: identity.id, token: saved, locale: identity.language)"
s = once(s, hook, hook + """
            if NoticeFixture.noAI {
                AlphaPush.shared.receive(.notification(UUID(uuidString: NoticeFixture.uid)!))
            }""")
p.write_text("import UserNotifications\n" + s)
staged = snapshot(app)
changed = sorted(name for name in inputs if inputs[name] != staged[name])
assert changed == ["AlphaAPI.swift", "AlphaGoogleSignIn.swift", "AlphaSession.swift", "AlphaUpdate.swift"]
assert inputs == snapshot(base / "Alpha")
(work / "staged.json").write_text(json.dumps(dict(build=versions[0], bundle=bundle, isolated=changed,
                                                  original=inputs, staged=staged), indent=2))
print("Staged isolated source", versions[0], bundle, "fixture overrides", changed)

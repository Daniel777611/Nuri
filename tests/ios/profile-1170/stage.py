"""Create a separate, unsigned settings-only iOS Simulator project."""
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
bundle = "com.ordashtech.nuri.qa.profile1170"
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
             ("stage.py", "build.sh", "run.sh", "Fixture.swift.in", "Drive.swift.in", "P41qa.in", "AlphaChatQA.in", "OnboardingQA.in", "scenes.txt")}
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
cases = (kit / "scenes.txt").read_text().split()
assert len(cases) == len(set(cases)) and all(re.fullmatch("[a-zA-Z0-9]+", name) for name in cases)
(app / "AlphaApp.swift").write_text((kit / "Fixture.swift.in").read_text().replace("SUITE_CASES", ", ".join(map(json.dumps,cases))))
# The isolated target never reads a credential. Keep the account equality check.
session = app / "AlphaSession.swift"
text = session.read_text()
guard = "try AlphaTokenKeychain().read() == token"
assert text.count(guard) == 1
session.write_text(text.replace(guard, "ProfileFixture.authorization == token"))
settings = app / "AlphaSettings.swift"
text = settings.read_text()
hook = ".task(id: page) { await reload() }"
assert text.count(hook) == 1
text = text.replace(hook, hook + "\n        .task { await runProfileFixture() }")
settings.write_text(text + "\n" + (kit / "Drive.swift.in").read_text() + "\n")

friends = app / "AlphaCommunityFriends.swift"
profile = friends.read_text()
hook = ".task(id: generation) { await load() }"
assert profile.count(hook) == 1
friends.write_text(profile.replace(hook, hook + "\n        .task { await runP41Fixture() }") + "\n" + (kit / "P41qa.in").read_text() + "\n")

chat = app / "AlphaChat.swift"
text = chat.read_text()
hook = ".task { if push?.reader == nil { await model.open(aiAllowed: aiAllowed) } }"
assert text.count(hook) == 1
chat.write_text(text.replace(hook, '.task { if ProfileFixture.scenario.hasPrefix("chat") { await runMainComposerFixture() } else if push?.reader == nil { await model.open(aiAllowed: aiAllowed) } }') + "\n" + (kit / "AlphaChatQA.in").read_text())

setup = app / "AlphaOnboarding.swift"
text = setup.read_text()
hook = ".task(id: user.id) { await load() }"
assert text.count(hook)==1
text=text.replace(hook,'.task(id: user.id) { await load(); if ProfileFixture.scenario.hasPrefix("setup") { await runSetupFixture() } }')
i=text.index("    private struct OnboardingStorage {")
j=text.index("    private struct ProfileUpdate:",i)
text=text[:i]+'''    private struct OnboardingStorage {
        let owner: String
        private static var answers = [String:SavedState]()
        func read() throws -> SavedState { Self.answers[owner] ?? SavedState() }
        func save(_ state:SavedState) throws { Self.answers[owner] = state }
    }

'''+text[j:]
setup.write_text(text+"\n"+(kit/"OnboardingQA.in").read_text()+"\n")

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
    patched = text.replace("URLSessionConfiguration.ephemeral", "ProfileFixture.configuration()")
    patched = patched.replace("URLSession(configuration: .ephemeral,",
                              "URLSession(configuration: ProfileFixture.configuration(),")
    if patched != text:
        file.write_text(patched)
assert "ProfileFixture.configuration()" in api.read_text()
assert snapshot(source) == inputs
manifest = {"bundle": bundle, "source": inputs, "files": snapshot(destination), "kit": templates}
with record.open("x") as handle:
    json.dump(manifest, handle, indent=2, sort_keys=True)
    handle.write("\n")
print("Staged", len(inputs), "input files for the offline profile simulator")

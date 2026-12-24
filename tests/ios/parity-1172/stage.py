"""Create a separate, unsigned reader and child form iOS Simulator project."""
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
bundle = "com.ordashtech.nuri.qa.reader1172"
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
             ("stage.py", "build.sh", "run.sh", "Fixture.swift.in", "Reader.swift.in", "Child.swift.in")}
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
(app / "AlphaApp.swift").write_text((kit / "Fixture.swift.in").read_text())
# The isolated target never reads a credential. Keep the account equality check.
session = app / "AlphaSession.swift"
text = session.read_text()
guard = "try AlphaTokenKeychain().read() == token"
assert text.count(guard) == 1
session.write_text(text.replace(guard, "ReaderFixture.authorization == token"))
# Expose only the observer type within this test bundle for verifying attachment.
style = app / "AlphaPushStyle.swift"
original = style.read_text()
assert original.count("private final class ReaderContact:") == 1
style.write_text(original.replace("private final class ReaderContact:", "final class ReaderContact:"))

reader = app / "AlphaForYou.swift"
text = reader.read_text()
hook = "guard article == nil else { return }\n            await load()"
assert text.count(hook) == 1
text = text.replace(hook, hook + "\n            await runReaderFixture()")
# Serve neutral Lab swatches in memory. Skip the independent DNS/network loader
# for all other test art, including U4's provider-derived thumbnail URL.
media = "    func image(primary: URL?, page: URL?, purpose: PushMediaPurpose) async -> UIImage? {"
assert text.count(media) == 1
text = text.replace(media, media + """
        if ReaderFixture.scenario == "U1Lab", primary?.host == "media.offline.invalid" {
            return await ReaderFixture.labSwatch()
        }
        if Bundle.main.bundleIdentifier == "com.ordashtech.nuri.qa.reader1172" { return nil }
""")
reader.write_text(text + "\n" + (kit / "Reader.swift.in").read_text() + "\n")

settings = app / "AlphaSettings.swift"
text = settings.read_text()
hooks = [
    ('.accessibilityIdentifier("child-save-btn")', '.background(ChildQAProbe(name: "save"))'),
    ('.accessibilityIdentifier("child-more")', '.background(ChildQAProbe(name: "more"))'),
    ('childDraft.gender = .init(rawValue:$0) ?? .other }', '.background(ChildQAProbe(name: "gender"))'),
    ('.id(page)', '.background(ChildQAProbe(name: "viewport"))'),
    ('.task(id: page) { await reload() }', '\n        .task { await runChildFixture() }'),
]
for hook, extra in hooks:
    assert text.count(hook) == 1, hook
    text = text.replace(hook, hook + extra)
end = '.frame(maxWidth: .infinity, alignment: .center)\n            }\n            .id(page)'
assert text.count(end) == 1
text = text.replace(end, end.replace('\n', '.id("child-qa-end")\n', 1))
settings.write_text(text + "\n" + (kit / "Child.swift.in").read_text() + "\n")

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
    patched = text.replace("URLSessionConfiguration.ephemeral", "ReaderFixture.configuration()")
    patched = patched.replace("URLSession(configuration: .ephemeral,",
                              "URLSession(configuration: ReaderFixture.configuration(),")
    if patched != text:
        file.write_text(patched)
assert "ReaderFixture.configuration()" in api.read_text()
assert snapshot(source) == inputs
manifest = {"bundle": bundle, "source": inputs, "files": snapshot(destination), "kit": templates}
with record.open("x") as handle:
    json.dump(manifest, handle, indent=2, sort_keys=True)
    handle.write("\n")
print("Staged", len(inputs), "input files for the offline reader simulator")

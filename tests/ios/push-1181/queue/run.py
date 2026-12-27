"""Offline regression for the Alpha notification delegate and its queue."""
import subprocess
import tempfile
from pathlib import Path
import sys

here = Path(__file__).resolve().parent
root = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else here.parents[2] / "native-ios"
src = root / "Alpha"
push = (src / "AlphaPush.swift").read_text()
app = (src / "AlphaApp.swift").read_text()
routing = (src / "AlphaPushNotification.swift").read_text()

def region(text, a, b):
    start = text.index(a)
    return text[start:text.index(b, start)]

code = (here / "OpenChecks.swift.in").read_text()
for key, source in {
    "ROUTE": region(push, "enum AlphaPushRoute:", "private enum AlphaPushEnvironment:"),
    "TYPES": region(push, "    private struct Account:", "    private struct Device:"),
    "QUEUE": region(push, "    func receive(", "    func mayShowForeground("),
    "CALLBACK": app[app.index("    nonisolated func userNotificationCenter("):app.rindex("}")],
}.items():
    assert code.count("// " + key) == 1
    code = code.replace("// " + key, source)
view = region(routing, "private final class AlphaPushHost", "private struct AlphaPushDestination")
for rule in ("anchor?.window", "window.isKeyWindow", "window.windowScene?.activationState == .foregroundActive",
             "root.presentedViewController == nil", "root.transitionCoordinator == nil", "UIApplication.shared.isProtectedDataAvailable",
             "phase == .active && !showingSettings", "request.revision == push.routeRevision", "guard host.canPresent"):
    assert rule in view, rule
assert "connectedScenes" not in view
assert view.index("guard host.canPresent") < view.index("destination = push.takeRoute")
assert "try Task.checkCancellation()" in routing and "ownerCheckedNotice()" in routing
with tempfile.TemporaryDirectory() as tmp:
    swift = Path(tmp) / "OpenChecks.swift"
    out = Path(tmp) / "OpenChecks"
    swift.write_text(code)
    subprocess.run(["swiftc", "-parse-as-library", "-swift-version", "5", str(swift), "-o", str(out)], check=True)
    subprocess.run([str(out)], check=True)
print("PASS presentation source guards")

home = (src / "AlphaHome.swift").read_text()
chat = (src / "AlphaChat.swift").read_text()
assert "AlphaChat(" not in routing and ".sheet(item: $destination)" not in routing
assert "onOpenChat(sessionID.uuidString.lowercased())" in routing
assert 'guard item.id.lowercased() == route.id' in routing
assert routing.index("let detail = try await ownerCheckedNotice()") < routing.index("} else if !aiAllowed {") < routing.index("onOpenChat(sessionID.uuidString")
assert "onOpenChat: openNotificationChat" in home and ".id(notificationSessionID)" in home
assert "notificationSessionID: notificationSessionID" in home
assert "notificationSessionID = nil" in region(home,"private func returnFromChat()", "private func refreshHome()")
assert "case .chat:" in home and "onBack: returnFromChat" in home
assert "face.smiling" not in chat and "ToolbarItemGroup(placement: .keyboard)" not in chat
done = region(chat, "private var keyboardDone:", "private func composer(width:")
assert ".foregroundColor(ChatStyle.coral)" in done and "editorFocused = false" in done
assert ".background(ChatStyle.coral, in: Circle())" in chat
assert "if showDone { keyboardDone }" in chat and "if expandedEditorFocused { keyboardDone }" in chat
print("PASS ordered notice resolution, workspace routing and shared coral Done guards")

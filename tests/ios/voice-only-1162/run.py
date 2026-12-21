"""Offline checks against the selected native Alpha sources. Run on macOS with Xcode."""
from pathlib import Path
import subprocess, sys, tempfile

if not __debug__:
    raise RuntimeError("Run with assertions enabled")
here = Path(__file__).resolve().parent
src = Path(sys.argv[1]) if len(sys.argv) > 1 else here.parents[2] / "native-ios" / "Alpha"
files = {p.stem: p.read_text(encoding="utf-8") for p in src.glob("*.swift")}
settings, chat, feed, api, calls = (files["Alpha" + name] for name in
                                    ("Settings", "Chat", "ForYou", "API", "RealtimeVoice"))

def block(source, start, end):
    i = source.index(start)
    return source[i:source.index(end, i) + len(end)]

parts = {
    "MODEL": block(settings, "enum AlphaVoice:", "\n}"),
    "OFFER": block(calls, "private struct VoiceOffer:", "\n}"),
    "PREVIEW": block(api.split("func voicePreview(", 1)[1], "struct Payload:", "\n        }"),
    "NARRATION": block(api.split("func downloadNarrationPart(", 1)[1], "struct Payload:", "\n        }"),
}
program = (here / "VoiceChecks.swift.in").read_text()
for key, source in parts.items():
    program = program.replace("// @" + key + "@", source)
with tempfile.TemporaryDirectory() as temp:
    path = Path(temp) / "main.swift"
    path.write_text(program)
    subprocess.run(["xcrun", "swift", str(path)], check=True)

# Wiring checks complement the executable Swift model and serialization checks.
all_sources = "\n".join(files.values())
for obsolete in ("nuri.swiftAlpha.settings.voice", "voiceChoice", "AlphaVoice.selected(",
                 "prefersAlternateDeviceVoice", "Woman · Bright", "Man · Warm", "Man · Calm"):
    assert obsolete not in all_sources, obsolete
assert settings.count("alpha0-voice-preview-") == 1
assert "let voice = AlphaVoice.marin" in settings
assert "guard aiAllowed, !togglingOff" in settings and "api.voicePreview(voice," in settings
assert "private let preferredVoice = AlphaVoice.marin" in chat
assert "voice: preferredVoice" in chat and "voice: voice, sessionID:" in calls
assert r"&voice=\(voice.rawValue)" in chat
assert "private let preferredVoice = AlphaVoice.marin" in feed
assert "private let voice = AlphaVoice.marin" in feed
assert "self.voice == voice" in feed
assert "Payload(voice: voice, locale: locale)" in api
assert "Payload(text: text, locale: locale, voice: voice, part: part)" in api
print("PASS single voice regression")

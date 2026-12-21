"""Run the production trace on synthetic input without access to microphone or network."""
from pathlib import Path
import subprocess, sys, tempfile

if not __debug__:
    raise RuntimeError("Run with assertions enabled")
here = Path(__file__).resolve().parent
root = Path(sys.argv[1]) if len(sys.argv) > 1 else here.parents[2] / "native-ios" / "Alpha"
source = (root / "AlphaChat.swift").read_text(encoding="utf-8")
start = source.index("private struct DictationTrace {")
end = source.index("private struct DictationWaveform:", start)
tests = (here / "WaveChecks.swift.in").read_text()
with tempfile.TemporaryDirectory() as temp:
    main = Path(temp) / "main.swift"
    main.write_text(tests.replace("// @TRACE@", source[start:end]))
    subprocess.run(["xcrun", "swift", str(main)], check=True)

# Verify recorder and UI integration in the actual source, outside the standalone math test.
assert source.index("recorder.isMeteringEnabled = true") < source.index("recorder.record(forDuration:")
view = source[end:source.index("private enum ChatStyle", end)]
assert ".task(id: ObjectIdentifier(recorder))" in view
assert "while !Task.isCancelled" in view and "Task.sleep(nanoseconds: DictationTrace.interval)" in view
assert view.index("if recorder.isRecording") < view.index("recorder.updateMeters()") < view.index("recorder.averagePower(forChannel: 0)")
assert "DictationWaveform(recorder: recording)" in source[source.index("private var voiceComposer"):source.index("private var editorBlocked")]
assert "DictationWaveform(recorder: recording)" in source[source.index("private var pushComposerActions"):source.index("private var backdrop:")]
assert "endRecording(send: false)" in source and "endRecording(send: true)" in source
assert "if phase == .background { cancelRecording() }" in source
print("PASS waveform regression")

"""Run the production recovery code with synthetic, temporary storage on macOS."""
import sys, tempfile, subprocess
from pathlib import Path

if not __debug__:
    raise RuntimeError("Run with assertions enabled")
here = Path(__file__).resolve().parent
root = Path(sys.argv[1]) if len(sys.argv) > 1 else here.parents[2] / "native-ios" / "Alpha"
chat = (root / "AlphaChat.swift").read_text()
products = (root / "AlphaChatProducts.swift").read_text()

def block(text, start, end):
    pos = text.index(start)
    return text[pos:text.index(end, pos)]

parts = [
    "import CryptoKit\nimport Foundation",
    block(products, "struct AlphaProductPrivacy:", "struct AlphaProductCards:"),
    block(chat, "private struct AlphaChatMessage:", "private enum AlphaChatOutbox"),
    block(chat, "private struct AlphaRetryTurn:", "private enum AlphaChatSSE"),
]
cases = (here / "Cases.swift.in").read_text()
cases = cases.replace("// Include rows", block(chat, "    enum Row: Identifiable", "    @Published private(set) var partial"))
source = "\n".join(parts + [cases])
with tempfile.TemporaryDirectory() as folder:
    swift = Path(folder) / "Cases.swift"
    swift.write_text(source)
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(swift), "-o", "verify"], cwd=folder, check=True)
    subprocess.run(["./verify"], cwd=folder, check=True)

delivery = block(chat, "    func deliver(aiAllowed:", '    // "clear" is a write-only')
assert "defer {" in delivery and "self.pending = nil" in delivery and "retries.append(turn)" in delivery
assert "finishOnDone: independentTurns" in delivery and "if finishOnDone { return completed }" in chat
assert "turn.accepts(user:" in delivery and "activeTurn = nil" in delivery
assert "pending = turn.draft" in chat and "model.retry(turn.id)" in chat
assert "try await AlphaChatPage.recent" in block(chat, "    func recoverAnswer(", "    func retry(_ id:")
assert "AlphaChatOutbox.protectedFile(sessionID: session)" in chat
assert ".completeFileProtection" in block(chat, "private struct AlphaRetryStore", "private enum AlphaChatFailure")
print("PASS chat recovery regression")

"""Build an isolated, offline executable from the current push source and test cases."""
import argparse
import subprocess
import tempfile
from pathlib import Path


def between(text, start, stop):
    try:
        pos = text.index(start)
        end = text.index(stop, pos + len(start))
    except ValueError:
        raise SystemExit(f"Source boundaries changed. Review {start!r} through {stop!r}.")
    return text[pos:end].rstrip()


def generate(src):
    feed = (src / "AlphaForYou.swift").read_text(encoding="utf-8")
    bridge = (src / "AlphaPushIntegration.swift").read_text(encoding="utf-8")
    # Recompile the private production types in the same file as the tests.
    # The UI, model providers and network layer are deliberately left out.
    models = [
        between(bridge, "struct PushContentLink:", "struct PushFeedbackRequest:"),
        between(feed, "struct ForYouLanguage:", "private struct ForYouArticle:"),
        between(feed, "private enum ForYouRepeatMode {", "#if !NURI_PUBLIC"),
        between(feed, "private extension ForYouItem {\n    // Keep album", "@MainActor private final class ShelfStore"),
        between(feed, "private struct LabEventInfo: Sendable", "private struct LabRecallInfo: Sendable"),
    ]
    delivery_list = [between(feed, "private struct ForYouDeliveryList:", "private struct ForYouWireSection:")]
    history = [
        between(feed, "    func delivered(excluding", "    func detail(_ reference:"),
        between(feed, "    private static func stamp(_ value:", "    private static func dateOnly"),
    ]
    cases = Path(__file__).with_name("PushChecks.swift.in").read_text(encoding="utf-8")
    for marker, block in [("// INSERT_MODELS", models), ("// INSERT_LIST", delivery_list), ("// INSERT_HISTORY", history)]:
        if cases.count(marker) != 1:
            raise SystemExit(f"Expected a single {marker} marker")
        cases = cases.replace(marker, "\n\n".join(block))
    return cases


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("sources", type=Path, nargs="+",
                        help="Directory containing AlphaForYou.swift and AlphaPushIntegration.swift")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="nuri-push-") as tmp:
        work = Path(tmp)
        swift = work / "PushChecks.swift"
        exe = work / "PushChecks"
        for src in args.sources:
            print(f"Checking {src.name}", flush=True)
            swift.write_text(generate(src), encoding="utf-8")
            subprocess.run(["swiftc", "-parse-as-library", "-Onone", "-module-cache-path",
                            work / "cache", swift, "-o", exe], cwd=work, check=True)
            subprocess.run([exe], cwd=work, check=True, timeout=60)


if __name__ == "__main__":
    main()

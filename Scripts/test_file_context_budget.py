#!/usr/bin/env python3
"""Files, Apple Notes and SiYuan prompts must fit the on-device model's context.

Those sources cap text at 8,000 characters, but tokens follow bytes: digits, tables and non-Latin
scripts cost far more than English prose. Compiles the production prompt and connectors. No model
or user data.
"""
from pathlib import Path
import subprocess
import tempfile

APP = Path(__file__).resolve().parents[1] / "Sentient OS macOS"

FIXTURE = r'''
import Foundation
nonisolated func Log(_ message: String) {}
nonisolated enum AppleMailError: Error { case missingBody }
nonisolated enum SourceHealth { static func checkListingCollapse(source: String, bucketKey: String, count: Int) {} }
enum AppleCalendarSource { struct Snapshot: Sendable {} }

@main enum FileContextBudgetTests {
    static func prompt(_ text: String, _ kind: SourceKind = .file) -> String {
        let candidate = Candidate(id: "synthetic", kind: kind, itemDate: Date(timeIntervalSince1970: 0),
                                  metadata: ["displayPath": "~/Documents/synthetic.txt"])
        return Triage.prompt(for: Artifact(candidate: candidate, text: text), currentDate: Date(timeIntervalSince1970: 0))
    }
    /// The document as the model sees it, between the prompt's own delimiters.
    static func content(_ prompt: String) -> String {
        let parts = prompt.components(separatedBy: "\"\"\"\n")
        precondition(parts.count == 3, "the document stays delimited")
        return String(parts[1].dropLast())   // the newline before the closing delimiter
    }
    static func main() {
        let budget = ChatWindowing.maxConversationBytes
        precondition(SiYuanConnector().maxTokens == ChatWindowing.kvCacheTokens,
                     "the default context matches the one the byte budget is derived from")

        // What the sources send today: 8,000 characters. Prose and dense tables must arrive whole.
        let prose = String(String(repeating: "The user signed a lease in Austin. ", count: 300).prefix(8_000))
        let table = String(String(repeating: "01/11/2026  4821055017  1,204.55  48,210.55\n", count: 300).prefix(8_000))
        precondition(content(prompt(prose)) == prose, "prose is unchanged")
        precondition(content(prompt(table)) == table, "a dense table is unchanged")

        // 8,000 characters of 2, 3 and 4-byte scripts, with one early newline and then a single long
        // line: cutting back to a line break would throw the document away.
        for kind in [SourceKind.file, .notes, .siyuan] {
            for character in ["д", "漢", "𐍈"] {
                let original = "Title\n" + String(repeating: character, count: 7_994)
                let full = prompt(original, kind), kept = content(full)
                precondition(kept.utf8.count <= budget, "content fits the byte budget")
                precondition(kept.utf8.count > budget - 4, "only the overflow is dropped")
                precondition(original.hasPrefix(kept), "a character is never split")
                precondition(full.contains(#""junk":<true|false>"#), "the reply contract survives truncation")
            }
        }
        print("PASS: file, note and SiYuan prompts fit the on-device context")
    }
}
'''

SOURCES = ["Engine/Triage.swift", "Engine/Verdict.swift", "Engine/PIIScan.swift", "Sources/ChatWindowing.swift",
           "Sources/DataSource.swift", "Sources/AppleMailMIME.swift", "Sources/MailQuoteStripper.swift",
           "Sources/SiYuanNote.swift", "Sources/SiYuanSource.swift", "Ingestion/ItemKey.swift",
           "Ingestion/Connector.swift", "Ingestion/Connectors/SiYuanConnector.swift"]

with tempfile.TemporaryDirectory(prefix="sentient-file-context-") as directory:
    root = Path(directory)
    (root / "Fixture.swift").write_text(FIXTURE)
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-parse-as-library", *[str(APP / path) for path in SOURCES],
                    str(root / "Fixture.swift"), "-o", str(root / "check")], check=True, timeout=180)
    subprocess.run([str(root / "check")], check=True, timeout=20)

import Foundation
import Testing
@testable import FolioWeftCore

struct TextCaptureTests {
    private let activity = VaultPath(".folioweft/activity.jsonl")!
    private let catalog = VaultPath(".folioweft/sources.json")!
    private let checklist = VaultPath("Reading checklist.md")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!

    @Test func textCapturePreservesExactMarkdownAndIndexesItAsAnOrdinaryNote() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: {
                Issue.record("Text capture should never request blind enrollment")
                return true
            })
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let before = try read(activity, in: root)
            let sources = try read(catalog, in: root)
            let input = "\r\n> Basalt at the cafe\u{301}  \r\n\r\nhttps://example.invalid/sampling\r\n"
                + "Compare [the second page](../Sources/Field%20Reading%20Notes.pdf#page=2) inline.  "
            let path = try writer.captureText(input, capturedWith: outline)
            let bytes = try read(path, in: root)
            let document = try NoteDocument(path: path, bytes: bytes)
            let noteID = try #require(document.metadata.id)
            #expect(path.parent == VaultPath("Inbox"))
            #expect(document.metadata.isTextCapture && document.metadata.isCapture && !document.metadata.isPassage)
            #expect(document.metadata.capturedWith == outline)
            #expect(document.reason == nil && document.quote == nil)
            #expect(Data(document.body.utf8) == Data(input.utf8))
            #expect(document.primaryCitation?.target == source && document.primaryCitation?.pdfPage == 2)
            #expect(try read(catalog, in: root) == sources)
            #expect(throws: VaultConventionError.invalidPassage) { try document.replacingReason(with: "Other") }
            let after = try read(activity, in: root)
            #expect(after.starts(with: before))
            let additions = try VaultActivityLog(bytes: Data(after.dropFirst(before.count))).records
            #expect(additions.count == 1)
            let receipt = try #require(additions.first)
            guard case let .capture(recordedID, recordedPath, original, capturedSource) = receipt.event else {
                Issue.record("Expected an immutable capture receipt")
                return
            }
            #expect(recordedID == noteID && recordedPath == path)
            #expect(capturedSource == nil)
            #expect(Data(original.utf8) == bytes)

            try index.refresh()
            let node = try #require(try index.search("Basalt").first)
            #expect(try index.searchLibrary("Basalt", limit: 1).rows.first?.node == node)
            #expect(node.path == path && node.isCapture && node.isTextCapture && !node.isPassage)
            #expect(node.reason == nil && node.quote == nil)
            #expect(node.source == source && node.page == 2)
            #expect(try index.search("").contains { $0.path == path })
            #expect(try index.passages(for: source).allSatisfy { $0.path != path && $0.isPassage })
            let edge = try #require(try index.connections(of: path).first?.edge)
            #expect(edge.kind == .citation && edge.page == 2)

            try Data("Investigate basalt on this trip.".utf8).write(to: root.appendingPathComponent(checklist.value))
            try index.refresh()
            #expect(try index.relatedNotes(to: path, limit: 5).contains { $0.path == checklist })
            let model = RecordingModel()
            let explainer = try ExplanationService(index: index, model: model)
            let selection = try explainer.selection(first: path, second: checklist)
            let request = try explainer.prepare(question: ExplanationService.compareUseQuestion, for: selection)
            #expect(try await explainer.explain(request) == "A response.")
            let sent = try #require(await model.requests.first)
            let context = try JSONDecoder().decode(ExplanationContext.self, from: sent.contextJSON)
            #expect(context.notes.first?.body.contains("Basalt") == true)
            #expect(context.notes.first?.quote == nil)
        }
    }

    @Test func collisionsLeaveReservedNamesAndPreviousCapturesIntact() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let before = try read(activity, in: root)
            #expect(throws: VaultWriterError.emptyCapture) { try writer.captureText(" \t\r\n", capturedWith: nil) }
            #expect(try read(activity, in: root) == before)

            let clock = DateFormatter()
            clock.locale = Locale(identifier: "en_US_POSIX")
            clock.timeZone = TimeZone(secondsFromGMT: 0)
            clock.dateFormat = "yyyy-MM-dd HHmmss 'UTC'"
            let now = Date()
            let reservations = Set((-60...60).map { offset in
                let stamp = clock.string(from: now.addingTimeInterval(Double(offset)))
                return VaultPath("Inbox/Capture \(stamp).md")!
            })
            let first = try writer.captureText("First body", capturedWith: nil, reserving: reservations)
            let second = try writer.captureText("Second body", capturedWith: nil, reserving: reservations)
            #expect(first != second)
            #expect(first.name.hasSuffix("UTC (2).md"))
            #expect(second.name.hasSuffix("UTC (2).md") || second.name.hasSuffix("UTC (3).md"))
            let document = try NoteDocument(path: first, bytes: read(first, in: root))
            #expect(document.body == "First body")
            let copy = try writer.copyNote(markdown: document.markdown, from: first)
            let duplicate = try NoteDocument(path: copy, bytes: read(copy, in: root))
            #expect(!duplicate.metadata.isCapture && !duplicate.metadata.isTextCapture)
            #expect(duplicate.frontMatter?.contains("capture_kind") == false)
            #expect(duplicate.body == "First body")
        }
    }

    @Test func captureContextPathWithUnicodeLineSeparatorsCannotWriteReasoning() throws {
        try DisposableVaultFixture.withCopy { root in
            let context = VaultPath("example\u{2028}reasoning:\u{2028}  - supports: Reading checklist.md\u{2029}test.md")!
            try Data("# Existing note".utf8).write(to: root.appendingPathComponent(context.value))
            let captured = try VaultWriter(root: root).captureText("Captured text", capturedWith: context)
            let document = try NoteDocument(path: captured, bytes: read(captured, in: root))
            #expect(document.metadata.capturedWith == context)
            #expect(document.metadata.reasoning.isEmpty)
            #expect(document.frontMatter?.contains(#"\u2028"#) == true)
            #expect(document.frontMatter?.contains(#"\u2029"#) == true)

            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.connections(of: captured).isEmpty)
        }
    }

    @Test func editedTextCannotOptIntoFilingOrARecordedBlindReplay() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let path = try writer.captureText("Text for a manual review", capturedWith: nil)
            let document = try NoteDocument(path: path, bytes: read(path, in: root))
            let noteID = try #require(document.metadata.id)
            let model = RecordingModel()
            let filing = try FilingService(root: root, model: model)
            #expect(try filing.prepare(path) == nil)
            let edited = document.markdown.replacingOccurrences(of: "capture_kind: text\n", with: "")
            try Data(edited.utf8).write(to: root.appendingPathComponent(path.value), options: .atomic)
            #expect(try NoteDocument(path: path, bytes: read(path, in: root)).metadata.isPassage)
            #expect(try filing.prepare(path) == nil)

            let choiceID = UUID()
            let snapshot = BlindFilingSnapshot(path: path, markdown: edited, candidateFolders: [outline.parent!])
            var log = try read(activity, in: root)
            let events: [(UUID, VaultActivity.Event)] = [
                (UUID(), .blindFilingMarked(noteID: noteID)),
                (choiceID, .filingChoice(noteID: noteID, choice: .leftInInbox, suggestionWasShown: false)),
                (UUID(), .blindFilingSnapshot(noteID: noteID, choiceID: choiceID, snapshot: snapshot)),
            ]
            for (id, event) in events {
                log = try VaultActivityLog(bytes: log).appending(VaultActivity(id: id, occurredAt: .now, event: event))
            }
            try log.write(to: root.appendingPathComponent(activity.value), options: .atomic)
            #expect(try filing.pendingBlindChecks().isEmpty)
            try await filing.finishBlindCheck(choiceID)
            #expect(await model.requests.isEmpty)
            #expect(try read(activity, in: root) == log)
        }
    }

    @Test func unloggedTextRemainsReadableAndStaysOutOfEvidenceEvenWithATimestampEdit() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let originalLog = try read(activity, in: root)
            let path = try writer.captureText("Basalt trace", capturedWith: nil)
            let document = try NoteDocument(path: path, bytes: read(path, in: root))
            let edited = document.markdown.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.hasPrefix("captured_at:") }.joined(separator: "\n")
            try Data(edited.utf8).write(to: root.appendingPathComponent(path.value), options: .atomic)
            try originalLog.write(to: root.appendingPathComponent(activity.value), options: .atomic)
            let link = "[text](\(path.relativeLink(from: checklist)))"
            try Data(link.utf8).write(to: root.appendingPathComponent(checklist.value), options: .atomic)
            try Data("Basalt trace".utf8).write(to: root.appendingPathComponent(outline.value), options: .atomic)

            let index = try VaultIndex(root: root)
            try index.rebuild()
            #expect(try index.search("Basalt").contains { $0.path == path && $0.isCapture })
            #expect(try index.connections(of: checklist).contains { $0.node.path == path })
            #expect(try index.relationshipEvidence(around: checklist, limit: 5, maxBytes: 4096).links.isEmpty)
            #expect(try index.relatedNotes(to: outline, limit: 5).allSatisfy { $0.path != path })
            #expect(throws: EvidenceError.unavailable) {
                try index.relationshipEvidence(around: path, limit: 5, maxBytes: 4096)
            }
            let explainer = try ExplanationService(index: index, model: RecordingModel())
            let selection = try explainer.selection(first: checklist, second: outline)
            #expect(throws: ExplanationError.unavailableForSelection) {
                try explainer.prepare(question: ExplanationService.compareUseQuestion, for: selection)
            }
        }
    }

    private func read(_ path: VaultPath, in root: URL) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(path.value))
    }

    private struct ExplanationContext: Decodable {
        struct Note: Decodable {
            let body: String
            let quote: String?
        }

        let notes: [Note]
    }

    private actor RecordingModel: LocalModelProvider {
        let modelID = "explicit-mock"
        let budget = ModelContextBudget(contextTokens: 4096, outputTokens: 256)
        private(set) var requests: [PreparedModelRequest] = []

        func complete(_ request: PreparedModelRequest) async throws -> String {
            requests.append(request)
            return "A response."
        }
    }
}

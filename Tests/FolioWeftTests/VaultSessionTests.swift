import AppKit
import Foundation
@testable import FolioWeftCore
import PDFKit
import Testing
@testable import FolioWeft

@MainActor
struct VaultSessionTests {
    private let checklist = VaultPath("Reading checklist.md")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!
    private let talk = VaultPath("Inbox/A recognizable observation.md")!
    private let methods = VaultPath("Thesis/Methods")!
    private let pdf = VaultPath("Sources/Field Reading Notes.pdf")!

    /// In a full run these tests wait up to ten seconds for their turn on the main thread. Each loop ends as soon as it can.
    private static var patience: ContinuousClock.Instant { .now.advanced(by: .seconds(60)) }

    private func withVault(model: (any LocalModelProvider)? = nil, _ use: (VaultSession) async throws -> Void) async throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/Reading Vault", isDirectory: true)
        let manager = FileManager.default
        let vault = manager.temporaryDirectory.appendingPathComponent("WorkspaceTests-\(UUID().uuidString)")
        try manager.copyItem(at: fixture, to: vault)
        defer { try? manager.removeItem(at: vault) }
        try Data().write(to: vault.appendingPathComponent(".folioweft/disposable"))
        let session = try await VaultSession.open(root: vault, model: model)
        #expect(session.activeTabPath == checklist)
        try await use(session)
    }

    private func node(_ path: VaultPath, in session: VaultSession) throws -> IndexedNode {
        try #require(session.graph.nodes.first { $0.path == path })
    }

    @Test func discoveryRequiresASavedBridgeEvenInQuickEdit() async throws {
        try await withVault { session in
            let bridge = VaultPath("Survey.md")!
            let saved = "Bathymetry [Outline](Projects/Talk/Opening%20outline.md)"
            try Data(saved.utf8).write(to: session.root.appendingPathComponent(bridge.value))
            await session.refresh()
            let first = try await session.discover(.words("bathymetry"), for: checklist)
            let chosen = try #require(first.evidence.matches.first)
            #expect(chosen.path == bridge)
            let result = try await session.discover(.links(chosen), for: checklist)
            #expect(result.evidence.matches.first?.witness?.edge.to == outline)
            let tab = try #require(session.tabForQuickEdit(bridge))
            session.edit("Unsaved replacement", at: bridge, tab: tab)
            do {
                _ = try await session.discover(.links(chosen), for: checklist)
                Issue.record("Followed a link from an unsaved intermediary.")
            } catch let error as EvidenceError {
                #expect(error == .stale)
            }
            #expect(session.activeTabPath == checklist && session.isDirty(bridge))
        }
    }

    @Test func aConceptSearchLinkUsesTheRealTabHistoryAndRejectsADirtyDefinition() async throws {
        try await withVault { session in
            let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Examples/Concepts")
            for name in ["Idea.md", "Fieldwork"] {
                try FileManager.default.copyItem(at: fixture.appendingPathComponent(name),
                                                 to: session.root.appendingPathComponent(name))
            }
            await session.refresh()
            let idea = VaultPath("Idea.md")!
            try #require(session.open(try node(idea, in: session)))
            let tab = try #require(session.tabID(for: idea))
            let saved = session.editorText
            let choices = try await session.conceptChoices(for: idea, focus: nil)
            let cue = try #require(choices.cues.first)
            let result = try await session.compareSearches(for: idea, focus: nil, input: .concept(cue), mode: .combined)
            let match = try #require(result.alternative.evidence.matches.first)
            #expect(match.path == VaultPath("Fieldwork/Polarity.md"))

            _ = NSApplication.shared
            let host = MarkdownEditorHost()
            let connection = MarkdownEditorConnection()
            defer { host.releaseEditor() }
            @MainActor func display() {
                host.display(MarkdownEditor(id: tab, path: idea, text: session.editorText, sourceMode: true,
                    focus: nil, textChanged: { session.edit($0, at: idea, tab: tab) }, follow: { _ in },
                    connection: connection, isCurrent: { session.editorText.utf8.elementsEqual($0.utf8) }))
            }
            display()
            #expect(connection.addLink(to: match, in: session)?.tabID == tab)
            let linked = saved + "\n[Polarity](Fieldwork/Polarity.md)\n"
            #expect(session.editorText == linked && session.isDirty(idea))
            display()
            #expect(connection.performHistory(.undo, tabID: tab))
            #expect(session.editorText == saved && !session.isDirty(idea))
            display()
            #expect(connection.performHistory(.redo, tabID: tab))
            #expect(session.editorText == linked && session.isDirty(idea))
            display()
            #expect(connection.performHistory(.undo, tabID: tab))
            #expect(try Data(contentsOf: session.root.appendingPathComponent(idea.value)) == Data(saved.utf8))

            try #require(session.open(try node(cue.source.path, in: session)))
            session.editorText += "\nUnsaved definition change"
            session.selectTab(idea)
            #expect(!session.openMatch(match))
            #expect(connection.addLink(to: match, in: session) == nil)
            #expect(session.editorText == saved)
            do {
                _ = try await session.compareSearches(for: idea, focus: nil, input: .concept(cue), mode: .combined)
                Issue.record("Ran a query using an unsaved term definition")
            } catch EvidenceError.stale {}
        }
    }

    private struct FilingReply: LocalModelProvider {
        let modelID = "synthetic-filing"
        let budget = ModelContextBudget(contextTokens: 4096)
        let result: Result<String, LocalModelError>
        func complete(_ request: PreparedModelRequest) async throws -> String { try result.get() }
    }

    /// Simulate a provider that returns a valid reply even after cancellation.
    private actor PausedFilingModel: LocalModelProvider {
        let modelID = "synthetic-paused"
        let budget = ModelContextBudget(contextTokens: 4096)
        private(set) var requests = [PreparedModelRequest]()
        private var reply: CheckedContinuation<Void, Never>?
        private var released = false

        func complete(_ request: PreparedModelRequest) async throws -> String {
            requests.append(request)
            if !released { await withCheckedContinuation { reply = $0 } }
            return #"{"folder":null}"#
        }

        func release() {
            released = true
            reply?.resume()
            reply = nil
        }
    }

    @Test(arguments: [false, true])
    func movedCaptureReviewSurvivesSavingAndLateResultsStopAtVaultExit(close: Bool) async throws {
        let model = PausedFilingModel()
        try await withVault(model: model) { session in
            defer { session.stopRefreshing() }
            #expect(!session.filing.sampleBlindChecks)
            let writer = try VaultWriter(root: session.root, chooseBlind: { true })
            let path = try writer.capture(source: pdf, page: 1, quote: "Frozen observation", reason: "", capturedWith: nil)
            let moved = VaultPath("Projects/Outside.md")!
            try FileManager.default.moveItem(at: session.root.appendingPathComponent(path.value),
                                             to: session.root.appendingPathComponent(moved.value))
            await session.refresh()
            try #require(session.open(try node(moved, in: session)))
            await session.filing.preparation?.value
            #expect(session.filing.review?.path == moved && session.canFileActiveNote)
            #expect(!session.filing.hasSuggestionRequest && session.filing.advice == nil)
            #expect(await model.requests.isEmpty)
            session.chooseFiling(.leaveInInbox)
            #expect(session.activeTabPath == VaultPath("Inbox/Outside.md"))
            #expect(session.leftInInbox == session.activeTabPath && session.error == nil)
            let (choice, task) = try #require(session.filing.checkingChoices.first)
            let deadline = Self.patience
            while await model.requests.isEmpty && .now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await model.requests.count == 1)
            session.selectTab(checklist)
            session.editorText += "\nSaved during inference."
            #expect(session.saveEditor())
            let log = session.root.appendingPathComponent(".folioweft/activity.jsonl")
            let before = try Data(contentsOf: log)
            if close { session.stopRefreshing() }
            await model.release()
            await task.value
            let after = try Data(contentsOf: log)
            #expect((before == after) == close)
            #expect(task.isCancelled == close)
            #expect(session.error == nil)
            #expect(try String(contentsOf: session.root.appendingPathComponent(checklist.value),
                               encoding: .utf8).hasSuffix("Saved during inference."))
            let pending = try VaultActivityLog(bytes: after).pendingBlindSnapshots().map(\.choiceID)
            #expect(pending == (close ? [choice] : []))
            if close {
                let reopened = try await VaultSession.open(root: session.root, model: model)
                defer { reopened.stopRefreshing() }
                await reopened.filing.checkingChoices[choice]?.value
                #expect(try VaultActivityLog(bytes: Data(contentsOf: log)).pendingBlindSnapshots().isEmpty)
                #expect(await model.requests.count == 2)
            }
            let results = try VaultActivityLog(bytes: Data(contentsOf: log)).records.filter { record in
                if case .blindFilingResult(let id, _, _, _) = record.event { return id == choice }
                return false
            }
            #expect(results.count == 1)
        }
    }

    /// The log records what the owner has seen. Typing a letter and taking it back changes nothing about that.
    @Test(arguments: [true, false])
    func aSeenSuggestionStaysOnRecordAfterAnUndoneEdit(undone: Bool) async throws {
        try await withVault(model: FilingReply(result: .success(#"{"folder":"Thesis/Methods"}"#))) { session in
            try #require(session.openSearchResult(try #require(session.graph.node(at: talk))))
            let deadline = Self.patience
            while session.filing.advice == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let advice = try #require(session.filing.advice)
            session.filing.markAdviceVisible(reviewID: advice.reviewID)
            let text = session.editorText
            session.editorText = text + "x"
            #expect(session.filing.advice == nil)
            if undone { session.editorText = text } else { try #require(session.saveEditor()) }
            await session.filing.preparation?.value
            // The next suggestion has not been seen yet.
            try #require(session.filing.review != nil)
            session.chooseFiling(.folder(methods))
            #expect(session.error == nil)
            let log = try String(contentsOf: session.root.appendingPathComponent(".folioweft/activity.jsonl"), encoding: .utf8)
            let choice = try #require(log.split(separator: "\n").last { $0.contains("filingChoice") })
            #expect(choice.contains(#""suggestionWasShown":\#(undone)"#))
            #expect(choice.contains(#""suggestion":{"destination":{"folder":{"_0":"Thesis/Methods"}}"#) == undone)
            #expect(choice.contains("accepted") == undone)
        }
    }

    /// Looking through the Inbox first and deciding afterwards is an ordinary way to work.
    @Test func aSeenSuggestionStaysOnRecordAfterLookingAtAnotherNote() async throws {
        let window = VaultPath("Inbox/The sampling window.md")!
        try await withVault(model: FilingReply(result: .success(#"{"folder":"Thesis/Methods"}"#))) { session in
            // Back on the first note, the owner decides before the panel shows the answer again.
            for (path, isSeen) in [(talk, true), (window, true), (talk, false)] {
                try #require(session.openSearchResult(try #require(session.graph.node(at: path))))
                let deadline = Self.patience
                while session.filing.advice == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
                let advice = try #require(session.filing.advice)
                if isSeen { session.filing.markAdviceVisible(reviewID: advice.reviewID) }
            }
            session.chooseFiling(.leaveInInbox)
            #expect(session.error == nil)
            let records = try VaultActivityLog(bytes: Data(contentsOf: session.root.appending(path: ".folioweft/activity.jsonl"))).records
            guard case .filingChoice(_, .leftInInbox, true, let shown?) = records.last?.event else {
                Issue.record("The suggestion was forgotten")
                return
            }
            #expect(shown == .init(destination: .folder(methods), modelID: "synthetic-filing"))
        }
    }

    @Test func aFailedFilingReplyIsDistinctFromAnExplicitInboxSuggestion() async throws {
        try await withVault { session in
            let index = try VaultIndex(root: session.root)
            let log = session.root.appendingPathComponent(".folioweft/activity.jsonl")
            let before = try Data(contentsOf: log)
            let note = try NoteDocument(path: talk, bytes: Data(contentsOf: session.root.appendingPathComponent(talk.value)))
            let cases: [(Result<String, LocalModelError>, FilingIssue?)] = [
                (.failure(.unavailable), .modelUnavailable),
                (.failure(.invalidResponse), .unreadableAnswer),
                (.failure(.answerCutOff), .outOfRoom),
                (.success(#"{"folder":"Unknown"}"#), .unknownFolder("Unknown")),
                (.success(#"{"folder":null}"#), nil)
            ]
            for (reply, issue) in cases {
                let filing = try FilingSession(index: index, model: FilingReply(result: reply), publisher: WorkspacePublication())
                filing.expectSuggestion(for: note)
                filing.prepare(note) { Issue.record($0) }
                let deadline = Self.patience
                while !filing.hasSuggestionRequest && .now < deadline {
                    try await Task.sleep(for: .milliseconds(5))
                }
                try #require(filing.hasSuggestionRequest)
                #expect(filing.suggestionIssue == issue)
                #expect(filing.advice?.suggestion == (issue == nil ? .leaveInInbox : nil))
                filing.prepare(note) { Issue.record($0) }
                await filing.preparation?.value
                #expect(!filing.hasSuggestionRequest)
                #expect(filing.suggestionIssue == nil)
                #expect(filing.advice == nil)
            }
            #expect(try Data(contentsOf: log) == before)
        }
    }

    /// Each of these withdraws the review that waits for the answer. The reason has to reach the next one.
    @Test(arguments: ["a folder", "the note", "the PDF", "typed and taken back", "a blind check", "nothing"])
    func aChangeDuringTheAnswerIsNamed(change: String) async throws {
        let model = PausedFilingModel()
        try await withVault(model: model) { session in
            defer { session.stopRefreshing() }
            try #require(session.open(try node(talk, in: session)))
            let deadline = Self.patience
            while await model.requests.isEmpty && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(await model.requests.count == 1)
            #expect(session.filing.suggestionIssue == nil)

            let file = session.root.appending(path: (change == "the PDF" ? pdf : talk).value)
            switch change {
            case "a folder":
                try FileManager.default.createDirectory(at: session.root.appending(path: "Reading group"), withIntermediateDirectories: false)
            case "the note", "the PDF":
                try (Data(contentsOf: file) + Data("\n% Changed elsewhere\n".utf8)).write(to: file, options: .atomic)
            case "typed and taken back":
                let text = session.editorText
                session.editorText = text + "x"
                #expect(session.filing.suggestionIssue == nil)
                session.editorText = text
            case "a blind check":
                let log = session.root.appending(path: ".folioweft/activity.jsonl")
                let id = try #require(session.activeNote?.metadata.id)
                try VaultActivityLog(bytes: Data(contentsOf: log))
                    .appending(VaultActivity(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: id)))
                    .write(to: log, options: .atomic)
            default: break
            }
            await session.refresh()
            await session.filing.preparation?.value
            await model.release()
            let isChange = !["a blind check", "nothing"].contains(change)
            if change == "nothing" {
                while session.filing.advice == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            }
            #expect(session.filing.suggestionIssue == (isChange ? .changed : nil))
            #expect((session.filing.advice != nil) == (change == "nothing"))
            guard isChange else { return }

            // The sentence stays until there is something newer to say, and the note can be filed.
            await session.refresh()
            #expect(session.filing.suggestionIssue == .changed && session.canFileActiveNote)
            session.selectTab(checklist)
            #expect(session.filing.suggestionIssue == nil)
            session.selectTab(talk)
            while session.filing.advice == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(session.filing.advice?.suggestion == .leaveInInbox && session.filing.suggestionIssue == nil)
            session.chooseFiling(.leaveInInbox)
            await session.filing.preparation?.value
            #expect(session.error == nil && session.filing.suggestionIssue == nil)
        }
    }

    private func mark(_ note: VaultPath, asBlindIn root: URL) throws {
        let log = root.appending(path: ".folioweft/activity.jsonl")
        let id = try #require(NoteDocument(path: note, bytes: Data(contentsOf: root.appending(path: note.value))).metadata.id)
        try VaultActivityLog(bytes: Data(contentsOf: log))
            .appending(VaultActivity(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: id)))
            .write(to: log, options: .atomic)
    }

    /// Asked once about the note in front. Refreshing again neither loses the answer nor asks a second time.
    private func expectOneRequest(_ model: PausedFilingModel, in session: VaultSession) async throws {
        let deadline = Self.patience
        while session.filing.advice == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        for _ in 0..<2 {
            await session.refresh()
            await session.filing.preparation?.value
        }
        let requests = await model.requests, note = try #require(session.activeNote)
        #expect(requests.count == 1 && session.error == nil && session.canFileActiveNote)
        #expect(requests.first?.requestJSON == session.filing.advice?.request.requestJSON)
        #expect(String(decoding: requests.first?.requestJSON ?? Data(), as: UTF8.self).contains(try #require(note.quote)))
        #expect(session.filing.advice?.suggestion == .leaveInInbox && session.filing.suggestionIssue == nil)
    }

    private func expectNoRequest(_ model: PausedFilingModel, in session: VaultSession) async throws {
        for _ in 0..<2 {
            await session.refresh()
            await session.filing.preparation?.value
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await model.requests.isEmpty)
        #expect(session.error == nil && session.canFileActiveNote)
        #expect(session.filing.advice == nil && session.filing.suggestionIssue == nil && !session.filing.hasSuggestionRequest)
    }

    /// One click can bring the app to the front, which refreshes the vault, and open a note.
    @Test(arguments: ["nothing", "a refresh", "typed and taken back"], [false, true])
    func aNoteIsAskedAboutOnceWhateverInterruptsItsOpening(interruption: String, blind: Bool) async throws {
        let model = PausedFilingModel()
        await model.release()
        try await withVault(model: model) { session in
            defer { session.stopRefreshing() }
            if blind { try mark(talk, asBlindIn: session.root) }
            await session.refresh()
            try #require(session.open(try node(talk, in: session)))
            // The preparation can't have started. Typing withdraws it for certain.
            try #require(session.filing.preparation != nil && session.filing.review == nil)
            if interruption == "a refresh" { await session.refresh() }
            if interruption == "typed and taken back" {
                let text = session.editorText
                session.editorText = text + "x"
                try #require(session.filing.preparation == nil)
                session.editorText = text
            }
            if blind { try await expectNoRequest(model, in: session) } else { try await expectOneRequest(model, in: session) }
        }
    }

    /// The app comes to the front, and refreshes, right after it has opened the vault.
    @Test(arguments: [false, true])
    func theNoteOpenAtStartIsAskedAboutOnce(blind: Bool) async throws {
        try await withWorkspaceCopy { vault in
            if blind { try mark(talk, asBlindIn: vault.root) }
            let first = try await vault.open()
            try #require(first.open(try node(talk, in: first)))
            first.finishWorkspace()
            first.stopRefreshing()

            let model = PausedFilingModel()
            await model.release()
            let session = try await vault.open(model: model)
            defer { session.stopRefreshing() }
            await session.refresh()
            #expect(session.activeTabPath == talk && session.navigationTarget(.back) == nil)
            if blind { try await expectNoRequest(model, in: session) } else { try await expectOneRequest(model, in: session) }
        }
    }

    /// Nothing is asked while the PDF can't be read. Once it can, the sentence goes and the model is asked,
    /// unless the owner has decided or left the note. Uses opens it again without a request.
    @Test(arguments: ["still open", "decided", "left and back through Uses"])
    func aReadablePDFBringsTheSuggestion(meanwhile: String) async throws {
        let model = PausedFilingModel()
        await model.release()
        try await withVault(model: model) { session in
            defer { session.stopRefreshing() }
            let file = session.root.appending(path: pdf.value).path
            func allowReading(_ allowed: Bool) throws {
                try FileManager.default.setAttributes([.posixPermissions: allowed ? 0o644 : 0], ofItemAtPath: file)
            }
            defer { try? allowReading(true) }
            let digest = SourceObservation.digest(of: try Data(contentsOf: session.root.appending(path: pdf.value)))
            try allowReading(false)
            try #require(session.open(try node(talk, in: session)))
            await session.filing.preparation?.value
            #expect(session.filing.suggestionIssue == .unreadableSource)
            // Nothing has been repaired yet, so the sentence stays.
            await session.refresh()
            await session.filing.preparation?.value
            #expect(session.filing.suggestionIssue == .unreadableSource)
            session.error = nil

            if meanwhile == "decided" {
                session.chooseFiling(.leaveInInbox)
                #expect(session.leftInInbox == talk)
                // The reader says that it can't show the PDF. The choice is saved all the same.
                session.error = nil
            }
            try allowReading(true)
            if meanwhile == "left and back through Uses" {
                for note in [try node(VaultPath("Inbox/The sampling window.md")!, in: session), try node(talk, in: session)] {
                    try session.showReviewedPlace(ReviewedPlace(note: note.path, revision: note.revision, place: nil,
                                                                pdf: pdf, page: 1, digest: digest))
                    await session.refresh()
                }
            }
            await session.refresh()
            #expect(session.activeTabPath == talk)
            if meanwhile == "still open" { try await expectOneRequest(model, in: session) } else { try await expectNoRequest(model, in: session) }
        }
    }

    @Test(arguments: [false, true])
    func undoingAFilingDoesNotAskOnItsOwn(revisited: Bool) async throws {
        let model = PausedFilingModel()
        await model.release()
        try await withVault(model: model) { session in
            defer { session.stopRefreshing() }
            try #require(session.open(try node(talk, in: session)))
            try await expectOneRequest(model, in: session)
            session.chooseFiling(.folder(methods))
            let filed = try #require(session.activeTabPath)
            try #require(filed.parent == methods)
            if revisited {
                session.selectTab(checklist)
                session.selectTab(filed)
            }
            session.undoMove(try #require(session.recentActivity.first { if case .move = $0.event { true } else { false } }))
            #expect(session.activeTabPath == talk)
            await session.refresh()
            await session.filing.preparation?.value
            try await Task.sleep(for: .milliseconds(300))
            #expect(await model.requests.count == 1 && session.filing.review != nil && session.error == nil)
            session.selectTab(checklist)
            session.selectTab(talk)
            let deadline = Self.patience
            while session.filing.advice == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(await model.requests.count == 2)
        }
    }

    /// The index doesn't know a passage yet when it opens. Going to another note and back before that changes nothing.
    @Test(arguments: [false, true], [false, true])
    func aCapturedPassageIsAskedAboutOnceItIsIndexed(reopened: Bool, blind: Bool) async throws {
        let model = PausedFilingModel()
        await model.release()
        try await withVault(model: model) { session in
            defer { session.stopRefreshing() }
            try #require(session.open(try node(pdf, in: session), page: 2))
            let page = try #require(session.reader.document?.page(at: 1))
            let log = session.root.appending(path: ".folioweft/activity.jsonl")
            var isMarked = false
            // About one passage in five is drawn. The draw is real, so capture until it hits one.
            session.filing.sampleBlindChecks = blind
            for _ in 0..<200 where isMarked == false {
                session.capture(selection: page.selection(for: NSRange(location: 20, length: 12)))
                if case .blindFilingMarked = try VaultActivityLog(bytes: Data(contentsOf: log)).records.last?.event { isMarked = true }
                if !blind { break }
            }
            try #require(isMarked == blind)
            let passage = try #require(session.activeTabPath)
            try #require(passage.isInInbox && session.filing.preparation == nil)
            if reopened {
                session.selectTab(checklist)
                session.selectTab(passage)
                try #require(session.filing.preparation == nil)
            }
            // The app indexes the passage by itself. Nobody has to refresh.
            let deadline = Self.patience
            while session.filing.review == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(session.activeTabPath == passage && session.filing.review?.path == passage)
            if blind { try await expectNoRequest(model, in: session) } else { try await expectOneRequest(model, in: session) }
        }
    }

    /// Someone who reads on and saves the next passage at once is asked about the last one only.
    @Test func capturesInQuickSuccessionSendOneRequest() async throws {
        let model = PausedFilingModel()
        await model.release()
        try await withVault(model: model) { session in
            defer { session.stopRefreshing() }
            try #require(session.open(try node(pdf, in: session), page: 2))
            let page = try #require(session.reader.document?.page(at: 1))
            for start in [0, 20, 40] { session.capture(selection: page.selection(for: NSRange(location: start, length: 12))) }
            #expect(session.tabPaths.filter(\.isInInbox).count == 3)
            await session.refresh()
            #expect(session.activeTabPath == session.tabPaths.last)
            try await expectOneRequest(model, in: session)
        }
    }

    /// Quick Capture saves text of the owner's own. It isn't filed by suggestion.
    @Test func aQuickCaptureIsNotSentToTheModel() async throws {
        let model = PausedFilingModel()
        await model.release()
        try await withVault(model: model) { session in
            defer { session.stopRefreshing() }
            session.beginQuickCapture(fromGraph: false)
            session.quickCapture?.text = "Just a note."
            try #require(session.saveQuickCapture())
            #expect(session.activeNote?.metadata.isTextCapture == true)
            try await expectNoRequest(model, in: session)
        }
    }

    /// A row in Uses opens a note without asking the model.
    @Test func typingInAnotherNoteIsNoChangeOfThisOne() async throws {
        try await withVault(model: FilingReply(result: .success(#"{"folder":null}"#))) { session in
            try #require(session.open(try node(talk, in: session)))
            let deadline = Self.patience
            while session.filing.advice == nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(session.filing.advice != nil)
            session.selectTab(checklist)
            let text = session.editorText
            session.editorText = text + "x"
            session.editorText = text
            let filing = session.filing, note = try #require(try? NoteDocument(
                path: talk, bytes: Data(contentsOf: session.root.appending(path: talk.value))))
            filing.prepare(note) { Issue.record($0) }
            await filing.preparation?.value
            #expect(filing.review != nil && filing.suggestionIssue == nil)
        }
    }

    /// Ordinary notes would say it and a blind check would not.
    @Test func aVaultWithoutFoldersDoesNotGiveABlindCheckAway() {
        #expect(FilingIssue.noFolders.message == nil)
        #expect(FilingIssue.noText.message != nil)
    }

    @Test(arguments: [false, true])
    func losingTheManagedHeaderOnSaveAllKeepsBothDraftsAndFiles(blind: Bool) async throws {
        try await withVault { session in
            let writer = try VaultWriter(root: session.root, chooseBlind: { blind })
            let path = try writer.capture(source: pdf, page: 1, quote: "Missing ID", reason: "", capturedWith: nil)
            let note = session.root.appendingPathComponent(path.value)
            let other = session.root.appendingPathComponent(checklist.value)
            let first = try Data(contentsOf: other)
            let second = try Data(contentsOf: note)
            await session.refresh()
            session.editorText += "\nSaved later."
            try #require(session.open(try node(path, in: session)))
            let draft = "Accidental prefix\n" + session.editorText
            session.editorText = draft
            #expect(!session.saveAllEditors())
            #expect(session.error?.contains("original ID") == true)
            #expect(session.editorText == draft)
            #expect(session.isDirty(path) && session.isDirty(checklist))
            #expect(try Data(contentsOf: other) == first)
            #expect(try Data(contentsOf: note) == second)
            session.editorText = String(decoding: second, as: UTF8.self) + "\nFurther notes."
            #expect(session.saveAllEditors())
            #expect(!session.isDirty(path) && !session.isDirty(checklist))
        }
    }

    @Test func recoveringADeletedDraftPreservesItsOriginalHoldWithoutTheHeader() async throws {
        try await withVault { session in
            let writer = try VaultWriter(root: session.root, chooseBlind: { true })
            let held = try writer.capture(source: pdf, page: 1, quote: "BoreholeHydrograph",
                                          reason: "Private", capturedWith: nil)
            let renamed = VaultPath("Outside rename.md")!
            let file = session.root.appendingPathComponent(renamed.value)
            try FileManager.default.moveItem(at: session.root.appendingPathComponent(held.value), to: file)
            await session.refresh()
            let opened = try node(renamed, in: session)
            try #require(session.open(opened))
            session.editorText = "BoreholeHydrograph edited"
            try FileManager.default.removeItem(at: file)
            try #require(!session.saveEditor())
            try #require(session.saveEditorAsCopy())
            #expect(session.editorText.contains("BoreholeHydrograph edited"))
            let result = try session.suggestionHistory.prepare(.words("BoreholeHydrograph"), for: checklist)
            #expect(result.evidence.matches.isEmpty)
        }
    }

    @Test(arguments: [
        "[outline](Projects/Talk/Opening%20outline.md)",
        "[[Projects/Talk/Opening outline#Intro|outline]]",
        "---\nreasoning:\n  - supports: \"Projects/Talk/Opening outline.md\"\n---\n"
    ])
    func movingTheTargetOfAnUnsavedLinkRequiresSavingItsDraft(_ link: String) async throws {
        try await withVault { session in
            session.editorText = link
            let history = session.recentActivity
            let outlineNode = try node(outline, in: session)
            #expect(session.open(outlineNode))
            session.moveActiveNote(to: methods)
            #expect(session.error?.contains(checklist.value) == true)
            #expect(session.activeTabPath == outline)
            #expect(session.recentActivity == history)
            session.selectTab(checklist)
            #expect(session.editorText == link)
            session.error = nil
            #expect(session.saveEditor())
            session.selectTab(outline)
            session.moveActiveNote(to: methods)
            #expect(session.error == nil)
            session.selectTab(checklist)
            #expect(session.editorText.contains("Thesis/Methods/"))
        }
    }

    @Test func renamingAnOpenNoteKeepsItsTabAndLinksAndCanBeUndone() async throws {
        try await withVault { session in
            session.editorText += "\n[talk](Projects/Talk/Opening%20outline.md#Intro) [[Opening outline|the outline]]"
            try #require(session.saveEditor())
            await session.refresh()
            try #require(session.open(try node(outline, in: session)))
            let tab = try #require(session.tabID(for: outline))
            let renamed = VaultPath("Projects/Talk/First words.md")!

            session.editorText += "\nA thought in progress"
            let draft = session.editorText
            #expect(throws: (any Error).self) { try session.renameNote(outline, to: "First words", revision: session.revision(of: outline)) }
            #expect(session.activeTabPath == outline && session.editorText == draft && session.error == nil)
            try #require(session.saveAndContinueEditing(outline))

            // The save has not reached the index yet. The dialog keeps the name for another try.
            let revision = session.revision(of: outline)
            #expect(revision != session.graph.node(at: outline)?.revision)
            #expect(throws: (any Error).self) { try session.renameNote(outline, to: "First words", revision: revision) }
            await session.refresh()
            try session.renameNote(outline, to: "First words", revision: revision)
            #expect(session.error == nil)
            #expect(session.activeTabPath == renamed && session.tabID(for: renamed) == tab)
            #expect(session.graph.node(at: outline) == nil && session.graph.node(at: renamed) != nil)
            #expect(session.editorText.hasSuffix("A thought in progress"))
            session.selectTab(checklist)
            #expect(session.editorText.hasSuffix(
                "[talk](Projects/Talk/First%20words.md#Intro) [[First words|the outline]]"))
            #expect(!session.isDirty(checklist))

            let activity = try #require(session.recentActivity.first)
            guard case .move(let move) = activity.event else { Issue.record("The rename was not recorded"); return }
            #expect(move.isRename && move.from == outline && move.to == renamed)
            session.undoMove(activity)
            #expect(session.error == nil && session.tabID(for: outline) == tab)
            #expect(session.editorText.hasSuffix(
                "[talk](Projects/Talk/Opening%20outline.md#Intro) [[Opening outline|the outline]]"))
        }
    }

    /// A folder stands in for the system Trash.
    @Test func aTrashedNoteLeavesTabsLinksAndActivityInOrder() async throws {
        try await withVault { session in
            let trash = FileManager.default.temporaryDirectory.appendingPathComponent("Trash-\(UUID())")
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: trash) }
            var fails = false
            func move(_ url: URL) throws {
                if fails { throw CocoaError(.featureUnsupported) }
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            }
            session.editorText += "\n[talk](Projects/Talk/Opening%20outline.md) [[Opening outline]]"
            try #require(session.saveEditor())
            let text = session.editorText
            try #require(session.open(try node(outline, in: session)))
            try session.renameNote(outline, to: "First words", revision: session.revision(of: outline))
            let renamed = VaultPath("Projects/Talk/First words.md")!
            let rename = try #require(session.recentActivity.first)
            #expect(session.notesLinking(to: renamed) >= 1)

            session.editorText += "\nUnsaved"
            session.trashNote(renamed, revision: session.revision(of: renamed), using: move)
            #expect(session.error != nil && session.activeTabPath == renamed && session.isDirty(renamed))
            session.error = nil
            try #require(session.saveEditor())
            fails = true
            session.trashNote(renamed, revision: session.revision(of: renamed), using: move)
            #expect(session.error != nil && session.activeTabPath == renamed && session.graph.node(at: renamed) != nil)
            session.error = nil
            fails = false

            // A reason typed beside the note would go with its tab.
            let pdf = try #require(session.graph.nodes.first { $0.kind == .source })
            try #require(session.open(pdf))
            session.captureReason = "Waiting"
            session.trashNote(renamed, revision: session.revision(of: renamed), using: move)
            #expect(session.error?.contains("page 1") == true && session.captureReason == "Waiting" && session.tabID(for: renamed) != nil)
            session.error = nil
            session.captureReason = ""

            // The tab reads a replacement at once. The question would still describe the note before.
            let file = session.root.appendingPathComponent(renamed.value), kept = try Data(contentsOf: file)
            session.selectTab(checklist)
            try Data("# Another note".utf8).write(to: file)
            session.selectTab(renamed)
            try #require(session.revision(of: renamed) != session.graph.node(at: renamed)?.revision)
            session.trashNote(renamed, revision: session.revision(of: renamed), using: move)
            #expect(session.error != nil && FileManager.default.fileExists(atPath: file.path))
            session.error = nil
            try kept.write(to: file)
            await session.refresh()

            let position = session.revision(of: renamed)
            session.trashNote(renamed, revision: position, using: move)
            #expect(session.error == nil)
            #expect(session.tabID(for: renamed) == nil && session.activeTabPath == checklist && session.graph.node(at: renamed) == nil)
            #expect(session.editorText == text.replacing("Opening%20outline", with: "First%20words").replacing("[[Opening outline]]", with: "[[First words]]"))
            #expect(!session.linkIssues.isEmpty)
            // Its last rename can't be undone any more, and saying so changes nothing.
            session.undoMove(rename)
            #expect(session.error != nil && session.graph.node(at: outline) == nil)
            session.error = nil

            // Put Back restores the file under its name. The links work again.
            try FileManager.default.moveItem(at: trash.appendingPathComponent(renamed.name),
                                             to: session.root.appendingPathComponent(renamed.value))
            await session.refresh()
            #expect(session.graph.node(at: renamed) != nil && session.notesLinking(to: renamed) >= 1)
        }
    }

    /// The note that was open at capture may have been moved and renamed since. Its old name can belong to another one.
    @Test func openAtCaptureFollowsTheNote() async throws {
        try await withVault { session in
            let first = try session.createNote(named: "Lecture plan", in: VaultPath("Projects"))
            await session.refresh()
            session.beginQuickCapture(fromGraph: false)
            session.quickCapture?.text = "A thought during the lecture"
            try #require(session.saveQuickCapture())
            await session.refresh()
            let capture = try #require(session.activeNote)
            #expect(session.noteOpenAtCapture(of: capture) == first)

            try session.renameNote(first, to: "Lecture notes", revision: session.revision(of: first))
            await session.refresh()
            let renamed = VaultPath("Projects/Lecture notes.md")!
            #expect(session.noteOpenAtCapture(of: capture) == renamed)
            try #require(session.openSearchResult(try #require(session.graph.node(at: renamed))))
            session.moveActiveNote(to: VaultPath("Thesis")!)
            await session.refresh()
            let moved = VaultPath("Thesis/Lecture notes.md")!
            // A later note with the former name is not the one that was open.
            #expect(try session.createNote(named: "Lecture plan", in: VaultPath("Projects")) == first)
            await session.refresh()
            #expect(session.noteOpenAtCapture(of: capture) == moved)

            // A capture beside the new note means the new one.
            session.beginQuickCapture(fromGraph: false)
            session.quickCapture?.text = "Another thought"
            try #require(session.saveQuickCapture())
            await session.refresh()
            #expect(session.noteOpenAtCapture(of: try #require(session.activeNote)) == first)

            let move = try #require(session.recentActivity.first)
            session.undoMove(move)
            await session.refresh()
            #expect(session.noteOpenAtCapture(of: capture) == renamed)

            // Once the app has recorded a move, it finds the note after one in Finder too.
            let finder = VaultPath("Projects/Talk/Moved in Finder.md")!
            try FileManager.default.moveItem(at: session.root.appendingPathComponent(renamed.value),
                                             to: session.root.appendingPathComponent(finder.value))
            _ = try VaultWriter(root: session.root).createNote(named: "Lecture notes", in: VaultPath("Projects"))
            await session.refresh()
            #expect(session.noteOpenAtCapture(of: capture) == finder)
        }
    }

    /// The next note of the same name gets its identity when it is filed. It wasn't there at capture.
    /// An older capture knows only the path of the note that was open.
    @Test func openAtCaptureNeverFollowsALaterNote() async throws {
        try await withVault { session in
            let meeting = try session.createNote(named: "Meeting", in: VaultPath("Projects"))
            let older = try VaultWriter(root: session.root).captureText("A thought in the meeting", capturedWith: meeting)
            await session.refresh()
            try #require(session.openSearchResult(try #require(session.graph.node(at: older))))
            let capture = try #require(session.activeNote), url = session.root.appendingPathComponent(meeting.value)
            try FileManager.default.moveItem(at: url, to: session.root.appendingPathComponent("Archived.md"))
            _ = try VaultWriter(root: session.root).createNote(named: "Meeting", in: VaultPath("Projects"))
            try FileManager.default.setAttributes([.creationDate: Date.now.addingTimeInterval(7 * 86_400)], ofItemAtPath: url.path)
            await session.refresh()
            try #require(session.openSearchResult(try #require(session.graph.node(at: meeting))))
            session.moveActiveNote(to: VaultPath("Thesis")!)
            await session.refresh()
            try #require(session.graph.node(at: VaultPath("Thesis/Meeting.md")!)?.documentID != nil)
            #expect(session.noteOpenAtCapture(of: capture) == meeting)
        }
    }

    /// With the ID neither a rename in Finder nor another note of that name can mix the notes up.
    @Test func openAtCaptureKnowsTheNoteAfterARenameInFinder() async throws {
        try await withVault { session in
            let first = try session.createNote(named: "Draft", in: VaultPath("Projects"))
            await session.refresh()
            try session.renameNote(first, to: "Meeting", revision: session.revision(of: first))
            let meeting = VaultPath("Projects/Meeting.md")!, saved = try Data(contentsOf: session.root.appendingPathComponent(meeting.value))
            let id = try #require(session.activeNote?.metadata.id)
            session.editorText += "Unsaved"
            session.beginQuickCapture(fromGraph: false)
            session.quickCapture?.text = "A thought in the meeting"
            try #require(session.saveQuickCapture())
            await session.refresh()
            let capture = try #require(session.activeNote)
            #expect(capture.metadata.capturedWithID == id && session.noteOpenAtCapture(of: capture) == meeting)
            #expect(session.isDirty(meeting) && !session.hasConflict(at: meeting))
            #expect(try Data(contentsOf: session.root.appendingPathComponent(meeting.value)) == saved)
            session.discardChangesAndCloseTab(meeting)

            let archived = VaultPath("Projects/Talk/January.md")!
            try FileManager.default.moveItem(at: session.root.appendingPathComponent(meeting.value),
                                             to: session.root.appendingPathComponent(archived.value))
            _ = try VaultWriter(root: session.root).createNote(named: "Meeting", in: VaultPath("Projects"))
            await session.refresh()
            #expect(session.noteOpenAtCapture(of: capture) == archived)

            try FileManager.default.removeItem(at: session.root.appendingPathComponent(archived.value))
            await session.refresh()
            #expect(session.graph.node(at: meeting) != nil && session.noteOpenAtCapture(of: capture) == nil)
        }
    }

    /// Whoever corrects the path by hand means another note.
    @Test func openAtCaptureFollowsACorrectionByHand() async throws {
        try await withVault { session in
            try session.renameNote(checklist, to: "Checklist", revision: session.revision(of: checklist))
            session.beginQuickCapture(fromGraph: false)
            session.quickCapture?.text = "A thought"
            try #require(session.saveQuickCapture())
            await session.refresh()
            let capture = try #require(session.activeNote)
            #expect(capture.metadata.capturedWithID != nil && session.noteOpenAtCapture(of: capture)?.name == "Checklist.md")
            let fields = EditableProperties(frontMatter: try #require(capture.frontMatter), historyID: capture.metadata.id)
            let row = try #require(fields.rows.first { $0.name == "captured_with" })
            session.editorText = try #require(fields.replacingValue(for: row.id, with: outline.value))
            try #require(session.saveEditor())
            await session.refresh()
            #expect(session.noteOpenAtCapture(of: try #require(session.activeNote)) == outline)
        }
    }

    /// The note that had the name is gone. Another one with that name is not it.
    @Test func openAtCaptureDoesNotOfferAnotherNoteAfterADeletion() async throws {
        try await withVault { session in
            let meeting = try session.createNote(named: "Meeting", in: VaultPath("Projects"))
            let older = try VaultWriter(root: session.root).captureText("Discuss January", capturedWith: meeting)
            await session.refresh()
            try #require(session.openSearchResult(try #require(session.graph.node(at: older))))
            let capture = try #require(session.activeNote)
            try session.renameNote(meeting, to: "January", revision: session.revision(of: meeting))
            try #require(try session.createNote(named: "Meeting", in: VaultPath("Projects")) == meeting)
            await session.refresh()
            #expect(session.noteOpenAtCapture(of: capture) == VaultPath("Projects/January.md"))
            try FileManager.default.removeItem(at: session.root.appendingPathComponent("Projects/January.md"))
            await session.refresh()
            try #require(session.graph.node(at: meeting) != nil)
            #expect(session.noteOpenAtCapture(of: capture) == nil)
        }
    }

    @Test func aNewFolderCanBeUsedForFilingRightAway() async throws {
        try await withVault { session in
            try #require(session.open(try node(talk, in: session)))
            await session.filing.preparation?.value
            let review = try #require(session.filing.review)
            let folder = try session.createFolder(named: "Reading group", in: VaultPath("Projects"))
            await session.folderReadyForFiling()
            #expect(folder == VaultPath("Projects/Reading group"))
            #expect(session.fileTree.folders.contains(folder) && session.fileTree.isEmpty(folder))
            #expect(session.foldersForActiveNote.contains(folder))
            #expect(session.activeTabPath == talk && session.filing.review?.path == talk, "Creating it files nothing")
            #expect(session.filing.review?.id != review.id)
            session.moveActiveNote(to: folder)
            #expect(session.error == nil && session.activeTabPath?.parent == folder)
            // The dialog shows this text as it is.
            let taken = #expect(throws: VaultConventionError.occupiedDestination(folder)) {
                try session.createFolder(named: "Reading group", in: VaultPath("Projects"))
            }
            #expect(taken?.localizedDescription == "“Projects/Reading group” already exists.")
        }
    }

    @Test func passagePropertiesProtectCaptureTime() async throws {
        try await withVault { session in
            try #require(session.open(try node(talk, in: session)))
            let note = try #require(session.activeNote)
            try #require(note.metadata.isPassage && session.activeHistoryID != nil)
            let fields = EditableProperties(markdown: note.markdown, frontMatter: note.frontMatter,
                                            historyID: session.activeHistoryID)
            let time = try #require(fields.rows.first { $0.name == "captured_at" })
            #expect(!time.canRemove)
            #expect(fields.removingProperty(for: time.id) == nil)
            #expect(fields.replacingValue(for: time.id, with: "") == nil)
        }
    }

    @Test func aPassageIsFiledBeforeItsRenameIsOffered() async throws {
        try await withVault { session in
            try #require(session.open(try node(talk, in: session)))
            await session.filing.preparation?.value
            #expect(session.renameObstacle(talk) != nil)
            #expect(throws: VaultMovesError.unfiledPassage(talk)) {
                try session.renameNote(talk, to: "For my talk", revision: session.revision(of: talk))
            }
            #expect(session.filing.review?.path == talk && session.error == nil)
            session.chooseFiling(.folder(methods))
            let filed = try #require(session.activeTabPath)
            #expect(session.renameObstacle(filed) == nil && session.renameObstacle(checklist) == nil)
            try session.renameNote(filed, to: "For my talk", revision: session.revision(of: filed))
            #expect(session.activeTabPath == VaultPath("Thesis/Methods/For my talk.md"))

            // Not open, and its new name is taken.
            #expect(throws: VaultConventionError.occupiedDestination(VaultPath("Thesis/Methods/Observation protocol.md")!)) {
                try session.renameNote(VaultPath("Thesis/Methods/For my talk.md")!, to: "Observation protocol",
                                       revision: session.revision(of: VaultPath("Thesis/Methods/For my talk.md")!))
            }
        }
    }

    @Test func refreshWithdrawsAdviceWhenOnlyTheCaptureRecordChanges() async throws {
        try await withVault(model: FilingReply(result: .success(#"{"folder":"Thesis/Methods"}"#))) { session in
            let note = try node(talk, in: session)
            let id = try #require(note.documentID)
            try #require(session.open(note))
            let deadline = Self.patience
            while !session.filing.hasSuggestionRequest && .now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(session.filing.advice != nil)
            let file = session.root.appendingPathComponent(".folioweft/activity.jsonl")
            let log = try VaultActivityLog(bytes: Data(contentsOf: file))
            let mark = VaultActivity(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: id))
            try log.appending(mark).write(to: file, options: .atomic)
            await session.refresh()
            await session.filing.preparation?.value
            #expect(session.filing.advice == nil && !session.filing.hasSuggestionRequest)
            #expect(session.canFileActiveNote)
        }
    }

    @Test(arguments: [false, true])
    func explainFlagsChangedPDFsAndKeepsTheAnswer(deleted: Bool) async throws {
        try await withVault(model: FilingReply(result: .success("Mock comparison"))) { session in
            defer { session.stopRefreshing() }
            for path in [checklist, outline] {
                try Data("See [[Field Reading Notes.pdf#page=2]].".utf8)
                    .write(to: session.root.appending(path: path.value))
            }
            await session.refresh()
            await session.waitForPDFSearch()
            try #require(session.selectExplanation(first: checklist, second: outline))
            let comparison = session.explanation
            try #require(comparison.selection?.sharedPDFLinks.first?.path == pdf)
            comparison.run(.withRelationships)
            let deadline = Self.patience
            while comparison.running != nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(comparison.attempts[.withRelationships]?.response == "Mock comparison")
            let file = session.root.appending(path: pdf.value)
            // An identical copy would let source reconciliation repair the links.
            try (Data(contentsOf: file) + Data("\n% unrelated\n".utf8))
                .write(to: session.root.appending(path: "Sources/Unrelated.pdf"))
            await session.refresh()
            await session.waitForPDFSearch()
            #expect(comparison.selectionError == nil)
            // Preview notes when it opened a file, Finder keeps tags there. The book is the same.
            try #require(setxattr(file.path, "com.apple.lastuseddate#PS", [1, 2, 3], 3, 0, 0) == 0)
            await session.refresh()
            await session.waitForPDFSearch()
            #expect(comparison.selectionError == nil)

            let original = try Data(contentsOf: file)
            if deleted { try FileManager.default.removeItem(at: file) }
            else { try (Data(contentsOf: file) + Data("\n% new edition\n".utf8)).write(to: file, options: .atomic) }
            await session.refresh()
            await session.waitForPDFSearch()
            #expect(session.graph.node(at: checklist)?.revision == comparison.selection?.first.revision)
            #expect(comparison.selectionError?.contains("PDF") == true)
            comparison.run(.withRelationships)
            #expect(comparison.running == nil)
            #expect(comparison.attempts[.withRelationships]?.response == "Mock comparison")

            // The PDF is back as it was.
            try original.write(to: file, options: .atomic)
            await session.refresh()
            await session.waitForPDFSearch()
            #expect(comparison.selectionError == nil)
            comparison.run(.withRelationships)
            #expect(comparison.running == .withRelationships)
        }
    }

    /// Every switch back to the app refreshes. Without a change it must not
    /// close a comparison or empty the results in Connections.
    @Test func aRefreshWithoutAChangeKeepsOpenResults() async throws {
        try await withVault { session in
            let version = session.resultsVersion, checks = session.connectionsVersion
            let result = try await session.discover(.words("recording"), for: checklist)
            let connections = session.connections.count
            await session.refresh()
            #expect(session.resultsVersion == version)
            #expect(session.connectionsVersion != checks, "A quote or a source use was not checked again")
            await session.refresh()
            #expect(session.resultsVersion == version)
            #expect(session.connections.count == connections)
            if let match = result.evidence.matches.first { #expect(session.openMatch(match)) }
        }
    }

    /// The log also decides what a search may show, such as a note in a blind check.
    /// It can differ for a moment and look unchanged by the next refresh.
    @Test func resultsReadUnderAnotherLogDoNotOutliveIt() async throws {
        try await withVault { session in
            let file = session.root.appendingPathComponent(".folioweft/activity.jsonl")
            let open = try Data(contentsOf: file)
            let id = try #require(try node(talk, in: session).documentID)
            let mark = VaultActivity(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: id))
            let marked = try VaultActivityLog(bytes: open).appending(mark)
            try marked.write(to: file, options: .atomic)
            await session.refresh()
            var version = session.resultsVersion
            _ = try await session.discover(.words("recording"), for: checklist)
            await session.refresh()
            #expect(session.resultsVersion == version, "An open blind check alone is no change")

            try open.write(to: file, options: .atomic)
            _ = try await session.discover(.words("recording"), for: checklist)
            try marked.write(to: file, options: .atomic)
            await session.refresh()
            #expect(session.resultsVersion != version, "An excerpt from before the mark stayed up")
            version = session.resultsVersion
            await session.refresh()
            #expect(session.resultsVersion == version)
        }
    }

    @Test func aFailedSearchStartsOverAfterTheNextRefresh() async throws {
        try await withVault { session in
            let file = session.root.appendingPathComponent(".folioweft/activity.jsonl")
            let before = try Data(contentsOf: file), version = session.resultsVersion
            try Data("damaged".utf8).write(to: file, options: .atomic)
            await #expect(throws: (any Error).self) { try await session.discover(.words("recording"), for: checklist) }
            try before.write(to: file, options: .atomic)
            await session.refresh()
            #expect(session.resultsVersion != version)
        }
    }

    /// Whatever the results were read from can change outside the app.
    @Test(arguments: ["another note", "the open note", "a new note", "the activity log", "the judgments", "a folder"])
    func aRefreshAfterAChangeDropsOpenResults(what: String) async throws {
        try await withVault { session in
            await session.refresh()
            let version = session.resultsVersion
            let root = session.root
            func file(_ path: String) -> URL { root.appendingPathComponent(path) }
            switch what {
            case "another note": try Data("Edited elsewhere.".utf8).write(to: file(outline.value))
            case "the open note": try Data("# Reading checklist\n\nEdited elsewhere.".utf8).write(to: file(checklist.value))
            case "a new note": try Data("# New".utf8).write(to: file("New.md"))
            case "the activity log":
                let id = try #require(try node(talk, in: session).documentID)
                let log = try VaultActivityLog(bytes: Data(contentsOf: file(".folioweft/activity.jsonl")))
                try log.appending(VaultActivity(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: id)))
                    .write(to: file(".folioweft/activity.jsonl"), options: .atomic)
            case "the judgments":
                let pair = OwnerJudgments.Pair(from: checklist, to: outline)
                let event = OwnerJudgments.Event(id: UUID(), occurredAt: .now, action: .withdraw,
                                                 changes: [.init(pair: pair, receipt: nil)])
                let change = try OwnerJudgments(root: session.root).appending(event)
                try #require(change.replacement).write(to: file(OwnerJudgments.path.value), options: .atomic)
            default:
                try FileManager.default.createDirectory(at: file("Empty"), withIntermediateDirectories: true)
            }
            await session.refresh()
            #expect(session.resultsVersion != version)
            #expect(session.error == nil)
        }
    }

    @Test func refreshedFilingRejectsADuplicateAndRecoversWhenItIsRemoved() async throws {
        try await withVault { session in
            let log = session.root.appendingPathComponent(".folioweft/activity.jsonl")
            let before = try Data(contentsOf: log)
            let duplicate = session.root.appendingPathComponent("Inbox/Copy.md")
            try #require(session.open(try node(talk, in: session)))
            await session.filing.preparation?.value
            let prior = try #require(session.filing.review)
            try FileManager.default.copyItem(at: session.root.appendingPathComponent(talk.value), to: duplicate)
            await session.refresh()
            await session.filing.preparation?.value
            #expect(session.filing.review == nil && !session.canFileActiveNote)
            #expect(session.error?.contains(FilingError.duplicateIdentity.localizedDescription) == true)
            session.chooseFiling(.leaveInInbox)
            #expect(try Data(contentsOf: log) == before)

            try FileManager.default.removeItem(at: duplicate)
            await session.refresh()
            await session.filing.preparation?.value
            let fresh = try #require(session.filing.review)
            #expect(fresh.id != prior.id && session.canFileActiveNote)
            try Data("Edited elsewhere.".utf8).write(to: session.root.appendingPathComponent(checklist.value))
            await session.refresh()
            #expect(session.filing.review?.id == fresh.id)
        }
    }

    @Test func filingAndUndoProtectDraftsButAllowUnrelatedEdits() async throws {
        try await withVault { session in
            session.editorText += "\n[passage](Inbox/A%20recognizable%20observation.md)"
            let talkNode = try node(talk, in: session)
            #expect(session.open(talkNode))
            await session.filing.preparation?.value
            #expect(session.filing.review != nil)
            session.chooseFiling(.folder(methods))
            #expect(session.activeTabPath == talk)
            #expect(session.error?.contains(checklist.value) == true)
            session.error = nil
            session.selectTab(checklist)
            session.editorText = "Unrelated changes"
            session.selectTab(talk)
            await session.filing.preparation?.value
            session.chooseFiling(.folder(methods))
            let move = try #require(session.recentActivity.first { if case .move = $0.event { true } else { false } })
            let moved = try #require(session.activeTabPath)
            #expect(moved.parent == methods)
            session.selectTab(checklist)
            #expect(session.editorText == "Unrelated changes")
            session.editorText += "\n[passage](Thesis/Methods/A%20recognizable%20observation.md)"
            session.undoMove(move)
            #expect(session.error?.contains(checklist.value) == true)
            #expect(session.tabPaths.contains(moved))
        }
    }

    @Test func renameProtectsBothTheReaderAndUnpublishedCitations() async throws {
        try await withVault { session in
            let pdfNode = try node(pdf, in: session)
            #expect(session.open(pdfNode))
            let url = session.root.appendingPathComponent(pdf.value)
            let bytes = try Data(contentsOf: url)
            try (bytes + Data("\n% annotated\n".utf8)).write(to: url)
            session.renameCurrentPDF(to: "Annotated")
            #expect(session.error != nil)
            #expect(session.reader.source == pdf)
            session.error = nil
            await session.refresh()
            session.editorText += "\n[keep](Sources/Field%20Reading%20Notes.pdf#page=1)"
            session.renameCurrentPDF(to: "New")
            #expect(session.error?.contains(checklist.value) == true)
            #expect(session.reader.source == pdf)
            session.error = nil
            #expect(session.saveEditor())
            session.renameCurrentPDF(to: "New")
            #expect(session.error == nil)
            #expect(session.editorText.contains("Sources/New.pdf#page=1"))
        }
    }

    @Test func returningToAnOldBaselineDoesNotDismissAnExternalConflict() async throws {
        try await withVault { session in
            let original = session.editorText
            session.editorText += " A draft"
            let current = "An external edit."
            let url = session.root.appendingPathComponent(checklist.value)
            try Data(current.utf8).write(to: url)
            await session.refresh()
            #expect(session.editorConflict)
            session.editorText = original
            #expect(session.editorConflict)
            #expect(session.hasUnsavedChanges)
            #expect(!session.canFileActiveNote)
            #expect(!session.closeTab(checklist))
            #expect(session.reloadEditor())
            #expect(!session.hasUnsavedChanges)
            #expect(session.editorText == current)
        }
    }

    @Test func reasonStaysWithTheTabPDFEditionAndPage() async throws {
        try await withVault { session in
            let source = try node(pdf, in: session)
            #expect(session.open(source))
            session.captureReason = "First page"
            session.reader.go(to: 2)
            #expect(session.captureReason.isEmpty)
            session.captureReason = "Second page"
            let outlineNode = try node(outline, in: session)
            #expect(session.open(outlineNode))
            #expect(session.captureReason.isEmpty)
            session.selectTab(checklist)
            #expect(session.captureReason == "Second page")
            session.reader.go(to: 1)
            #expect(session.captureReason == "First page")
            session.capture()
            #expect(session.activeNote?.reason == "First page")
            session.selectTab(checklist)
            #expect(session.captureReason.isEmpty)
            session.reader.go(to: 2)
            #expect(session.captureReason == "Second page")
            let url = session.root.appendingPathComponent(pdf.value)
            let original = try Data(contentsOf: url)
            try (original + Data("\n% new edition\n".utf8)).write(to: url)
            await session.refresh()
            #expect(session.captureReason.isEmpty)
            try original.write(to: url)
            await session.refresh()
            #expect(session.captureReason == "Second page")
        }
    }

    @Test func aFailedIndexReadAfterCaptureCannotLeaveAnotherNotesFilingControls() async throws {
        try await withVault { session in
            let passage = try node(talk, in: session)
            #expect(session.open(passage))
            await session.filing.preparation?.value
            #expect(session.filing.review != nil)
            #expect(!session.connections.isEmpty)
            let sidecar = session.root.appendingPathComponent(VaultIndex.relativeDatabasePath + "-wal")
            try Data().write(to: sidecar)
            session.beginQuickCapture(fromGraph: false)
            session.quickCapture?.text = "Just a note."
            #expect(session.saveQuickCapture())
            #expect(session.error != nil)
            #expect(session.quickCapture == nil)
            #expect(session.activeNote?.metadata.isTextCapture == true)
            #expect(session.filing.review == nil)
            #expect(session.connections.isEmpty)
            try FileManager.default.removeItem(at: sidecar)
            session.error = nil
            await session.refresh()
            #expect(session.filing.review == nil)
            #expect(session.canFileActiveNote)
            #expect(session.activeNote?.body == "Just a note.")
        }
    }

    @Test func quickCapturePreservesOtherDraftsAndSurvivesAFailedSave() async throws {
        try await withVault { session in
            let original = session.editorText
            session.editorText += " A pending thought."
            session.beginQuickCapture(fromGraph: false)
            let draft = try #require(session.quickCapture)
            #expect(!session.saveQuickCapture())
            draft.text = "What defines the sampling window?\r\nhttps://example.invalid"
            let log = session.root.appendingPathComponent(".folioweft/activity.jsonl")
            let before = try Data(contentsOf: log)
            // Simulate an interrupted external log edit. The write must not become a partial capture.
            try (before + Data("incomplete".utf8)).write(to: log)
            #expect(!session.saveQuickCapture())
            #expect(session.quickCapture === draft)
            #expect(draft.error != nil)
            try before.write(to: log)
            #expect(session.saveQuickCapture())
            #expect(session.quickCapture == nil)
            let capture = try #require(session.activeNote)
            #expect(capture.metadata.capturedWith == checklist)
            #expect(capture.body.utf8.elementsEqual(draft.text.utf8))
            #expect(session.filing.review == nil)
            #expect(session.isRefreshing && !session.canFileActiveNote)
            let deadline = Self.patience
            while session.isRefreshing && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            #expect(session.graph.node(at: capture.path)?.isTextCapture == true)
            #expect(session.canFileActiveNote)
            let matches = try await session.discover(.words(nil), for: capture.path).evidence.matches
            #expect(matches.contains { $0.path.name == "The sampling window.md" })
            session.moveActiveNote(to: methods)
            #expect(session.activeTabPath?.parent == methods)
            let move = try #require(session.recentActivity.first)
            session.undoMove(move)
            #expect(session.activeTabPath == capture.path)
            session.selectTab(checklist)
            #expect(session.editorText == original + " A pending thought.")
            #expect(session.isDirty(checklist))
            #expect(try String(contentsOf: session.root.appendingPathComponent(checklist.value),
                               encoding: .utf8) == original)
        }
    }

    @Test func saveAllIncludesPendingQuickCaptureAndOmitsHiddenGraphTabProvenance() async throws {
        try await withVault { session in
            session.beginQuickCapture(fromGraph: true)
            session.quickCapture?.text = "A thought from the graph."
            #expect(session.hasUnsavedChanges)
            #expect(session.saveAllEditors())
            #expect(!session.hasUnsavedChanges)
            #expect(session.activeNote?.metadata.isTextCapture == true)
            #expect(session.activeNote?.metadata.capturedWith == nil)
            #expect(session.activeNote?.body == "A thought from the graph.")
        }
    }

    @Test func selectingAnotherPageCannotMisattributeAQuote() async throws {
        try await withVault { session in
            let source = try node(pdf, in: session)
            #expect(session.open(source))
            let document = try #require(session.reader.document)
            let other = try #require(document.page(at: 1))
            let selection = try #require(other.selection(for: NSRange(location: 0, length: 10)))
            #expect(session.reader.page == 1)
            session.captureReason = "This is for page one."
            let log = session.root.appendingPathComponent(".folioweft/activity.jsonl")
            let original = try Data(contentsOf: log)
            session.capture(selection: selection)
            #expect(session.error?.contains("current page") == true)
            #expect(session.captureReason == "This is for page one.")
            #expect(try Data(contentsOf: log) == original)

            session.reader.go(to: 2)
            let passage = try session.reader.passage(selection: selection)
            #expect(passage.page == 2 && passage.quote == selection.string)
        }
    }

    @Test func relinkRejectsLockedPDF() async throws {
        try await withVault { session in
            defer { session.stopRefreshing() }
            let original = session.root.appending(path: pdf.value)
            let document = try #require(PDFDocument(data: Data(contentsOf: original)))
            let locked = try #require(document.dataRepresentation(options: [
                PDFDocumentWriteOption.userPasswordOption: "test-password",
                PDFDocumentWriteOption.ownerPasswordOption: "test-owner",
            ]))
            try #require(PDFDocument(data: locked)?.isLocked == true)
            try FileManager.default.removeItem(at: original)
            try locked.write(to: session.root.appending(path: "Sources/Locked.pdf"))
            await session.refresh()
            let question = try #require(session.sourceQuestions.first)
            let choice = try #require(try session.sourceAlternatives(for: question).first)
            let files = [talk.value, ".folioweft/sources.json", ".folioweft/activity.jsonl"].map { session.root.appending(path: $0) }
            let before = try files.map { try Data(contentsOf: $0) }
            session.resolveSource(question, to: choice)
            #expect(session.error?.contains("unlocked PDF") == true)
            #expect(session.sourceQuestions == [question])
            for (file, bytes) in zip(files, before) {
                #expect(try Data(contentsOf: file) == bytes, "\(file.lastPathComponent)")
            }
        }
    }

    @Test func anUnmatchedPDFCannotChangeAfterThePickerWasDisplayed() async throws {
        try await withVault { session in
            let original = session.root.appendingPathComponent(pdf.value)
            let replacement = session.root.appendingPathComponent("Sources/Replacement.pdf")
            let bytes = try Data(contentsOf: original)
            try FileManager.default.removeItem(at: original)
            try (bytes + Data("\n% first edition".utf8)).write(to: replacement)
            await session.refresh()
            let question = try #require(session.sourceQuestions.first)
            #expect(question.matchingPaths.isEmpty)
            let choices = try session.sourceAlternatives(for: question)
            let shown = try #require(choices.first)
            try (bytes + Data("\n% different edition".utf8)).write(to: replacement)
            let log = session.root.appendingPathComponent(".folioweft/activity.jsonl")
            let before = try Data(contentsOf: log)
            session.resolveSource(question, to: shown)
            #expect(session.error != nil)
            #expect(try Data(contentsOf: log) == before)
            #expect(session.sourceQuestions == [question])
            session.error = nil
            let updated = try session.sourceAlternatives(for: question)
            let reviewed = try #require(updated.first)
            session.resolveSource(question, to: reviewed)
            #expect(session.error == nil)
            #expect(session.sourceQuestions.isEmpty)
        }
    }

    @Test func noteTemplatesUseTheSavedTabAndVisiblePageOnly() async throws {
        try await withVault { session in
            session.editorText += "\nSaved revision."
            try #require(session.saveAndContinueEditing(checklist))
            session.editorText += "\nUnpublished thought."
            let linked = try #require(session.noteTemplates(fromGraph: false).first {
                if case .linkedIdea = $0 { return true }
                return false
            })
            try session.createNote(named: "A link", in: nil, template: linked)
            #expect(session.editorText == "[Reading checklist](Reading%20checklist.md)\n\n## Idea\n\n")
            #expect(session.isDirty(checklist))
            await session.refresh()
            try #require(session.open(try node(pdf, in: session), page: 2))
            #expect(session.noteTemplates(fromGraph: true).allSatisfy {
                switch $0 {
                case .blank, .question: true
                default: false
                }
            })
            let reading = try #require(session.noteTemplates(fromGraph: false).first {
                if case .readingNote = $0 { return true }
                return false
            })
            session.reader.go(to: 1)
            try session.createNote(named: "Window", in: methods, template: reading)
            await session.refresh()
            let search = session.librarySearch
            search.query = "Window"
            search.filter = .savedPassages
            let stale = search.request
            #expect(search.submit() == nil)
            search.filter = .pdfCitations
            #expect(await search.load(stale) == nil)
            #expect(await search.load(search.request) == nil)
            let result = try #require(search.rows.first { $0.path == session.activeTabPath })
            #expect(!result.node.isCapture && result.node.page == 2)
            #expect(session.openSearchResult(result.node))
            #expect(session.reader.page == 2 && session.reader.source == pdf)
            search.filter = .all
            #expect(search.query == "Window" && search.pending && search.selection == nil)
        }
    }

    @Test func searchOpensOnlyTheCurrentRequestAndCancelsReturnWhenLeaving() async throws {
        try await withVault { session in
            let search = session.librarySearch
            search.query = "talk"
            let old = search.request
            #expect(search.submit() == nil)
            search.query = "sampling"
            search.query = "talk"
            #expect(await search.load(old) == nil)
            #expect(search.pending && search.rows.isEmpty)
            #expect(await search.load(search.request) == nil)
            #expect(search.submit()?.path == talk)
            search.query = "neighboring"
            #expect(search.submit() == nil)
            search.endNavigation()
            #expect(await search.load(search.request) == nil)
            #expect(search.submit()?.path == checklist)
            search.query = "talk"
            search.move(1)
            #expect(search.submit() == nil)
            let result = await search.load(search.request)
            #expect(result?.path == outline, "Search ordered \(search.rows.map(\.path.value))")
            #expect(search.selection == outline)
        }
    }

    @Test func libraryPropertiesFollowSavesAndClearWithoutLosingSearchText() async throws {
        try await withVault { session in
            let search = session.librarySearch
            let tag = LibraryProperty(name: "tags", value: "fieldwork")
            let anyTag = LibraryProperty(name: "tags")
            session.editorText = "---\ntags: [fieldwork, coast]\n---\nShoreline"
            search.addProperty(anyTag)
            #expect(!search.showingRecents)
            await search.load(search.request)
            #expect(search.rows.isEmpty)
            try #require(session.saveEditor())
            let old = search.request
            #expect(search.submit() == nil)
            search.addProperty(tag)
            search.addProperty(.init(name: "Tags", value: "FIELDWORK"))
            #expect(search.properties == [tag])
            #expect(await search.load(old) == nil)
            #expect(await search.load(search.request) == nil)
            #expect(search.rows.map(\.path) == [checklist])
            search.addProperty(.init(name: "tags", value: "inland"))
            await search.load(search.request)
            #expect(search.rows.isEmpty)
            search.addProperty(anyTag)
            #expect(search.properties == [anyTag])
            session.editorText = "Shoreline"
            try #require(session.saveEditor())
            await search.load(search.request)
            #expect(search.rows.isEmpty)
            search.query = "Shoreline"
            search.filter = .savedPassages
            search.clearFilters()
            await search.load(search.request)
            #expect(!search.filtered && search.query == "Shoreline" && search.rows.map(\.path) == [checklist])
        }
    }

    @Test func editedDisplayMatchesFullReadsIncludingAfterAMissedPublication() async throws {
        try await withVault { session in
            let index = try VaultIndex(root: session.root)
            let file = session.root.appendingPathComponent(checklist.value)
            var listing = try WorkspaceListing(index: index, folders: index.rebuild())
            for body in ["# Alone", """
                # With links
                [[Reading checklist#Self]] [[Opening outline#Intro]]
                [one](Sources/Field%20Reading%20Notes.pdf#page=1)
                [two](Sources/Field%20Reading%20Notes.pdf#page=2)
                """, "# Alone again"] {
                try Data(body.utf8).write(to: file, options: .atomic)
                listing = try listing.refreshed(index: index)
                #expect(try listing.graph == index.graph(includingBodies: false))
                #expect(listing.graph.neighbors(of: checklist) == (body.contains("[") ? [outline, pdf] : []))
            }
            try Data("# Missed change".utf8).write(to: file, options: .atomic)
            try index.refresh()
            try Data("# Another edit".utf8).write(to: session.root.appendingPathComponent(outline.value), options: .atomic)
            listing = try listing.refreshed(index: index)
            #expect(try listing.graph == index.graph(includingBodies: false))
            // A new name may also resolve links in *other* notes. Compare both
            // the isolated insertion and the case with a newly resolved origin.
            for name in ["Z 10", "Z 2"] {
                try Data("# New\n[[Z 2]]".utf8).write(to: session.root.appendingPathComponent("\(name).md"))
                listing = try listing.refreshed(index: index)
                let full = try WorkspaceListing(index: index, folders: listing.fileTree.folders)
                #expect(listing.graph == full.graph)
                #expect(listing.fileTree.visibleRows(expanded: []).map(\.id) == full.fileTree.visibleRows(expanded: []).map(\.id))
            }
        }
    }

    @Test func refreshReusesTheListingOnlyWhileItsIndexAndFolderNamesStillMatch() async throws {
        try await withVault { session in
            let current = session.editorText
            session.editorText += " A pending thought."
            let folder = session.root.appendingPathComponent("New shelf")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            await session.refresh()
            #expect(session.foldersForActiveNote.contains(VaultPath("New shelf")!))
            #expect(session.isDirty(checklist))
            let newNote = folder.appendingPathComponent("Fresh.md")
            try Data("# FreshlyAdded".utf8).write(to: newNote)
            await session.refresh()
            let search = session.librarySearch
            search.query = "FreshlyAdded"
            await search.load(search.request)
            #expect(search.rows.first?.path == VaultPath("New shelf/Fresh.md"))
            #expect(session.graph.nodes.contains { $0.path == VaultPath("New shelf/Fresh.md") })
            #expect(session.editorText == current + " A pending thought.")
            #expect(!session.editorConflict)
            #expect(!session.isRefreshing)
        }
    }

    @Test func finderRelinkWaitsForANewCitationInADraft() async throws {
        try await withVault { session in
            let renamed = session.root.appendingPathComponent("Sources/New.pdf")
            session.editorText += "\n[read](Sources/Field%20Reading%20Notes.pdf#page=2)"
            try FileManager.default.moveItem(at: session.root.appendingPathComponent(pdf.value), to: renamed)
            await session.refresh()
            #expect(session.error?.contains(checklist.value) == true)
            session.error = nil
            #expect(session.saveEditor())
            await session.refresh()
            #expect(session.error == nil)
            #expect(session.editorText.contains("Sources/New.pdf#page=2"))
        }
    }

    @Test func pdfReferencesSeparatePassagesSelectionsAndFileLinks() async throws {
        try await withVault { session in
            let file = pdf.relativeLink(from: checklist)
            session.editorText = """
            [file](\(file))
            [one](\(file)#page=1)
            [one again](\(file)#page=1&selection=0,0,0,4)
            [two](\(file)#page=2&selection=1,0,1,4)
            [invalid](\(file)#page=3&selection=)
            """
            try #require(session.saveEditor())
            try #require(session.open(try node(talk, in: session)))
            session.editorText += "\nCompare [page two](\(pdf.relativeLink(from: talk, fragment: "page=2")))."
            try #require(session.saveEditor())

            let all = session.graph.pdfReferences(to: pdf)
            #expect(all.passages.map(\.page) == [2, 1])
            #expect(all.links.filter { $0.note.path == checklist }.map(\.page) == [nil, 1, 2])
            #expect(all.links.filter { $0.note.path == talk }.map(\.page) == [2])
            let page = session.graph.pdfReferences(to: pdf, page: 2)
            #expect(page.passages.map(\.page) == [2])
            #expect(page.links.map(\.note.path) == [talk, checklist])
            #expect(page.links.allSatisfy { $0.page == 2 && !$0.isPrimary })
            #expect(!session.graph.edges.contains { $0.from == checklist && $0.page == 2 })

            await session.waitForPDFSearch()
            let uses = try await session.sourceUses(of: pdf)
            let list = SourceUseList(uses, page: nil)
            let selection = try #require(list.writing.first { $0.use.note == checklist && $0.paths.contains { $0.route.page == 2 } })
            let selected = try #require(selection.paths.first { $0.route.page == 2 })
            try await session.followUse(selection.use, route: selected.route, in: uses, pdf: pdf)
            #expect(session.activeTabPath == checklist && session.reader.page == 2)
            await session.refresh()
            #expect(session.reader.page == 2)
            let wholePDF = try #require(list.writing.first { $0.use.note == checklist && $0.paths.contains { $0.route.page == nil } })
            let whole = try #require(wholePDF.paths.first { $0.route.page == nil })
            try await session.followUse(wholePDF.use, route: whole.route, in: uses, pdf: pdf)
            #expect(session.reader.page == 2)
            let passage = try #require(list.saved.first { $0.use.note == talk })
            let citation = try #require(passage.paths.first)
            try await session.followUse(passage.use, route: citation.route, in: uses, pdf: pdf)
            #expect(session.activeTabPath == talk && session.reader.page == 1)
        }
    }

    @Test func pdfReferencesKeepSecondarySourcesAndDraftsAndRejectStaleRows() async throws {
        try await withVault { session in
            let other = VaultPath("Sources/Other.pdf")!
            let bytes = try Data(contentsOf: session.root.appendingPathComponent(pdf.value))
            try (bytes + Data("\n% Another edition\n".utf8)).write(to: session.root.appendingPathComponent(other.value))
            session.editorText = """
            [primary](Sources/Other.pdf#page=1)
            [secondary](Sources/Field%20Reading%20Notes.pdf#page=2)
            """
            try #require(session.saveEditor())
            let reference = try #require(session.graph.pdfReferences(to: pdf).links.first)
            #expect(reference.note.source == other && reference.note.page == 1)
            session.editorText += "\nUnpublished revision"
            try #require(session.open(try node(outline, in: session)))
            session.editorText += "\nOutline draft"
            let drafts = session.pendingDrafts
            try #require(session.open(try node(pdf, in: session), page: 1))
            await session.waitForPDFSearch()
            let uses = try await session.sourceUses(of: pdf)
            let secondary = try #require(uses.places.first { $0.note == checklist })
            let link = try #require(secondary.routes.first)
            func follow() async throws {
                try await session.followUse(secondary, route: link, in: uses, pdf: pdf)
            }
            try await follow()
            #expect(session.activeTabPath == checklist && session.reader.source == pdf && session.reader.page == 2)
            session.selectTab(outline)
            session.selectTab(checklist)
            await session.refresh()
            #expect(session.reader.source == pdf && session.reader.page == 2)
            #expect(session.pendingDrafts == drafts)

            session.selectTab(outline)
            let source = session.root.appendingPathComponent(pdf.value)
            try (bytes + Data("\n% Another edition\n".utf8)).write(to: source)
            await #expect(throws: EvidenceError.self) { try await follow() }
            #expect(session.activeTabPath == outline && session.reader.page == 1)
            try bytes.write(to: source)
            try Data("Removed the reference".utf8).write(to: session.root.appendingPathComponent(checklist.value))
            await #expect(throws: EvidenceError.self) { try await follow() }
            #expect(session.activeTabPath == outline && session.reader.page == 1)
            #expect(session.pendingDrafts == drafts)
            await session.refresh()
            #expect(session.graph.pdfReferences(to: pdf).links.isEmpty)
            await #expect(throws: EvidenceError.self) { try await follow() }
        }
    }

    @Test func leavingOrEditingAPassageCancelsItsPendingReview() async throws {
        try await withVault { session in
            let note = try node(talk, in: session)
            try #require(session.open(note))
            let first = try #require(session.filing.preparation)
            #expect(!session.canFileActiveNote)
            session.selectTab(checklist)
            await first.value
            #expect(session.filing.review == nil && session.canFileActiveNote)
            session.selectTab(talk)
            let second = try #require(session.filing.preparation)
            session.editorText += "\nUnsaved thought"
            await second.value
            #expect(session.filing.review == nil && !session.canFileActiveNote)
            session.editorText = try #require(session.activeNote?.markdown)
            await session.filing.preparation?.value
            #expect(session.filing.review?.path == talk && session.canFileActiveNote)
            #expect(session.error == nil)
        }
    }

    @Test func filingRequiresTheRevisionVisibleInTheEditor() async throws {
        try await withVault { session in
            let file = session.root.appendingPathComponent(talk.value)
            let saved = try Data(contentsOf: file)
            try (saved + Data("\nOther revision".utf8)).write(to: file)
            try #require(session.open(try node(talk, in: session)))
            try saved.write(to: file)
            await session.filing.preparation?.value
            #expect(session.editorText.hasSuffix("Other revision"))
            #expect(session.filing.review == nil && !session.canFileActiveNote)
            #expect(!session.filing.hasSuggestionRequest && session.filing.preparationFailed)
        }
    }

    @Test func navigatingACitationAndGraphRestoresDraftAndPageWithoutRecordingPageTurns() async throws {
        try await withVault { session in
            let note = try node(talk, in: session)
            let source = try node(pdf, in: session)
            #expect(session.navigationTarget(.back) == nil)
            try #require(session.openSearchResult(note))
            session.editorText += "\nRemember this observation."
            let draft = session.editorText
            session.reader.go(to: 2)
            try #require(session.openSearchResult(note))
            #expect(session.reader.page == 1)
            session.navigate(.back)
            #expect(session.activeTabPath == talk && session.reader.page == 2)
            #expect(session.navigationTarget(.back)?.tab == session.tabID(for: checklist))
            session.navigate(.forward)
            #expect(session.reader.page == 1)
            session.showGraph(.local)
            try #require(session.open(source, page: 2))
            #expect(session.graphTab == .background && session.reader.page == 2)
            session.navigate(.back)
            #expect(session.graphTab.isSelected && session.graphScope == .local)
            #expect(session.activeTabPath == talk && session.reader.page == 1)
            session.navigate(.back)
            #expect(session.graphTab == .background && session.editorText == draft)
            session.navigate(.forward)
            session.closeGraph()
            #expect(session.navigationTarget(.back)?.reader?.location.page == 2)
            #expect(session.navigationTarget(.forward)?.graph == nil)
            session.selectTab(checklist)
            #expect(session.reader.source == nil && session.navigationTarget(.forward) == nil)
            session.navigate(.back)
            #expect(session.editorText == draft && session.reader.page == 1)
            #expect(session.error == nil)
        }
    }

    @Test func closingTheLastReadingSurfaceSelectsTheRemainingGraph() async throws {
        try await withVault { session in
            session.showGraph(.local)
            session.selectTab(checklist)
            try #require(session.closeTab(checklist))
            #expect(session.graphTab.isSelected && session.graphScope == .global)
            try #require(session.open(try node(pdf, in: session), page: 2))
            #expect(session.graphTab == .background && session.activeTabPath == nil)
            session.closePDF()
            #expect(session.graphTab.isSelected && session.reader.source == nil)
            session.closeGraph()
            #expect(session.graphTab == .closed && session.tabPaths.isEmpty)
        }
    }

    @Test func backFollowsAMovedTabButNeverAReopenedFilename() async throws {
        try await withVault { session in
            try #require(session.open(try node(outline, in: session)))
            let original = try #require(session.tabID(for: outline))
            session.showGraph(.local)
            session.selectTab(checklist)
            session.navigate(.back)
            #expect(session.graphTab.isSelected && session.activeTabPath == outline)
            session.closeGraph()
            session.moveActiveNote(to: methods)
            let moved = try #require(session.activeTabPath)
            try #require(moved.parent == methods && session.tabID(for: moved) == original)
            session.selectTab(checklist)
            session.navigate(.back)
            #expect(session.activeTabPath == moved)
            try #require(session.closeTab(moved))
            #expect(session.activeTabPath == checklist && session.navigationTarget(.back) == nil)
            #expect(session.navigationTarget(.forward) == nil)
            try #require(session.open(try node(moved, in: session)))
            #expect(session.tabID(for: moved) != original)
            session.navigate(.back)
            #expect(session.activeTabPath == checklist && session.navigationTarget(.back) == nil)
        }
    }

    @Test func navigationSkipsThePageAlreadyVisibleAndCancelsPendingSearchReturn() async throws {
        try await withVault { session in
            try #require(session.open(try node(talk, in: session)))
            try #require(session.open(try node(pdf, in: session), page: 2))
            session.reader.go(to: 1)
            #expect(session.navigationTarget(.back)?.tab == session.tabID(for: checklist))
            session.librarySearch.query = "talk"
            #expect(session.librarySearch.submit() == nil)
            session.navigate(.back)
            #expect(session.activeTabPath == checklist && session.reader.source == nil)
            #expect(await session.librarySearch.load(session.librarySearch.request) == nil)
            session.navigate(.forward)
            #expect(session.activeTabPath == talk && session.reader.page == 1)
        }
    }

    @Test func anUnavailablePageOrIndexLeavesTheCurrentEditorAndHistoryIntact() async throws {
        try await withVault { session in
            try #require(session.open(try node(talk, in: session)))
            session.reader.go(to: 2)
            session.selectTab(checklist)
            session.editorText += "\nKeep this draft"
            let file = session.root.appendingPathComponent(pdf.value)
            let saved = try Data(contentsOf: file)
            try FileManager.default.removeItem(at: file)
            session.navigate(.back)
            #expect(session.error != nil && session.activeTabPath == checklist && session.reader.source == nil)
            #expect(session.navigationTarget(.back)?.reader?.location.page == 2)
            try saved.write(to: file)
            let sidecar = session.root.appendingPathComponent(VaultIndex.relativeDatabasePath + "-wal")
            try Data().write(to: sidecar)
            session.error = nil
            session.navigate(.back)
            #expect(session.error != nil && session.activeTabPath == checklist && session.editorText.hasSuffix("Keep this draft"))
            #expect(session.navigationTarget(.back)?.reader?.location.page == 2)
            try FileManager.default.removeItem(at: sidecar)
            session.error = nil
            session.navigate(.back)
            #expect(session.error == nil && session.activeTabPath == talk && session.reader.page == 2)
        }
    }

    @Test func aMoveCannotReplaceAnOpenTabAfterAnExternalDeletion() async throws {
        try await withVault { session in
            let other = VaultPath(methods.value + "/" + outline.name)!
            let file = session.root.appendingPathComponent(other.value)
            try Data("Only remaining copy".utf8).write(to: file)
            try #require(session.openCapturedWith(other))
            try #require(session.open(try node(outline, in: session)))
            try FileManager.default.removeItem(at: file)
            session.moveActiveNote(to: methods)
            #expect(session.error != nil && session.activeTabPath == outline)
            session.navigate(.back)
            #expect(session.activeTabPath == other && session.editorText == "Only remaining copy")
            #expect(session.editorConflict)
        }
    }

    @Test func failedPDFJumpDoesNotSelectTheResultOrConsumeForward() async throws {
        try await withVault { session in
            let note = try node(talk, in: session)
            try #require(session.open(try node(pdf, in: session), page: 2))
            let shown = try #require(session.reader.document)
            session.editorText += "\nDraft before opening Search"
            let drafts = session.pendingDrafts
            session.showGraph()
            session.navigate(.back)
            try FileManager.default.removeItem(at: session.root.appendingPathComponent(pdf.value))
            #expect(!session.openSearchResult(note))
            #expect(session.tabPaths == [checklist] && session.activeTabPath == checklist)
            #expect(session.pendingDrafts == drafts && session.reader.document === shown && session.reader.page == 2)
            #expect(session.navigationTarget(.forward)?.graph == .global)
            #expect(session.error != nil)
        }
    }

    @Test func closingACitedTabReusesItsNeighborsVerifiedPDF() async throws {
        try await withVault { session in
            try #require(session.open(try node(talk, in: session)))
            let shown = try #require(session.reader.document)
            let other = VaultPath("Inbox/The sampling window.md")!
            try #require(session.open(try node(other, in: session)))
            #expect(session.reader.page == 2)
            try #require(session.closeTab(other))
            #expect(session.activeTabPath == talk && session.reader.document === shown && session.reader.page == 1)
        }
    }

    @Test func staleSearchResultCannotOpenAnOldPageBesideNewText() async throws {
        try await withVault { session in
            session.editorText = "[Bathymetry](Sources/Field%20Reading%20Notes.pdf#page=2)"
            try #require(session.saveEditor())
            await session.refresh()
            let search = session.librarySearch
            search.query = "Bathymetry"
            await search.load(search.request)
            let row = try #require(search.rows.first { $0.path == checklist }?.node)
            try #require(row.source == pdf && row.page == 2)
            session.editorText += "\nUnpublished revision"
            try #require(session.open(try node(outline, in: session)))
            session.editorText += "\nOutline draft"
            try #require(session.open(try node(pdf, in: session), page: 1))
            let drafts = session.pendingDrafts
            let file = session.root.appendingPathComponent(checklist.value)
            try Data("Citation removed".utf8).write(to: file)
            #expect(!session.openSearchResult(row))
            #expect(session.activeTabPath == outline && session.reader.page == 1)
            #expect(session.pendingDrafts == drafts)
            #expect(session.error != nil)
            #expect(try String(contentsOf: file, encoding: .utf8) == "Citation removed")
        }
    }

    @Test func retainedResultsRejectADifferentPrimaryCitationEvenWhenTheNoteIsUnchanged() async throws {
        try await withVault { session in
            session.editorText = """
            Bathymetry
            [lost](Missing.pdf#page=1)
            [available](Sources/Field%20Reading%20Notes.pdf#page=2)
            """
            try #require(session.saveEditor())
            let row = try node(checklist, in: session)
            try #require(row.source == pdf && row.page == 2)
            try #require(session.open(try node(outline, in: session)))
            let matches = try await session.discover(.words("Bathymetry"), for: outline).evidence.matches
            let match = try #require(matches.first { $0.path == checklist })
            try FileManager.default.copyItem(at: session.root.appendingPathComponent(pdf.value),
                                             to: session.root.appendingPathComponent("Missing.pdf"))
            await session.refresh()
            let current = try node(checklist, in: session)
            try #require(current.revision == row.revision && current.page == 1)
            #expect(!session.openMatch(match))
            #expect(!session.openSearchResult(row))
            #expect(session.activeTabPath == outline)
            #expect(session.openSearchResult(current))
            #expect(session.reader.source == VaultPath("Missing.pdf") && session.reader.page == 1)
        }
    }

    @Test func citationChosenBySearchSurvivesATabSwitchAndRefresh() async throws {
        try await withVault { session in
            session.editorText = """
            [lost](Missing.pdf#page=1)
            [available](Sources/Field%20Reading%20Notes.pdf#page=2)
            """
            #expect(session.saveEditor())
            let found = try node(checklist, in: session)
            #expect(found.source == pdf)
            #expect(session.openSearchResult(found))
            #expect(session.reader.page == 2)
            let outlineNode = try node(outline, in: session)
            #expect(session.open(outlineNode))
            session.selectTab(checklist)
            #expect(session.reader.source == pdf)
            #expect(session.reader.page == 2)
            await session.refresh()
            #expect(session.reader.source == pdf)
            #expect(session.reader.page == 2)
        }
    }
}

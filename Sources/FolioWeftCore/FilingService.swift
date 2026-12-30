import Foundation

public enum FilingSuggestion: Codable, Equatable, Sendable {
    case folder(VaultPath)
    case leaveInInbox
}

public enum FilingDecision: Sendable {
    case folder(VaultPath)
    case leaveInInbox
}

extension VaultPath {
    package var isInInbox: Bool { value.split(separator: "/").first?.lowercased() == "inbox" }

    fileprivate func inboxDestination(in folders: [VaultPath]) -> VaultPath? {
        guard !isInInbox else { return nil }
        let candidates = folders.filter { $0.value.lowercased() == "inbox" }
        return candidates.count == 1 ? candidates.first : nil
    }
}

extension VaultActivityLog {
    /// Reserve the original name and offer the same review controls for
    /// unanswered passages and for decisions missing their frozen input.
    var unreviewedCaptures: [UUID: VaultPath] {
        var captures: [UUID: VaultPath] = [:]
        var choices = Set<UUID>()
        var marked = Set<UUID>()
        for record in records {
            switch record.event {
            case .capture(let id, let path, _, _): captures[id] = path
            case .filingChoice(let id, _, _, _): choices.insert(id)
            case .blindFilingMarked(let id): marked.insert(id)
            default: break
            }
        }
        for id in choices.subtracting(marked) { captures[id] = nil }
        if !marked.isDisjoint(with: choices) {
            for answer in blindSnapshots() { captures[answer.noteID] = nil }
        }
        return captures
    }
}

extension VaultMoves.WorkspaceHistory {
    /// A live review still has to verify the receipt, the current file and uniqueness.
    package var unreviewedCaptureIDs: Set<UUID> { Set(log.unreviewedCaptures.keys) }
}

public struct FilingReview: Sendable {
    public let id: UUID
    public let path: VaultPath
    public let folders: [VaultPath]
    /// The Inbox is a separate decision and is never offered to the model as a folder.
    package let returnToInbox: VaultPath?
    /// Why the model will not be asked. For a blind check only a list of folders that is
    /// too long is named, because then every note says so.
    public let issue: FilingIssue?

    package let noteID: UUID
    fileprivate let service: FilingService
    fileprivate let document: NoteDocument
    fileprivate var markdown: String { document.markdown }
    fileprivate let status: EvidenceAccess.FilingStatus
    fileprivate let input: QuoteInput?
    fileprivate let receipt = ModelRequestReceipt()

    /// Reuse a review only while its saved note, choices and permissions still match.
    package func canRetain(in graph: IndexedGraph, allFolders: [VaultPath], history: VaultMoves.WorkspaceHistory) -> Bool {
        guard graph.node(at: path)?.documentID == noteID,
              !graph.nodes.contains(where: { $0.path != path && $0.documentID == noteID }),
              let status = EvidenceAccess.filingStatus(in: history.log, for: document) else { return false }
        guard matches(allFolders: allFolders, status: status) else { return false }
        // A coarse timestamp would require hashing on the UI thread.
        // Recreate that review on the worker instead.
        if let input {
            guard input.stamp?.supportsReuse != false,
                  service.quoteInput(document, history: history.log) == input else { return false }
        }
        return true
    }

    fileprivate func matches(allFolders: [VaultPath], status: EvidenceAccess.FilingStatus) -> Bool {
        status == self.status
            && path.inboxDestination(in: allFolders) == returnToInbox
            && hasFolders(VaultMoves.filingFolders(in: allFolders))
    }

    private func hasFolders(_ others: [VaultPath]) -> Bool {
        others.elementsEqual(folders) { $0.value.utf8.elementsEqual($1.value.utf8) }
    }

    /// The model was asked about this note in a state that has passed. A blind check has no input and never says so.
    package func hasChanged(since asked: FilingReview, edited: Bool) -> Bool {
        guard let input, asked.noteID == noteID else { return false }
        return edited || input != asked.input || !hasFolders(asked.folders)
            || !markdown.utf8.elementsEqual(asked.markdown.utf8)
    }

    /// Reads no file, unlike the request itself, which is checked again when the owner opens it.
    package var wasSent: Bool {
        get async { await receipt.request != nil }
    }

    /// Available even when the provider failed or returned an unusable answer.
    public var lastSuggestionRequest: PreparedModelRequest? {
        get async {
            guard !status.marked, let request = await receipt.request,
                  (try? service.isCurrent(self)) == true else { return nil }
            return request
        }
    }
}

public struct FilingAdvice: Sendable {
    public let reviewID: UUID
    public let suggestion: FilingSuggestion
    public let request: PreparedModelRequest
    fileprivate let provider: String?
    private let note: (id: UUID, markdown: String, status: EvidenceAccess.FilingStatus)

    fileprivate init(for review: FilingReview, suggestion: FilingSuggestion, request: PreparedModelRequest) {
        reviewID = review.id
        note = (review.noteID, review.markdown, review.status)
        self.suggestion = suggestion
        self.request = request
        // Record the server whose advice was visible, even after a later settings change.
        // Keep private endpoint paths and credential references out of portable notes.
        provider = review.service.reviewedModel.map { model in
            if model.provider == .custom {
                return "custom-" + SourceObservation.digest(of: Data(model.endpoint.absoluteString.utf8)).prefix(16)
            }
            return model.provider.rawValue
        }
    }

    /// A new folder brings a new review. What the owner saw for the same text still counts.
    fileprivate func concerns(_ review: FilingReview) -> Bool {
        note.id == review.noteID && note.status == review.status && note.markdown.utf8.elementsEqual(review.markdown.utf8)
    }
}

/// A manual filing request has no path to a blind snapshot or an automatic call.
package struct ReviewedFiling: Identifiable, Sendable {
    package let id = UUID()
    package let destination: ReviewedModel
    package let request: PreparedModelRequest
    fileprivate let review: FilingReview

    package var currentPreview: PreparedModelRequest? {
        get async { (try? review.service.isCurrent(review)) == true ? request : nil }
    }
}

public struct FilingResolution: Sendable {
    public let path: VaultPath
    public let blindChoiceID: UUID?
}

public struct BlindFilingSnapshot: Codable, Equatable, Sendable {
    public let path: VaultPath
    public let markdown: String
    public let candidateFolders: [VaultPath]
}

public enum FilingError: LocalizedError, Equatable {
    case staleReview
    case duplicateIdentity
    case unavailableFolder

    public var errorDescription: String? {
        switch self {
        case .staleReview: "The note, its source or its filing choices changed. Reopen filing and try again."
        case .duplicateIdentity: "Another note has the same ID. Resolve the duplicate and refresh the vault."
        case .unavailableFolder: "Choose one of the folders offered for this note."
        }
    }
}

public struct FilingService: Sendable {
    private let id = UUID()
    private let files: VaultTransaction
    private let moves: VaultMoves
    private let index: VaultIndex
    private let rebuildsIndex: Bool
    private let model: (any LocalModelProvider)?
    package var hasModel: Bool { model != nil }
    package let reviewedModel: ReviewedModel?
    private let providerReadLock: NSLock
    private let context = ModelContextBuilder()
    private let blindRequests = BlindRequests()

    public init(root: URL, model: (any LocalModelProvider)? = LMStudioModel()) throws {
        try self.init(index: VaultIndex(root: root), model: model, rebuildsIndex: true)
    }

    public init(index: VaultIndex, model: (any LocalModelProvider)? = LMStudioModel()) throws {
        try self.init(index: index, model: model, rebuildsIndex: false)
    }

    package init(index: VaultIndex, model: (any LocalModelProvider)?, providerReadLock: NSLock,
                 reviewedModel: ReviewedModel? = nil) throws {
        try self.init(index: index, model: model, rebuildsIndex: false, providerReadLock: providerReadLock,
                      reviewedModel: reviewedModel)
    }

    private init(index: VaultIndex, model: (any LocalModelProvider)?, rebuildsIndex: Bool,
                 providerReadLock: NSLock = NSLock(), reviewedModel: ReviewedModel? = nil) throws {
        files = try VaultTransaction(root: index.root)
        moves = try VaultMoves(index: index)
        self.index = index
        self.model = reviewedModel == nil ? model : nil
        self.reviewedModel = reviewedModel
        self.rebuildsIndex = rebuildsIndex
        self.providerReadLock = providerReadLock
    }

    /// Reads the current note, rather than the immutable capture retained in the activity log.
    public func prepare(_ note: VaultPath, expectedMarkdown: String? = nil) throws -> FilingReview? {
        guard !note.isMetadata, note.name.lowercased().hasSuffix(".md"),
              let markdown = try files.read(note) else { return nil }
        if let expectedMarkdown, !markdown.elementsEqual(expectedMarkdown.utf8) { throw FilingError.staleReview }
        let current = try NoteDocument(path: note, bytes: markdown)
        guard let noteID = current.metadata.id, current.metadata.isPassage else { return nil }

        if rebuildsIndex { _ = try index.rebuild(reporting: nil) }
        let records = try index.notes(withID: noteID)
        guard records.count < 2 else { throw FilingError.duplicateIdentity }
        guard let indexed = records.first, indexed.path == note,
              indexed.revision == SourceObservation.digest(of: markdown) else { throw FilingError.staleReview }
        guard let state = try state(for: current, id: noteID) else { return nil }
        let folders = VaultMoves.filingFolders(in: state.inventory.folders)
        // The workspace says so if the list is too long. That sentence must not come
        // or go with a blind check, so then no note gets a source check or a request.
        var issue: FilingIssue? = try isTooLong(folders, at: note) ? .tooManyFolders : nil
        var input: QuoteInput?
        // Anything else would tell something about this note. A blind check keeps it to itself.
        if issue == nil, model != nil || reviewedModel != nil, note.isInInbox, !state.status.marked {
            if folders.isEmpty {
                issue = .noFolders
            } else if !Self.hasFilingText(current.filingText.body, at: note) {
                issue = .noText
            } else {
                input = quoteInput(current, history: state.activity.log)
                if input == nil { issue = .unreadableSource }
            }
        }
        return FilingReview(
            id: UUID(), path: note, folders: folders,
            returnToInbox: note.inboxDestination(in: state.inventory.folders), issue: issue,
            noteID: noteID, service: self, document: current, status: state.status, input: input
        )
    }

    /// An unreadable source or catalog must not disable manual filing.
    /// Never look up today's PDF for a frozen blind decision.
    fileprivate func quoteInput(_ document: NoteDocument, history: VaultActivityLog) -> QuoteInput? {
        guard let id = document.metadata.id, let receipt = history.captureReceipt(id) else { return nil }
        return try? QuoteInput(receipt: receipt, source: document.primaryCitation?.target,
                               files: files, catalog: SourceCatalog.read(from: files))
    }

    /// A suggestion or the reason why there is none. Nil if nothing may be said, above all for a blind check.
    public func answer(for review: FilingReview) async throws -> Result<FilingAdvice, FilingIssue>? {
        guard review.service.id == id, review.path.isInInbox, !review.status.marked, let model else { return nil }
        do {
            let request = try suggestionRequest(for: review)
            return .success(try await perform(review, request) { try await model.complete(request) })
        } catch let issue as FilingIssue {
            return mayExplain(review) ? .failure(issue) : nil
        }
    }

    package func preview(for review: FilingReview) async throws -> ReviewedFiling? {
        guard let reviewedModel, review.service.id == id, review.path.isInInbox, !review.status.marked else { return nil }
        let request = try suggestionRequest(for: review)
        guard try await isStillCurrent(review) else { return nil }
        return ReviewedFiling(destination: reviewedModel, request: request, review: review)
    }

    package func sendReviewed(_ preview: ReviewedFiling, apiKey: String) async throws -> FilingAdvice {
        guard preview.review.service.id == id, let reviewedModel, reviewedModel == preview.destination else {
            throw FilingError.staleReview
        }
        let call = try reviewedModel.call(for: preview.request, apiKey: apiKey, budget: ReviewedModel.filingBudget)
        return try await perform(preview.review, preview.request) { try await ChatCompletions.send(call) }
    }

    private func suggestionRequest(for review: FilingReview) throws -> PreparedModelRequest {
        if let issue = review.issue { throw issue }
        guard let input = review.input else { throw FilingIssue.unreadableSource }
        var verifier = QuoteVerifier(files: files)
        let evidence: QuoteEvidence
        do {
            evidence = try verifier.check(input, noteID: review.noteID, capturedAt: review.document.metadata.capturedAt,
                                          quote: review.document.quote, page: review.document.primaryCitation?.pdfPage)
        } catch EvidenceError.stale {
            throw FilingIssue.changed
        } catch {
            try Task.checkCancellation()
            throw FilingIssue.unreadableSource
        }
        return try filingRequest(note: review.document, folders: review.folders, evidence: evidence)
    }

    private func perform(_ review: FilingReview, _ request: PreparedModelRequest,
                         send: () async throws -> String) async throws -> FilingAdvice {
        guard try await isStillCurrent(review) else { throw FilingIssue.changed }
        try Task.checkCancellation()
        let output: Result<String, any Error>
        do { output = .success(try await send()) } catch { output = .failure(error) }
        await review.receipt.record(request)
        try Task.checkCancellation()
        guard try await isStillCurrent(review) else { throw FilingIssue.changed }
        do {
            return FilingAdvice(for: review, suggestion: try Self.suggestion(from: output.get(), offered: review.folders), request: request)
        } catch let error as LocalModelError {
            throw FilingIssue(error) ?? error
        }
    }

    /// A second FolioWeft can hold the vault for a moment. That must not cost the owner a finished answer.
    private func isStillCurrent(_ review: FilingReview) async throws -> Bool {
        for _ in 0..<20 {
            do { return try isCurrent(review) } catch VaultTransactionError.busy {}
            try await Task.sleep(for: .milliseconds(100))
        }
        return try isCurrent(review)
    }

    /// A mark or a protected copy can arrive from another program while the model is answering. The policy
    /// that admits a note to the model decides here too, for the note as it is now. In doubt nothing is said.
    private func mayExplain(_ review: FilingReview) -> Bool {
        let status = try? providerReadLock.withLock { () -> EvidenceAccess.FilingStatus? in
            guard let bytes = try files.read(review.path) else { return nil }
            let note = try NoteDocument(path: review.path, bytes: bytes)
            guard note.metadata.id == review.noteID else { return nil }
            return EvidenceAccess.filingStatus(in: try VaultActivityFile(reading: files.read).log, for: note)
        }
        return status?.marked == false
    }

    /// Commits the owner's decision before returning a blind-check ID that may be sent to the model.
    public func choose(
        _ decision: FilingDecision, for review: FilingReview, shownSuggestion: FilingAdvice? = nil,
        protecting drafts: [VaultPath: String] = [:]
    ) throws -> FilingResolution {
        guard let current = try currentState(for: review) else { throw FilingError.staleReview }
        let shown = review.status.marked || shownSuggestion?.concerns(review) != true ? nil : shownSuggestion
        if shown?.reviewID == review.id,
           quoteInput(review.document, history: current.activity.log) != review.input {
            throw FilingError.staleReview
        }
        let choice: VaultActivity.FilingChoice
        let destination: VaultPath?
        switch decision {
        case .folder(let folder):
            guard review.folders.contains(where: { $0.value.utf8.elementsEqual(folder.value.utf8) }) else {
                throw FilingError.unavailableFolder
            }
            choice = shown?.suggestion == .folder(folder) ? .accepted(folder: folder) : .choseAnother(folder: folder)
            destination = folder
        case .leaveInInbox:
            guard review.path.isInInbox || review.returnToInbox != nil else { throw FilingError.unavailableFolder }
            choice = .leftInInbox
            destination = review.returnToInbox
        }

        let choiceRecord = activity(.filingChoice(
            noteID: review.noteID, choice: choice, suggestionWasShown: shown != nil,
            suggestion: shown.map { .init(destination: $0.suggestion, modelID: $0.request.modelID, provider: $0.provider) }))
        var records = [choiceRecord]
        if review.status.needsSnapshot {
            let snapshot = BlindFilingSnapshot(path: review.path, markdown: review.markdown, candidateFolders: review.folders)
            // Using the note ID makes a second attempt to freeze a different first choice conflict at commit.
            records.append(activity(.blindFilingSnapshot(noteID: review.noteID, choiceID: choiceRecord.id, snapshot: snapshot),
                                    id: review.noteID))
        }

        let path: VaultPath
        if let folder = destination, folder != review.path.parent {
            path = try moves.protecting(drafts).move(
                review.path, to: folder, expectedMarkdown: review.markdown, recording: records,
                basedOn: current.activity, inventory: current.inventory, returningToInbox: folder == review.returnToInbox
            )
        } else {
            // Confirming the current folder still needs an atomic owner choice.
            let markdown = Data(review.markdown.utf8)
            try files.commit([
                .init(path: review.path, expected: markdown, replacement: markdown),
                try current.activity.change(appending: records),
            ], checkingInventory: current.inventory)
            path = review.path
        }
        return FilingResolution(path: path, blindChoiceID: review.status.needsSnapshot ? choiceRecord.id : nil)
    }

    /// An unanswered mark has no snapshot, so it cannot produce a pending model request.
    public func pendingBlindChecks() throws -> [UUID] {
        try VaultActivityFile(reading: files.read).log.pendingBlindSnapshots().map(\.choiceID)
    }

    /// Safe to retry after relaunch. The context is rebuilt only from the frozen owner choice record.
    public func finishBlindCheck(_ choiceID: UUID) async throws {
        try await finishBlindCheck(choiceID) { try $0() }
    }

    package typealias Commit = @Sendable (@escaping @Sendable () throws -> Void) async throws -> Void

    /// Only the final validation and write need to share the editor's writer.
    package func finishBlindCheck(_ choiceID: UUID, serializing commit: Commit) async throws {
        try Task.checkCancellation()
        guard let model, await blindRequests.begin(choiceID) else { return }
        do {
            try await completeBlindCheck(choiceID, model: model, serializing: commit)
        } catch {
            await blindRequests.end(choiceID)
            throw error
        }
        await blindRequests.end(choiceID)
    }

    private func completeBlindCheck(
        _ choiceID: UUID, model: any LocalModelProvider, serializing commit: Commit
    ) async throws {
        guard let pending = try pendingCheck(choiceID) else { return }
        let snapshot = pending.snapshot
        let document = try NoteDocument(path: snapshot.path, bytes: Data(snapshot.markdown.utf8))
        var request: PreparedModelRequest?
        var suggestion: FilingSuggestion?
        var issue: FilingIssue?
        do {
            let prepared = try filingRequest(note: document, folders: snapshot.candidateFolders)
            try Task.checkCancellation()
            guard try pendingCheck(choiceID) == pending else { return }
            try Task.checkCancellation()
            request = prepared
            suggestion = try Self.suggestion(from: await model.complete(prepared), offered: snapshot.candidateFolders)
        } catch let reason as FilingIssue {
            issue = reason
        } catch let error as LocalModelError where error == .invalidResponse || error == .answerCutOff {
            // A completed but unusable reply is a recorded hold. Transport failures remain pending.
            issue = FilingIssue(error)
        }
        try Task.checkCancellation()
        try await commit { [request, suggestion, issue] in
            try Task.checkCancellation()
            let current = try VaultActivityFile(reading: files.read)
            guard PendingCheck(choiceID, in: current.log) == pending else { return }
            let result = activity(.blindFilingResult(choiceID: choiceID, suggestion: suggestion, request: request,
                                                     issue: issue.map(RecordedFilingIssue.init)))
            try files.commit([current.change(appending: [result])])
        }
    }

    /// Appends for other captures are harmless. Replacing the decision under
    /// the same UUID must never attach an in-flight reply to another choice.
    private struct PendingCheck: Equatable, Sendable {
        let choice: VaultActivity
        let snapshot: BlindFilingSnapshot

        init?(_ id: UUID, in log: VaultActivityLog) {
            let candidates = log.pendingBlindSnapshots().filter { $0.choiceID == id }
            guard candidates.count == 1, let snapshot = candidates.first?.snapshot,
                  let choice = log.records.first(where: { $0.id == id }) else { return nil }
            self.choice = choice
            self.snapshot = snapshot
        }
    }

    private func pendingCheck(_ choiceID: UUID) throws -> PendingCheck? {
        try providerReadLock.withLock {
            try Task.checkCancellation()
            return try PendingCheck(choiceID, in: VaultActivityFile(reading: files.read).log)
        }
    }

    private var target: (id: String, budget: ModelContextBudget, provider: ReviewedModel.Provider?)? {
        if let model { return (model.modelID, model.budget, nil) }
        if let reviewedModel { return (reviewedModel.modelID, ReviewedModel.filingBudget, reviewedModel.provider) }
        return nil
    }

    private func filingRequest(note: NoteDocument, folders: [VaultPath],
                               evidence: QuoteEvidence? = nil) throws -> PreparedModelRequest {
        guard let target else { throw LocalModelError.unavailable }
        guard !folders.isEmpty else { throw FilingIssue.noFolders }
        let prepared: ModelContextBuilder.FilingRequest
        do {
            prepared = try context.filing(
                note: note, offeredFolders: folders, modelID: target.id, budget: target.budget,
                evidence: evidence, provider: target.provider)
        } catch LocalModelError.contextTooSmall {
            throw FilingIssue.outOfRoom
        }
        guard Set(prepared.includedFolders) == Set(folders) else { throw FilingIssue.tooManyFolders }
        // Truncation or removing links can leave a citation as the entire input.
        guard Self.hasFilingText(prepared.bodyForEligibility, at: note.path) else {
            throw Self.hasFilingText(note.filingText.body, at: note.path) ? FilingIssue.outOfRoom : .noText
        }
        return prepared.request
    }

    /// Looks at the folders alone. If they don't fit without a note, they fit
    /// with none, so the answer is the same for every note in the Inbox.
    private func isTooLong(_ folders: [VaultPath], at note: VaultPath) throws -> Bool {
        guard note.isInInbox, let target else { return false }
        let empty = try NoteDocument(path: note, bytes: Data())
        guard let prepared = try? context.filing(note: empty, offeredFolders: folders, modelID: target.id,
                                                 budget: target.budget, provider: target.provider) else { return false }
        return prepared.includedFolders.count < Set(folders).count
    }

    private static func hasFilingText(_ body: String, at path: VaultPath) -> Bool {
        let prose = NoteDocument.explanationBody(body, path: path, isCapture: true)
        if prose.contains(where: { !$0.isWhitespace && $0 != ">" }) { return true }
        return body.split(whereSeparator: \.isNewline).contains {
            $0.hasPrefix(">") && $0.dropFirst().contains(where: { !$0.isWhitespace })
        }
    }

    private struct ReviewState {
        let activity: VaultActivityFile
        let inventory: VaultTransaction.Inventory
        let status: EvidenceAccess.FilingStatus
    }

    /// Validate the same evidence for preparation, dispatch, inspection and choice.
    /// Both kinds of choice recheck this inventory under the write lock.
    private func state(for document: NoteDocument, id: UUID) throws -> ReviewState? {
        try files.withIndexAccess { inventory, read, _ in
            guard try read(document.path) == Data(document.markdown.utf8),
                  try index.hasUniqueIdentity(id, at: document.path, in: inventory, read: read) else { return nil }
            let activity = try VaultActivityFile(reading: read)
            guard let status = EvidenceAccess.filingStatus(in: activity.log, for: document)
            else { return nil }
            return ReviewState(activity: activity, inventory: inventory, status: status)
        }
    }

    private func currentState(for review: FilingReview) throws -> ReviewState? {
        guard review.service.id == id, let current = try state(for: review.document, id: review.noteID),
              review.matches(allFolders: current.inventory.folders, status: current.status)
        else { return nil }
        return current
    }

    fileprivate func isCurrent(_ review: FilingReview) throws -> Bool {
        // Preparation and choices are already serialized by the workspace.
        // Provider dispatch, response and inspection run on independent tasks.
        try providerReadLock.withLock {
            try Task.checkCancellation()
            guard let input = review.input, let current = try currentState(for: review) else { return false }
            return quoteInput(review.document, history: current.activity.log) == input
        }
    }

    private static func suggestion(from output: String, offered: [VaultPath]) throws -> FilingSuggestion {
        // A local model may wrap the entire answer in one JSON fence. Never extract
        // a proposal from surrounding prose or accept duplicate keys collapsed by a decoder.
        var body = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```json") {
            let lines = body.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard lines.count >= 3, lines.first == "```json", lines.last == "```" else { throw FilingIssue.unreadableAnswer }
            body = lines.dropFirst().dropLast().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let format = /\{\s*"folder"\s*:\s*(null|"(?:[^"\\]|\\.)*")\s*\}/
        guard let match = body.wholeMatch(of: format) else { throw FilingIssue.unreadableAnswer }
        if match.1 == "null" { return .leaveInInbox }
        guard let proposed = try? JSONDecoder().decode(String.self, from: Data(match.1.utf8)) else {
            throw FilingIssue.unreadableAnswer
        }
        guard let folder = offered.first(where: { $0.value.utf8.elementsEqual(proposed.utf8) }) else {
            let issue = FilingIssue.named(proposed)
            // Only a space, a control character or a quotation mark is wrong. The owner does have the folder that would be shown.
            throw offered.contains { issue == .unknownFolder($0.value) } ? .unreadableAnswer : issue
        }
        return .folder(folder)
    }

    private func activity(_ event: VaultActivity.Event, id: UUID = UUID()) -> VaultActivity {
        VaultActivity(id: id, occurredAt: .now, event: event)
    }

    private actor BlindRequests {
        private var pending: Set<UUID> = []

        func begin(_ id: UUID) -> Bool { pending.insert(id).inserted }
        func end(_ id: UUID) { pending.remove(id) }
    }
}

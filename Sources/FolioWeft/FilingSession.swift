import FolioWeftCore
import Foundation
import Observation

@MainActor
@Observable
final class FilingSession {
    private var service: FilingService
    private let publisher: WorkspacePublication
    @ObservationIgnored private(set) var preparation: Task<Void, Never>?
    @ObservationIgnored private var suggestionTask: Task<Void, Never>?
    @ObservationIgnored private(set) var checkingChoices: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastBlindCheck: Task<Void, Never>?
    @ObservationIgnored private var stopped = false
    private var unreviewedCaptureIDs = Set<UUID>()
    // An experiment applies only to new PDF captures in this open vault.
    var sampleBlindChecks = false
    /// By note, because the owner can look at several before deciding on the first.
    @ObservationIgnored private var seenAdvice: [UUID: FilingAdvice] = [:]
    /// The passage the owner opened or saved while the model hasn't been asked yet. The app refreshes whenever
    /// it comes to the front, and that must not cost the owner the suggestion for a note opened with the same click.
    @ObservationIgnored private var waitingToAsk: UUID?
    /// The last state of a note that the model was asked about.
    @ObservationIgnored private var asked: FilingReview?
    @ObservationIgnored private var editedSinceAsked = false
    private(set) var review: FilingReview?
    private(set) var advice: FilingAdvice?
    private var answerIssue: FilingIssue?
    private(set) var hasSuggestionRequest = false
    private(set) var preparationFailed = false
    private(set) var preview: ReviewedFiling?
    private(set) var manualBusy = false
    private(set) var manualError: String?
    var reviewedModel: ReviewedModel? { service.reviewedModel }

    init(index: VaultIndex, model: (any LocalModelProvider)?, publisher: WorkspacePublication,
         reviewedModel: ReviewedModel? = nil) throws {
        self.publisher = publisher
        service = try FilingService(index: index, model: model, providerReadLock: publisher.lock,
                                    reviewedModel: reviewedModel)
    }

    /// Keep any advice the owner already saw for a later decision, even
    /// after switching off requests. Retire work owned by the old service.
    func configure(index: VaultIndex, route: ModelRoute) throws {
        let next = try FilingService(index: index, model: route.local, providerReadLock: publisher.lock,
                                     reviewedModel: route.destination)
        clear()
        waitingToAsk = nil
        asked = nil
        cancelBlindChecks()
        service = next
        resumePendingChecks()
    }

    /// Why there is no suggestion. The service never gives a reason that belongs to a blind check.
    var suggestionIssue: FilingIssue? { review?.issue ?? answerIssue }

    func updateHistory(_ history: VaultMoves.WorkspaceHistory) {
        unreviewedCaptureIDs = history.unreviewedCaptureIDs
    }

    func requiresReview(_ note: NoteDocument) -> Bool {
        guard note.metadata.isPassage, note.metadata.id != nil else { return false }
        return note.path.isInInbox || needsDecision(for: note)
    }

    func needsDecision(for note: NoteDocument) -> Bool {
        note.metadata.id.map(unreviewedCaptureIDs.contains) == true
    }

    /// Counts for this one opening of the note, until the model is asked or the owner decides. Nil for an opening without a request.
    /// A filed note doesn't wait. Undoing its filing later must not ask on its own.
    func expectSuggestion(for note: NoteDocument?) {
        waitingToAsk = note?.path.isInInbox == true ? note?.metadata.id : nil
    }

    func prepare(_ note: NoteDocument, failed: @escaping (Error) -> Void) {
        guard !stopped else { return }
        clear()
        preparation = Task { [weak self, publisher, service] in
            guard !Task.isCancelled else { return }
            do {
                let review = try await publisher.review(note, using: service)
                guard let self, !Task.isCancelled else { return }
                self.preparation = nil
                self.review = review
                guard let review else { return }
                if self.waitingToAsk == review.noteID {
                    self.requestAdvice(for: review)
                } else if let asked = self.asked, review.hasChanged(since: asked, edited: self.editedSinceAsked) {
                    // The change also withdrew the review that was waiting for the answer.
                    self.answerIssue = .changed
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.preparation = nil
                self.preparationFailed = true
                failed(error)
            }
        }
    }

    private func requestAdvice(for review: FilingReview) {
        // The PDF or the folders can still be put in order while the note is open.
        guard service.hasModel, review.issue == nil else { return }
        waitingToAsk = nil
        asked = review
        editedSinceAsked = false
        suggestionTask = Task { [weak self, service] in
            // The answer has just passed the vault's policy. Nothing here may read the vault again before it shows.
            guard let answer = try? await service.answer(for: review) else { return }
            let wasSent = await review.wasSent
            guard !Task.isCancelled, let self, self.review?.id == review.id else { return }
            switch answer {
            case .success(let advice):
                self.advice = advice
                self.hasSuggestionRequest = true
            case .failure(let issue):
                self.answerIssue = issue
                self.hasSuggestionRequest = wasSent && issue != .changed
            }
        }
    }

    func reviewSuggestion() {
        guard let review, reviewedModel != nil, preview == nil, !manualBusy else { return }
        manualBusy = true
        manualError = nil
        suggestionTask = Task { [weak self, service] in
            let prepared = try? await service.preview(for: review)
            guard !Task.isCancelled, let self, self.review?.id == review.id else { return }
            self.manualBusy = false
            self.preview = prepared
            if prepared == nil && self.suggestionIssue == nil {
                self.manualError = "No suggestion is available for this passage."
            }
        }
    }

    func cancelPreview() { preview = nil }

    func confirm(_ id: UUID) {
        guard let preview, preview.id == id, let review, !manualBusy else { return }
        self.preview = nil
        manualBusy = true
        advice = nil
        answerIssue = nil
        asked = review
        editedSinceAsked = false
        suggestionTask = Task { [weak self, service] in
            do {
                let key = try await ModelKeychain.shared.key(for: preview.destination)
                try Task.checkCancellation()
                let advice = try await service.sendReviewed(preview, apiKey: key)
                guard !Task.isCancelled, let self, self.review?.id == review.id else { return }
                self.advice = advice
                self.hasSuggestionRequest = true
                self.manualBusy = false
            } catch {
                let canInspect = await review.lastSuggestionRequest != nil
                guard !Task.isCancelled, let self, self.review?.id == review.id else { return }
                self.manualBusy = false
                self.hasSuggestionRequest = canInspect
                if let issue = error as? FilingIssue {
                    if canInspect { self.answerIssue = issue }
                    else { self.manualError = "No suggestion is available for this passage." }
                } else {
                    self.manualError = error.localizedDescription
                }
            }
        }
    }

    /// Typing withdraws the review, even if the owner takes every letter back.
    func noteEdited() {
        if let asked, review?.noteID == asked.noteID { editedSinceAsked = true }
        clear()
    }

    /// What the owner has seen stays. The service checks whether it still concerns the note.
    func clear() {
        preparation?.cancel()
        preparation = nil
        suggestionTask?.cancel()
        suggestionTask = nil
        preview = nil
        manualError = nil
        manualBusy = false
        advice = nil
        answerIssue = nil
        review = nil
        hasSuggestionRequest = false
        preparationFailed = false
    }

    /// A tab change clears visible advice. Leaving the vault also retires
    /// pending work and the record of which suggestions have been seen.
    func stop() {
        stopped = true
        clear()
        seenAdvice.removeAll()
        waitingToAsk = nil
        asked = nil
        cancelBlindChecks()
    }

    private func cancelBlindChecks() {
        for task in checkingChoices.values { task.cancel() }
        checkingChoices.removeAll()
        lastBlindCheck = nil
    }

    func markAdviceVisible(reviewID: UUID) {
        guard let review, review.id == reviewID, let advice else { return }
        seenAdvice[review.noteID] = advice
    }

    func choose(
        _ decision: FilingDecision, for review: FilingReview, protecting drafts: [VaultPath: String]
    ) throws -> FilingResolution {
        guard !stopped, self.review?.id == review.id else { throw FilingError.staleReview }
        let resolution = try service.choose(decision, for: review, shownSuggestion: seenAdvice[review.noteID], protecting: drafts)
        clear()
        seenAdvice[review.noteID] = nil
        waitingToAsk = nil
        asked = nil
        if let choiceID = resolution.blindChoiceID { requestBlindCheck(choiceID) }
        return resolution
    }

    func resumePendingChecks() {
        guard !stopped, service.hasModel, let pending = try? service.pendingBlindChecks() else { return }
        for choiceID in pending { requestBlindCheck(choiceID) }
    }

    private func requestBlindCheck(_ choiceID: UUID) {
        guard !stopped, service.hasModel, checkingChoices[choiceID] == nil else { return }
        // Drain blind checks sequentially so pending checks don't saturate a single local model endpoint.
        let previous = lastBlindCheck
        let task = Task { [weak self, service, publisher] in
            if let previous { await previous.value }
            guard !Task.isCancelled else { return }
            // The provider may ignore cancellation. Admit only the final
            // recheck and commit to the same critical section used by Save.
            try? await service.finishBlindCheck(choiceID) { commit in
                try await MainActor.run {
                    try Task.checkCancellation()
                    try publisher.write(commit)
                }
            }
            // Cancellation removed this task. A replacement may now own the same choice.
            guard !Task.isCancelled else { return }
            self?.checkingChoices[choiceID] = nil
            if self?.checkingChoices.isEmpty == true { self?.lastBlindCheck = nil }
        }
        checkingChoices[choiceID] = task
        lastBlindCheck = task
    }
}

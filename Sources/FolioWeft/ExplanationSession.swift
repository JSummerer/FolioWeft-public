import FolioWeftCore
import Foundation
import Observation

enum ExplanationArm: String, CaseIterable {
    case withRelationships = "With relationships"
    case withoutRelationships = "Without relationships"

    var relationships: ExplanationRelationships {
        self == .withRelationships ? .included : .excluded
    }
}

@MainActor
@Observable
final class ExplanationSession {
    struct Attempt {
        let omissions: [ExplanationOmission]
        var invocation: ExplanationRequest?
        var attempted = false
        var response: String?
        var error: String?
    }

    struct Review: Identifiable {
        let id = UUID()
        let arm: ExplanationArm
        let destination: ReviewedModel
        let invocation: ExplanationRequest
        let request: PreparedModelRequest
    }

    private var service: ExplanationService
    private(set) var comparison: ReviewedModel?
    private(set) var localID: String?
    private(set) var review: Review?
    @ObservationIgnored private var task: Task<Void, Never>?
    private(set) var selectionID = UUID()
    private(set) var inspectionVersion = UUID()
    private(set) var selection: ExplanationSelection?
    private(set) var selectionError: String?
    private(set) var attempts: [ExplanationArm: Attempt] = [:]
    private(set) var running: ExplanationArm?

    init(index: VaultIndex, model: (any LocalModelProvider)?, comparison: ReviewedModel? = nil) throws {
        service = try ExplanationService(index: index, model: model)
        localID = model?.modelID
        self.comparison = comparison
    }

    func configure(index: VaultIndex, route: ModelRoute) throws {
        let model = route.local
        service = try ExplanationService(index: index, model: model)
        localID = model?.modelID
        comparison = route.destination
        if let selection { select(first: selection.first.path, second: selection.second.path) }
        else { stop() }
    }

    func stop() {
        task?.cancel()
        task = nil
        review = nil
        selectionID = UUID()
        selection = nil
        selectionError = nil
        attempts.removeAll()
        running = nil
    }

    func select(first: VaultPath, second: VaultPath) {
        stop()
        do {
            selection = try service.selection(first: first, second: second)
        } catch {
            selectionError = error.localizedDescription
        }
    }

    private static let changedSource = "A PDF changed or is missing. Reopen this comparison to check the sources."

    func refreshSources() {
        // A log-only refresh can withdraw access without changing either PDF.
        if selection != nil { inspectionVersion = UUID() }
        guard let selection, selectionError == nil || selectionError == Self.changedSource,
              let changed = service.sourcesChanged(in: selection) else { return }
        let warning = changed ? Self.changedSource : nil
        if selectionError != warning { selectionError = warning }
        if changed { review = nil }
    }

    func run(_ arm: ExplanationArm) {
        guard let selection, selectionError == nil, running == nil, review == nil else { return }
        let generation = selectionID
        running = arm
        task = Task { [weak self, service, comparison] in
            do {
                let job = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let invocation = try service.prepare(question: ExplanationService.compareUseQuestion,
                                                         for: selection, relationships: arm.relationships,
                                                         reviewing: comparison)
                    let review = try comparison.map {
                        Review(arm: arm, destination: $0, invocation: invocation, request: try invocation.preview())
                    }
                    return (invocation, review)
                }
                let (invocation, review) = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: { job.cancel() }
                guard !Task.isCancelled, let self, self.selectionID == generation else { return }
                self.task = nil
                self.running = nil
                guard self.selectionError == nil else { return }
                if let review { self.review = review }
                else { self.send(invocation, arm: arm) }
            } catch {
                guard !Task.isCancelled, let self, self.selectionID == generation else { return }
                self.attempts[arm] = Attempt(omissions: [], error: error.localizedDescription)
                self.running = nil
                self.task = nil
            }
        }
    }

    func cancelReview() { review = nil }

    func confirm(_ id: UUID) {
        guard let review, review.id == id, running == nil, selectionError == nil else { return }
        self.review = nil
        send(review.invocation, arm: review.arm)
    }

    private func send(_ invocation: ExplanationRequest, arm: ExplanationArm) {
        let generation = selectionID
        attempts[arm] = nil
        running = arm
        task = Task { [weak self, service] in
            var attempt = Attempt(omissions: invocation.omissions, invocation: invocation)
            do {
                if let destination = invocation.destination {
                    let apiKey = try await ModelKeychain.shared.key(for: destination)
                    try Task.checkCancellation()
                    attempt.response = try await service.sendReviewed(invocation, apiKey: apiKey)
                } else {
                    attempt.response = try await service.explain(invocation)
                }
            } catch {
                attempt.error = error.localizedDescription
            }
            attempt.attempted = await invocation.attempted
            guard !Task.isCancelled, let self, self.selectionID == generation else { return }
            self.attempts[arm] = attempt
            self.running = nil
            self.task = nil
        }
    }
}

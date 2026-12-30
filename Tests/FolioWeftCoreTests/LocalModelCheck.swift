import Foundation
import Testing
@testable import FolioWeftCore

/// Strictly opt in. Never substitute personal material for this bundled synthetic fixture.
struct LocalModelCheck {
    private struct ObservedFiling: LocalModelProvider {
        let local: LMStudioModel
        var modelID: String { local.modelID }
        var budget: ModelContextBudget { local.budget }
        func complete(_ request: PreparedModelRequest) async throws -> String {
            let output = try await local.complete(request)
            print("Synthetic filing response", output.debugDescription)
            return output
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_CHECK_LOCAL_MODEL"] == "1"))
    func liveSyntheticComparison() async throws {
        try await DisposableVaultFixture.withAsyncCopy { root in
            let port = try #require(UInt16(ProcessInfo.processInfo.environment["FOLIOWEFT_CHECK_LOCAL_PORT"] ?? "1234"))
            let model = LMStudioModel(modelID: nil, loopbackPort: port)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let first = VaultPath("Inbox/A recognizable observation.md")!
            let second = VaultPath("Inbox/The sampling window.md")!
            let service = try ExplanationService(index: index, model: model)
            let pair = try service.selection(first: first, second: second)
            let request = try service.prepare(question: ExplanationService.compareUseQuestion, for: pair)
            let answer = try await service.explain(request)
            let receipt = try #require(await request.lastAttemptedRequest)
            #expect(receipt.requestJSON.count <= model.explanationBudget.inputBytes)
            let context = String(decoding: receipt.contextJSON, as: UTF8.self)
            #expect(context.contains("\"page\":1") && context.contains("\"page\":2"))
            #expect(context.contains("\"pdfVersion\":\"unknown\""))
            #expect(context.contains("\"quoteMatch\":"))
            #expect(context.contains("\"distinctPDFBytes\":1"))
            print("Local synthetic comparison", model.modelID, "request bytes", receipt.requestJSON.count,
                  "omissions", request.omissions, "answer", answer)

            // Simulate the owner's explicit review on the disposable Markdown.
            // The provider must see that direction, not infer an opinion from a link.
            let paper = VaultPath("Sources/Field Reading Notes.pdf")!
            let target = VaultPath("Thesis/Methods/Observation protocol.md")!
            let uses = try index.sourceUses(of: paper)
            let place = try #require(uses.places.first { $0.note == target && $0.routes.first?.via == second })
            let graph = try index.graph()
            let undo = try OwnerJudgments.apply(root: root, from: #require(graph.node(at: second)),
                                                to: #require(graph.node(at: target)), kind: .supports, claimRange: place.range)
            try index.refresh()
            let reviewed = try service.selection(first: second, second: target)
            let review = try service.prepare(question: "What did I judge, and which page is linked?", for: reviewed)
            let explanation = try await service.explain(review)
            let sent = try #require(await review.lastAttemptedRequest)
            let sentText = String(decoding: sent.contextJSON, as: UTF8.self)
            #expect(sent.requestJSON.count <= model.explanationBudget.inputBytes)
            #expect(sentText.contains("\"kind\":\"supports\"") && sentText.contains("\"ownerConfirmed\":true"))
            #expect(sentText.contains("\"targetScope\":\"passage\"") && sentText.contains("\"page\":2"))
            print("Local synthetic judgment", model.modelID, "request bytes", sent.requestJSON.count,
                  "omissions", review.omissions, "answer", explanation)
            try undo.apply(root: root)
            try index.refresh()
            #expect(await review.lastAttemptedRequest == nil)

            let filing = try FilingService(index: index, model: ObservedFiling(local: model))
            let writer = try VaultWriter(root: root, chooseBlind: { false })
            let files = try VaultTransaction(root: root)
            let activity = try files.read(VaultActivityFile.path)
            // Hold the passage, path and offered folders fixed. The quote itself mentions a talk.
            for reason: String? in [nil, "For my methods chapter, as an example of the observation protocol.", ""] {
                let prior = try #require(try files.read(first))
                if let reason {
                    try writer.setReason(reason, at: first, expectedMarkdown: String(decoding: prior, as: UTF8.self))
                    try index.refresh()
                }
                let before = try #require(try files.read(first))
                let review = try #require(try filing.prepare(first))
                print("Synthetic purpose", reason ?? "original")
                switch try await filing.answer(for: review) {
                case .success(let advice): print("Local synthetic filing", advice.suggestion)
                case .failure(let issue):
                    print("Local synthetic filing without a suggestion", issue)
                    #expect(issue != .modelUnavailable)
                case nil: Issue.record("The example is no blind check.")
                }
                let attempt = try #require(await review.lastSuggestionRequest)
                #expect(attempt.requestJSON.count <= model.budget.inputBytes)
                let context = String(decoding: attempt.contextJSON, as: UTF8.self)
                #expect(context.contains("\"pdfVersion\":\"unknown\"") && context.contains("\"quoteMatch\":"))
                #expect(try files.read(first) == before)
                #expect(try files.read(VaultActivityFile.path) == activity)
            }
        }
    }
}

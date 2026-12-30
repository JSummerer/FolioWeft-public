import FolioWeftCore
import Foundation
import Testing
@testable import FolioWeft

@MainActor
struct ModelSettingsTests {
    @Test func aDamagedSettingCannotReenableAutomaticFiling() throws {
        let suite = "ModelPreferences-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = #"{"localID":"local","automaticFiling":false,"provider":"ollama","comparisonID":"example","baseURL":""}"#
        defaults.set(Data(legacy.utf8), forKey: "generationModels")
        let choice = ModelPreferences.load(from: defaults)
        #expect(choice.filing == nil && choice.profiles.count == 2)
        #expect(try choice.route(choice.comparison).destination?.modelID == "example")
        try choice.save(to: defaults)
        #expect(ModelPreferences.load(from: defaults) == choice)
        defaults.set("wrong type", forKey: "generationModels")
        #expect(ModelPreferences.load(from: defaults).filing == nil)
        defaults.set(Data("unreadable".utf8), forKey: "generationModels")
        #expect(ModelPreferences.load(from: defaults).filing == nil)
    }

    @Test func tasksUseIndependentModelsAndRemovalNeverPicksAnotherServer() throws {
        var choices = ModelPreferences()
        var first = ModelProfile(provider: .custom, baseURL: "https://example.test/one", modelIDs: ["a", "b"])
        first.credentialID = UUID()
        let other = ModelProfile(provider: .custom, baseURL: "https://example.test/two", modelIDs: ["b"])
        try choices.update(first)
        try choices.update(other)
        choices.filing = first.choices[0]
        choices.comparison = first.choices[1]
        let filing = try #require(try choices.route(choices.filing).destination)
        let comparison = try #require(try choices.route(choices.comparison).destination)
        #expect(filing.modelID == "a" && comparison.modelID == "b")
        #expect(filing.credentialID == first.credentialID && comparison.credentialID == first.credentialID)
        first.modelIDs = ["a"]
        try choices.update(first)
        #expect(choices.comparison == nil && choices.filing == first.choices.first)
        try choices.update(first, remove: true)
        #expect(choices.filing == nil)
    }

    @Test func anOldReviewCannotApproveAChangedDestination() async throws {
        try await withWorkspaceCopy { fixture in
            let vault = try await fixture.open()
            defer { vault.stopRefreshing() }
            let original = ModelPreferences(automaticFiling: false)
            var first = original
            let openAI = ModelProfile(provider: .openAI, modelIDs: ["example"])
            let groq = ModelProfile(provider: .groq, modelIDs: ["example"])
            try first.update(openAI)
            try first.update(groq)
            first.comparison = openAI.choices.first
            var next = first
            next.comparison = groq.choices.first
            try vault.configureModels(first, replacing: original)
            let session = vault.explanation
            try #require(vault.selectExplanation(first: VaultPath("Inbox/A recognizable observation.md")!,
                                                 second: VaultPath("Inbox/The sampling window.md")!))
            session.run(.withRelationships)
            let deadline = ContinuousClock.now + .seconds(10)
            while session.running != nil && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            let review = try #require(session.review)
            #expect(await !review.invocation.attempted)
            try vault.configureModels(next, replacing: first)
            session.confirm(review.id)
            #expect(session.review == nil && session.running == nil && session.attempts.isEmpty)
            #expect(session.comparison?.provider == .groq)
            #expect(await !review.invocation.attempted)
        }
    }
}

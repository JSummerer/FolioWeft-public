import Foundation
import Testing
@testable import FolioWeftCore

struct ConceptSearchTests {
    let anchor = VaultPath("Question.md")!
    let glossary = VaultPath("Field terms.md")!
    let target = VaultPath("Conductivity.md")!
    let original = VaultPath("Salt.md")!

    func write(_ text: String, _ path: VaultPath, in root: URL) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent(path.value))
    }

    func declaration(_ fields: String = "related: conductivity", version: String = "1",
                     language: String = "en", label: String = "brackish") -> String {
        """
        ---
        folioweft_concept:
          scheme: coast
          id: water
          version: "\(version)"
          language: \(language)
          label: \(label)
          scope: Field instruments
          \(fields.replacingOccurrences(of: "\n", with: "\n  "))
        ---
        """
    }

    @Test func onlyDeliberateUnambiguousDeclarationsActivate() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("Brackish", anchor, in: root)
            let index = try VaultIndex(root: root)
            for bad in [
                "---\naliases: [conductivity]\ntags: [brackish]\n---\n" + declaration(),
                "Body only\n" + declaration(), declaration("earlier: old"),
                declaration("through: 1900"), declaration("aliases: [[secret]]"),
                declaration("aliases: one\naliases: two"), declaration("unknown: hidden\naliases: two"),
                declaration("related: BRACKISH"), declaration("related: [\"  \"]"),
                declaration("aliases: [bad"), declaration("aliases: 'unclosed"),
                declaration("related: term # comment"), declaration("related: [\"value\", 1]"),
                declaration("related: first\nfolioweft_concept: second")
            ] {
                try write(bad, glossary, in: root)
                try index.refresh()
                #expect(try index.conceptChoices(for: anchor, focus: nil).cues.isEmpty)
            }
        }
    }

    @Test func distinguishDirectionsAndHistoricalInstructions() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("Is this BRACKISH?", anchor, in: root)
            try write(declaration("""
                aliases: ["salty", "salt water"]
                narrower: 'estuarine'
                related: conductivity
                earlier: mesohaline
                through: 1950
                """), glossary, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let choices = try index.conceptChoices(for: anchor, focus: nil)
            #expect(choices.cues.map(\.proposed.role) == [.alias, .alias, .narrower, .related, .historical])
            #expect(choices.cues.compactMap(\.through) == [1950])
            #expect(choices.cues.allSatisfy { $0.matched.role == .preferred && $0.scope == "Field instruments" })
            for word in ["conductivity", "estuarine", "Salt   water"] {
                let reverse = try index.conceptChoices(for: anchor, focus: word)
                #expect(reverse.cues.map(\.proposed.text) == ["brackish"])
                #expect(reverse.cues.first?.matched.role != .preferred)
            }
            for word in ["brackishness", "unbrackish", "salt waters", "mesohaline", ""] {
                #expect(try index.conceptChoices(for: anchor, focus: word).cues.isEmpty)
            }
            let long = String(repeating: " ", count: 8184) + "brackishness"
            let clipped = try index.conceptChoices(for: anchor, focus: long)
            #expect(clipped.cues.isEmpty && clipped.truncated)
            #expect(try index.discoveryEvidence(to: anchor, focus: "conductivity", limit: 5, maxBytes: .max).matches.isEmpty)
        }
    }

    @Test func identitySurvivesMovesButAmbiguitySuppressesOnlyTheAffectedEdition() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("Brackish", anchor, in: root)
            try write(declaration(), glossary, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let old = try #require(index.conceptChoices(for: anchor, focus: nil).cues.first)
            let moved = VaultPath("Moved.md")!
            try FileManager.default.moveItem(at: root.appendingPathComponent(glossary.value),
                                             to: root.appendingPathComponent(moved.value))
            try index.refresh()
            let current = try #require(index.conceptChoices(for: anchor, focus: nil).cues.first)
            #expect(old.key == current.key && old.source.path != current.source.path)
            #expect(old.source.revision == current.source.revision)
            // Same identity with no common tokens must still count as a conflict.
            try write(declaration("related: salinity", label: "seawater"), glossary, in: root)
            try write(declaration("aliases: saline", version: "2"), VaultPath("V2.md")!, in: root)
            try write(declaration("aliases: salzig", language: "DE"), VaultPath("DE.md")!, in: root)
            try index.refresh()
            let conflict = try index.conceptChoices(for: anchor, focus: nil)
            #expect(conflict.conflictingKeys == 1)
            #expect(conflict.cues.map(\.key.language) == ["de", "en"])
            #expect(conflict.cues.map(\.key.version) == ["1", "2"])
            try index.rebuild()
            #expect(try index.conceptChoices(for: anchor, focus: nil) == conflict)
            try write("Moved glossary retired.", moved, in: root)
            try write(declaration("related: salinity"), glossary, in: root)
            try index.refresh()
            let restored = try index.conceptChoices(for: anchor, focus: nil)
            #expect(restored.conflictingKeys == 0)
            #expect(restored.cues.contains { $0.key == old.key && $0.proposed.text == "salinity" })
        }
    }

    @Test func theTokenIndexPreservesWholeUnicodePhrasesAndIgnoresUnrelatedStaleFiles() throws {
        try DisposableVaultFixture.withCopy { root in
            let other = VaultPath("Another label.md")!
            try write("Field Déjà vu.", anchor, in: root)
            try write(declaration("aliases: sea-salt", label: "Déjà vu"), glossary, in: root)
            try write(declaration("aliases: quay", version: "2", label: "harbour"), other, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            try write("Changed outside the app", other, in: root)
            let phrase = "de\u{301}ja\u{300}   VU"
            for query in [nil, phrase, "(DÉJÀ vu)", "sea-salt"] {
                #expect(try index.conceptChoices(for: anchor, focus: query).cues.count == 1)
            }
            for query in ["déjà", "_déjà vu", "sea salt", "sea-saltwater", "notdéjà vu"] {
                #expect(try index.conceptChoices(for: anchor, focus: query).cues.isEmpty)
            }
            #expect(throws: EvidenceError.stale) { try index.conceptChoices(for: anchor, focus: "quay") }
        }
    }

    @Test func aProtectedDeclarationCannotSupplyOrSuppressAChoice() throws {
        try DisposableVaultFixture.withCopy { root in
            try write("Brackish", anchor, in: root)
            try write(declaration(), glossary, in: root)
            let writer = try VaultWriter(root: root, chooseBlind: { true })
            let held = try writer.capture(source: VaultPath("Sources/Field Reading Notes.pdf")!, page: 1,
                                          quote: "Glaucophane", reason: "Fieldwork", capturedWith: nil)
            let url = root.appendingPathComponent(held.value)
            let bytes = try String(contentsOf: url, encoding: .utf8)
            #expect(bytes.hasPrefix("---\n"))
            let fields = declaration("aliases: hidden").dropFirst(4).dropLast(3)
            try write("---\n" + String(fields) + String(bytes.dropFirst(4)), held, in: root)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let allowed = try index.conceptChoices(for: anchor, focus: nil)
            #expect(allowed.conflictingKeys == 0)
            #expect(allowed.cues.map(\.proposed.text) == ["conductivity"])
            #expect(try index.conceptChoices(for: anchor, focus: "hidden").cues.isEmpty)
            for mode in AlternativeMode.allCases {
                let pair = try index.comparisonBatches(to: anchor, focus: nil, input: .wording("glaucophane"),
                                                       mode: mode, limit: 5, maxBytes: 16_384)
                #expect(pair.original.pool.allSatisfy { $0.path != held })
                #expect(pair.alternative.pool.allSatisfy { $0.path != held })
            }
        }
    }
}

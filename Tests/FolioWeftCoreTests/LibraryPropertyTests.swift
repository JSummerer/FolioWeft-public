import Foundation
import Testing
@testable import FolioWeftCore

struct LibraryPropertyTests {
    @Test func exactFieldsIntersectBeforeRankingAndRefreshWithTheNote() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let path = VaultPath("Reading checklist.md")!
            let url = root.appendingPathComponent(path.value)
            let markdown = """
                ---
                tags: [fieldwork, "#Café", FIELDWORK]
                Status: "Owner's 100%_review" # keep this
                topics:
                  - "soil, sediment"
                  - storms
                empty: []
                detail:
                  nested: hidden
                ---
                A sampling window. #bodytag
                [one](Sources/Field%20Reading%20Notes.pdf#page=1)
                """
            try Data(markdown.utf8).write(to: url)
            try index.rebuild()
            let tag = LibraryProperty(name: "Tags", value: "fieldwork")
            let status = LibraryProperty(name: "status", value: "OWNER'S 100%_review")
            func matches(_ properties: [LibraryProperty], _ query: String = "", _ kind: LibraryFilter = .all) throws -> [VaultPath] {
                try index.searchLibrary(query, limit: 1, filter: kind, properties: properties).rows.map(\.path)
            }
            #expect(try index.propertyChoices(named: nil, matching: "", limit: 10) == ["tags", "empty", "Status", "topics"])
            #expect(try index.propertyChoices(named: "tags", matching: "", limit: 10) == ["Café", "fieldwork"])
            #expect(try index.propertyChoices(named: "status", matching: "%_", limit: 1) == ["Owner's 100%_review"])
            #expect(try matches([tag]) == [path])
            #expect(try matches([tag, .init(name: "tags", value: "CAFE\u{301}")]) == [path])
            #expect(try matches([.init(name: "empty")]) == [path])
            #expect(try matches([.init(name: "topics", value: "soil, sediment")]) == [path])
            #expect(try matches([.init(name: "topics", value: "soil")]).isEmpty)
            #expect(try matches([tag, status], "sampling", .pdfCitations) == [path])
            #expect(try matches([tag, status], "sampling", .savedPassages).isEmpty)
            #expect(try matches([tag, .init(name: "tags", value: "bodytag")]).isEmpty)
            #expect(try index.search("fieldwork").isEmpty)

            try Data("---\ntags: revised\n---\nA sampling window.".utf8).write(to: url)
            try index.refresh()
            #expect(try matches([tag]).isEmpty)
            #expect(try index.propertyChoices(named: nil, matching: "", limit: 10) == ["tags"])
            let revised = LibraryProperty(name: "tags", value: "revised")
            #expect(try matches([revised]) == [path])
            let moved = VaultPath("Revised.md")!
            try FileManager.default.moveItem(at: url, to: root.appendingPathComponent(moved.value))
            try index.refresh()
            #expect(try matches([revised]) == [moved])
            try index.rebuild()
            #expect(try matches([revised]) == [moved])
        }
    }

    @Test func conflictingNamesKeepUnrelatedFilters() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            let path = VaultPath("Reading checklist.md")!
            let url = root.appendingPathComponent(path.value)
            for pair in ["Maße: lang\nMasse: schwer", "Status: A\nstatus: B"] {
                let markdown = "---\ntags: [lesen]\n\(pair)\nOrt: Köln\n---\nBody"
                try Data(markdown.utf8).write(to: url)
                try index.refresh()
                let filters = [LibraryProperty(name: "tags", value: "lesen"), .init(name: "Ort", value: "Köln")]
                let hits = try index.searchLibrary("", limit: 10, filter: .all, properties: filters)
                #expect(hits.rows.map(\.path) == [path])
                #expect(try index.propertyChoices(named: nil, matching: "", limit: 10) == ["tags", "Ort"])
            }
            try Data("---\nStatus: A\ntags: [lesen]\n---\nBody".utf8).write(to: url)
            try index.refresh()
            #expect(try index.propertyChoices(named: "status", matching: "", limit: 10) == ["A"])
            #expect(try index.propertyChoices(named: "Ort", matching: "", limit: 10).isEmpty)
        }
    }

    @Test func unsafeOrAmbiguousHeadersNeverSupplyPickerValues() throws {
        let path = VaultPath("Note.md")!
        for header in ["capture_kind: draft_copy\ntags: [hidden]", "Status: A\nstatus: B",
                       "tags: [hidden]\n<<: *defaults", "reasoning: hidden\nfolioweft_concept: hidden"] {
            let note = try NoteDocument(path: path, bytes: Data("---\n\(header)\n---\nBody".utf8))
            #expect(LibraryProperty.indexed(in: note).isEmpty)
        }
    }
}

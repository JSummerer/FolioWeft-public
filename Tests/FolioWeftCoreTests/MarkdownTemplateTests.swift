import Foundation
import Testing
@testable import FolioWeftCore

struct MarkdownTemplateTests {
    private let path = VaultPath(".folioweft/templates.json")!

    @Test func templatesSurviveReopeningAndManageOnlyTheSelectedEntry() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let empty = try writer.loadTemplates()
            #expect(empty.items.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(path.value).path))
            let first = try writer.saveTemplate(id: nil, named: "  Weekly  ", markdown: "# First", in: empty)
            let second = try writer.saveTemplate(id: nil, named: "Ideas", markdown: "# Other", in: first.templates)
            let reopened = try VaultWriter(root: root).loadTemplates()
            #expect(reopened.items.map(\.name) == ["Ideas", "Weekly"])
            let edited = try writer.saveTemplate(
                id: first.saved.id, named: "Agenda", markdown: "# Agenda 📝\n", in: reopened
            )
            #expect(edited.saved.id == first.saved.id)
            #expect(edited.templates.items.map(\.name) == ["Agenda", "Ideas"])
            let note = try writer.createNote(named: "Friday", in: nil, template: .custom(edited.saved))
            let rendered = NoteTemplate.custom(edited.saved).render(at: note)
            #expect(rendered.markdown == edited.saved.markdown && rendered.offset == rendered.markdown.utf16.count)
            let after = try writer.deleteTemplate(id: first.saved.id, in: edited.templates)
            #expect(after.items.map(\.id) == [second.saved.id])
            #expect(try writer.loadTemplates().items.map(\.markdown) == ["# Other"])
            #expect(try Data(contentsOf: root.appendingPathComponent(note.value)) == Data(edited.saved.markdown.utf8))
        }
    }

    @Test func templateRebasesOnlyActiveLocalLinksAndKeepsCursorWithText() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let header = "---\ntags: [talk, study]\nstatus: planned\n---\n"
            let literals = """
            [Online](https://example.org/plan#draft) [Local](#topic) [[Example]]
            `[Inline](Page.md)`
            `Example
            [Multi](Page.md)`
            ~~~
            [Fence](Page.md)
            ~~~
                [Indented](Page.md)
            """
            let pdf = "Sources/Field%20Reading%20Notes.pdf#page=2"
            let prefix = header + literals + "\n📖 [Source](<\(pdf)> \"Title\")\n"
            let body = prefix + "{{cursor}}\n[Outline](Projects/Talk/Opening%20outline.md#topic)\n"
            let saved = try writer.saveTemplate(id: nil, named: "Seminar", markdown: body, in: writer.loadTemplates())
            let choice = NoteTemplate.custom(saved.saved)
            let note = try writer.createNote(named: "Opening outline", in: VaultPath("Projects/Talk"), template: choice)
            #expect(note.value == "Projects/Talk/Opening outline (2).md")
            let expectedPrefix = header + literals + "\n📖 [Source](<../../\(pdf)> \"Title\")\n"
            let expected = expectedPrefix + "\n[Outline](Opening%20outline.md#topic)\n"
            let preview = choice.render(at: note)
            #expect(preview.markdown == expected && preview.offset == expectedPrefix.utf16.count)
            let opened = try NoteDocument(path: note, bytes: Data(preview.markdown.utf8))
            #expect(!opened.links.contains { $0.target.name == "Page.md" })
            #expect(try Data(contentsOf: root.appendingPathComponent(note.value)) == Data(expected.utf8))
            let atRoot = choice.render(at: VaultPath("Root.md")!)
            #expect(atRoot.markdown == body.replacingOccurrences(of: "{{cursor}}", with: ""))
            #expect(atRoot.offset == prefix.utf16.count)
        }
    }

    @Test func templatesRefuseAmbiguousPropertiesAndManagedFieldsBeforeWriting() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let start = try writer.saveTemplate(id: nil, named: "Weekly", markdown: "Keep me", in: writer.loadTemplates())
            let file = root.appendingPathComponent(path.value)
            let original = try Data(contentsOf: file)
            let fields = [
                "id: another", "folioweft_id: value", "'Captured_At': yesterday", "captured_with: Diary.md",
                "capture_kind: draft_copy", "captured_with:Diary: value", "folioweft_concept: yes",
                "reasoning:\n  - supports: Claim.md",
                #""\u0069d": reserved"#, "tags: []\nTags: [b]", "tags: [open", "status:\n  id: nested",
                "i{{cursor}}d: blocked", "tags: [{{cursor}}]", "<<: *link"
            ]
            let invalid = fields.map { "---\n\($0)\n---\nText" } + [
                "---\nstatus: unclosed", "{{cursor}}---\nid: value\n---\nBody", "---\nstatus: ok\n---",
                "   ---\nreasoning:\n  - supports: Claim.md\n---\nBody", "[[Week{{cursor}}ly]]",
                "\u{feff}---\r\ncapture_kind: text\r\n---\r\nBody", "A {{cursor}} B {{cursor}}", "   ",
                "[Out](../Private.md)", "[Hidden](.folioweft/activity.jsonl)", "[[./Local]]", "[Link](N{{cursor}}.md)",
                "[La{{cursor}}bel](Note.md)", "[[Week#Int{{cursor}}ro|Alias]]", "[[Week|Al{{cursor}}ias]]",
                "[[{{cursor}}]]", "[Link]({{cursor}})"
            ]
            for text in invalid {
                #expect(throws: MarkdownTemplateError.self) {
                    try writer.saveTemplate(id: start.saved.id, named: "Updated", markdown: text, in: start.templates)
                }
            }
            for name in [" ", "A\nB", " weekly ", "BLANK", "question", "Linked idea", "Reading note"] {
                #expect(throws: MarkdownTemplateError.self) {
                    try writer.saveTemplate(id: nil, named: name, markdown: "Text", in: start.templates)
                }
            }
            #expect(try Data(contentsOf: file) == original)
        }
    }

    @Test func changedFileBlocksEveryStaleMutationAndNoteCreation() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let initial = try writer.loadTemplates()
            let first = try writer.saveTemplate(id: nil, named: "Topic", markdown: "First", in: initial)
            let file = root.appendingPathComponent(path.value)
            let external = try Data(contentsOf: file) + Data([10])
            try external.write(to: file)
            let conflict = VaultTransactionError.conflict(path)
            #expect(throws: conflict) {
                try writer.saveTemplate(id: nil, named: "New", markdown: "Other", in: initial)
            }
            #expect(throws: conflict) {
                try writer.saveTemplate(id: first.saved.id, named: "New", markdown: "Other", in: first.templates)
            }
            #expect(throws: conflict) { try writer.deleteTemplate(id: first.saved.id, in: first.templates) }
            #expect(throws: conflict) { try writer.createNote(named: "Stale", in: nil, template: .custom(first.saved)) }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Stale.md").path))
            #expect(try Data(contentsOf: file) == external)
            let fresh = try #require(try writer.loadTemplates().items.first)
            #expect(try writer.createNote(named: "Fresh", in: nil, template: .custom(fresh)).value == "Fresh.md")
        }
    }

    @Test func invalidOrLinkedFilesNeverBecomeEditableTemplateLibraries() throws {
        try DisposableVaultFixture.withCopy { root in
            let writer = try VaultWriter(root: root)
            let file = root.appendingPathComponent(path.value)
            let id = UUID().uuidString
            let valid = #"{"id":"\#(id)","name":"Weekly","markdown":"Okay"}"#
            let unsafe = #"{"id":"\#(id)","name":"Weekly","markdown":"---\nid: x\n---\nBody"}"#
            for value in ["{", #"{"version":2,"templates":[]}"#, #"{"version":1,"templates":[\#(unsafe)]}"#,
                          #"{"version":1,"templates":[\#(valid),\#(valid)]}"#] {
                try Data(value.utf8).write(to: file)
                #expect(throws: MarkdownTemplateError.invalidFile) { try writer.loadTemplates() }
                #expect(try Data(contentsOf: file) == Data(value.utf8))
            }
            let manager = FileManager.default
            try manager.removeItem(at: file)
            let empty = try writer.loadTemplates()
            let target = root.appendingPathComponent("Reading checklist.md")
            let original = try Data(contentsOf: target)
            try manager.createSymbolicLink(at: file, withDestinationURL: target)
            #expect(throws: VaultTransactionError.unsafePath(path)) { try writer.loadTemplates() }
            #expect(throws: VaultTransactionError.unsafePath(path)) {
                try writer.saveTemplate(id: nil, named: "Weekly", markdown: "Plan", in: empty)
            }
            #expect(try Data(contentsOf: target) == original)
            #expect(try writer.createNote(named: "Plain", in: nil).value == "Plain.md")
        }
    }
}

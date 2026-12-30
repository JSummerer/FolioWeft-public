@testable import FolioWeft
import FolioWeftCore
import Foundation
import Testing

struct EditablePropertiesTests {
    private let path = VaultPath("Inbox/Passage.md")!

    /// The ID belongs to the note that the old path meant. A comment beside it is the owner's.
    @Test func correctingTheNoteOpenAtCaptureEmptiesItsID() throws {
        let start = "---\ncaptured_with: \"A.md\"\n"
        for (line, left) in [("captured_with_id: 7F0E\n", "captured_with_id: \n"),
                             ("captured_with_id: 7F0E # mine\n", "captured_with_id:  # mine\n")] {
            let markdown = start + line + "tags: [a]\n---\nBody"
            let note = try NoteDocument(path: VaultPath("Capture.md")!, bytes: Data(markdown.utf8))
            let fields = EditableProperties(frontMatter: try #require(note.frontMatter))
            #expect(fields.replacingValue(for: 0, with: "A.md") == markdown)
            let corrected = try #require(fields.replacingValue(for: 0, with: "B.md"))
            #expect(corrected == "---\ncaptured_with: \"B.md\"\n" + left + "tags: [a]\n---\nBody")
            // The rows stay, so typing goes on in the same field.
            let next = EditableProperties(frontMatter: try #require(try NoteDocument(path: note.path, bytes: Data(corrected.utf8)).frontMatter))
            #expect(NoteProperties.Layout(next) == NoteProperties.Layout(fields))
            #expect(next.replacingValue(for: 0, with: "C.md") == corrected.replacing("B.md", with: "C.md"))
        }
    }

    @Test func scalarEditPreservesUnrelatedBytesAndUsesTheCurrentDraft() throws {
        let source = "\u{FEFF}---\r\n" +
            "title:  \"The old # title\"  # keep the separator\r\n" +
            "review_status: pending\t\r\n" +
            "captured_at: 2026-12-09T08:03:00Z\r\n" +
            "captured_with: \"Projects/Old.md\"\r\n" +
            "unknown: &anchor {a: b}\r\n" +
            "reasoning:\r\n  - supports: \"Thesis/Methods.md\"\r\n" +
            "---\r\n\r\nCafe\u{301} 📖\r\n\r\n[Source, p. 2](../Sources/Study.pdf#page=2)\r\n"
        let properties = try properties(in: source)
        #expect(properties.rows.map(\.name) == [
            "title", "review_status", "captured_at", "captured_with", "unknown", "reasoning",
        ])
        #expect(properties.rows[0].value == .scalar("The old # title"))
        #expect(properties.replacingValue(for: 0, with: "The old # title")?.utf8.elementsEqual(source.utf8) == true)

        let titled = try #require(properties.replacingValue(for: 0, with: "New \"title\""))
        let expectedTitle = source.replacingOccurrences(of: "The old # title", with: #"New \"title\""#)
        #expect(titled.utf8.elementsEqual(expectedTitle.utf8))
        let edited = try #require(self.properties(in: titled).replacingValue(for: 1, with: "reviewed"))
        let expected = expectedTitle.replacingOccurrences(of: "pending", with: "reviewed")
        #expect(edited.utf8.elementsEqual(expected.utf8))

        let provenance = try #require(self.properties(in: edited).replacingValue(for: 3, with: "Projects/New # note.md"))
        let document = try NoteDocument(path: path, bytes: Data(provenance.utf8))
        #expect(document.metadata.capturedWith == VaultPath("Projects/New # note.md"))
        #expect(document.primaryCitation?.pdfPage == 2)
        #expect(provenance.utf8.elementsEqual(expected.replacingOccurrences(of: "Projects/Old.md", with: "Projects/New # note.md").utf8))
    }

    @Test func decodesCommonQuotesAndKeepsOrSafelyAddsQuoting() throws {
        let source = """
        ---
        'quoted key': 'Robin''s # example' # keep this
        path: "C:\\\\path \\"quoted\\"" # and this
        link: https://example.net/page#anchor
        ---
        Body
        """
        let properties = try properties(in: source)
        #expect(properties.rows[0].name == "quoted key")
        #expect(properties.rows.map(\.value) == [
            .scalar("Robin's # example"), .scalar(#"C:\path "quoted""#), .scalar("https://example.net/page#anchor"),
        ])
        let single = try #require(properties.replacingValue(for: 0, with: "new 'value'"))
        #expect(single.contains("'quoted key': 'new ''value''' # keep this"))
        let quoted = try #require(self.properties(in: single).replacingValue(for: 2, with: "Chapter: draft #2"))
        #expect(quoted.contains(#"link: "Chapter: draft #2""#))
        let withNewline = try #require(self.properties(in: quoted).replacingValue(for: 2, with: "line\n\u{2028}break"))
        #expect(withNewline.contains(#"link: "line\n\u2028break""#))
        #expect(try self.properties(in: withNewline).rows[2].value == .scalar("line\n\u{2028}break"))
    }

    @Test func emptyValuesStayEditable() throws {
        let source = "---\ntitle:\nsubtitle: # blank\nsummary: ''\n---"
        let properties = try properties(in: source)
        #expect(properties.rows.map(\.value) == [.scalar(""), .scalar(""), .scalar("")])
        let titled = try #require(properties.replacingValue(for: 0, with: "Draft"))
        #expect(titled == "---\ntitle: Draft\nsubtitle: # blank\nsummary: ''\n---")
        let subtitled = try #require(self.properties(in: titled).replacingValue(for: 1, with: "Talk"))
        #expect(subtitled == "---\ntitle: Draft\nsubtitle: Talk # blank\nsummary: ''\n---")
        let cleared = try #require(self.properties(in: subtitled).replacingValue(for: 1, with: ""))
        #expect(cleared == "---\ntitle: Draft\nsubtitle:  # blank\nsummary: ''\n---")
        #expect(try self.properties(in: cleared).rows[1].value == .scalar(""))
        #expect(try self.properties(in: cleared).replacingValue(for: 1, with: "Talk") == subtitled)
    }

    @Test func flowAndBlockListEditsKeepOtherItemsAndComments() throws {
        let source = """
        ---
        tags: [read, 'needs, review', "external"] # flow list
        topics: # block list
          - "field study" # item comment
          # stand-alone comment
          - methods
        aliases:
        - one
        - two
        ---
        Body
        """
        let properties = try properties(in: source)
        #expect(properties.rows.map(\.value) == [
            .list(["read", "needs, review", "external"]), .list(["field study", "methods"]), .list(["one", "two"]),
        ])
        let flow = try #require(properties.replacingListItem(at: 0, for: 0, with: "read, annotated"))
        #expect(flow == source.replacingOccurrences(of: "[read,", with: #"["read, annotated","#))
        let block = try #require(self.properties(in: flow).replacingListItem(at: 0, for: 1, with: "sample"))
        #expect(block == flow.replacingOccurrences(of: "\"field study\"", with: "\"sample\""))
        let empty = try #require(self.properties(in: block).replacingListItem(at: 1, for: 2, with: ""))
        #expect(empty == block.replacingOccurrences(of: "- two", with: "- \"\""))
        #expect(try self.properties(in: empty).rows[2].value == .list(["one", ""]))
    }

    @Test func emptyFlowListAcceptsItsFirstValueWithoutChangingItsSpacing() throws {
        let source = "---\ntags: [  ] # keep\n---"
        let properties = try properties(in: source)
        #expect(properties.rows[0].value == .list([]))
        #expect(properties.replacingListItem(at: 0, for: 0, with: "") == source)
        let edited = try #require(properties.replacingListItem(at: 0, for: 0, with: "draft"))
        #expect(edited == "---\ntags: [draft  ] # keep\n---")
        #expect(try self.properties(in: edited).rows[0].value == .list(["draft"]))
    }

    @Test(arguments: ["#️⃣", "*️⃣", "\u{301}new", "text #️⃣ appendix", "chapter: \u{301}draft", "\u{E0100}extender"])
    func quotesUnicodeThatWouldChangeYAMLSyntax(value: String) throws {
        let source = "---\ntitle: old # keep\n---"
        let edited = try #require(self.properties(in: source).replacingValue(for: 0, with: value))
        #expect(edited.hasPrefix("---\ntitle: \""))
        #expect(edited.hasSuffix("\" # keep\n---"))
        #expect(try self.properties(in: edited).rows[0].value == .scalar(value))
    }

    @Test(arguments: ["?now", ":now", "null", "true", "42", "https://example.net"])
    func keepsNewListTextAsAScalar(value: String) throws {
        let source = "---\ntags: [old] # keep\n---"
        let edited = try #require(self.properties(in: source).replacingListItem(at: 0, for: 0, with: value))
        #expect(edited == "---\ntags: [\"\(value)\"] # keep\n---")
        #expect(try self.properties(in: edited).rows[0].value == .list([value]))
    }

    @Test func complexYAMLDoesNotExposeNestedValuesOrContinuationLinesAsProperties() throws {
        let source = """
        ---
        schema: &ref {
        language: "English",
        format: json
        }
        json: {"quoted":"still } within its value",
        faux-field: false
        }
        summary: "first line
        fake-key: still the summary"
        nested:
          children:
            - name: first
              age: 12
        block: |-
          fake-key: [
          a line with a quote '
        reasoning:
          - supports: "Thesis/Methods.md"
        label: &alias read
        aliased: *alias
        supported: okay
        ---
        """
        let properties = try properties(in: source)
        #expect(properties.rows.map(\.name) == [
            "schema", "json", "summary", "nested", "block", "reasoning", "label", "aliased", "supported",
        ])
        for row in properties.rows.dropLast() {
            #expect(properties.replacingValue(for: row.id, with: "change") == nil)
            #expect(properties.replacingListItem(at: 0, for: row.id, with: "change") == nil)
        }
        let edited = try #require(properties.replacingValue(for: 8, with: "better"))
        #expect(edited.utf8.elementsEqual(source.replacingOccurrences(of: "supported: okay", with: "supported: better").utf8))
    }

    @Test func protectsTheUUIDRecordedInMoveOrCaptureHistory() throws {
        let id = try #require(UUID(uuidString: "abcdef01-2345-6789-abcd-ef0123456789"))
        let spelling = id.uuidString.lowercased()
        let capture = "---\nid: \(spelling)\ncaptured_at: 2026-12-09T08:03:00Z\n---"
        let captured = try properties(in: capture, historyID: id)
        #expect(captured.rows[0].value == .identity(spelling))
        #expect(captured.replacingValue(for: 0, with: "") == nil)
        #expect(captured.replacingValue(for: 1, with: "2026-12-09T09:30:00Z") == nil)

        let legacy = "---\nid: a local ID\nfolioweft_id: '\(spelling)' # move history\n---"
        let moved = try properties(in: legacy, historyID: id)
        #expect(moved.rows[0].value == .scalar("a local ID"))
        #expect(moved.rows[1].value == .identity(spelling))
        #expect(moved.replacingValue(for: 0, with: "a different local ID") ==
            legacy.replacingOccurrences(of: "a local ID", with: "a different local ID"))
        #expect(moved.replacingValue(for: 1, with: "replacement") == nil)
        #expect(moved.replacingValue(for: 0, with: "abcdef01-2345-6789-abcd-ef0123456790") == nil)
    }

    @Test func UUIDsWithoutMatchingHistoryRemainEditable() throws {
        let spelling = "abcdef01-2345-6789-abcd-ef0123456789"
        let source = "---\nid: \(spelling)\n---"
        let otherID = try #require(UUID(uuidString: "abcdef01-2345-6789-abcd-ef0123456790"))
        for historyID in [nil, otherID] {
            let properties = try properties(in: source, historyID: historyID)
            #expect(properties.rows[0].value == .scalar(spelling))
            #expect(properties.replacingValue(for: 0, with: "updated") == "---\nid: updated\n---")
        }
    }

    @Test func unmanagedTimestampRemainsEditable() throws {
        let fields = try properties(in: "---\ncaptured_at: 2026-12-09T08:03:00Z\n---\nBody")
        #expect(fields.replacingValue(for: 0, with: "later") != nil)
        #expect(fields.removingProperty(for: 0) == "Body")
    }

    @Test func newPropertyNamesUseTheFilterSpelling() throws {
        let fields = try properties(in: "---\ntags: [lesen]\nMaße: lang\n---\nBody")
        #expect(throws: EditableProperties.EditError.duplicateName) { try fields.addingProperty(named: "Masse") }
    }

    @Test func firstPropertyPreservesTheBOMAndTheBodyBytes() throws {
        let body = "# Cafe\u{301}\r\n\r\n[Source, p. 2](../Sources/Study.pdf#page=2)\r\n"
        let source = "\u{FEFF}" + body
        let bare = try snapshot(in: source)
        #expect(bare.canAddProperty)
        #expect(bare.rows.isEmpty)
        let added = try bare.addingProperty(named: " topic ")
        #expect(added.utf8.elementsEqual(("\u{FEFF}---\r\ntopic:\r\n---\r\n" + body).utf8))
        let edited = try #require(self.properties(in: added).replacingValue(for: 0, with: "Dissertation"))
        let document = try NoteDocument(path: path, bytes: Data(edited.utf8))
        #expect(document.body.utf8.elementsEqual(body.utf8))
        #expect(document.primaryCitation?.pdfPage == 2)
        let removed = try #require(self.properties(in: edited).removingProperty(for: 0))
        #expect(removed.utf8.elementsEqual(source.utf8))
    }

    @Test func validatesNewNamesAndAppendsToAnExistingHeader() throws {
        let source = "---\ntitle: Talk\n'status': Draft\n# keep this\n---\nBody"
        let properties = try properties(in: source)
        #expect(throws: EditableProperties.EditError.emptyName) { try properties.addingProperty(named: " ") }
        #expect(throws: EditableProperties.EditError.duplicateName) { try properties.addingProperty(named: "Status") }
        #expect(throws: EditableProperties.EditError.invalidName) { try properties.addingProperty(named: "key:\nnew") }
        #expect(throws: EditableProperties.EditError.reservedName) { try properties.addingProperty(named: "reasoning") }
        #expect(throws: EditableProperties.EditError.reservedName) { try properties.addingProperty(named: "folioweft_id") }
        let added = try properties.addingProperty(named: "Tags")
        #expect(added == "---\ntitle: Talk\n'status': Draft\n# keep this\ntags: []\n---\nBody")
        #expect(try self.properties(in: added).rows[2].value == .list([]))
        #expect(try snapshot(in: "").addingProperty(named: "tags") == "---\ntags: []\n---\n")
    }

    @Test(arguments: ["--- note", "... note", "review: status", "on", "? value", "id"])
    func newNamesRoundTripAsStrings(name: String) throws {
        let added = try snapshot(in: "Body").addingProperty(named: name)
        let yamlKey = name == "id" ? name : "\"\(name)\""
        #expect(added == "---\n\(yamlKey):\n---\nBody")
        #expect(try properties(in: added).rows[0].name == name)
    }

    @Test func measuresTheImplicitKeyLimitAfterQuoting() throws {
        let bare = try snapshot(in: "")
        let ascii = String(repeating: "a", count: 1024)
        #expect(try bare.addingProperty(named: ascii).contains(ascii + ":"))
        #expect(throws: EditableProperties.EditError.longName) { try bare.addingProperty(named: ascii + "a") }
        let quoted = "#" + String(repeating: "a", count: 1021)
        #expect(try bare.addingProperty(named: quoted).contains("\"\(quoted)\":"))
        #expect(throws: EditableProperties.EditError.longName) { try bare.addingProperty(named: quoted + "a") }
    }

    @Test(arguments: [
        ("---\n# keep\ntopic: text\n---\nBody", "---\n# keep\n---\nBody"),
        ("---\n\ntopic: text\n---\nBody", "---\n\n---\nBody"),
        ("---\ntopic: text\n---\n---\nkey: body\n---", "---\n---\n---\nkey: body\n---"),
        ("---\ntopic: text\n---", ""),
        ("---\ntags:\n  - item\n---\nBody", "Body"),
    ])
    func onlyDropsAnEmptyHeaderThatCanExposeItsBody(source: String, expected: String) throws {
        #expect(try properties(in: source).removingProperty(for: 0) == expected)
    }

    @Test func propertyRemovalKeepsCommentsAndProtectsReservedAndComplexRows() throws {
        let id = try #require(UUID(uuidString: "abcdef01-2345-6789-abcd-ef0123456789"))
        let source = """
        ---
        id: \(id.uuidString)
        title: Talk # preserve this remark

        tags: # tag heading
          - read # preserve this item comment
          # preserve this separate comment
          - draft
        reasoning:
          - supports: "Thesis/Methods.md"
        config: &anchor {language: en}
        ---
        Body
        """
        let properties = try properties(in: source, historyID: id)
        #expect(properties.rows.map(\.canRemove) == [false, true, true, false, false])
        #expect(properties.removingProperty(for: 0) == nil)
        #expect(properties.removingProperty(for: 3) == nil)
        #expect(properties.removingProperty(for: 4) == nil)
        let removedTitle = try #require(properties.removingProperty(for: 1))
        #expect(removedTitle == source.replacingOccurrences(of: "title: Talk", with: ""))
        let removedTags = try #require(self.properties(in: removedTitle, historyID: id).removingProperty(for: 1))
        #expect(removedTags == removedTitle
            .replacingOccurrences(of: "tags:", with: "")
            .replacingOccurrences(of: "- read", with: "")
            .replacingOccurrences(of: "  - draft\n", with: ""))
        #expect(try self.properties(in: removedTags, historyID: id).rows.map(\.name) == ["id", "reasoning", "config"])
    }

    @Test func flowTagsPreserveSeparatorStyleAndRemoveTheLastComma() throws {
        let source = "---\ntags: [ one ,  'two, words', ] # keep\nother: field\n---\nBody"
        let properties = try properties(in: source)
        #expect(properties.rows[0].canEditTags)
        #expect(throws: EditableProperties.EditError.duplicateTag) { try properties.addingTag(" ONE ", for: 0) }
        #expect(throws: EditableProperties.EditError.emptyTag) { try properties.addingTag(" ", for: 0) }
        #expect(throws: EditableProperties.EditError.invalidTag) { try properties.addingTag("next\ntag", for: 0) }
        let added = try properties.addingTag("true", for: 0)
        #expect(added == source.replacingOccurrences(of: "'two, words'", with: "'two, words' ,  \"true\""))
        let middle = try #require(self.properties(in: added).removingTag(at: 1, for: 0))
        #expect(middle == source.replacingOccurrences(of: "'two, words'", with: "\"true\""))
        let last = try #require(self.properties(in: middle).removingTag(at: 1, for: 0))
        #expect(last == source.replacingOccurrences(of: " ,  'two, words'", with: ""))
        let empty = try #require(self.properties(in: last).removingTag(at: 0, for: 0))
        #expect(empty == source.replacingOccurrences(of: "one ,  'two, words',", with: ""))
        #expect(try self.properties(in: empty).rows[0].value == .list([]))
    }

    @Test(arguments: ["", "  "])
    func blockTagEditsPreserveIndentationAndComments(indent: String) throws {
        let source = "---\r\ntags: # group\r\n\(indent)- read # one\r\n\(indent)# keep\r\nother: field\r\n---"
        let properties = try properties(in: source)
        let added = try properties.addingTag("next", for: 0)
        #expect(added == source.replacingOccurrences(of: "# one", with: "# one\r\n\(indent)- next"))
        let removed = try #require(self.properties(in: added).removingTag(at: 0, for: 0))
        #expect(removed == added.replacingOccurrences(of: "- read", with: ""))
        let emptied = try #require(self.properties(in: removed).removingTag(at: 0, for: 0))
        #expect(emptied == removed
            .replacingOccurrences(of: "tags:", with: "tags: []")
            .replacingOccurrences(of: "\(indent)- next\r\n", with: ""))
        #expect(try self.properties(in: emptied).rows[0].value == .list([]))
        #expect(try self.properties(in: emptied).addingTag("again", for: 0).contains("tags: [again] # group"))
    }

    @Test func legacyScalarTagsConvertWithoutChangingExistingQuoting() throws {
        let source = "---\ntags: 'label, ''quoted''' # keep\n---"
        let properties = try properties(in: source)
        let added = try properties.addingTag("second", for: 0)
        #expect(added == "---\ntags: ['label, ''quoted''', second] # keep\n---")
        #expect(try self.properties(in: added).rows[0].value == .list(["label, 'quoted'", "second"]))
        #expect(properties.removingTag(at: 0, for: 0) == "---\ntags: [] # keep\n---")
        let blank = try self.properties(in: "---\ntags:\n---")
        #expect(try blank.addingTag("first", for: 0) == "---\ntags: [first]\n---")
    }

    @Test(arguments: ["2026-03-01", "1_000", "n"])
    func addedTagsStayStringsInEachSupportedLayout(value: String) throws {
        let prefix = "---\ntags: "
        let suffix = "\n---"
        let examples = [
            ("[]", "[\"\(value)\"]"),
            ("[one]", "[one, \"\(value)\"]"),
            ("one", "[one, \"\(value)\"]"),
            ("\n- one", "\n- one\n- \"\(value)\""),
        ]
        for (original, expected) in examples {
            let result = try properties(in: prefix + original + suffix).addingTag(value, for: 0)
            #expect(result == prefix + expected + suffix)
            #expect(try properties(in: result).rows[0].value == .list(original == "[]" ? [value] : ["one", value]))
        }
    }

    @Test(arguments: ["null", "NULL", "~"])
    func legacyNullTagsStartEmpty(value: String) throws {
        let absent = try properties(in: "---\ntags: \(value) # keep\n---")
        #expect(absent.rows[0].value == .scalar(""))
        #expect(absent.removingTag(at: 0, for: 0) == nil)
        #expect(try absent.addingTag("first", for: 0) == "---\ntags: [first] # keep\n---")
        let literal = try properties(in: "---\ntags: '\(value)'\n---")
        #expect(try literal.addingTag("first", for: 0) == "---\ntags: ['\(value)', first]\n---")
    }

    @Test(arguments: [
        "\u{FEFF}---\ntags: [read]\nMissing end",
        "---  \nvalue: unfinished",
        "---\n- an item\n- another\n---\nBody",
        "---\ntags: [read\ntitle: malformed\n---\nBody",
        "---\n'x': first\nX: duplicate\n---",
        "---\nbase: &ref {title: inherited}\n<<: *ref\n---",
        "---\nname: text\u{2028}tags: [read]\n---\nBody",
        "---\ntags: [read]\n---\u{2028}Body",
    ])
    func declinesAmbiguousStructuresWithoutAddingASecondHeader(source: String) throws {
        let properties = try snapshot(in: source)
        #expect(!properties.canAddProperty)
        #expect(throws: EditableProperties.EditError.useSource) { try properties.addingProperty(named: "new") }
        #expect(properties.rows.allSatisfy { !$0.canRemove && !$0.canEditTags })
    }

    private func snapshot(in markdown: String) throws -> EditableProperties {
        let document = try NoteDocument(path: path, bytes: Data(markdown.utf8))
        return EditableProperties(markdown: document.markdown, frontMatter: document.frontMatter)
    }

    private func properties(in markdown: String, historyID: UUID? = nil) throws -> EditableProperties {
        let document = try NoteDocument(path: path, bytes: Data(markdown.utf8))
        return EditableProperties(frontMatter: try #require(document.frontMatter), historyID: historyID)
    }
}

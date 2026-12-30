import Foundation
import Testing
@testable import FolioWeftCore

/// The vault's log outlives the app version that wrote it, in both directions.
struct ActivityFormatTests {
    private static let note = UUID(uuidString: "299B0BBA-5944-407D-BC55-3CA51CA6418A")!
    private static let choice = UUID(uuidString: "410C07C1-F1A3-4E1A-819F-E72F5CEC30CE")!
    private static let methods = VaultPath("Thesis/Methods")!
    private static let request = PreparedModelRequest(
        modelID: "folioweft-local", requestJSON: Data("{}".utf8), contextJSON: Data("{}".utf8), complete: true)

    /// Put together by hand in the earlier format, before the new fields were added.
    private static let earlier = #"""
        {"event":{"filingChoice":{"choice":{"accepted":{"folder":"Thesis/Methods"}},"noteID":"299B0BBA-5944-407D-BC55-3CA51CA6418A","suggestionWasShown":true}},"id":"00000000-0000-4000-8000-000000000001","occurredAt":1797955200000}
        {"event":{"filingChoice":{"choice":{"choseAnother":{"folder":"Projects/Talk"}},"noteID":"299B0BBA-5944-407D-BC55-3CA51CA6418A","suggestionWasShown":true}},"id":"00000000-0000-4000-8000-000000000002","occurredAt":1797955200000}
        {"event":{"filingChoice":{"choice":{"leftInInbox":{}},"noteID":"299B0BBA-5944-407D-BC55-3CA51CA6418A","suggestionWasShown":false}},"id":"00000000-0000-4000-8000-000000000003","occurredAt":1797955200000}
        {"event":{"blindFilingResult":{"choiceID":"410C07C1-F1A3-4E1A-819F-E72F5CEC30CE","request":{"complete":true,"contextJSON":"e30=","modelID":"folioweft-local","requestJSON":"e30="},"suggestion":{"folder":{"_0":"Thesis/Methods"}}}},"id":"00000000-0000-4000-8000-000000000004","occurredAt":1797955200000}
        {"event":{"blindFilingResult":{"choiceID":"410C07C1-F1A3-4E1A-819F-E72F5CEC30CE","request":{"complete":true,"contextJSON":"e30=","modelID":"folioweft-local","requestJSON":"e30="}}},"id":"00000000-0000-4000-8000-000000000005","occurredAt":1797955200000}
        {"event":{"blindFilingResult":{"choiceID":"410C07C1-F1A3-4E1A-819F-E72F5CEC30CE"}},"id":"00000000-0000-4000-8000-000000000006","occurredAt":1797955200000}

        """#

    @Test func anEarlierLogOpensAndIsWrittenTheSame() throws {
        let bytes = Data(Self.earlier.utf8)
        let log = try VaultActivityLog(bytes: bytes)
        #expect(log.records.map(\.event) == [
            .filingChoice(noteID: Self.note, choice: .accepted(folder: Self.methods), suggestionWasShown: true),
            .filingChoice(noteID: Self.note, choice: .choseAnother(folder: VaultPath("Projects/Talk")!), suggestionWasShown: true),
            .filingChoice(noteID: Self.note, choice: .leftInInbox, suggestionWasShown: false),
            .blindFilingResult(choiceID: Self.choice, suggestion: .folder(Self.methods), request: Self.request),
            .blindFilingResult(choiceID: Self.choice, suggestion: nil, request: Self.request),
            .blindFilingResult(choiceID: Self.choice, suggestion: nil, request: nil),
        ])
        #expect(try log.appending(contentsOf: log.records) == bytes)
        #expect(try VaultActivityLog().appending(contentsOf: log.records) == bytes)
    }

    /// The two records as the earlier version declared them. The types inside have not changed since.
    private struct EarlierRecord: Decodable {
        enum Event: Decodable, Equatable {
            case filingChoice(noteID: UUID, choice: VaultActivity.FilingChoice, suggestionWasShown: Bool)
            case blindFilingResult(choiceID: UUID, suggestion: FilingSuggestion?, request: PreparedModelRequest?)
        }

        let event: Event
    }

    @Test func anEarlierVersionStillReadsTheNewFields() throws {
        let choice = VaultActivity.FilingChoice.choseAnother(folder: Self.methods)
        let events: [(VaultActivity.Event, EarlierRecord.Event)] = [
            (.filingChoice(noteID: Self.note, choice: choice, suggestionWasShown: true,
                           suggestion: .init(destination: .folder(VaultPath("Projects/Talk")!), modelID: "gemma")),
             .filingChoice(noteID: Self.note, choice: choice, suggestionWasShown: true)),
            (.filingChoice(noteID: Self.note, choice: choice, suggestionWasShown: true,
                           suggestion: .init(destination: .leaveInInbox, modelID: "gemma")),
             .filingChoice(noteID: Self.note, choice: choice, suggestionWasShown: true)),
            (.blindFilingResult(choiceID: Self.choice, suggestion: nil, request: Self.request, issue: .init(.unknownFolder("Interviews"))),
             .blindFilingResult(choiceID: Self.choice, suggestion: nil, request: Self.request)),
            (.blindFilingResult(choiceID: Self.choice, suggestion: nil, request: nil, issue: .init(.noText)),
             .blindFilingResult(choiceID: Self.choice, suggestion: nil, request: nil)),
        ]
        for (event, earlier) in events {
            let bytes = try VaultActivityLog().appending(VaultActivity(id: UUID(), occurredAt: .now, event: event))
            #expect(try VaultActivityLog(bytes: bytes).records.first?.event == event)
            #expect(try VaultActivityLog.decoder().decode(EarlierRecord.self, from: bytes).event == earlier)
        }
    }

    @Test(arguments: [
        .noFolders, .tooManyFolders, .noText, .unreadableSource, .changed, .modelUnavailable, .outOfRoom,
        .unreadableAnswer, .unknownFolder("Interviews"),
    ] as [FilingIssue])
    func everyReasonComesBackFromTheLog(issue: FilingIssue) throws {
        let recorded = RecordedFilingIssue(issue)
        #expect(recorded.issue == issue)
        #expect(try JSONDecoder().decode(RecordedFilingIssue.self, from: JSONEncoder().encode(recorded)) == recorded)
    }

    /// This version must not be locked out by the next one either.
    @Test func aReasonFromALaterVersionLeavesTheLogReadable() throws {
        let line = #"{"event":{"blindFilingResult":{"choiceID":"410C07C1-F1A3-4E1A-819F-E72F5CEC30CE","issue":{"kind":"alreadyFiled","since":2027}}},"#
            + #""id":"00000000-0000-4000-8000-000000000007","occurredAt":1797955200000}"# + "\n"
        let log = try VaultActivityLog(bytes: Data(line.utf8))
        guard case .blindFilingResult(Self.choice, nil, nil, let issue?) = log.records.first?.event else {
            Issue.record("The record was not read")
            return
        }
        #expect(issue.kind == "alreadyFiled" && issue.issue == nil)
        let mark = VaultActivity(id: UUID(), occurredAt: .now, event: .blindFilingMarked(noteID: Self.note))
        #expect(try log.appending(mark).starts(with: Data(line.utf8)))
    }
}

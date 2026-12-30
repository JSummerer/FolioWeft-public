import Foundation

public struct VaultActivity: Codable, Equatable, Sendable {
    public enum FilingChoice: Codable, Equatable, Sendable {
        case accepted(folder: VaultPath)
        case choseAnother(folder: VaultPath)
        case leftInInbox
    }

    /// The last suggestion the owner saw for this text before they decided. Nothing from the note is repeated here.
    public struct ShownSuggestion: Codable, Equatable, Sendable {
        public let destination: FilingSuggestion
        public let modelID: String
        /// Older records and the built-in local route omit this field.
        public let provider: String?

        init(destination: FilingSuggestion, modelID: String, provider: String? = nil) {
            self.destination = destination
            self.modelID = modelID
            self.provider = provider
        }
    }

    /// Older versions read this log too. They skip a field they don't know, but a case they don't know
    /// makes the whole log unreadable for them. So add optional fields and never a case, here or in a type used here.
    public enum Event: Codable, Equatable, Sendable {
        // The PDF as observed at capture. Text and earlier receipts have no version.
        case capture(noteID: UUID, path: VaultPath, originalMarkdown: String, source: SourceRecord? = nil)
        case move(VaultMove)
        case undo(moveID: UUID, reversal: VaultMove)
        // Older records only say that a suggestion was shown.
        case filingChoice(noteID: UUID, choice: FilingChoice, suggestionWasShown: Bool, suggestion: ShownSuggestion? = nil)
        case blindFilingMarked(noteID: UUID)
        // An empty list means the source was a capture whose original identity could not be verified.
        // Old records have only the path. New drafts get their own note ID
        // so an external rename cannot separate the copy from its protection.
        case protectedDraftCopy(path: VaultPath, captureIDs: [UUID], noteID: UUID? = nil)
        case blindFilingSnapshot(noteID: UUID, choiceID: UUID, snapshot: BlindFilingSnapshot)
        // Without a suggestion, newer records say why.
        case blindFilingResult(choiceID: UUID, suggestion: FilingSuggestion?, request: PreparedModelRequest?,
                               issue: RecordedFilingIssue? = nil)
        case sourceRenamed(sourceID: UUID, from: VaultPath, to: VaultPath)
        case sourceQuestion(SourceQuestion)
        case sourceChoice(sourceID: UUID, chosenPath: VaultPath?)

        /// Apply the same identity lock in Properties and Source. Neither
        /// editor needs to know whether a particular capture was a blind check.
        var managedNoteID: UUID? {
            switch self {
            case .move(let move), .undo(_, let move): move.noteID
            case .capture(let id, _, _, _), .filingChoice(let id, _, _, _), .blindFilingMarked(let id),
                 .blindFilingSnapshot(let id, _, _): id
            case .protectedDraftCopy(_, _, let id): id
            default: nil
            }
        }
    }

    public let id: UUID
    public let occurredAt: Date
    public let event: Event
    /// Old captures predate this field. A new held capture and its mark are
    /// one transaction, even if a sync conflict drops only the last line.
    let blindCheckID: UUID?
    // Absent from older receipts, page-only captures and non-unique text.
    let quoteLocation: QuoteLocation?

    public init(id: UUID, occurredAt: Date, event: Event, blindCheckID: UUID? = nil,
                quoteLocation: QuoteLocation? = nil) {
        self.id = id
        self.occurredAt = occurredAt
        self.event = event
        self.blindCheckID = blindCheckID
        self.quoteLocation = quoteLocation
    }
}

public struct VaultActivityLog: Sendable {
    public let records: [VaultActivity]
    let bytes: Data
    private let recordIndices: [UUID: Int]
    private let captureReceipts: [UUID: [Int]]

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }

    public init(bytes: Data = Data()) throws {
        guard bytes.isEmpty || bytes.last == 10 else { throw VaultConventionError.invalidActivityLog }
        let decoder = Self.decoder()
        self.records = try bytes.split(separator: 10, omittingEmptySubsequences: false).dropLast().map {
            try decoder.decode(VaultActivity.self, from: Data($0))
        }
        self.bytes = bytes
        var indices: [UUID: Int] = [:]
        indices.reserveCapacity(records.count)
        var receipts: [UUID: [Int]] = [:]
        for (index, record) in records.enumerated() {
            if let expectedMark = record.blindCheckID {
                guard case .capture(let id, _, _, _) = record.event, index + 1 < records.count,
                      records[index + 1].id == expectedMark,
                      records[index + 1].event == .blindFilingMarked(noteID: id)
                else { throw VaultConventionError.invalidActivityLog }
            }
            guard indices.updateValue(index, forKey: record.id) == nil else {
                throw VaultConventionError.invalidActivityLog
            }
            if case .capture(let noteID, _, _, _) = record.event {
                receipts[noteID, default: []].append(index)
            }
        }
        recordIndices = indices
        captureReceipts = receipts
    }

    func hasCapture(_ noteID: UUID) -> Bool { captureReceipts[noteID] != nil }

    func hasUniqueCapture(_ noteID: UUID) -> Bool { captureReceipts[noteID]?.count == 1 }

    func captureReceipt(_ noteID: UUID) -> VaultActivity? {
        guard let receipts = captureReceipts[noteID], receipts.count == 1, let index = receipts.first else { return nil }
        return records[index]
    }

    /// Keep a route back to Inbox after a Finder move. Use the same allocation
    /// for all undecided captures so the next filename reveals no experiment.
    var pendingCapturePaths: Set<VaultPath> {
        Set(unreviewedCaptures.values)
    }

    func hasPassageReceipt(_ noteID: UUID) -> Bool {
        guard case .capture(_, _, let markdown, _)? = captureReceipt(noteID)?.event else { return false }
        let metadata = NoteDocument.captureMetadata(in: markdown)
        return metadata.isPassage && metadata.id == noteID
    }

    /// Returns the unchanged prefix followed by one complete UTF-8 JSON line.
    public func appending(_ record: VaultActivity) throws -> Data {
        try appending(contentsOf: [record])
    }

    func appending(contentsOf newRecords: [VaultActivity]) throws -> Data {
        guard !newRecords.isEmpty else { return bytes }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode((date.timeIntervalSince1970 * 1000).rounded())
        }
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var updated = bytes
        var added: [UUID: Data] = [:]
        for record in newRecords {
            let encoded = try encoder.encode(record)
            let prior = try recordIndices[record.id].map { try encoder.encode(records[$0]) } ?? added[record.id]
            if let prior {
                guard prior == encoded else { throw VaultConventionError.conflictingActivityID }
                continue
            }
            updated.append(encoded)
            updated.append(10)
            added[record.id] = encoded
        }
        return updated
    }

    func pendingBlindSnapshots() -> [(choiceID: UUID, snapshot: BlindFilingSnapshot)] {
        let completed = Set(records.compactMap { record -> UUID? in
            if case .blindFilingResult(let choiceID, _, _, _) = record.event { return choiceID }
            return nil
        })
        return blindSnapshots().filter { !completed.contains($0.choiceID) }.map { ($0.choiceID, $0.snapshot) }
    }

    func blindSnapshots() -> [(noteID: UUID, choiceID: UUID, snapshot: BlindFilingSnapshot)] {
        var captures: Set<UUID> = []
        var marks: Set<UUID> = []
        var choices: [UUID: UUID] = [:]
        var snapshots: [(noteID: UUID, choiceID: UUID, snapshot: BlindFilingSnapshot)] = []
        for record in records {
            switch record.event {
            case .capture(let noteID, _, _, _): captures.insert(noteID)
            case .blindFilingMarked(let noteID): marks.insert(noteID)
            case .filingChoice(let noteID, _, false, _) where marks.contains(noteID) && captures.contains(noteID):
                choices[record.id] = noteID
            case .blindFilingSnapshot(let noteID, let choiceID, let snapshot) where choices[choiceID] == noteID:
                guard hasPassageReceipt(noteID) else { continue }
                let metadata = NoteDocument.captureMetadata(in: snapshot.markdown)
                guard metadata.id == noteID, metadata.isPassage else { continue }
                snapshots.append((noteID, choiceID, snapshot))
            default: continue
            }
        }
        return snapshots
    }

    /// Ask about a source once while pending, or after a declined case changes.
    public func shouldAsk(_ question: SourceQuestion) -> Bool {
        var wasDeclined = false
        for record in records.reversed() {
            switch record.event {
            case .sourceQuestion(let prior) where prior.source.id == question.source.id:
                return wasDeclined && prior != question
            case .sourceChoice(let id, let path) where id == question.source.id:
                guard path == nil else { return true }
                wasDeclined = true
            case .sourceRenamed(let id, _, _) where id == question.source.id:
                return true
            default: continue
            }
        }
        return true
    }
}

/// Retains the exact disk expectation, including a missing log versus an empty one.
struct VaultActivityFile: Sendable {
    static let path = VaultPath(".folioweft/activity.jsonl")!

    let log: VaultActivityLog
    private let bytes: Data?

    init(reading read: (VaultPath) throws -> Data?) throws {
        bytes = try read(Self.path)
        log = try VaultActivityLog(bytes: bytes ?? Data())
    }

    func change(appending records: [VaultActivity]) throws -> VaultTransaction.Change {
        let replacement = records.isEmpty ? bytes : try log.appending(contentsOf: records)
        return .init(path: Self.path, expected: bytes, replacement: replacement)
    }
}

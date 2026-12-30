import CoreGraphics
import Foundation

public enum VaultWriterError: LocalizedError, Equatable {
    case invalidPDF
    case emptyCapture
    case unavailablePage(Int)
    case missingFile(VaultPath)
    case unavailableFolder(VaultPath)
    case unsafeName
    case unsafeFolderName
    case reservedFolder(VaultPath)
    case managedIdentity(VaultPath)

    public var errorDescription: String? {
        switch self {
        case .invalidPDF: "Choose an unlocked PDF with at least one readable page."
        case .emptyCapture: "Enter some text or paste a link to capture."
        case .unavailablePage(let page): "Page \(page) is unavailable in this PDF."
        case .missingFile(let path): "The file is missing from this vault: \(path.value)"
        case .unavailableFolder(let folder): "This folder is unavailable: \(folder.value)"
        case .unsafeName: "This filename cannot be used as a vault path."
        case .unsafeFolderName: "This name can’t be used for a folder."
        case .reservedFolder(let folder): "Notes can’t be filed in “\(folder.value)”. Choose another name."
        case .managedIdentity(let path):
            "Keep the original ID and origin in the opening properties of “\(path.name)”. Its history depends on them."
        }
    }
}

public struct VaultWriter: Sendable {
    public struct MarkdownEdit: Sendable {
        public let path: VaultPath
        public let expected: Data
        public let text: String

        public init(path: VaultPath, expected: Data, text: String) {
            self.path = path
            self.expected = expected
            self.text = text
        }
    }

    private static let catalogPath = VaultPath(".folioweft/sources.json")!
    private let files: VaultTransaction
    private let chooseBlind: (@Sendable () -> Bool)?

    public init(root: URL) throws {
        try self.init(root: root, chooseBlind: nil)
    }

    init(root: URL, chooseBlind: (@Sendable () -> Bool)?) throws {
        files = try VaultTransaction(root: root)
        self.chooseBlind = chooseBlind
        try files.recover()
    }

    /// Read and validate the selected edition before reserving the vault writer.
    package struct PDFImport: Sendable {
        package let bytes: Data
        fileprivate let title: String
        fileprivate let suffix: String
        package let digest: String

        package init(reading url: URL) throws {
            guard url.isFileURL, url.pathExtension.lowercased() == "pdf",
                  try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw VaultWriterError.invalidPDF
            }
            title = url.deletingPathExtension().lastPathComponent
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
            guard !title.isEmpty else { throw VaultWriterError.unsafeName }
            suffix = url.pathExtension
            bytes = try Data(contentsOf: url)
            _ = try VaultWriter.pageCount(in: bytes)
            digest = SourceObservation.digest(of: bytes)
        }
    }

    @discardableResult
    public func importPDF(from url: URL) throws -> VaultPath {
        try importPDF(PDFImport(reading: url))
    }

    package func importPDF(_ input: PDFImport) throws -> VaultPath {
        let bytes = input.bytes
        let catalog = try readCatalog()
        let hash = input.digest
        for number in 1...Int.max {
            let candidate = try Self.candidate(folder: "Sources", title: input.title, extension: input.suffix, number: number)
            let (resolved, existing) = try files.readEntry(at: candidate)
            if let existing, existing != bytes { continue }
            // Reserve missing spellings that would resolve to this file. Restoring
            // the same edition is safe only when one catalog entry claims it.
            var path = resolved
            if existing == nil {
                let claims = try catalog.value.sources.filter { record in
                    if record.path == resolved { return true }
                    guard record.path.value.caseInsensitiveCompare(resolved.value) == .orderedSame else { return false }
                    return try files.sharesCaseInsensitiveDirectory(resolved, with: record.path)
                }
                if let record = claims.first {
                    guard claims.count == 1, record.sha256 == hash else { continue }
                    path = record.path
                }
            }

            try files.commit([
                .init(path: path, expected: existing, replacement: bytes),
                try catalogUpdate(catalog, observation: .init(path: path, sha256: hash)).change,
            ])
            return path
        }
        throw VaultWriterError.unsafeName
    }

    /// Pass the bytes used to render the selected page when capturing from an open reader.
    @discardableResult
    public func capture(
        source requestedSource: VaultPath, page: Int, quote: String, reason: String, capturedWith: VaultPath?,
        capturedWithID: UUID? = nil, expectedSourceBytes: Data? = nil, reserving reservedPaths: Set<VaultPath> = [],
        sampleBlindChecks: Bool = false, selectionRange: NSRange? = nil
    ) throws -> VaultPath {
        guard page > 0, !reason.contains(where: \.isNewline),
              !requestedSource.isMetadata, requestedSource.name.lowercased().hasSuffix(".pdf"),
              capturedWith?.isMetadata != true else { throw VaultConventionError.invalidPassage }
        let (source, bytes) = try files.readEntry(at: requestedSource)
        guard let currentBytes = bytes else { throw VaultWriterError.missingFile(source) }
        let sourceBytes = expectedSourceBytes ?? currentBytes
        guard currentBytes == sourceBytes else { throw VaultTransactionError.conflict(source) }
        guard page <= (try Self.pageCount(in: sourceBytes)) else { throw VaultWriterError.unavailablePage(page) }
        let update = try catalogUpdate(readCatalog(), observation: .init(path: source, bytes: sourceBytes))

        let now = Date()
        let id = UUID()
        let passage = PassageNote(id: id, capturedAt: now, capturedWith: capturedWith, capturedWithID: capturedWithID,
                                  reason: reason.allSatisfy(\.isWhitespace) ? "" : reason,
                                  quote: quote, source: source, page: page)
        let title = "\((source.name as NSString).deletingPathExtension) - p. \(page)"
        let activity = try VaultActivityFile(reading: files.read)
        let path = try availableCapturePath(title: title, reserving: reservedPaths.union(activity.log.pendingCapturePaths))
        let original = try passage.render(at: path)
        let location = QuoteLocation.capture(in: sourceBytes, page: page, quote: quote, preferred: selectionRange)
        let markBlind = chooseBlind?() ?? Self.sampleBlindCheck(enabled: sampleBlindChecks)
        try files.commit([
            VaultTransaction.Change(path: source, expected: sourceBytes, replacement: sourceBytes),
            VaultTransaction.Change(path: path, expected: nil, replacement: original),
            try captureReceipt(original, at: path, id: id, time: now, markBlind: markBlind, activity: activity,
                               source: update.record, quoteLocation: location),
            update.change,
        ])
        return path
    }

    /// Keep a scratch note or pasted URL exactly as submitted in the inbox.
    @discardableResult
    public func captureText(
        _ text: String, capturedWith: VaultPath?, capturedWithID: UUID? = nil,
        reserving reservedPaths: Set<VaultPath> = [], id: UUID = UUID()
    ) throws -> VaultPath {
        guard text.contains(where: { !$0.isWhitespace }) else { throw VaultWriterError.emptyCapture }
        guard capturedWith?.isMetadata != true else { throw VaultWriterError.unsafeName }
        let now = Date()
        let timestamp = NoteDocument.canonicalCaptureTime(now)
        // The ISO 8601 representation is always UTC and the clock occupies eight characters.
        let clock = timestamp.dropFirst(11).prefix(8).filter { $0 != ":" }
        let title = "Capture \(timestamp.prefix(10)) \(clock) UTC"
        let header = try NoteDocument.captureHeader(id: id, timestamp: timestamp, capturedWith: capturedWith,
                                                    capturedWithID: capturedWithID, isTextCapture: true)
        let original = Data((header + text).utf8)
        let activity = try VaultActivityFile(reading: files.read)
        return try writeNewNote(named: title, in: VaultPath("Inbox")!,
                                reserving: reservedPaths.union(activity.log.pendingCapturePaths)) { _ in
            original
        } alongside: { path in
            [try captureReceipt(original, at: path, id: id, time: now, markBlind: false, activity: activity)]
        }
    }

    public func setReason(_ reason: String, at path: VaultPath, expectedMarkdown: String) throws {
        guard !path.isMetadata, path.name.lowercased().hasSuffix(".md") else {
            throw VaultConventionError.invalidPassage
        }
        let expected = Data(expectedMarkdown.utf8)
        guard try files.read(path) == expected else { throw VaultTransactionError.conflict(path) }
        let current = try NoteDocument(path: path, bytes: expected)
        guard current.reason != reason else { return }
        let replacement = try current.replacingReason(with: reason)
        try files.commit([.init(path: path, expected: expected, replacement: replacement)])
    }

    public func saveMarkdown(at path: VaultPath, text: String, expected: Data) throws {
        try saveMarkdown([.init(path: path, expected: expected, text: text)])
    }

    public func saveMarkdown(_ edits: [MarkdownEdit]) throws {
        var replacedIDs: [UUID: VaultPath] = [:]
        var changes = try edits.map { edit -> VaultTransaction.Change in
            let path = edit.path
            guard Self.isVisible(path), path.name.lowercased().hasSuffix(".md") else {
                throw VaultWriterError.unsafeName
            }
            let resolved = try files.resolvedPath(at: path)
            // The filesystem can decompose an accent at creation. Keep its exact spelling
            // on replacement and still reject differently cased or missing files.
            guard let resolved, resolved == path else { throw VaultTransactionError.conflict(path) }
            let old = NoteDocument.captureMetadata(in: String(decoding: edit.expected, as: UTF8.self))
            if old.id != nil || old.requiresCopyRecord {
                let new = NoteDocument.captureMetadata(in: edit.text)
                if old.id != new.id || (old.requiresCopyRecord && !new.requiresCopyRecord) {
                    guard try files.read(resolved) == edit.expected else { throw VaultTransactionError.conflict(path) }
                    if old.requiresCopyRecord { throw VaultWriterError.managedIdentity(path) }
                    if let id = old.id { replacedIDs[id] = path }
                }
            }
            return .init(path: resolved, expected: edit.expected, replacement: Data(edit.text.utf8))
        }
        // Check the log only on a proposed identity change. Ordinary edits
        // and changes to an owner's unrelated YAML don't rewrite the log.
        if !replacedIDs.isEmpty {
            let activity = try VaultActivityFile(reading: files.read)
            for record in activity.log.records {
                if let id = record.event.managedNoteID, let path = replacedIDs[id] {
                    throw VaultWriterError.managedIdentity(path)
                }
            }
            changes.append(try activity.change(appending: []))
        }
        try files.commit(changes)
    }

    package func loadTemplates() throws -> MarkdownTemplates {
        try MarkdownTemplates(reading: files)
    }

    package func saveTemplate(
        id: UUID?, named name: String, markdown: String, in templates: MarkdownTemplates
    ) throws -> (templates: MarkdownTemplates, saved: MarkdownTemplate) {
        try templates.saving(id: id, name: name, markdown: markdown, using: files)
    }

    package func deleteTemplate(id: UUID, in templates: MarkdownTemplates) throws -> MarkdownTemplates {
        try templates.deleting(id: id, using: files)
    }

    @discardableResult
    public func createNote(
        named name: String, in folder: VaultPath?, template: NoteTemplate = .blank,
        reserving reservedPaths: Set<VaultPath> = []
    ) throws -> VaultPath {
        if let folder, !((try files.inventory()).folders.contains(folder)) {
            throw VaultWriterError.unavailableFolder(folder)
        }
        var reserved = reservedPaths
        let checks: [VaultTransaction.Change]
        switch template {
        case .blank, .question:
            checks = []
        case .custom(let template):
            checks = [template.precondition]
        case .linkedIdea(let path, let saved):
            guard Self.isVisible(path), NoteRelationshipResolver.hasMarkdownExtension(path.name)
            else { throw VaultWriterError.unsafeName }
            // A deleted target must never become its own replacement.
            reserved.insert(path)
            checks = [try checkedTarget(path, bytes: Data(saved.utf8))]
        case .readingNote(let source, let page, let bytes):
            guard Self.isVisible(source), source.name.lowercased().hasSuffix(".pdf")
            else { throw VaultWriterError.invalidPDF }
            guard page > 0, page <= (try Self.pageCount(in: bytes)) else { throw VaultWriterError.unavailablePage(page) }
            // A PDF opened from Files may have no catalog record for rename repair yet.
            checks = [
                try checkedTarget(source, bytes: bytes),
                try catalogUpdate(readCatalog(), observation: .init(path: source, bytes: bytes)).change,
            ]
        }
        return try writeNewNote(named: name, in: folder, reserving: reserved) { destination in
            Data(template.render(at: destination).markdown.utf8)
        } alongside: { _ in checks }
    }

    // On a case-insensitive volume a rename can preserve readable bytes while
    // breaking the portable link. The transaction verifies the bytes at commit.
    private func checkedTarget(_ path: VaultPath, bytes: Data) throws -> VaultTransaction.Change {
        guard let actual = try files.resolvedPath(at: path), actual.value.utf8.elementsEqual(path.value.utf8)
        else { throw VaultTransactionError.conflict(path) }
        return .init(path: path, expected: bytes, replacement: bytes)
    }

    /// Save a draft as a new ordinary note without duplicating capture or move identity.
    @discardableResult
    public func copyNote(
        markdown: String, from original: VaultPath, openedBytes: Data? = nil,
        reserving reservedPaths: Set<VaultPath> = []
    ) throws -> VaultPath {
        let inventory = try files.inventory()
        let folder = original.parent.flatMap { inventory.folders.contains($0) ? $0 : nil }
        let draft = try NoteDocument(path: original, bytes: Data(markdown.utf8))
        let current = try files.read(original)
        let live = current.flatMap { try? NoteDocument(path: original, bytes: $0) }
        // An external replacement may have removed the only recognizable
        // ID while the unsaved draft also lacks its original header.
        let opened = openedBytes.map { NoteDocument.captureMetadata(in: String(decoding: $0, as: UTF8.self)) }
        let metadata = [draft.metadata, live?.metadata, opened].compactMap { $0 }
        let activityFile = try VaultActivityFile(reading: files.read)
        // Record lineage even after an answer. Normal discovery can then
        // release the copy, while history still excludes every blind check.
        let captureIDs = EvidenceAccess(log: activityFile.log, excludeAnsweredChecks: true)
            .draftCopyProtection(from: original, metadata: metadata)
        let copyID = captureIDs.map { _ in UUID() }
        var copy = draft.withoutManagedIdentity()
        if let copyID {
            copy = try NoteDocument(path: original, bytes: copy).assigningID(copyID, draftCopy: true)
        }
        let name = (original.name as NSString).deletingPathExtension + " (copy)"
        return try writeNewNote(named: name, in: folder, reserving: reservedPaths) { destination in
            try VaultLinkRepair.copyBytes(copy, from: original, to: destination,
                                          notePaths: Set(inventory.notes).union(inventory.sources))
        } alongside: { destination in
            let records = captureIDs.map { ids in
                [VaultActivity(id: UUID(), occurredAt: .now,
                               event: .protectedDraftCopy(path: destination, captureIDs: ids, noteID: copyID))]
            } ?? []
            // Assert the evidence used for the decision even when there is no protection to record.
            return [
                .init(path: original, expected: current, replacement: current),
                try activityFile.change(appending: records),
            ]
        }
    }

    private func writeNewNote(
        named name: String, in folder: VaultPath?, reserving reservedPaths: Set<VaultPath>,
        contents: (VaultPath) throws -> Data,
        alongside: (VaultPath) throws -> [VaultTransaction.Change] = { _ in [] }
    ) throws -> VaultPath {
        let title = try Self.noteTitle(name)
        for number in 1...Int.max {
            let candidate = try Self.candidate(folder: folder?.value, title: title, extension: "md", number: number)
            guard !Self.isReserved(candidate, in: reservedPaths) else { continue }
            do {
                let (path, existing) = try files.readEntry(at: candidate)
                guard existing == nil else { continue }
                let note = VaultTransaction.Change(path: path, expected: nil, replacement: try contents(path))
                try files.commit([note] + alongside(path))
                return path
            } catch VaultTransactionError.conflict(let busyPath) where busyPath == candidate {
                continue
            }
        }
        throw VaultWriterError.unsafeName
    }

    /// The filename without its extension, as the owner typed it.
    static func noteTitle(_ name: String) throws -> String {
        var title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.lowercased().hasSuffix(".md") { title = String(title.dropLast(3)) }
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let leaf = VaultPath(title), leaf.parent == nil, !title.hasPrefix("."),
              !title.contains(":") else { throw VaultWriterError.unsafeName }
        return title
    }

    /// An empty folder leaves no trace in the activity log, because no note depends on it yet.
    @discardableResult
    public func createFolder(named name: String, in parent: VaultPath?) throws -> VaultPath {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines), ending = (name as NSString).pathExtension.lowercased()
        guard let leaf = VaultPath(name), leaf.parent == nil, !name.hasPrefix("."), !name.contains(":"),
              name.utf8.count <= 255, ending != "md", ending != "pdf" else { throw VaultWriterError.unsafeFolderName }
        guard let parent else {
            try files.createFolder(leaf)
            return leaf
        }
        guard try files.inventory().folders.contains(parent) else { throw VaultWriterError.unavailableFolder(parent) }
        guard let path = VaultPath(parent.value + "/" + leaf.value) else { throw VaultWriterError.unsafeFolderName }
        try files.createFolder(path)
        return path
    }

    private static func isVisible(_ path: VaultPath) -> Bool {
        path.value.split(separator: "/").allSatisfy { !$0.hasPrefix(".") }
    }

    private static func isReserved(_ candidate: VaultPath, in reservedPaths: Set<VaultPath>) -> Bool {
        reservedPaths.contains { $0.value.caseInsensitiveCompare(candidate.value) == .orderedSame }
    }

    private func availableCapturePath(title: String, reserving reservedPaths: Set<VaultPath>) throws -> VaultPath {
        for number in 1...Int.max {
            let candidate = try Self.candidate(folder: "Inbox", title: title, extension: "md", number: number)
            guard !Self.isReserved(candidate, in: reservedPaths) else { continue }
            let (path, existing) = try files.readEntry(at: candidate)
            if existing == nil { return path }
        }
        throw VaultWriterError.unsafeName
    }

    static func pageCount(in bytes: Data) throws -> Int {
        guard let provider = CGDataProvider(data: bytes as CFData),
              let document = CGPDFDocument(provider), document.isUnlocked, document.numberOfPages > 0 else {
            throw VaultWriterError.invalidPDF
        }
        return document.numberOfPages
    }

    private func captureReceipt(
        _ original: Data, at path: VaultPath, id: UUID, time: Date, markBlind: Bool,
        activity: VaultActivityFile, source: SourceRecord? = nil, quoteLocation: QuoteLocation? = nil
    ) throws -> VaultTransaction.Change {
        let markID = markBlind ? UUID() : nil
        let capture = VaultActivity(
            id: UUID(), occurredAt: time,
            event: .capture(noteID: id, path: path, originalMarkdown: String(decoding: original, as: UTF8.self),
                            source: source), blindCheckID: markID, quoteLocation: quoteLocation
        )
        var records = [capture]
        if let markID {
            records.append(VaultActivity(id: markID, occurredAt: time, event: .blindFilingMarked(noteID: id)))
        }
        guard !activity.log.records.contains(where: { $0.event.managedNoteID == id }) else {
            throw VaultTransactionError.notesChanged
        }
        return try activity.change(appending: records)
    }

    private static func candidate(folder: String?, title: String, extension suffix: String, number: Int) throws -> VaultPath {
        let counter = number == 1 ? "" : " (\(number))"
        // Keep the readable stem within the filename byte limit and leave room for disambiguation.
        var remaining = 255 - counter.utf8.count - suffix.utf8.count - 1
        let stem = title.prefix { character in
            remaining -= String(character).utf8.count
            return remaining >= 0
        }
        let prefix = folder.map { $0 + "/" } ?? ""
        guard !stem.isEmpty, let path = VaultPath("\(prefix)\(stem)\(counter).\(suffix)") else {
            throw VaultWriterError.unsafeName
        }
        return path
    }

    private func readCatalog() throws -> (value: SourceCatalog, bytes: Data?) {
        let bytes = try files.read(Self.catalogPath)
        let value = try bytes.map { try JSONDecoder().decode(SourceCatalog.self, from: $0) } ?? SourceCatalog()
        return (value, bytes)
    }

    private func catalogUpdate(
        _ catalog: (value: SourceCatalog, bytes: Data?), observation: SourceObservation
    ) throws -> (record: SourceRecord, change: VaultTransaction.Change) {
        var records = catalog.value.sources
        let record: SourceRecord
        if let index = records.firstIndex(where: { $0.path == observation.path }) {
            if records[index].sha256 == observation.sha256 {
                return (records[index], .init(path: Self.catalogPath, expected: catalog.bytes, replacement: catalog.bytes))
            }
            record = SourceRecord(id: records[index].id, observation: observation)
            records[index] = record
        } else {
            record = SourceRecord(id: UUID(), observation: observation)
            records.append(record)
        }
        let updated = try catalog.value.encodedUpdating(records)
        return (record, .init(path: Self.catalogPath, expected: catalog.bytes, replacement: updated))
    }
    static func sampleBlindCheck(enabled: Bool, draw: () -> Int = { Int.random(in: 0..<5) }) -> Bool {
        enabled && draw() == 0
    }
}

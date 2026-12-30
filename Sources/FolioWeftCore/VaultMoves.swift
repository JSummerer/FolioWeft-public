import Darwin
import Foundation
import os

public enum VaultMovesError: LocalizedError, Equatable {
    case unsavedLink(VaultPath)
    case atRiskReferences([ReferenceRisk])
    case missingNote(VaultPath)
    case missingSource(VaultPath)
    case unavailableFolder(VaultPath)
    case invalidPDFName
    case sameNameInAnotherCase
    case unfiledPassage(VaultPath)
    case unusableNoteID(VaultPath)
    case unrepresentableWikiTarget(VaultPath)
    case unknownMove(UUID)
    case noPendingSourceQuestion(UUID)
    case staleSourceQuestion(UUID)

    public var errorDescription: String? {
        switch self {
        case .unsavedLink(let path):
            "Save or close the draft for “\(path.value)” before updating its links."
        case .atRiskReferences(let risks):
            "These links may break. In Source mode, give ambiguous links the full vault path "
            + "or use inline Markdown links in the note body. Save and try again.\n" +
            risks.map { "\($0.path.value), line \($0.line) (\($0.kind))" }.joined(separator: "\n")
        case .missingNote(let path): "The note is missing: \(path.value)"
        case .missingSource(let path): "The PDF is missing: \(path.value)"
        case .unavailableFolder(let folder): "This folder is unavailable: \(folder.value)"
        case .invalidPDFName: "Enter a visible filename for the PDF."
        case .sameNameInAnotherCase:
            "Only upper and lower case differ. FolioWeft can’t change that yet. Choose another name."
        case .unfiledPassage:
            "This passage still waits for filing. Move it to a folder or leave it in the Inbox first. Then you can rename it."
        case .unusableNoteID(let path): "FolioWeft cannot identify this note uniquely: \(path.value)"
        case .unrepresentableWikiTarget(let path):
            "A wikilink cannot represent “\(path.value)”. Choose another name or convert the link to inline Markdown."
        case .unknownMove: "This move is missing from Recent Activity."
        case .noPendingSourceQuestion: "There is no open question for this PDF. Refresh the vault."
        case .staleSourceQuestion: "The PDF or its matches changed. Refresh the vault and review the current choices."
        }
    }
}

public struct VaultMoves: Sendable {
    private static let catalogPath = VaultPath(".folioweft/sources.json")!
    private let files: VaultTransaction
    private let index: VaultIndex?
    private var drafts: [VaultPath: String] = [:]
    private typealias SourceDigest = (stamp: VaultTransaction.FileStamp, hash: String)
    private let sourceDigests = OSAllocatedUnfairLock(initialState: [VaultPath: SourceDigest]())

    /// Use a snapshot from the editor for this operation. Never save drafts as part of link repair.
    public func protecting(_ drafts: [VaultPath: String]) -> Self {
        var copy = self
        copy.drafts = drafts
        return copy
    }

    public init(root: URL) throws {
        files = try VaultTransaction(root: root)
        index = nil
        try files.recover()
    }

    public init(index: VaultIndex) throws {
        files = try VaultTransaction(root: index.root)
        self.index = index
        try files.recover()
    }

    public func candidateFolders() throws -> [VaultPath] {
        Self.filingFolders(in: try files.inventory())
    }

    @discardableResult
    public func move(
        _ path: VaultPath, to folder: VaultPath, expectedMarkdown: String? = nil,
        recording additionalActivities: [VaultActivity] = []
    ) throws -> VaultPath {
        try move(path, to: folder, expectedMarkdown: expectedMarkdown, recording: additionalActivities, basedOn: nil)
    }

    @discardableResult
    func move(
        _ path: VaultPath, to folder: VaultPath, expectedMarkdown: String?,
        recording additionalActivities: [VaultActivity], basedOn activityFile: VaultActivityFile?,
        inventory reviewedInventory: VaultTransaction.Inventory? = nil, returningToInbox: Bool = false
    ) throws -> VaultPath {
        let inventory = try reviewedInventory ?? files.inventory()
        guard Self.filingFolders(in: inventory).contains(folder)
                || (returningToInbox && folder.value.lowercased() == "inbox" && inventory.folders.contains(folder)) else {
            throw VaultMovesError.unavailableFolder(folder)
        }
        return try relocate(path, to: VaultPath(folder.value + "/" + path.name)!, expectedMarkdown: expectedMarkdown,
                            recording: additionalActivities, basedOn: activityFile, inventory: inventory)
    }

    /// The filename as a person edits it. Typing it again gives the same file.
    package static func editableName(of path: VaultPath) -> String {
        let stem = String(path.name.unicodeScalars.dropLast(3))
        return stem.lowercased().hasSuffix(".md") ? path.name : stem
    }

    package static func renamed(_ path: VaultPath, to name: String) throws -> VaultPath {
        let filename = try VaultWriter.noteTitle(name) + String(path.name.unicodeScalars.suffix(3))
        guard filename.utf8.count <= 255,
              let destination = VaultPath((path.parent.map { $0.value + "/" } ?? "") + filename) else {
            throw VaultWriterError.unsafeName
        }
        return destination
    }

    /// A rename is a move within the folder. Links, crash recovery and Undo work the same way.
    @discardableResult
    public func renameNote(_ path: VaultPath, to name: String, expectedRevision: String? = nil) throws -> VaultPath {
        let destination = try Self.renamed(path, to: name)
        let inventory = try files.inventory()
        guard inventory.notes.contains(path) else { throw VaultMovesError.missingNote(path) }
        if path != destination, try files.resolvedPath(at: destination) == path {
            throw VaultMovesError.sameNameInAnotherCase
        }
        if let expectedRevision, try files.read(path).map(SourceObservation.digest) != expectedRevision {
            throw VaultTransactionError.conflict(path)
        }
        return try relocate(path, to: destination, expectedMarkdown: nil, recording: [],
                            basedOn: checkRename(of: path), inventory: inventory)
    }

    /// Known before the owner types a new name.
    @discardableResult
    func checkRename(of path: VaultPath) throws -> VaultActivityFile {
        let activity = try VaultActivityFile(reading: files.read)
        if let note = try files.read(path).flatMap({ try? NoteDocument(path: path, bytes: $0) }),
           EvidenceAccess.awaitsFiling(note, in: activity.log) { throw VaultMovesError.unfiledPassage(path) }
        return activity
    }

    package func canRename(_ path: VaultPath) throws { try checkRename(of: path) }

    package static let systemTrash: @Sendable (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }

    /// Leaves the vault as if the note had been moved to the Trash in Finder. Links to it
    /// stay as written and work again once it is put back.
    package func trashNote(_ path: VaultPath, expectedRevision: String, using trash: (URL) throws -> Void = systemTrash) throws {
        guard try files.inventory().notes.contains(path) else { throw VaultMovesError.missingNote(path) }
        try files.discard(path, expecting: expectedRevision, using: trash)
    }

    private func relocate(
        _ path: VaultPath, to destination: VaultPath, expectedMarkdown: String?,
        recording additionalActivities: [VaultActivity], basedOn activityFile: VaultActivityFile?,
        inventory: VaultTransaction.Inventory
    ) throws -> VaultPath {
        let inputs = try index?.moveInputs(for: path, to: destination, in: inventory)
        let notes = try readNotes(inventory, selecting: inputs)
        guard let note = notes.documents[path] else { throw VaultMovesError.missingNote(path) }
        if let expectedMarkdown, Data(expectedMarkdown.utf8) != notes.bytes[path] {
            throw VaultTransactionError.conflict(path)
        }
        guard path != destination else { return path }
        guard try files.read(destination) == nil else { throw VaultConventionError.occupiedDestination(destination) }

        try files.checkSingleLink(path)
        let id = note.metadata.id ?? UUID()
        guard !notes.documents.values.contains(where: { $0.path != path && $0.metadata.id == id }) else {
            throw VaultMovesError.unusableNoteID(path)
        }
        let move = VaultMove(noteID: id, from: path, to: destination)
        let current = try activityFile ?? VaultActivityFile(reading: files.read)
        let activity = Self.activity(.move(move))
        var changes = try noteMoveChanges(move, notes: notes, inventory: inventory, assignID: note.metadata.id == nil)
        changes.append(try current.change(appending: [activity] + additionalActivities))
        try files.commit(changes, checkingInventory: inventory) { changedPath in
            #if DEBUG
            if changedPath == destination,
               ProcessInfo.processInfo.environment["FOLIOWEFT_DEBUG_STOP_AFTER_MOVE_WRITE"] == "1" {
                raise(SIGSTOP)
            }
            #endif
        }
        return destination
    }

    public func recentActivity() throws -> [VaultActivity] {
        try workspaceHistory().recentActivity
    }

    public struct WorkspaceHistory: Sendable {
        public let recentActivity: [VaultActivity]
        public let noteIDs: Set<UUID>
        // Core can validate an open review against this same read without
        // exposing blind checks or model requests to the workspace.
        let log: VaultActivityLog

        /// Includes records the workspace never shows, such as a new blind mark.
        package func isSame(as other: Self) -> Bool { log.bytes == other.log.bytes }
    }

    /// Whether another process has written to the log since this read.
    package func isCurrent(_ history: WorkspaceHistory) throws -> Bool {
        try files.read(VaultActivityFile.path) ?? Data() == history.log.bytes
    }

    /// Keep a note attached to its recorded history even if its capture properties are later removed.
    public func workspaceHistory() throws -> WorkspaceHistory {
        let log = try VaultActivityFile(reading: files.read).log
        var activity: [VaultActivity] = []
        var ids: Set<UUID> = []
        for record in log.records.reversed() {
            if let id = record.event.managedNoteID { ids.insert(id) }
            switch record.event {
            case .move, .undo:
                activity.append(record)
            default:
                continue
            }
        }
        return WorkspaceHistory(recentActivity: activity, noteIDs: ids, log: log)
    }

    /// The latest move still in effect for each note in newest-first activity.
    public static func undoableMoveIDs(inNewestFirst activity: some Sequence<VaultActivity>) -> Set<UUID> {
        var undone: Set<UUID> = []
        var notesWithEffectiveMoves: Set<UUID> = []
        var available: Set<UUID> = []
        for record in activity {
            switch record.event {
            case .undo(let moveID, _):
                undone.insert(moveID)
            case .move(let move) where !undone.contains(record.id):
                if notesWithEffectiveMoves.insert(move.noteID).inserted { available.insert(record.id) }
            default:
                continue
            }
        }
        return available
    }

    @discardableResult
    public func undo(_ moveID: UUID) throws -> VaultPath {
        let current = try VaultActivityFile(reading: files.read)
        guard let record = current.log.records.first(where: { $0.id == moveID }),
              case .move(let recorded) = record.event else { throw VaultMovesError.unknownMove(moveID) }
        guard Self.undoableMoveIDs(inNewestFirst: current.log.records.reversed()).contains(moveID) else {
            throw VaultConventionError.noteMovedAgain
        }
        let inventory = try files.inventory()
        // The folder can have been renamed in Finder since, if only from "Drafts" to "drafts".
        let origin = try files.readEntry(at: recorded.from)
        let move = VaultMove(noteID: recorded.noteID, from: origin.path, to: recorded.to)
        let inputs = try index?.moveInputs(for: move.to, to: move.from, undoing: move.noteID, in: inventory)
        let notes = try readNotes(inventory, selecting: inputs)
        if notes.documents[move.to] != nil { try files.checkSingleLink(move.to) }
        let matches = notes.documents.values.filter { $0.metadata.id == move.noteID }
        let currentPath = matches.count == 1 ? matches.first?.path : nil
        let occupied: Set<VaultPath> = origin.bytes == nil ? [] : [move.from]
        let reversal = try move.undo(currentPath: currentPath, occupiedPaths: occupied)
        var changes = try noteMoveChanges(reversal, notes: notes, inventory: inventory, assignID: false)
        changes.append(try current.change(appending: [Self.activity(.undo(moveID: moveID, reversal: reversal))]))
        try files.commit(changes, checkingInventory: inventory)
        return reversal.to
    }

    @discardableResult
    public func renamePDF(_ path: VaultPath, to filename: String, expectedSourceBytes: Data? = nil) throws -> VaultPath {
        try renamePDF(path, to: filename, expectedSourceBytes: expectedSourceBytes, afterStaging: { _ in })
    }

    @discardableResult
    func renamePDF(
        _ path: VaultPath, to filename: String, expectedSourceBytes: Data? = nil,
        afterStaging: (VaultPath) throws -> Void
    ) throws -> VaultPath {
        let inventory = try files.inventory()
        guard inventory.sources.contains(path), let sourceBytes = try files.read(path) else {
            throw VaultMovesError.missingSource(path)
        }
        if let expectedSourceBytes, expectedSourceBytes != sourceBytes {
            throw VaultTransactionError.conflict(path)
        }
        let entered = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !entered.isEmpty, !entered.hasPrefix("."), let leaf = VaultPath(entered), leaf.parent == nil else {
            throw VaultMovesError.invalidPDFName
        }
        let name = entered.lowercased().hasSuffix(".pdf") ? entered : entered + ".pdf"
        let destination = VaultPath((path.parent.map { $0.value + "/" } ?? "") + name)!
        guard destination != path else { return path }
        let catalog = try readCatalog()
        guard !catalog.value.sources.contains(where: { $0.path == destination }) else {
            throw VaultConventionError.occupiedDestination(destination)
        }
        let fileChange = try files.renameChange(from: path, to: destination, expected: sourceBytes)
        let id = catalog.value.sources.first(where: { $0.path == path })?.id ?? UUID()
        let updated = SourceRecord(id: id, observation: SourceObservation(path: destination, bytes: sourceBytes))
        let records = Self.updating(updated, in: catalog.value.sources)
        let notes = try readNotes(inventory)
        let links = try linkChanges(notes: notes, renaming: [(path, destination)], inventory: inventory)
        let current = try VaultActivityFile(reading: files.read)
        let event = Self.activity(.sourceRenamed(sourceID: id, from: path, to: destination))
        try files.commit([fileChange] + links + [
            try catalogChange(catalog, records: records),
            try current.change(appending: [event]),
        ], checkingInventory: inventory, afterStagingRename: afterStaging, afterApplying: { _ in })
        return destination
    }

    /// Reconcile annotations and Finder renames, and return the source questions still open.
    public func reconcileSources() throws -> [SourceQuestion] {
        try inspectSources()?.reconcile(protecting: drafts) ?? []
    }

    /// Only the inventory and hashes are prepared ahead of time. A scan is
    /// bound to the vault it came from and has no permission to edit drafts.
    package struct SourceScan: Sendable {
        fileprivate let vault: VaultMoves
        fileprivate let catalog: Catalog
        fileprivate let inventory: VaultTransaction.Inventory
        fileprivate let observed: [SourceObservation]
        fileprivate let priorSpellings: [VaultPath: VaultPath]

        package func reconcile(protecting drafts: [VaultPath: String]) throws -> [SourceQuestion] {
            try vault.protecting(drafts).reconcile(self)
        }
    }

    package func inspectSources() throws -> SourceScan? {
        let catalog = try readCatalog()
        guard !catalog.value.sources.isEmpty else { return nil }
        let inventory = try files.inventory()
        let (observed, priorSpellings) = try sourceObservations(in: inventory, catalog: catalog.value)
        return SourceScan(vault: self, catalog: catalog, inventory: inventory, observed: observed,
                          priorSpellings: priorSpellings)
    }

    private func reconcile(_ scan: SourceScan) throws -> [SourceQuestion] {
        let catalog = scan.catalog
        let inventory = scan.inventory
        let newSpellings = Dictionary(uniqueKeysWithValues: scan.priorSpellings.map { ($0.value, $0.key) })
        let activityFile = try VaultActivityFile(reading: files.read)
        var records = catalog.value.sources
        var events: [VaultActivity] = []
        var questions: [SourceQuestion] = []
        var renames: [(VaultPath, VaultPath)] = []
        var checkedSources: [SourceRecord] = []
        for (prior, resolution) in zip(records, catalog.value.resolutions(in: scan.observed)) {
            switch resolution {
            case .atRecordedPath(let record):
                if let spelling = newSpellings[record.path] {
                    let updated = SourceRecord(id: record.id, observation: SourceObservation(path: spelling, sha256: record.sha256))
                    records = Self.updating(updated, in: records)
                    checkedSources.append(updated)
                    renames.append((prior.path, spelling))
                    events.append(Self.activity(.sourceRenamed(sourceID: record.id, from: prior.path, to: spelling)))
                } else if prior != record {
                    records = Self.updating(record, in: records)
                    checkedSources.append(record)
                }
            case .renamed(let record):
                records = Self.updating(record, in: records)
                checkedSources.append(record)
                renames.append((prior.path, record.path))
                events.append(Self.activity(.sourceRenamed(sourceID: record.id, from: prior.path, to: record.path)))
            case .needsChoice(let question):
                if activityFile.log.shouldAsk(question) {
                    events.append(Self.activity(.sourceQuestion(question)))
                    questions.append(question)
                } else if Self.pendingQuestion(question.source.id, in: activityFile.log) != nil {
                    questions.append(question)
                }
            }
        }
        var changes = try checkedSources.map(assertSource)
        if !renames.isEmpty {
            changes += try linkChanges(notes: readNotes(inventory), renaming: renames, inventory: inventory)
        }
        if records != catalog.value.sources {
            changes.append(try catalogChange(catalog, records: records))
        } else if !events.isEmpty {
            // A question still depends on the catalog read before the scan.
            changes.append(.init(path: Self.catalogPath, expected: catalog.bytes, replacement: catalog.bytes))
        }
        if !events.isEmpty { changes.append(try activityFile.change(appending: events)) }
        if !changes.isEmpty { try files.commit(changes, checkingInventory: inventory) }
        return questions
    }

    public func sourceAlternatives(excluding sourceID: UUID) throws -> [VaultPath] {
        let registered = try readCatalog().value.sources.filter { $0.id != sourceID }
        let claimed = Set(registered.map(\.path))
        return try files.inventory().sources.filter { !claimed.contains($0) }
    }

    /// Resolve against the question present in the activity log. Use the displayed question when available.
    public func resolveSource(_ sourceID: UUID, to path: VaultPath?) throws {
        try resolveSource(sourceID, to: path, expecting: nil)
    }

    /// Use a PDF chosen from a current question, or record that the source remains unresolved.
    public func resolveSource(
        _ question: SourceQuestion, to path: VaultPath?, expectedSHA256: String? = nil
    ) throws {
        try resolveSource(question.source.id, to: path, expecting: question, expectedSHA256: expectedSHA256)
    }

    private func resolveSource(
        _ sourceID: UUID, to path: VaultPath?, expecting question: SourceQuestion?, expectedSHA256: String? = nil
    ) throws {
        let catalog = try readCatalog()
        let activityFile = try VaultActivityFile(reading: files.read)
        guard let pending = Self.pendingQuestion(sourceID, in: activityFile.log),
              let index = catalog.value.sources.firstIndex(where: { $0.id == sourceID }) else {
            throw VaultMovesError.noPendingSourceQuestion(sourceID)
        }
        let expected = question ?? pending
        let old = catalog.value.sources[index]
        guard old == expected.source else { throw VaultMovesError.staleSourceQuestion(sourceID) }

        let inventory = try files.inventory()
        let (observed, priorSpellings) = try sourceObservations(in: inventory, catalog: catalog.value)
        guard case .needsChoice(let current) = catalog.value.resolutions(in: observed)[index],
              current == expected else {
            throw VaultMovesError.staleSourceQuestion(sourceID)
        }

        // Reconciliation can update the displayed matches while a question is pending.
        // Record the reviewed version so a decline still suppresses that same question.
        var events = pending == current ? [] : [Self.activity(.sourceQuestion(current))]
        events.append(Self.activity(.sourceChoice(sourceID: sourceID, chosenPath: path)))
        var sourceChecks: [VaultTransaction.Change] = []
        if let absent = try assertMissingSource(old.path, choosing: path) {
            sourceChecks.append(absent)
        }
        guard let path else {
            try files.commit([
                .init(path: Self.catalogPath, expected: catalog.bytes, replacement: catalog.bytes),
                try activityFile.change(appending: events),
            ] + sourceChecks, checkingInventory: inventory)
            return
        }
        guard inventory.sources.contains(path), let bytes = try files.read(path) else {
            throw VaultMovesError.missingSource(path)
        }
        let recordedPath = priorSpellings[path] ?? path
        guard !catalog.value.sources.contains(where: { $0.path == recordedPath && $0.id != sourceID }) else {
            throw VaultConventionError.occupiedDestination(path)
        }
        let selected = SourceObservation(path: path, bytes: bytes)
        // The list of exact matches alone cannot detect one unmatched edition
        // replacing another at a path in the open picker.
        guard observed.contains(selected), expectedSHA256 == nil || selected.sha256 == expectedSHA256 else {
            throw VaultTransactionError.conflict(path)
        }
        _ = try VaultWriter.pageCount(in: bytes)
        let record = SourceRecord(id: old.id, observation: selected)
        let updated = Self.updating(record, in: catalog.value.sources)
        events.append(Self.activity(.sourceRenamed(sourceID: sourceID, from: old.path, to: path)))
        let links = try linkChanges(notes: readNotes(inventory), renaming: [(old.path, path)], inventory: inventory)
        sourceChecks.append(.init(path: path, expected: bytes, replacement: bytes))
        try files.commit(links + [
            try catalogChange(catalog, records: updated),
            try activityFile.change(appending: events),
        ] + sourceChecks, checkingInventory: inventory)
    }

    private static func filingFolders(in inventory: VaultTransaction.Inventory) -> [VaultPath] {
        filingFolders(in: inventory.folders)
    }

    public static func filingFolders(in folders: [VaultPath]) -> [VaultPath] {
        folders.filter {
            let top = $0.value.split(separator: "/").first?.lowercased()
            return top != "inbox" && top != "sources"
        }
    }

    private typealias Notes = (documents: [VaultPath: NoteDocument], bytes: [VaultPath: Data])
    fileprivate typealias Catalog = (value: SourceCatalog, bytes: Data?)

    private func readNotes(
        _ inventory: VaultTransaction.Inventory, selecting inputs: Set<VaultPath>? = nil
    ) throws -> Notes {
        var notes: Notes = ([:], [:])
        for path in inventory.notes where inputs?.contains(path) ?? true {
            guard let bytes = try files.read(path) else { throw VaultTransactionError.conflict(path) }
            do {
                notes.documents[path] = try NoteDocument(path: path, bytes: bytes)
                notes.bytes[path] = bytes
            } catch VaultConventionError.invalidUTF8 {
                // Unsupported encodings stay opaque and never become rewrite targets.
                continue
            }
        }
        return notes
    }

    private func noteMoveChanges(
        _ move: VaultMove, notes: Notes, inventory: VaultTransaction.Inventory, assignID: Bool
    ) throws -> [VaultTransaction.Change] {
        let repairs = try planRepairs(notes: notes, moves: [move.from: move.to], inventory: inventory)
        guard let moved = repairs.first(where: { $0.oldPath == move.from }) else { throw VaultMovesError.missingNote(move.from) }
        let bytes = try assignID ? NoteDocument(path: move.to, bytes: moved.bytes).assigningID(move.noteID) : moved.bytes
        let destination = VaultLinkRepair.Rewrite(oldPath: move.from, newPath: move.to,
                                                  originalBytes: moved.originalBytes, bytes: bytes)
        let incoming = repairs.filter { $0.oldPath != move.from }
        let inbound = incoming.map {
            VaultTransaction.Change(path: $0.oldPath, expected: $0.originalBytes, replacement: $0.bytes)
        }
        return [
            .init(path: move.to, replacement: bytes, inheritingAttributesFrom: move.from),
        ] + inbound + [
            .init(path: move.from, expected: moved.originalBytes, replacement: nil),
            try OwnerJudgments.repair([destination] + incoming, in: files),
        ]
    }

    private func linkChanges(
        notes: Notes, renaming: [(VaultPath, VaultPath)], inventory: VaultTransaction.Inventory
    ) throws -> [VaultTransaction.Change] {
        let moves = Dictionary(uniqueKeysWithValues: renaming)
        let repairs = try planRepairs(notes: notes, moves: moves, inventory: inventory)
        guard !repairs.isEmpty else { return [] }
        return repairs.map {
            VaultTransaction.Change(path: $0.oldPath, expected: $0.originalBytes, replacement: $0.bytes)
        } + [try OwnerJudgments.repair(repairs, in: files)]
    }

    /// Check both versions. A new reference might exist only in the draft,
    /// while an unsaved deletion can hide an affected link on disk.
    private func planRepairs(
        notes: Notes, moves: [VaultPath: VaultPath], inventory: VaultTransaction.Inventory
    ) throws -> [VaultLinkRepair.Rewrite] {
        let paths = Set(inventory.notes).union(inventory.sources)
        func plan(_ documents: [NoteDocument], _ bytes: [VaultPath: Data]) throws -> [VaultLinkRepair.Rewrite] {
            var targets = Set(documents.flatMap { $0.links.map(\.target) })
            for document in documents { targets.formUnion(document.unsupportedMarkdownTargets) }
            var aliases = [VaultPath: VaultPath]()
            for (from, to) in moves {
                let current = paths.contains(from) ? from : to
                for alias in try linkAliases(of: from, currentlyAt: current, in: targets, existingPaths: paths) {
                    aliases[alias] = to
                }
            }
            return try VaultLinkRepair.rewrites(in: documents, bytes: bytes, paths: paths, moves: moves, aliases: aliases)
        }

        if !drafts.isEmpty {
            if let occupied = moves.values.first(where: { drafts[$0] != nil }) {
                throw VaultMovesError.unsavedLink(occupied)
            }
            let bytes = drafts.mapValues { Data($0.utf8) }
            let documents = try bytes.keys.sorted().map { try NoteDocument(path: $0, bytes: bytes[$0]!) }
            do {
                if let affected = try plan(documents, bytes).first {
                    throw VaultMovesError.unsavedLink(affected.oldPath)
                }
            } catch VaultMovesError.atRiskReferences(let risks) {
                guard let first = risks.first else { throw VaultMovesError.atRiskReferences(risks) }
                throw VaultMovesError.unsavedLink(first.path)
            }
        }
        let repairs = try plan(notes.documents.values.sorted { $0.path < $1.path }, notes.bytes)
        if let affected = repairs.first(where: { drafts[$0.oldPath] != nil }) {
            throw VaultMovesError.unsavedLink(affected.oldPath)
        }
        return repairs
    }

    private func linkAliases(
        of original: VaultPath, currentlyAt current: VaultPath, in targets: Set<VaultPath>, existingPaths: Set<VaultPath>
    ) throws -> Set<VaultPath> {
        var aliases: Set<VaultPath> = []
        for target in targets where target != original && !existingPaths.contains(target)
            && target.value.caseInsensitiveCompare(original.value) == .orderedSame {
            do {
                if let native = try files.resolvedPath(at: target) {
                    if native == current { aliases.insert(target) }
                } else if current != original, try files.isMissingCaseAlias(target, of: original) {
                    aliases.insert(target)
                }
            } catch VaultTransactionError.unsafePath {
                // A reference through a symbolic link or special file is outside the rewrite.
            }
        }
        return aliases
    }

    /// Maps an on-disk spelling back to the recorded path when the filesystem proves they still resolve together.
    private func sourceSpellings(_ catalog: SourceCatalog, observed: [SourceObservation]) throws -> [VaultPath: VaultPath] {
        let present = Set(observed.map(\.path))
        let registered = Set(catalog.sources.map(\.path))
        var matches: [VaultPath: [VaultPath]] = [:]
        for path in registered.subtracting(present) {
            do {
                if let resolved = try files.resolvedPath(at: path), present.contains(resolved), !registered.contains(resolved) {
                    matches[resolved, default: []].append(path)
                }
            } catch VaultTransactionError.unsafePath {
                // A symlink or special file cannot take the identity of the missing regular PDF.
            }
        }
        return matches.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    private func sourceObservations(
        in inventory: VaultTransaction.Inventory, catalog: SourceCatalog
    ) throws -> (observed: [SourceObservation], priorSpellings: [VaultPath: VaultPath]) {
        // An existing registered path wins over every copy. If any path is
        // missing, compare all PDFs afresh to detect duplicate candidates.
        // A repair always verifies the selected bytes again in assertSource.
        let registered = Set(catalog.sources.map(\.path))
        let allPresent = registered.allSatisfy { inventory.sourceStamps[$0] != nil }
        let prior = sourceDigests.withLock { $0 }
        var current = [VaultPath: SourceDigest]()
        var observed = [SourceObservation]()
        for path in inventory.sources where !allPresent || registered.contains(path) {
            try Task.checkCancellation()
            guard let stamp = inventory.sourceStamps[path] else { throw VaultTransactionError.conflict(path) }
            let hash: String
            if allPresent, stamp.nanos != 0, let saved = prior[path], saved.stamp == stamp {
                hash = saved.hash
            } else {
                guard let bytes = try files.read(path) else { throw VaultTransactionError.conflict(path) }
                hash = SourceObservation.digest(of: bytes)
            }
            if registered.contains(path) { current[path] = (stamp, hash) }
            observed.append(SourceObservation(path: path, sha256: hash))
        }
        sourceDigests.withLock { [current] cache in cache = current }
        if allPresent { return (observed, [:]) }
        let priorSpellings = try sourceSpellings(catalog, observed: observed)
        // A recorded path that still opens its PDF is stronger evidence than any copy with the old hash.
        let normalized = observed.map { file in
            priorSpellings[file.path].map { SourceObservation(path: $0, sha256: file.sha256) } ?? file
        }
        return (normalized, priorSpellings)
    }

    private func assertMissingSource(_ path: VaultPath, choosing replacement: VaultPath?) throws -> VaultTransaction.Change? {
        do {
            guard try files.resolvedPath(at: path) == nil else { throw VaultTransactionError.conflict(path) }
        } catch VaultTransactionError.unsafePath {
            // A symlink or special file cannot stand in for the missing regular PDF.
            return nil
        }
        // The transaction reserves case variants together, even on a case-sensitive disk.
        guard path.value.lowercased() != replacement?.value.lowercased() else { return nil }
        return .init(path: path, expected: nil, replacement: nil)
    }

    private func assertSource(_ record: SourceRecord) throws -> VaultTransaction.Change {
        guard let bytes = try files.read(record.path), SourceObservation.digest(of: bytes) == record.sha256 else {
            throw VaultTransactionError.conflict(record.path)
        }
        return .init(path: record.path, expected: bytes, replacement: bytes)
    }

    private static func activity(_ event: VaultActivity.Event) -> VaultActivity {
        VaultActivity(id: UUID(), occurredAt: .now, event: event)
    }

    private static func pendingQuestion(_ id: UUID, in log: VaultActivityLog) -> SourceQuestion? {
        for entry in log.records.reversed() {
            switch entry.event {
            case .sourceQuestion(let question) where question.source.id == id: return question
            case .sourceChoice(let sourceID, _) where sourceID == id: return nil
            case .sourceRenamed(let sourceID, _, _) where sourceID == id: return nil
            default: continue
            }
        }
        return nil
    }

    private func readCatalog() throws -> Catalog {
        let bytes = try files.read(Self.catalogPath)
        let value = try bytes.map { try JSONDecoder().decode(SourceCatalog.self, from: $0) } ?? SourceCatalog()
        return (value, bytes)
    }

    private static func updating(_ record: SourceRecord, in originals: [SourceRecord]) -> [SourceRecord] {
        var records = originals
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
        return records
    }

    private func catalogChange(_ catalog: Catalog, records: [SourceRecord]) throws -> VaultTransaction.Change {
        let bytes = try catalog.value.encodedUpdating(records)
        return .init(path: Self.catalogPath, expected: catalog.bytes, replacement: bytes)
    }
}

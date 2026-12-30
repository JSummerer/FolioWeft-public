import Darwin
import Foundation
import os

public enum VaultTransactionError: LocalizedError, Equatable {
    case unsafePath(VaultPath)
    case conflict(VaultPath)
    case hardLinked(VaultPath)
    case pendingRecovery(VaultPath)
    case notesChanged
    case invalidJournal
    case busy

    public var errorDescription: String? {
        switch self {
        case .unsafePath(let path): "An unsafe file or folder blocked “\(path.value)”."
        case .conflict(let path): "“\(path.value)” changed on disk. Refresh the vault before trying again."
        case .hardLinked(let path):
            "“\(path.value)” has multiple hard links. Replacing it would leave other names pointing to an older version. Make an independent copy before editing or moving it."
        case .pendingRecovery(let path):
            "Recovery paused at “\(path.value)”. Keep the vault and its .folioweft folder together. Choose File → Inspect Recovery Files to check both versions."
        case .notesChanged: "The vault changed while checking links. Refresh it and try again."
        case .invalidJournal:
            "The vault’s recovery record could not be verified. Choose File → Inspect Recovery Files. Preserve the vault and its .folioweft folder."
        case .busy: "The vault is busy. Try again when the other operation has finished."
        }
    }
}

/// Serializes application writes and keeps enough on disk to finish after an interruption.
public struct VaultTransaction: Sendable {
    public struct Change: Codable, Equatable, Sendable {
        public let path: VaultPath
        public let expected: Data?
        public let replacement: Data?
        fileprivate let attributeSource: VaultPath?
        fileprivate let rename: Rename?

        public init(path: VaultPath, expected: Data?, replacement: Data?) {
            self.path = path
            self.expected = expected
            self.replacement = replacement
            self.attributeSource = nil
            self.rename = nil
        }

        init(path: VaultPath, replacement: Data, inheritingAttributesFrom source: VaultPath) {
            self.path = path
            self.expected = nil
            self.replacement = replacement
            self.attributeSource = source
            self.rename = nil
        }

        fileprivate init(path: VaultPath, expected: Data, rename: Rename) {
            self.path = path
            self.expected = expected
            self.replacement = nil
            self.attributeSource = nil
            self.rename = rename
        }

        fileprivate var removesFile: Bool { expected != nil && replacement == nil && rename == nil }
        fileprivate var hasEffect: Bool { rename != nil || expected != replacement }
    }

    fileprivate struct Identity: Codable, Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    fileprivate struct Rename: Codable, Equatable, Sendable {
        let destination: VaultPath
        let identity: Identity
    }

    // Independent services open separate descriptors for the same vault. Queue
    // our own synchronous operations before trying the cross-process lock.
    // Resolve case aliases by directory identity. No vault stays alive here.
    private struct WeakGate: Sendable { weak var lock: NSRecursiveLock? }
    private static let gates = OSAllocatedUnfairLock(initialState: [Identity: WeakGate]())
    private let gate: NSRecursiveLock
    private let root: URL
    private static let journalName = "transaction.json"
    private static let progressName = "transaction.progress"
    private static let scratchName = "transaction.tmp"
    private static let metadataPath = VaultPath(".folioweft")!
    private static let markerPath = VaultPath(".folioweft/disposable")!
    private static let journalPath = VaultPath(".folioweft/transaction.json")!

    public init(root: URL) throws {
        self.root = try VaultWriteGate.verifiedRoot(root)
        var info = stat()
        guard lstat(self.root.path, &info) == 0 else { throw Self.posixError() }
        let key = Identity(device: info.st_dev, inode: info.st_ino)
        gate = Self.gates.withLock { gates in
            if let lock = gates[key]?.lock { return lock }
            gates = gates.filter { $0.value.lock != nil }
            let lock = NSRecursiveLock()
            gates[key] = WeakGate(lock: lock)
            return lock
        }
    }

    public func read(_ path: VaultPath) throws -> Data? {
        try Self.validate(path)
        return try storage().read(path)
    }

    /// Returns the spelling used by existing directories and files on the vault's volume.
    public func readEntry(at path: VaultPath) throws -> (path: VaultPath, bytes: Data?) {
        try Self.validate(path)
        return try storage().readEntry(at: path)
    }

    /// Resolves an existing regular file without reading its contents.
    public func resolvedPath(at path: VaultPath) throws -> VaultPath? {
        try Self.validate(path)
        return try storage().resolvedPath(at: path)
    }

    /// Two hard links can also look like duplicate note IDs during a move.
    /// Report the more specific issue up front, then recheck under the write lock.
    func checkSingleLink(_ path: VaultPath) throws {
        try Self.validate(path)
        try storage().directory(containing: path, create: false)?
            .regularFile(path.name, path: path)?.requireSingleLink(path)
    }

    func sharesCaseInsensitiveDirectory(_ path: VaultPath, with previousPath: VaultPath) throws -> Bool {
        try Self.validate(path)
        try Self.validate(previousPath)
        let storage = try storage()
        guard let parent = try storage.directory(containing: path, create: false),
              let original = try storage.directory(containing: previousPath, create: false),
              try parent.descriptor.fileSystemPath() == original.descriptor.fileSystemPath() else { return false }
        return fpathconf(parent.descriptor.value, _PC_CASE_SENSITIVE) == 0
    }

    /// Once the original leaf has moved, infer only ASCII case changes within a confirmed directory.
    func isMissingCaseAlias(_ path: VaultPath, of previousPath: VaultPath) throws -> Bool {
        guard try sharesCaseInsensitiveDirectory(path, with: previousPath) else { return false }
        func foldASCII(_ byte: UInt8) -> UInt8 { (65...90).contains(byte) ? byte + 32 : byte }
        return path.name.utf8.map(foldASCII) == previousPath.name.utf8.map(foldASCII)
    }

    func renameChange(from path: VaultPath, to destination: VaultPath, expected: Data) throws -> Change {
        try Self.validate(path)
        try Self.validate(destination)
        return try storage().renameChange(from: path, to: destination, expected: expected)
    }

    package struct FileStamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
        /// A whole-second stamp may come from a volume with coarse timestamps.
        package var supportsReuse: Bool { nanos != 0 }

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            size = value.st_size
            seconds = value.st_ctimespec.tv_sec
            nanos = value.st_ctimespec.tv_nsec
        }
    }

    /// Validate each directory and the leaf without reading or mapping its bytes.
    package func fileStamp(at path: VaultPath) throws -> FileStamp? {
        try Self.validate(path)
        return try storage().directory(containing: path, create: false)?.regularFile(path.name, path: path)?.stamp
    }

    struct Inventory {
        var folders: [VaultPath] = []
        var notes: [VaultPath] = []
        var noteStamps: [VaultPath: FileStamp] = [:]
        var sources: [VaultPath] = []
        var sourceStamps: [VaultPath: FileStamp] = [:]

        func hasSameNotes(as other: Self) -> Bool {
            notes.elementsEqual(other.notes) { $0.value.utf8.elementsEqual($1.value.utf8) }
                && noteStamps == other.noteStamps
        }

        func hasSameSources(as other: Self) -> Bool {
            sources.elementsEqual(other.sources) { $0.value.utf8.elementsEqual($1.value.utf8) }
                && sourceStamps == other.sourceStamps
        }
    }

    func inventory() throws -> Inventory {
        try storage().inventory()
    }

    func createFolder(_ path: VaultPath) throws {
        guard !path.isMetadata else { throw VaultTransactionError.unsafePath(path) }
        try withStableStorage { storage in
            guard let parent = try storage.directory(containing: path, create: false) else {
                throw VaultTransactionError.conflict(path)
            }
            try parent.makeDirectory(path.name, path: path)
        }
    }

    /// Hands one file to `trash` while no other change is under way. The vault never deletes it itself.
    func discard(_ path: VaultPath, expecting revision: String, using trash: (URL) throws -> Void) throws {
        guard !path.isMetadata else { throw VaultTransactionError.unsafePath(path) }
        try withStableStorage { storage in
            guard let bytes = try storage.read(path), SourceObservation.digest(of: bytes) == revision,
                  try storage.resolvedPath(at: path)?.value.utf8.elementsEqual(path.value.utf8) == true else {
                throw VaultTransactionError.conflict(path)
            }
            try trash(root.appendingPathComponent(path.value))
        }
    }

    /// One verified directory handle for the entire scan. Never publish a mixed
    /// snapshot while another FolioWeft process is moving or recovering files.
    func withIndexAccess<T>(_ operation: (Inventory, @Sendable (VaultPath) throws -> Data?,
                                         (VaultPath) throws -> VaultPath?) throws -> T) throws -> T {
        try withStableStorage { storage in
            @Sendable func read(_ path: VaultPath) throws -> Data? {
                try Self.validate(path)
                return try storage.read(path)
            }
            func resolve(_ path: VaultPath) throws -> VaultPath? {
                try Self.validate(path)
                return try storage.resolvedPath(at: path)
            }
            return try operation(storage.inventory(), read, resolve)
        }
    }

    /// Keep a policy read and the evidence it authorizes in the same local transaction.
    /// No inventory walk and no lock held over an asynchronous provider call.
    func withStableRead<T>(_ operation: ((VaultPath) throws -> Data?) throws -> T) throws -> T {
        try withStableStorage { storage in
            try operation { path in
                try Self.validate(path)
                return try storage.read(path)
            }
        }
    }

    private func withStableStorage<T>(_ operation: (Storage) throws -> T) throws -> T {
        try withLock { storage in
            guard try storage.metadata.regularFile(Self.journalName, path: Self.journalPath) == nil else {
                throw VaultTransactionError.pendingRecovery(Self.journalPath)
            }
            return try operation(storage)
        }
    }

    public func recover() throws {
        try withLock { try Self.recover(in: $0) }
    }

    /// Validate the complete decision history before any startup reconciliation,
    /// index publication or model work. A damaged line may be a privacy hold.
    package func prepareForOpening() throws {
        try withLock { try Self.recover(in: $0, opening: true) }
    }

    public func commit(_ changes: [Change]) throws {
        try commit(changes, afterApplying: { _ in })
    }

    func commit(_ changes: [Change], checkingInventory expected: Inventory) throws {
        try commit(changes, checkingInventory: expected, afterApplying: { _ in })
    }

    /// Keep afterApplying required so a trailing interruption hook cannot bind to a staging hook.
    func commit(
        _ changes: [Change], checkingInventory expected: Inventory? = nil,
        afterStagingRename: (VaultPath) throws -> Void = { _ in },
        beforeSwap: (VaultPath) throws -> Void = { _ in },
        afterApplying: (VaultPath) throws -> Void
    ) throws {
        try Self.validate(changes)
        try withLock { storage in
            try Self.recover(in: storage)
            // A new citation or a replacement PDF can invalidate a repair even when
            // every individual file in the transaction still has its expected bytes.
            if let expected {
                let current = try storage.inventory()
                guard current.hasSameNotes(as: expected), current.hasSameSources(as: expected),
                      current.folders.elementsEqual(expected.folders, by: { $0.value.utf8.elementsEqual($1.value.utf8) })
                else { throw VaultTransactionError.notesChanged }
            }
            for change in changes {
                try storage.preflight(change)
            }
            let effective = changes.filter(\.hasEffect)
            guard !effective.isEmpty else { return }
            let journal = Journal(id: UUID(), changes: effective, swapsInPlace: true)
            try storage.writeScratch(JSONEncoder().encode(journal))
            try storage.installScratch(in: storage.metadata, name: Self.journalName, path: Self.journalPath)
            try Self.finish(journal, in: storage, afterStagingRename: afterStagingRename,
                            beforeSwap: beforeSwap, afterApplying: afterApplying)
        }
    }

    private struct Journal: Codable {
        let id: UUID
        let changes: [Change]
        // Only a legacy replacement can leave the destination temporarily absent.
        let swapsInPlace: Bool?

        func backupName(_ index: Int) -> String { "transaction-\(id.uuidString)-\(index).old" }

        /// A move starts with a live source. After removal, or after an
        /// in-place swap, only the backup can attest to the original attributes.
        func attributeOriginal(
            at index: Int, appliedCount: Int, in storage: Storage
        ) throws -> (path: VaultPath, file: RegularFile?)? {
            let change = changes[index]
            let sourceIndex: Int
            if let path = change.attributeSource {
                guard let removal = changes.firstIndex(where: { $0.path == path && $0.removesFile })
                else { throw VaultTransactionError.invalidJournal }
                sourceIndex = removal
            } else if change.expected != nil {
                sourceIndex = index
            } else { return nil }
            let path = changes[sourceIndex].path
            let source = change.attributeSource == nil ? nil : try storage.file(at: path)
            let backup = try storage.metadata.regularFile(backupName(sourceIndex), path: path)
            if source != nil, sourceIndex < appliedCount || backup != nil {
                throw VaultTransactionError.pendingRecovery(path)
            }
            return (path, source ?? backup)
        }

        /// A different, individually valid log might introduce another hold.
        /// Check every surviving copy before exposing previews or replaying writes.
        func checkedHistory(_ current: Data?, in storage: Storage) throws -> VaultActivityLog {
            let path = VaultActivityFile.path
            let log = try VaultActivityLog(bytes: current ?? Data())
            guard let index = changes.firstIndex(where: { $0.path == path }) else { return log }
            let change = changes[index]
            guard let next = change.replacement, next.starts(with: change.expected ?? Data()),
                  let final = try? VaultActivityLog(bytes: next) else { throw VaultTransactionError.invalidJournal }
            let backup = try storage.metadata.regularFile(backupName(index), path: path)?.bytes()
            let legacyGap = swapsInPlace == nil && current == nil && backup == change.expected
            guard current == change.expected || current == next || legacyGap,
                  backup == nil || backup == change.expected || backup == next else {
                throw VaultTransactionError.pendingRecovery(path)
            }
            return final
        }
    }

    private struct Progress: Codable {
        let journalID: UUID
        let appliedCount: Int
    }

    private static func validate(_ path: VaultPath) throws {
        if path.isMetadata, path.value != ".folioweft/sources.json", path.value != ".folioweft/activity.jsonl",
           path != MarkdownTemplates.path, path != OwnerJudgments.path {
            throw VaultTransactionError.unsafePath(path)
        }
    }

    private static func validate(_ changes: [Change]) throws {
        var paths: Set<String> = []
        for (index, change) in changes.enumerated() {
            try validate(change.path)
            if let source = change.attributeSource {
                guard change.expected == nil, change.replacement != nil, !change.path.isMetadata,
                      !source.isMetadata, changes.dropFirst(index + 1).contains(where: {
                          $0.path == source && $0.removesFile
                      }) else { throw VaultTransactionError.invalidJournal }
            }
            var affected = Set([change.path.value.lowercased()])
            if let rename = change.rename {
                try validate(rename.destination)
                guard change.expected != nil, change.replacement == nil, !change.path.isMetadata,
                      !rename.destination.isMetadata, change.path != rename.destination,
                      change.path.parent == rename.destination.parent else {
                    throw VaultTransactionError.unsafePath(rename.destination)
                }
                affected.insert(rename.destination.value.lowercased())
            }
            // A rename reserves both spellings as one operation.
            guard paths.isDisjoint(with: affected) else {
                throw VaultTransactionError.conflict(change.path)
            }
            paths.formUnion(affected)
        }
    }

    private func storage() throws -> Storage {
        let verified = try VaultWriteGate.verifiedRoot(root)
        return try Storage(root: verified)
    }

    private func withLock<T>(_ operation: (Storage) throws -> T) throws -> T {
        // A nested call on the same thread still reaches the nonblocking
        // file lock and fails busy instead of deadlocking on itself.
        gate.lock()
        defer { gate.unlock() }
        try Task.checkCancellation()
        let storage = try storage()
        guard let marker = try storage.metadata.regularFile("disposable", path: Self.markerPath) else {
            throw VaultConventionError.missingDisposableMarker
        }
        guard flock(marker.descriptor.value, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw VaultTransactionError.busy }
            throw Self.posixError()
        }
        defer { _ = flock(marker.descriptor.value, LOCK_UN) }
        return try operation(storage)
    }

    private static func recover(in storage: Storage, opening: Bool = false) throws {
        guard let file = try storage.metadata.regularFile(journalName, path: journalPath) else {
            if opening { _ = try VaultActivityFile(reading: storage.read) }
            try storage.metadata.removeRegular(scratchName, path: journalPath)
            try storage.metadata.removeRegular(progressName, path: journalPath)
            return
        }
        let journal = try decodeJournal(file.bytes())
        _ = try journal.checkedHistory(storage.read(VaultActivityFile.path), in: storage)
        try finish(journal, in: storage, afterApplying: { _ in })
    }

    private static func decodeJournal(_ bytes: Data) throws -> Journal {
        guard let journal = try? JSONDecoder().decode(Journal.self, from: bytes),
              !journal.changes.isEmpty, journal.changes.allSatisfy(\.hasEffect) else {
            throw VaultTransactionError.invalidJournal
        }
        try validate(journal.changes)
        return journal
    }

    private static func appliedCount(_ journal: Journal, in storage: Storage) throws -> Int {
        if let file = try storage.metadata.regularFile(progressName, path: journalPath) {
            let bytes = try file.bytes()
            guard let progress = try? JSONDecoder().decode(Progress.self, from: bytes),
                  progress.journalID == journal.id, (1...journal.changes.count).contains(progress.appliedCount) else {
                throw VaultTransactionError.invalidJournal
            }
            return progress.appliedCount
        }
        return 0
    }

    private static func finish(
        _ journal: Journal, in storage: Storage, afterStagingRename: (VaultPath) throws -> Void = { _ in },
        beforeSwap: (VaultPath) throws -> Void = { _ in },
        afterApplying: (VaultPath) throws -> Void
    ) throws {
        let appliedCount = try appliedCount(journal, in: storage)
        // Note moves install a rewritten copy, adjust links, then remove the source.
        // Progress certifies an earlier write, never that the copy is still there.
        // Standalone captures have no removal and may have been edited after a crash.
        let movesFiles = journal.changes.contains(where: \.removesFile)
        @discardableResult
        func verifyInstalledCopies(through count: Int) throws -> [VaultPath: FileStamp] {
            var verifiedOriginals: [VaultPath: FileStamp] = [:]
            for (index, change) in journal.changes.prefix(count).enumerated() {
                if let rename = change.rename {
                    try storage.verifyRename(change, rename, backupName: journal.backupName(index))
                    continue
                }
                guard change.replacement != nil, movesFiles || change.expected != nil || change.path.isMetadata
                else { continue }
                let installed = try storage.verifiedCopy(change)
                guard let (path, file) = try journal.attributeOriginal(at: index, appliedCount: count, in: storage)
                else { continue }
                guard let original = file else {
                    // Power loss may have interrupted cleanup after all writes were recorded.
                    if count == journal.changes.count { continue }
                    throw VaultTransactionError.pendingRecovery(path)
                }
                guard original.status.st_nlink == 1, try original.attributeDifference(from: installed) == nil else {
                    throw VaultTransactionError.pendingRecovery(path)
                }
                verifiedOriginals[path] = original.stamp
            }
            return verifiedOriginals
        }

        try verifyInstalledCopies(through: appliedCount)
        for index in appliedCount..<journal.changes.count {
            let change = journal.changes[index]
            if change.removesFile { try verifyInstalledCopies(through: index) }
            if let rename = change.rename {
                try storage.applyRename(change, rename, backupName: journal.backupName(index), afterStaging: afterStagingRename)
            } else {
                try storage.apply(change, backupName: journal.backupName(index),
                                  legacy: journal.swapsInPlace == nil, beforeSwap: beforeSwap)
            }
            let progress = Progress(journalID: journal.id, appliedCount: index + 1)
            try storage.writeScratch(JSONEncoder().encode(progress))
            try storage.recordProgress()
            try afterApplying(change.path)
        }
        let originals = try verifyInstalledCopies(through: journal.changes.count)
        // Check the whole set before releasing any original. At unlink time
        // recheck each identity and change stamp, and refuse open descriptors.
        let backups = try journal.changes.enumerated().map { index, change in
            let stamp = try storage.checkedCopy(journal.backupName(index), path: change.path,
                                                matching: change.rename == nil ? change.expected : nil)
            if let verified = originals[change.path], verified != stamp {
                throw VaultTransactionError.pendingRecovery(change.path)
            }
            return stamp
        }
        for (index, stamp) in backups.enumerated() {
            if let stamp {
                try storage.removeCopy(journal.backupName(index), path: journal.changes[index].path, stamp: stamp)
            }
        }
        try storage.metadata.removeRegular(scratchName, path: journalPath)
        try storage.metadata.sync()
        try storage.metadata.removeRegular(journalName, path: journalPath)
        try storage.metadata.sync()
        try storage.metadata.removeRegular(progressName, path: journalPath)
        try storage.metadata.sync()
    }

    private struct Storage {
        let rootURL: URL
        let root: Directory
        let metadata: Directory

        init(root: URL) throws {
            let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw VaultTransaction.posixError() }
            self.rootURL = root
            self.root = try Directory(descriptor: Descriptor(descriptor))
            guard let metadata = try self.root.directory(".folioweft", path: metadataPath, create: false) else {
                throw VaultConventionError.missingDisposableMarker
            }
            self.metadata = metadata
        }

        func inventory() throws -> Inventory {
            var inventory = Inventory()
            try root.collect(prefix: "", into: &inventory)
            inventory.folders.sort()
            inventory.notes.sort()
            inventory.sources.sort()
            // Swift keys compare canonically equivalent Unicode spellings as equal.
            // A volume that stores both cannot safely be represented by this index.
            for paths in [inventory.notes, inventory.sources, inventory.folders] {
                for (prior, next) in zip(paths, paths.dropFirst()) where prior == next {
                    throw VaultTransactionError.unsafePath(next)
                }
            }
            return inventory
        }

        func read(_ path: VaultPath) throws -> Data? {
            try file(at: path)?.bytes()
        }

        func file(at path: VaultPath) throws -> RegularFile? {
            try directory(containing: path, create: false)?.regularFile(path.name, path: path)
        }

        func verifiedCopy(_ change: Change) throws -> RegularFile {
            let path = change.path
            guard let parent = try directory(containing: path, create: false),
                  let file = try parent.regularFile(path.name, path: path), file.status.st_nlink == 1,
                  try spelling(of: path, in: parent, file: file) == path,
                  try file.bytes() == change.replacement else { throw VaultTransactionError.pendingRecovery(path) }
            return file
        }

        func readEntry(at path: VaultPath) throws -> (path: VaultPath, bytes: Data?) {
            guard let parent = try directory(containing: path, create: false) else {
                // A move may recreate missing folders below a renamed ancestor.
                var suffix = path.name
                var missing = path.parent
                while let folder = missing {
                    if let existing = try directory(containing: folder, create: false) {
                        let prefix = try spelling(of: folder, in: existing, file: nil)
                        return (VaultPath(prefix.value + "/" + suffix)!, nil)
                    }
                    suffix = folder.name + "/" + suffix
                    missing = folder.parent
                }
                return (path, nil)
            }
            let file = try parent.regularFile(path.name, path: path)
            return (try spelling(of: path, in: parent, file: file), try file?.bytes())
        }

        func resolvedPath(at path: VaultPath) throws -> VaultPath? {
            guard let parent = try directory(containing: path, create: false),
                  let file = try parent.regularFile(path.name, path: path) else { return nil }
            return try spelling(of: path, in: parent, file: file)
        }

        private func spelling(of path: VaultPath, in parent: Directory, file: RegularFile?) throws -> VaultPath {
            let rootPath = try root.descriptor.fileSystemPath()
            let prefix = rootPath == "/" ? "/" : rootPath + "/"
            let parentPath = try parent.descriptor.fileSystemPath()
            let requested = (parentPath == "/" ? "/" : parentPath + "/") + path.name
            let opened = try file?.descriptor.fileSystemPath() ?? requested
            // If both spellings are present, an inode can have more than one directory entry.
            let hasExactEntry = try opened != requested && parent.entryNames().contains(path.name)
            let actualPath = hasExactEntry ? requested : opened
            guard actualPath.hasPrefix(prefix),
                  let resolved = VaultPath(String(actualPath.dropFirst(prefix.count))) else {
                throw VaultTransactionError.unsafePath(path)
            }
            // F_GETPATH may describe another hard link. Adopt spelling variants of this alias only.
            return resolved.value.caseInsensitiveCompare(path.value) == .orderedSame ? resolved : path
        }

        func renameChange(from path: VaultPath, to destination: VaultPath, expected: Data) throws -> Change {
            guard let parent = try directory(containing: path, create: false),
                  let file = try parent.regularFile(path.name, path: path) else {
                throw VaultTransactionError.conflict(path)
            }
            let change = Change(path: path, expected: expected, rename: Rename(destination: destination, identity: file.identity))
            try preflight(change)
            return change
        }

        func preflight(_ change: Change) throws {
            guard let rename = change.rename else {
                let path = change.path
                let file = try directory(containing: path, create: false)?.regularFile(path.name, path: path)
                guard try file?.bytes() == change.expected else { throw VaultTransactionError.conflict(path) }
                if change.hasEffect { try file?.requireSingleLink(path) }
                return
            }
            let path = change.path
            guard let parent = try directory(containing: path, create: false) else {
                throw VaultTransactionError.conflict(path)
            }
            let names = try parent.entryNames()
            guard names.contains(path.name), let file = try parent.regularFile(path.name, path: path),
                  file.identity == rename.identity, try file.bytes() == change.expected else {
                throw VaultTransactionError.conflict(path)
            }
            let destination = rename.destination
            guard !names.contains(destination.name) else { throw VaultConventionError.occupiedDestination(destination) }
            if let hit = try parent.regularFile(destination.name, path: destination), hit.identity != file.identity {
                throw VaultConventionError.occupiedDestination(destination)
            }
            try file.requireSingleLink(path)
        }

        func applyRename(
            _ change: Change, _ rename: Rename, backupName: String, afterStaging: (VaultPath) throws -> Void
        ) throws {
            let path = change.path
            let destination = rename.destination
            guard let parent = try directory(containing: path, create: false) else {
                throw VaultTransactionError.pendingRecovery(path)
            }
            let names = try parent.entryNames()
            let oldNameExists = names.contains(path.name)
            if names.contains(destination.name) {
                return try verifyRename(change, rename, backupName: backupName)
            }
            if try metadata.regularFile(backupName, path: path) == nil {
                guard oldNameExists, let source = try parent.regularFile(path.name, path: path),
                      source.identity == rename.identity, source.status.st_nlink == 1,
                      try source.bytes() == change.expected else {
                    throw VaultTransactionError.pendingRecovery(path)
                }
                try renameForRecovery(path.name, in: parent, to: backupName, in: metadata, path: path)
                try afterStaging(path)
            } else if oldNameExists {
                throw VaultTransactionError.pendingRecovery(path)
            }
            guard let backup = try metadata.regularFile(backupName, path: path),
                  backup.status.st_nlink == 1 else { throw VaultTransactionError.pendingRecovery(path) }
            guard backup.identity == rename.identity, try backup.bytes() == change.expected else {
                // Put an unexpected original back when the old path is still vacant.
                try renameForRecovery(backupName, in: metadata, to: path.name, in: parent, path: path)
                throw VaultTransactionError.pendingRecovery(path)
            }
            try renameForRecovery(backupName, in: metadata, to: destination.name, in: parent, path: destination)
            try verifyRename(change, rename, backupName: backupName)
        }

        /// A progress record attests to the earlier rename only. Neither an
        /// identical replacement nor a newly annotated original is the PDF
        /// against which the pending repairs and catalog entry were prepared.
        func verifyRename(_ change: Change, _ rename: Rename, backupName: String) throws {
            let destination = rename.destination
            guard let parent = try directory(containing: destination, create: false),
                  let file = try parent.regularFile(destination.name, path: destination),
                  file.identity == rename.identity, file.status.st_nlink == 1,
                  try spelling(of: destination, in: parent, file: file) == destination,
                  try !parent.entryNames().contains(change.path.name),
                  try metadata.regularFile(backupName, path: change.path) == nil,
                  try file.bytes() == change.expected else {
                throw VaultTransactionError.pendingRecovery(destination)
            }
        }

        private func renameForRecovery(
            _ name: String, in directory: Directory, to destination: String, in target: Directory, path: VaultPath
        ) throws {
            do {
                try directory.move(name, to: target, named: destination, path: path)
            } catch VaultTransactionError.conflict {
                throw VaultTransactionError.pendingRecovery(path)
            }
        }

        func directory(containing path: VaultPath, create: Bool) throws -> Directory? {
            let target = rootURL.appendingPathComponent(path.value)
            let home = FileManager.default.homeDirectoryForCurrentUser
            guard !VaultWriteGate.isProtected(target, home: home) else {
                throw VaultConventionError.protectedVaultPath
            }
            if path.isMetadata { return metadata }
            var directory = root
            let parents = path.value.split(separator: "/").dropLast()
            for parent in parents {
                guard let child = try directory.directory(String(parent), path: path, create: create) else { return nil }
                directory = child
            }
            return directory
        }

        func apply(
            _ change: Change, backupName: String, legacy: Bool, beforeSwap: (VaultPath) throws -> Void
        ) throws {
            let path = change.path
            let parent = try directory(containing: path, create: change.replacement != nil)
            let file = try parent?.regularFile(path.name, path: path)
            let current = try file?.bytes()
            // A prior attempt may have already installed the new file or completed the removal.
            if current == change.replacement {
                let old = try checkedCopy(backupName, path: path, matching: change.expected)
                guard change.expected == nil || old != nil else { throw VaultTransactionError.pendingRecovery(path) }
                return
            }

            guard let parent else { throw VaultTransactionError.pendingRecovery(path) }
            do {
                if file == nil, let replacement = change.replacement {
                    // A legacy journal may already have moved the original aside.
                    // New swaps never remove the live name, so respect external deletions.
                    let backup = try metadata.regularFile(backupName, path: path)
                    try backup?.requireSingleLink(path)
                    var source: RegularFile?
                    if let origin = change.attributeSource {
                        source = try directory(containing: origin, create: false)?.regularFile(origin.name, path: origin)
                        guard source != nil else { throw VaultTransactionError.pendingRecovery(origin) }
                        try source?.requireSingleLink(origin)
                    }
                    if change.expected != nil {
                        guard legacy, let backup, try backup.bytes() == change.expected else {
                            throw VaultTransactionError.pendingRecovery(path)
                        }
                        source = backup
                    } else if backup != nil {
                        throw VaultTransactionError.pendingRecovery(path)
                    }
                    try writeScratch(replacement, copyingAttributesOf: source)
                    try installScratch(in: parent, name: path.name, path: path)
                    return
                }
                guard let file, current == change.expected else { throw VaultTransactionError.pendingRecovery(path) }
                try file.requireSingleLink(path)
                if let replacement = change.replacement {
                    // Stage under this change's durable name, never the reusable progress
                    // scratch name. After the atomic exchange this entry holds the original.
                    // On retry rebuild the staged copy with today's attributes. The
                    // owner may have tagged the original without changing its bytes.
                    if let stage = try checkedCopy(backupName, path: path, matching: replacement) {
                        try removeCopy(backupName, path: path, stamp: stage)
                    }
                    try writeScratch(replacement, copyingAttributesOf: file)
                    try installScratch(in: metadata, name: backupName, path: path)
                    try beforeSwap(path)
                    guard try parent.regularFile(path.name, path: path)?.stamp == file.stamp,
                          try checkedCopy(backupName, path: path, matching: replacement) != nil else {
                        throw VaultTransactionError.pendingRecovery(path)
                    }
                    try parent.swap(path.name, with: metadata, named: backupName, path: path)
                } else {
                    try parent.move(path.name, to: metadata, named: backupName, path: path)
                }
                // The namespace or file contents could change between the check and
                // the syscall. Never discard the displaced object or swap back blindly.
                guard let displaced = try metadata.regularFile(backupName, path: path),
                      displaced.identity == file.identity, try displaced.bytes() == change.expected,
                      try read(path) == change.replacement else {
                    throw VaultTransactionError.pendingRecovery(path)
                }
                try displaced.requireSingleLink(path)
            } catch VaultTransactionError.conflict {
                throw VaultTransactionError.pendingRecovery(path)
            }
        }

        func checkedCopy(_ name: String, path: VaultPath, matching expected: Data?) throws -> FileStamp? {
            guard let copy = try metadata.regularFile(name, path: path) else { return nil }
            try copy.requireSingleLink(path)
            guard try copy.bytes() == expected else { throw VaultTransactionError.pendingRecovery(path) }
            return copy.stamp
        }

        func removeCopy(_ name: String, path: VaultPath, stamp: FileStamp) throws {
            // No descriptor of ours may keep the old inode busy during unlink.
            var current = stat()
            let fd = metadata.descriptor.value
            guard fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  FileStamp(current) == stamp, current.st_nlink == 1,
                  unlinkat(fd, name, AT_NODELETEBUSY) == 0 else { throw VaultTransactionError.pendingRecovery(path) }
        }

        func writeScratch(_ data: Data, copyingAttributesOf original: RegularFile? = nil) throws {
            try metadata.removeRegular(scratchName, path: journalPath)
            let fd = openat(
                metadata.descriptor.value, scratchName,
                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600
            )
            guard fd >= 0 else { throw VaultTransaction.posixError() }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            if let original { try original.copyAttributes(to: fd) }
            try handle.synchronize()
            try handle.close()
        }

        func installScratch(in parent: Directory, name: String, path: VaultPath) throws {
            try metadata.move(scratchName, to: parent, named: name, path: path)
        }

        func recordProgress() throws {
            // Progress is application-owned metadata under the same advisory lock as the journal.
            _ = try metadata.regularFile(progressName, path: journalPath)
            let fd = metadata.descriptor.value
            guard renameat(fd, scratchName, fd, progressName) == 0 else { throw VaultTransaction.posixError() }
            try metadata.sync()
        }
    }

    // Index readers share directory handles for openat. Every file read owns
    // its own handle and offset. No user of the wrapper can close it early.
    private final class Descriptor: Sendable {
        let value: Int32

        init(_ value: Int32) { self.value = value }

        func fileSystemPath() throws -> String {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let result = buffer.withUnsafeMutableBufferPointer { fcntl(value, F_GETPATH, $0.baseAddress!) }
            guard result == 0 else { throw VaultTransaction.posixError() }
            let path = buffer.withUnsafeBytes { String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8) }
            guard let path else { throw POSIXError(.EILSEQ) }
            return path
        }

        deinit { _ = close(value) }
    }

    private struct RegularFile {
        let descriptor: Descriptor
        let status: stat
        var identity: Identity { Identity(device: status.st_dev, inode: status.st_ino) }
        var stamp: FileStamp { FileStamp(status) }

        func requireSingleLink(_ path: VaultPath) throws {
            guard status.st_nlink == 1 else { throw VaultTransactionError.hardLinked(path) }
        }

        func copyAttributes(to destination: Int32) throws {
            // Copy Finder metadata, xattrs, ACLs and POSIX attributes through the
            // already verified file handles. Keep the edit time of the new bytes.
            var written = stat()
            guard fstat(destination, &written) == 0,
                  fcopyfile(descriptor.value, destination, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0
            else { throw VaultTransaction.posixError() }
            var attributes = attrlist()
            attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
            attributes.commonattr = attrgroup_t(ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
            var times = (status.st_birthtimespec, written.st_mtimespec)
            let size = MemoryLayout.size(ofValue: times)
            guard fsetattrlist(destination, &attributes, &times, size, 0) == 0 else {
                throw VaultTransaction.posixError()
            }
        }

        /// A rename changes ctime and an edit changes mtime. Compare the
        /// attributes that should survive instead, using only verified handles.
        func attributeDifference(from other: RegularFile) throws -> VaultRecovery.AttributeIssue? {
            let left = status, right = other.status
            guard left.st_mode == right.st_mode else { return .permissions }
            guard left.st_uid == right.st_uid, left.st_gid == right.st_gid else { return .ownership }
            guard left.st_flags == right.st_flags else { return .flags }
            guard left.st_birthtimespec.tv_sec == right.st_birthtimespec.tv_sec,
                  left.st_birthtimespec.tv_nsec == right.st_birthtimespec.tv_nsec else { return .creationDate }
            guard try accessRules() == other.accessRules() else { return .permissions }
            let names = try attributeNames()
            guard try names == other.attributeNames() else { return .extendedAttributes }
            for name in names {
                guard try attribute(name) == other.attribute(name) else { return .extendedAttributes }
            }
            return nil
        }

        private func accessRules() throws -> Data? {
            guard let acl = acl_get_fd_np(descriptor.value, ACL_TYPE_EXTENDED) else {
                if errno == ENOENT { return nil }
                throw VaultTransaction.posixError()
            }
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            let size = acl_size(acl)
            guard size >= 0 else { throw VaultTransaction.posixError() }
            var value = Data(count: size)
            let copied = value.withUnsafeMutableBytes { acl_copy_ext($0.baseAddress, acl, size) }
            guard copied == size else { throw VaultTransaction.posixError() }
            return value
        }

        private func attributeNames() throws -> Set<String> {
            let fd = descriptor.value
            let count = flistxattr(fd, nil, 0, 0)
            guard count >= 0 else { throw VaultTransaction.posixError() }
            guard count > 0 else { return [] }
            var names = [CChar](repeating: 0, count: count)
            guard flistxattr(fd, &names, count, 0) == count else { throw VaultTransaction.posixError() }
            return try names.withUnsafeBytes { bytes in
                try Set(bytes.split(separator: 0).map {
                    guard let name = String(bytes: $0, encoding: .utf8) else { throw POSIXError(.EILSEQ) }
                    return name
                })
            }
        }

        private func attribute(_ name: String) throws -> Data {
            let fd = descriptor.value
            let size = fgetxattr(fd, name, nil, 0, 0, 0)
            guard size >= 0 else { throw VaultTransaction.posixError() }
            var value = Data(count: size)
            let count = value.withUnsafeMutableBytes { fgetxattr(fd, name, $0.baseAddress, size, 0, 0) }
            guard count == size else { throw VaultTransaction.posixError() }
            return value
        }

        func bytes() throws -> Data {
            let handle = FileHandle(fileDescriptor: descriptor.value, closeOnDealloc: false)
            return try handle.readToEnd() ?? Data()
        }
    }

    private struct Directory {
        let descriptor: Descriptor
        let device: dev_t

        init(descriptor: Descriptor) throws {
            var status = stat()
            guard fstat(descriptor.value, &status) == 0 else { throw VaultTransaction.posixError() }
            self.descriptor = descriptor
            self.device = status.st_dev
        }

        func makeDirectory(_ name: String, path: VaultPath) throws {
            guard mkdirat(descriptor.value, name, 0o700) == 0 else {
                if errno == EEXIST { throw VaultConventionError.occupiedDestination(path) }
                throw VaultTransaction.posixError()
            }
            try sync()
        }

        func directory(_ name: String, path: VaultPath, create: Bool) throws -> Directory? {
            let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            var fd = openat(descriptor.value, name, flags)
            if fd < 0, errno == ENOENT, create {
                if mkdirat(descriptor.value, name, 0o700) == 0 {
                    try sync()
                } else if errno != EEXIST {
                    throw VaultTransaction.posixError()
                }
                fd = openat(descriptor.value, name, flags)
            }
            if fd < 0 {
                if errno == ENOENT { return nil }
                if errno == ELOOP || errno == ENOTDIR { throw VaultTransactionError.unsafePath(path) }
                throw VaultTransaction.posixError()
            }
            let child = try Directory(descriptor: Descriptor(fd))
            guard child.device == device else { throw VaultTransactionError.unsafePath(path) }
            return child
        }

        func entryNames() throws -> [String] {
            let fd = openat(descriptor.value, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw VaultTransaction.posixError() }
            guard let stream = fdopendir(fd) else {
                let error = VaultTransaction.posixError()
                _ = close(fd)
                throw error
            }
            defer { _ = closedir(stream) }
            var names: [String] = []
            while true {
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { throw VaultTransaction.posixError() }
                    return names
                }
                let name = withUnsafePointer(to: entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                        String(validatingCString: $0)
                    }
                }
                if let name { names.append(name) }
            }
        }

        func collect(prefix: String, into inventory: inout Inventory) throws {
            for name in try entryNames() {
                try Task.checkCancellation()
                guard !name.hasPrefix("."), let path = VaultPath(prefix + name) else { continue }
                var status = stat()
                if fstatat(descriptor.value, name, &status, AT_SYMLINK_NOFOLLOW) != 0 {
                    if errno == ENOENT { continue }
                    throw VaultTransaction.posixError()
                }
                guard status.st_dev == device, status.st_flags & UInt32(UF_HIDDEN) == 0 else { continue }
                switch status.st_mode & S_IFMT {
                case S_IFDIR:
                    guard let child = try directory(name, path: path, create: false) else { continue }
                    inventory.folders.append(path)
                    try child.collect(prefix: path.value + "/", into: &inventory)
                case S_IFREG:
                    let suffix = (name as NSString).pathExtension.lowercased()
                    if suffix == "md" {
                        inventory.notes.append(path)
                        inventory.noteStamps[path] = FileStamp(status)
                    }
                    if suffix == "pdf" {
                        inventory.sources.append(path)
                        inventory.sourceStamps[path] = FileStamp(status)
                    }
                default: continue
                }
            }
        }

        func regularFile(_ name: String, path: VaultPath) throws -> RegularFile? {
            let fd = openat(descriptor.value, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0 {
                if errno == ENOENT { return nil }
                if errno == ELOOP { throw VaultTransactionError.unsafePath(path) }
                throw VaultTransaction.posixError()
            }
            let file = Descriptor(fd)
            var status = stat()
            guard fstat(fd, &status) == 0 else { throw VaultTransaction.posixError() }
            guard status.st_mode & S_IFMT == S_IFREG, status.st_dev == device else {
                throw VaultTransactionError.unsafePath(path)
            }
            return RegularFile(descriptor: file, status: status)
        }

        func swap(_ source: String, with target: Directory, named name: String, path: VaultPath) throws {
            if renameatx_np(descriptor.value, source, target.descriptor.value, name, UInt32(RENAME_SWAP)) != 0 {
                if errno == ENOENT { throw VaultTransactionError.conflict(path) }
                throw VaultTransaction.posixError()
            }
            try sync()
            if descriptor.value != target.descriptor.value { try target.sync() }
        }

        func move(_ source: String, to target: Directory, named name: String, path: VaultPath) throws {
            if renameatx_np(descriptor.value, source, target.descriptor.value, name, UInt32(RENAME_EXCL)) != 0 {
                if errno == EEXIST || errno == ENOENT { throw VaultTransactionError.conflict(path) }
                throw VaultTransaction.posixError()
            }
            try sync()
            if descriptor.value != target.descriptor.value { try target.sync() }
        }

        func removeRegular(_ name: String, path: VaultPath) throws {
            guard try regularFile(name, path: path) != nil else { return }
            guard unlinkat(descriptor.value, name, 0) == 0 else { throw VaultTransaction.posixError() }
        }

        func sync() throws {
            guard fsync(descriptor.value) == 0 else { throw VaultTransaction.posixError() }
        }
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

extension VaultTransaction {
    /// This path deliberately uses neither recover() nor an index. It must
    /// leave even a malformed journal, its scratch file and every backup alone.
    package func inspectRecovery() throws -> VaultRecovery {
        try withLock { storage in
            guard let rootID = VaultWriteGate.localIdentifier(root) else { throw VaultTransactionError.busy }
            var entries = Set(try storage.metadata.entryNames())
            var files: [VaultRecovery.File] = []
            let history = VaultActivityFile.path
            let historyFile = try? storage.file(at: history)
            let bytes = try? historyFile?.bytes()
            let log = bytes.flatMap { try? VaultActivityLog(bytes: $0) }
            let damaged = log == nil && (bytes != nil || entries.contains(history.name))
            if let log {
                files.append(.init(history, "\(log.records.count) readable activity records"))
            } else if let bytes {
                files.append(.init(history, "Invalid or incomplete record on line \(VaultRecovery.invalidLine(in: bytes))"))
            } else {
                files.append(.init(history, damaged ? "Couldn’t read the activity log safely" : "No activity log"))
            }

            let pending = entries.contains(Self.journalName)
            if pending {
                let journal = try? storage.metadata.regularFile(Self.journalName, path: Self.journalPath)
                    .map { try Self.decodeJournal($0.bytes()) }
                if let journal {
                    let progress = try? Self.appliedCount(journal, in: storage)
                    let state = progress.map { "\($0) of \(journal.changes.count) file changes recorded" }
                    files.append(.init(Self.journalPath, state ?? "Unverified progress file"))
                    let verifiedHistory = try? journal.checkedHistory(bytes, in: storage)
                    if verifiedHistory == nil && !damaged {
                        files[0] = .init(history, "Activity history disagrees with the journal or its backup")
                    }
                    let access = log != nil && progress != nil
                        ? verifiedHistory.map { EvidenceAccess(log: $0, excludeAnsweredChecks: true) } : nil
                    for (index, change) in journal.changes.enumerated() {
                        func attributeIssue(_ file: RegularFile?, contents: Data?) -> VaultRecovery.AttributeIssue? {
                            guard let file, let contents, contents == change.replacement,
                                  change.expected != nil || change.attributeSource != nil else { return nil }
                            do {
                                guard let progress, let original = try journal.attributeOriginal(
                                    at: index, appliedCount: progress, in: storage
                                )?.file else { return .unverified }
                                guard original.status.st_nlink == 1 else { return .linkedOriginal }
                                return try original.attributeDifference(from: file)
                            } catch { return .unverified }
                        }
                        func inspect(_ path: VaultPath, backup: Bool = false) {
                            files.append(VaultRecovery.describe(path, for: change, backup: backup, access: access) { path in
                                let file = try storage.file(at: path)
                                try file?.requireSingleLink(path)
                                let contents = try file?.bytes()
                                return (contents, backup ? nil : attributeIssue(file, contents: contents))
                            })
                        }
                        if change.path == history {
                            if let historyFile, historyFile.status.st_nlink != 1 {
                                files[0] = .init(history, files[0].status + " · Multiple hard links")
                            } else if let issue = attributeIssue(historyFile, contents: bytes) {
                                files[0] = .init(history, files[0].status + " · " + issue.rawValue)
                            }
                        } else {
                            inspect(change.path)
                        }
                        if let rename = change.rename { inspect(rename.destination) }
                        let name = journal.backupName(index)
                        if entries.remove(name) != nil { inspect(VaultPath(".folioweft/" + name)!, backup: true) }
                    }
                } else {
                    files.append(.init(Self.journalPath, "Unverified recovery record"))
                }
            }
            for name in entries.sorted() where name == Self.progressName || name == Self.scratchName ||
                (name.hasPrefix("transaction-") && name.hasSuffix(".old")) {
                if let path = VaultPath(".folioweft/" + name) {
                    files.append(.init(path, "Retained recovery file"))
                }
            }
            return VaultRecovery(root: root, rootID: rootID, damagedHistory: damaged,
                                 pendingTransaction: pending, files: files)
        }
    }
}

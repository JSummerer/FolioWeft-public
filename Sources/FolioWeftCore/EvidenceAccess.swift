import Foundation

/// Eligibility for model-facing evidence. Local reading and graph navigation do not consult this policy.
struct EvidenceAccess: Sendable {
    // The index can reuse this projection without retaining captures or provider payloads.
    private let uniqueCaptures: Set<UUID>
    private let marks: Set<UUID>
    private let unanswered: Set<UUID>
    private var protectedPaths: [String: Set<UUID>]
    private let protectedDraftPaths: Set<String>
    private var freedNames: Set<String>
    private let protectedDraftIDs: [UUID: Set<UUID>]
    private let releasedDraftIDs: Set<UUID>
    private let latestChoices: [UUID: UUID]
    private let unlocatedMarks: Set<UUID>

    init(log: VaultActivityLog, excludeAnsweredChecks: Bool = false) {
        var unique: Set<UUID> = []
        var marks: Set<UUID> = []
        var choices: [UUID: UUID] = [:]
        for record in log.records {
            switch record.event {
            case .capture(let id, _, _, _) where log.hasUniqueCapture(id):
                unique.insert(id)
            case .blindFilingMarked(let id):
                marks.insert(id)
            case .filingChoice(let id, _, _, _):
                choices[id] = record.id
            default:
                continue
            }
        }

        let answered = excludeAnsweredChecks ? [] : Set(log.blindSnapshots().map(\.noteID))
        let unanswered = marks.subtracting(answered)
        var paths: [String: Set<UUID>] = [:]
        var drafts: Set<String> = []
        var copies: [UUID: Set<UUID>] = [:]
        // A renamed draft copy leaves its old name free for another note, unless something
        // else has protected that name. Labels of links to it stay held all the same.
        var names: [UUID: (key: String, wasFree: Bool, holds: Int)] = [:]
        var freed: Set<String> = []
        var holds: [String: Int] = [:]
        func hold(_ key: String, for ids: Set<UUID>) {
            Self.protect(key, with: ids, in: &paths)
            holds[key, default: 0] += 1
            freed.remove(key)
        }
        func isFree(_ key: String) -> Bool { paths[key] == nil || freed.contains(key) }
        var released: Set<UUID> = []
        var repeated: Set<UUID> = []
        for record in log.records {
            switch record.event {
            case .capture(let id, let path, _, _) where unanswered.contains(id):
                hold(Self.pathKey(path), for: [id])
            case .protectedDraftCopy(let path, let captureIDs, let noteID):
                let open = Set(captureIDs).subtracting(answered)
                if captureIDs.isEmpty || !open.isEmpty {
                    let key = Self.pathKey(path)
                    let wasFree = isFree(key)
                    hold(key, for: open)
                    if let noteID {
                        Self.protect(noteID, with: open, in: &copies)
                        names[noteID] = (key, wasFree, holds[key]!)
                    }
                    drafts.insert(key)
                } else if let noteID, !released.insert(noteID).inserted {
                    repeated.insert(noteID)
                }
            case .move(let move), .undo(_, let move):
                let from = Self.pathKey(move.from), to = Self.pathKey(move.to)
                let toWasFree = isFree(to)
                let leavesFreeName = move.isRename && names[move.noteID].map {
                    $0.key == from && $0.wasFree && $0.holds == holds[from]
                } == true
                if unanswered.contains(move.noteID) { hold(from, for: [move.noteID]) }
                if let ids = copies[move.noteID] {
                    hold(from, for: ids)
                    drafts.insert(from)
                }
                if let ids = paths[from] {
                    let isOtherNote = freed.contains(from)
                    hold(to, for: ids)
                    if isOtherNote {
                        // Old links to the copy are repaired along with this note and keep their labels.
                        if toWasFree { freed.insert(to) }
                    } else if drafts.contains(from) {
                        // The first recorded move also gives a legacy path-only copy an ID.
                        Self.protect(move.noteID, with: ids, in: &copies)
                        drafts.insert(to)
                    }
                }
                if copies[move.noteID] != nil {
                    names[move.noteID] = (to, toWasFree, holds[to] ?? 0)
                    if leavesFreeName { freed.insert(from) }
                }
            default:
                continue
            }
        }

        uniqueCaptures = unique
        self.marks = marks
        self.unanswered = unanswered
        protectedPaths = paths
        protectedDraftPaths = drafts.subtracting(freed)
        freedNames = freed
        protectedDraftIDs = copies
        releasedDraftIDs = released.subtracting(repeated).subtracting(copies.keys)
        latestChoices = choices
        unlocatedMarks = unanswered.filter { !log.hasCapture($0) }
    }

    var hasRestrictedPaths: Bool { !protectedPaths.isEmpty }

    /// Also cover current paths learned from indexed IDs, including Finder
    /// renames and duplicate IDs for which there is no app move receipt.
    mutating func protectLinkTarget(_ path: VaultPath) {
        protectedPaths[Self.pathKey(path)] = []
        freedNames.remove(Self.pathKey(path))
    }

    /// What protects a note under this name. Labels use `protectedPaths`, former names included.
    private func protection(of key: String) -> Set<UUID>? {
        freedNames.contains(key) ? nil : protectedPaths[key]
    }

    /// The local marker can require evidence. It can never grant access.
    mutating func verifyDraft(at path: VaultPath, id: UUID?) {
        guard let id, releasedDraftIDs.contains(id) else {
            protectLinkTarget(path)
            return
        }
    }

    func allows(path: VaultPath, documentID: UUID?, isCapture: Bool) -> Bool {
        guard unlocatedMarks.isEmpty, protectedPaths.isEmpty || protection(of: Self.pathKey(path)) == nil,
              documentID.map({ !unanswered.contains($0) && protectedDraftIDs[$0] == nil }) ?? true else { return false }
        if isCapture {
            return documentID.map(uniqueCaptures.contains) ?? false
        }
        return true
    }

    /// Missing, ambiguous and unreadable targets have no edge to check. A selected
    /// note can still carry their link labels into both explanation variants.
    func allowsLinkLabels(in bytes: Data, at path: VaultPath) -> Bool {
        guard !protectedPaths.isEmpty else { return true }
        guard let note = try? NoteDocument(path: path, bytes: bytes) else { return false }
        if note.links.contains(where: { protectedPaths[Self.pathKey($0.target)] != nil }) { return false }
        let possible = note.possibleProseReferences
        if possible.paths.contains(where: { protectedPaths[Self.pathKey($0)] != nil }) { return false }
        guard !note.wikilinks.isEmpty || !possible.wiki.isEmpty else { return true }
        guard let source = VaultPath(Self.pathKey(path)) else { return false }
        // Even an ambiguous name must be held if one possible reading is protected.
        let resolver = NoteRelationshipResolver(notePaths: Set(protectedPaths.keys.compactMap(VaultPath.init)))
        return !(note.wikilinks.map(\.destination) + possible.wiki).contains { destination in
            resolver.wikiTarget(Self.fold(destination), from: source) != nil
        }
    }

    struct FilingStatus: Equatable, Sendable {
        let marked: Bool
        let needsSnapshot: Bool
        let latestChoice: UUID?
        let receipt: UUID
    }

    /// A filename alone is never a receipt. A moved capture may have been
    /// edited, but its original ID, timestamp and capture provenance survive.
    private static func receipt(in log: VaultActivityLog, for document: NoteDocument) -> (noteID: UUID, record: VaultActivity)? {
        let metadata = document.metadata
        guard let noteID = metadata.id, metadata.isPassage, log.hasUniqueCapture(noteID),
              let receipt = log.captureReceipt(noteID),
              case .capture(_, let origin, let original, _) = receipt.event, origin.isInInbox else { return nil }
        let captured = NoteDocument.captureMetadata(in: original)
        guard captured.isPassage, captured.id == noteID, captured.capturedAt == metadata.capturedAt,
              captured.capturedWith == metadata.capturedWith else { return nil }
        return (noteID, receipt)
    }

    /// A blind check protects every name its passage has had, and another note there would
    /// share that protection. So a passage keeps its name until it is filed, marked or not.
    static func awaitsFiling(_ document: NoteDocument, in log: VaultActivityLog) -> Bool {
        receipt(in: log, for: document).map { log.unreviewedCaptures[$0.noteID] != nil } ?? false
    }

    /// The owner can still choose for a marked capture with a verifiable identity.
    static func filingStatus(
        in log: VaultActivityLog, for document: NoteDocument
    ) -> FilingStatus? {
        guard let (noteID, receipt) = receipt(in: log, for: document) else { return nil }
        let access = EvidenceAccess(log: log)
        let path = document.path
        let key = pathKey(path)
        guard !access.protectedDraftPaths.contains(key), access.protectedDraftIDs[noteID] == nil else { return nil }
        if let ids = access.protection(of: key), ids != [noteID] { return nil }
        let pending = access.unanswered.contains(noteID)
        if !pending, !access.allows(path: path, documentID: noteID, isCapture: true) { return nil }
        let latest = access.latestChoices[noteID]
        // A choice without its snapshot cannot release a mark. Keep that
        // choice's ID in the revision check and require a fresh owner decision.
        guard path.isInInbox || latest == nil || pending else { return nil }
        return FilingStatus(marked: access.marks.contains(noteID), needsSnapshot: pending,
                            latestChoice: latest, receipt: receipt.id)
    }

    /// A nil result leaves a normal copy unchanged. An empty list keeps a draft of unknown identity held.
    func draftCopyProtection(from path: VaultPath, metadata: [NoteMetadata]) -> [UUID]? {
        let prior = protection(of: Self.pathKey(path))
        if prior?.isEmpty == true { return [] }
        var ids = unlocatedMarks.union(prior ?? [])
        for note in metadata {
            if let id = note.id, let parents = protectedDraftIDs[id] {
                if parents.isEmpty { return [] }
                ids.formUnion(parents)
            } else if note.requiresCopyRecord {
                return []
            }
            if let id = note.id, unanswered.contains(id) { ids.insert(id) }
        }
        // A known receipt on the replacement file cannot vouch for a
        // different orphaned capture in the draft or its opened revision.
        for note in metadata where note.isCapture {
            guard let id = note.id else { return [] }
            if !uniqueCaptures.contains(id) { ids.insert(id) }
        }
        return ids.isEmpty ? nil : ids.sorted { $0.uuidString < $1.uuidString }
    }

    private static func protect<Key>(_ key: Key, with ids: Set<UUID>, in paths: inout [Key: Set<UUID>]) {
        if ids.isEmpty || paths[key]?.isEmpty == true {
            paths[key] = []
        } else {
            paths[key, default: []].formUnion(ids)
        }
    }

    private static func pathKey(_ path: VaultPath) -> String {
        fold(path.value)
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}

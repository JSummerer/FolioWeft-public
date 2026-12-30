import Foundation

/// A read-only view of the files involved in a failed open. Never retain raw
/// journal, activity or provider payloads in the view model.
package struct VaultRecovery: Sendable, Identifiable {
    package struct File: Sendable, Identifiable {
        package var id: VaultPath { path }
        package let path: VaultPath
        package let status: String
        package let versions: [Version]

        init(_ path: VaultPath, _ status: String, versions: [Version] = []) {
            self.path = path
            self.status = status
            self.versions = versions
        }
    }

    package struct Version: Sendable, Identifiable {
        package var id: String { name }
        package let name: String
        package let text: String
    }

    /// Report only the first difference. Never retain ACL entries, attribute
    /// names or values in the report.
    enum AttributeIssue: String {
        case permissions = "Permissions or ACL differ from the original"
        case ownership = "Owner or group differs from the original"
        case flags = "File flags differ from the original"
        case creationDate = "Creation date differs from the original"
        case extendedAttributes = "Finder tags or extended attributes differ from the original"
        case linkedOriginal = "The original has multiple hard links"
        case unverified = "Couldn’t verify attributes against the original"
    }

    package let id = UUID()
    package let root: URL
    package let rootID: String
    package let damagedHistory: Bool
    package let pendingTransaction: Bool
    package let files: [File]

    package var needsRecovery: Bool { damagedHistory || pendingTransaction }

    /// Find a damaged line for the owner. Never assemble a usable log from a
    /// valid subset, even when the bad line is at the very end.
    static func invalidLine(in bytes: Data) -> Int {
        var ids = Set<UUID>()
        let lines = bytes.split(separator: 10, omittingEmptySubsequences: false)
        let decoder = VaultActivityLog.decoder()
        var expected: (id: UUID, note: UUID)?
        for (index, line) in lines.dropLast().enumerated() {
            guard let record = try? decoder.decode(VaultActivity.self, from: Data(line)),
                  ids.insert(record.id).inserted else { return index + 1 }
            if let expected, record.id != expected.id || record.event != .blindFilingMarked(noteID: expected.note) {
                return index + 1
            }
            expected = nil
            if let mark = record.blindCheckID {
                guard case .capture(let id, _, _, _) = record.event else { return index + 1 }
                expected = (mark, id)
            }
        }
        return lines.count
    }

    /// Recovery cannot rely on the index, or guess what an unreadable or
    /// incomplete history would have withheld. Use plain text only.
    static func describe(
        _ path: VaultPath, for change: VaultTransaction.Change, backup: Bool = false,
        access: EvidenceAccess?, read: (VaultPath) throws -> (Data?, AttributeIssue?)
    ) -> File {
        do {
            let (contents, issue) = try read(path)
            let state = switch contents {
            case nil: "Missing"
            case change.expected: "Contents match the original"
            case change.replacement: "Contents match the planned version"
            default: "Different version on disk"
            }
            let role = contents == change.replacement ? "Staged file" : "Backup"
            let label = backup ? "\(role) for \(change.path.value) · \(state)" : issue?.rawValue ?? state
            var versions: [Version] = []
            func include(_ label: String, _ bytes: Data?) {
                if let preview = version(label, bytes: bytes, path: change.path, access: access) {
                    versions.append(preview)
                }
            }
            include("On disk", contents)
            if !backup && path == change.path {
                if contents != change.expected { include("Original in journal", change.expected) }
                if contents != change.replacement { include("Planned in journal", change.replacement) }
            }
            return File(path, label, versions: versions)
        } catch VaultTransactionError.hardLinked {
            return File(path, "Multiple hard links · Preview unavailable")
        } catch {
            return File(path, "Couldn’t read safely")
        }
    }

    private static func version(
        _ name: String, bytes: Data?, path: VaultPath, access: EvidenceAccess?
    ) -> Version? {
        guard let access, !access.hasRestrictedPaths, let bytes,
              path.name.lowercased().hasSuffix(".md"),
              path.value.split(separator: "/").allSatisfy({ !$0.hasPrefix(".") }),
              let note = try? NoteDocument(path: path, bytes: bytes), !note.metadata.requiresCopyRecord,
              access.allows(path: path, documentID: note.metadata.id, isCapture: note.metadata.isCapture)
        else { return nil }
        return Version(name: name, text: note.markdown)
    }
}

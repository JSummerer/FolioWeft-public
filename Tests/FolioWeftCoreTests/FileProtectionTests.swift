import Darwin
import Foundation
import Testing
@testable import FolioWeftCore

struct FileProtectionTests {
    private let note = VaultPath("Inbox/A recognizable observation.md")!
    private let inbound = VaultPath("Projects/Talk/Opening outline.md")!
    private let folder = VaultPath("Thesis/Methods")!
    private let birth = Date(timeIntervalSince1970: 1_577_836_800)
    private let tags = "com.apple.metadata:_kMDItemUserTags"
    private enum Interruption: Error { case stop }

    enum PDFChange: CaseIterable {
        case removed, identicalReplacement, edited, editedBeforeProgress, hardLink, spelling
    }

    @Test(arguments: PDFChange.allCases)
    func interruptedPDFRenameMustStillMatchBeforeRepairingLinks(_ change: PDFChange) throws {
        try DisposableVaultFixture.withCopy { root in
            let files = try VaultTransaction(root: root)
            let source = VaultPath("Sources/Field Reading Notes.pdf")!
            let renamed = VaultPath("Sources/Revised.pdf")!
            let target = root.appendingPathComponent(renamed.value)
            let parked = root.appendingPathComponent("Sources/Other.pdf")
            let original = try #require(try files.read(source))
            let catalog = VaultPath(".folioweft/sources.json")!
            let history = VaultActivityFile.path
            let before = try [note, catalog, history].map(files.read)
            let metadata = root.appendingPathComponent(".folioweft")
            let journal = metadata.appendingPathComponent("transaction.json")
            let manager = FileManager.default
            #expect(throws: Interruption.stop) {
                try VaultMoves(root: root).renamePDF(source, to: renamed.name) { _ in throw Interruption.stop }
            }
            // Use the real rename journal and original inode. Recreate the two
            // crash positions immediately before and after the progress write.
            let record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: journal)) as? [String: Any])
            let id = try #require(record["id"] as? String)
            try manager.moveItem(at: metadata.appendingPathComponent("transaction-\(id)-0.old"), to: target)
            if change != .editedBeforeProgress {
                let progress = try JSONSerialization.data(withJSONObject: ["journalID": id, "appliedCount": 1])
                try progress.write(to: metadata.appendingPathComponent("transaction.progress"))
            }
            let alternative = root.appendingPathComponent("Sources/revised.pdf")
            switch change {
            case .removed, .identicalReplacement, .spelling:
                try manager.moveItem(at: target, to: parked)
                if change == .identicalReplacement { try original.write(to: target) }
                if change == .spelling { try manager.moveItem(at: parked, to: alternative) }
            case .edited, .editedBeforeProgress:
                let writer = try FileHandle(forWritingTo: target)
                try writer.seekToEnd()
                try writer.write(contentsOf: Data("\n% Owner annotation.\n".utf8))
                try writer.close()
            case .hardLink: try manager.linkItem(at: target, to: parked)
            }
            let external = try files.read(renamed)
            #expect(throws: VaultTransactionError.pendingRecovery(renamed)) { try files.prepareForOpening() }
            if change == .hardLink {
                let report = try files.inspectRecovery()
                let row = try #require(report.files.first { $0.path == renamed })
                #expect(row.status.contains("hard links") && row.versions.isEmpty)
            }
            #expect(try [note, catalog, history].map(files.read) == before)
            #expect(try files.read(renamed) == external)
            #expect(manager.fileExists(atPath: journal.path))
            if change == .removed {
                try manager.moveItem(at: parked, to: target)
                try files.prepareForOpening()
                #expect(try files.read(note) != before[0])
                #expect(try files.read(catalog) != before[1])
                #expect(try files.read(history) != before[2])
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func interruptedMoveProtectsAttributesOnEitherSideOfRemoval(afterRemoval: Bool, changeACL: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let files = try VaultTransaction(root: root)
            let moved = VaultPath(folder.value + "/" + note.name)!
            let original = try #require(try files.read(note))
            let revised = original + Data("\nMoved.\n".utf8)
            let changes: [VaultTransaction.Change] = [
                .init(path: moved, replacement: revised, inheritingAttributesFrom: note),
                .init(path: note, expected: original, replacement: nil),
            ]
            #expect(throws: Interruption.stop) {
                try files.commit(changes) { if $0 == (afterRemoval ? note : moved) { throw Interruption.stop } }
            }
            let metadata = root.appendingPathComponent(".folioweft")
            let entries = try FileManager.default.contentsOfDirectory(at: metadata, includingPropertiesForKeys: nil)
            let owner = try afterRemoval ? #require(entries.first { $0.pathExtension == "old" })
                                         : root.appendingPathComponent(note.value)
            func edit(_ target: URL) throws {
                if changeACL {
                    let acl = try #require(acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:execute\n"))
                    defer { acl_free(UnsafeMutableRawPointer(acl)) }
                    try #require(acl_set_file(target.path, ACL_TYPE_EXTENDED, acl) == 0)
                } else {
                    let labels = try PropertyListSerialization.data(fromPropertyList: ["Owner\n4"], format: .binary, options: 0)
                    let result = labels.withUnsafeBytes { setxattr(target.path, tags, $0.baseAddress, labels.count, 0, 0) }
                    try #require(result == 0)
                }
            }
            try edit(owner)
            let records = entries.filter { $0.lastPathComponent.hasPrefix("transaction.") }
            let before = try records.map { try Data(contentsOf: $0) }
            for _ in 0..<2 {
                #expect(throws: VaultTransactionError.pendingRecovery(note)) { try files.prepareForOpening() }
                let report = try files.inspectRecovery()
                let row = try #require(report.files.first { $0.path == moved })
                #expect(row.status.contains(changeACL ? "ACL" : "extended attributes"))
                #expect(!row.status.contains("Owner") && !row.status.contains("everyone"))
                #expect(try records.map { try Data(contentsOf: $0) } == before)
                #expect(try Data(contentsOf: owner) == original)
                #expect(try files.read(moved) == revised)
            }
            // Once the owner has reconciled the attributes, a retry can finish.
            try edit(root.appendingPathComponent(moved.value))
            try files.prepareForOpening()
            #expect(try files.read(moved) == revised)
            #expect(!FileManager.default.fileExists(atPath: owner.path))
        }
    }

    @Test func saveLinkRewriteMoveAndUndoPreserveFileAttributes() throws {
        try DisposableVaultFixture.withCopy { root in
            func url(_ path: VaultPath) -> URL { root.appendingPathComponent(path.value) }
            let labels = try PropertyListSerialization.data(
                fromPropertyList: ["Reading\n4"], format: .binary, options: 0
            )
            let rule = try #require(acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:execute\n"))
            defer { acl_free(UnsafeMutableRawPointer(rule)) }
            for item in [note, inbound] {
                let file = url(item).path
                try FileManager.default.setAttributes([.creationDate: birth, .modificationDate: birth,
                                                       .posixPermissions: 0o640], ofItemAtPath: file)
                let result = labels.withUnsafeBytes { setxattr(file, tags, $0.baseAddress, labels.count, 0, 0) }
                try #require(result == 0)
                try #require(acl_set_file(file, ACL_TYPE_EXTENDED, rule) == 0)
            }
            func inspect(_ path: VaultPath) throws {
                let file = url(path).path
                let attributes = try FileManager.default.attributesOfItem(atPath: file)
                #expect(attributes[.creationDate] as? Date == birth)
                #expect(attributes[.modificationDate] as? Date != birth)
                #expect(attributes[.posixPermissions] as? Int == 0o640)
                var actual = Data(count: labels.count)
                let count = actual.withUnsafeMutableBytes { getxattr(file, tags, $0.baseAddress, labels.count, 0, 0) }
                #expect(count == labels.count && actual == labels)
                let acl = try #require(acl_get_file(file, ACL_TYPE_EXTENDED))
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                let description = try #require(acl_to_text(acl, nil))
                defer { acl_free(description) }
                #expect(String(cString: description).contains("deny:execute"))
            }

            let vault = try VaultMoves(root: root)
            let original = try Data(contentsOf: url(note))
            let revised = String(decoding: original, as: UTF8.self) + "\nRevised.\n"
            try VaultWriter(root: root).saveMarkdown(at: note, text: revised, expected: original)
            try inspect(note)
            let moved = try vault.move(note, to: folder)
            try inspect(moved)
            try inspect(inbound)
            let move = try #require(try vault.recentActivity().first)
            let handle = try FileHandle(forWritingTo: url(moved))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("External edit.\n".utf8))
            try handle.close()
            #expect(try vault.undo(move.id) == note)
            try inspect(note)
            try inspect(inbound)
            #expect(try String(contentsOf: url(note), encoding: .utf8) == revised + "External edit.\n")
        }
    }

    @Test(arguments: [false, true])
    func aHardLinkStopsTheWholeOperationBeforeJournaling(linkToInbound: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let files = try VaultTransaction(root: root)
            let linked = linkToInbound ? inbound : note
            let before = try #require(try files.read(linked))
            // Cover both an apparent duplicate note ID and a name outside the Markdown inventory.
            let alias = root.appendingPathComponent(linkToInbound ? "Alias.txt" : "Alias.md")
            try FileManager.default.linkItem(at: root.appendingPathComponent(linked.value), to: alias)
            if !linkToInbound {
                #expect(throws: VaultTransactionError.hardLinked(note)) {
                    let revised = String(decoding: before, as: UTF8.self) + "\nRevised."
                    try VaultWriter(root: root).saveMarkdown(at: note, text: revised, expected: before)
                }
            }
            #expect(throws: VaultTransactionError.hardLinked(linked)) {
                try VaultMoves(root: root).move(note, to: folder)
            }
            #expect(try Data(contentsOf: alias) == before)
            #expect(try files.read(linked) == before)
            #expect(try files.read(VaultPath(folder.value + "/" + note.name)!) == nil)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".folioweft/transaction.json").path))
        }
    }

    @Test(arguments: [false, true])
    func interruptedSwapResumesFromEitherSideOfTheExchange(swapped: Bool) throws {
        try DisposableVaultFixture.withCopy { root in
            let files = try VaultTransaction(root: root)
            let original = try #require(try files.read(note))
            let revised = original + Data("\nRevision.\n".utf8)
            #expect(throws: Interruption.stop) {
                try files.commit([.init(path: note, expected: original, replacement: revised)], beforeSwap: { _ in
                    #expect(try files.read(note) == original)
                    if !swapped { throw Interruption.stop }
                }, afterApplying: { _ in
                    // Simulate loss of progress just after the swap.
                    try FileManager.default.removeItem(at: root.appendingPathComponent(".folioweft/transaction.progress"))
                    throw Interruption.stop
                })
            }
            #expect(try files.read(note) == (swapped ? revised : original))
            let file = root.appendingPathComponent(note.value).path
            if swapped {
                let manager = FileManager.default
                let attributes = try manager.attributesOfItem(atPath: file)
                let mode = try #require(attributes[.posixPermissions] as? Int)
                try manager.setAttributes([.posixPermissions: mode ^ 0o100], ofItemAtPath: file)
                let report = try files.inspectRecovery()
                #expect(report.files.first { $0.path == note }?.status.contains("Permissions") == true)
                #expect(throws: VaultTransactionError.pendingRecovery(note)) { try files.prepareForOpening() }
                try manager.setAttributes([.posixPermissions: mode], ofItemAtPath: file)
            } else {
                try FileManager.default.setAttributes([.creationDate: birth], ofItemAtPath: file)
            }
            try files.prepareForOpening()
            try files.prepareForOpening()
            #expect(try files.read(note) == revised)
            if !swapped { #expect(try FileManager.default.attributesOfItem(atPath: file)[.creationDate] as? Date == birth) }
        }
    }

    @Test func aConcurrentReplacementBeforeSwapKeepsBothVersionsAndDoesNotRecycleTheStage() throws {
        try DisposableVaultFixture.withCopy { root in
            let files = try VaultTransaction(root: root)
            let original = try #require(try files.read(note))
            let revised = original + Data("Revision.\n".utf8)
            let external = original + Data("External revision.\n".utf8)
            let url = root.appendingPathComponent(note.value)
            #expect(throws: VaultTransactionError.pendingRecovery(note)) {
                try files.commit([.init(path: note, expected: original, replacement: revised)], beforeSwap: { _ in
                    try external.write(to: url, options: .atomic)
                }, afterApplying: { _ in })
            }
            #expect(throws: VaultTransactionError.pendingRecovery(note)) { try files.prepareForOpening() }
            let versions = try files.inspectRecovery().files.flatMap(\.versions).map { Data($0.text.utf8) }
            #expect(versions.contains(original) && versions.contains(external) && versions.contains(revised))
            #expect(try files.read(note) == external)
        }
    }

    @Test func aWriterHoldingTheOldInodeCannotLoseItsEditDuringCleanup() throws {
        try DisposableVaultFixture.withCopy { root in
            let files = try VaultTransaction(root: root)
            let original = try #require(try files.read(note))
            let revised = original + Data("Revision.\n".utf8)
            let handle = try FileHandle(forWritingTo: root.appendingPathComponent(note.value))
            #expect(throws: VaultTransactionError.pendingRecovery(note)) {
                try files.commit([.init(path: note, expected: original, replacement: revised)])
            }
            try handle.seekToEnd()
            let annotation = Data("External annotation.\n".utf8)
            try handle.write(contentsOf: annotation)
            try handle.close()
            let metadata = root.appendingPathComponent(".folioweft")
            let backups = try FileManager.default.contentsOfDirectory(at: metadata, includingPropertiesForKeys: nil)
            let originalFile = try #require(backups.first { $0.pathExtension == "old" })
            for _ in 0..<2 {
                #expect(throws: VaultTransactionError.pendingRecovery(note)) { try files.prepareForOpening() }
                #expect(try files.read(note) == revised)
                #expect(try Data(contentsOf: originalFile) == original + annotation)
            }
        }
    }

    @Test func legacyInterruptedReplacementCanFinishFromTheOnlyOriginal() throws {
        try DisposableVaultFixture.withCopy { root in
            let files = try VaultTransaction(root: root)
            let original = try #require(try files.read(note))
            let revised = original + Data("\nRevision.\n".utf8)
            let id = UUID()
            let journal = try JSONSerialization.data(withJSONObject: [
                "id": id.uuidString,
                "changes": [["path": note.value, "expected": original.base64EncodedString(),
                             "replacement": revised.base64EncodedString()]],
            ])
            let metadata = root.appendingPathComponent(".folioweft")
            let source = root.appendingPathComponent(note.value)
            try FileManager.default.setAttributes([.creationDate: birth], ofItemAtPath: source.path)
            try journal.write(to: metadata.appendingPathComponent("transaction.json"))
            try FileManager.default.moveItem(at: source, to: metadata.appendingPathComponent("transaction-\(id.uuidString)-0.old"))
            try files.prepareForOpening()
            #expect(try files.read(note) == revised)
            #expect(try FileManager.default.attributesOfItem(atPath: source.path)[.creationDate] as? Date == birth)
        }
    }
}

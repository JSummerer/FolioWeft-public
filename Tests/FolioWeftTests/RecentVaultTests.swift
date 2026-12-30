import Foundation
import FolioWeftCore
import Testing
@testable import FolioWeft

@MainActor
struct RecentVaultTests {
    private let manager = FileManager.default

    private func withDirectory(_ body: (URL, URL) throws -> Void) throws {
        let base = manager.temporaryDirectory.resolvingSymlinksInPath().appending(path: "Recents-\(UUID())")
        try manager.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: base) }
        try body(base, base.appending(path: "Local"))
    }

    private func vault(_ folder: URL) throws -> URL {
        try manager.createDirectory(at: folder.appending(path: ".folioweft"), withIntermediateDirectories: true)
        try Data().write(to: folder.appending(path: ".folioweft/disposable"))
        return try VaultWriteGate.verifiedRoot(folder)
    }

    @Test func lastFiveReopenInOrderAndSameNamedFoldersStayDistinct() throws {
        try withDirectory { base, local in
            let history = RecentVaults(directory: local)
            #expect(history.entries.isEmpty)
            let roots = try (1...6).map { try vault(base.appending(path: "\($0)/Vault")) }
            for root in roots { history.record(root) }
            let alias = base.appending(path: "Alias")
            try manager.createSymbolicLink(at: alias, withDestinationURL: roots[2])
            history.record(try VaultWriteGate.verifiedRoot(alias))
            let restored = RecentVaults(directory: local)
            #expect(restored.entries.map(\.path) == [2, 5, 4, 3, 1].map { roots[$0].path })
            #expect(restored.entries.allSatisfy { $0.name == "Vault" })
            #expect(Set(restored.entries.map(\.parent)).count == 5)
            let file = local.appending(path: "recent-vaults.json")
            let attributes = try manager.attributesOfItem(atPath: file.path)
            #expect(attributes[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test func aReplacedVaultRequiresExplicitSelection() throws {
        try withDirectory { base, local in
            let original = try vault(base.appending(path: "Vault"))
            let history = RecentVaults(directory: local)
            history.record(original)
            let first = try #require(history.entries.first)
            try manager.moveItem(at: original, to: base.appending(path: "Moved"))
            #expect(!first.matches(original))
            let replacement = try vault(original)
            #expect(!first.matches(replacement))
            history.record(replacement)
            #expect(history.entries.count == 1)
            #expect(history.entries.first?.matches(replacement) == true)
        }
    }

    @Test func forgettingOnlyChangesTheListAndUndoKeepsNewOpens() throws {
        try withDirectory { base, local in
            let first = try vault(base.appending(path: "First"))
            let second = try vault(base.appending(path: "Second"))
            let history = RecentVaults(directory: local)
            history.record(first)
            let before = history.entries
            history.remove(try #require(before.first))
            let another = RecentVaults(directory: local)
            #expect(another.entries.isEmpty)
            another.record(second)
            history.restore(before)
            #expect(history.entries.map(\.path) == [second.path, first.path])
            history.clear()
            #expect(!manager.fileExists(atPath: local.appending(path: "recent-vaults.json").path))
            #expect(try VaultWriteGate.verifiedRoot(first).path == first.path)
            #expect(try VaultWriteGate.verifiedRoot(second).path == second.path)
        }
    }

    @Test func corruptOrRedirectedHistoryDoesNotTouchUnrelatedFiles() throws {
        try withDirectory { base, local in
            let root = try vault(base.appending(path: "Vault"))
            let file = local.appending(path: "recent-vaults.json")
            try manager.createDirectory(at: local, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
            try WorkspaceStore.writePrivate("wrong format", to: file)
            let history = RecentVaults(directory: local)
            #expect(history.entries.isEmpty)
            history.record(root)
            #expect(history.entries.count == 1)
            let saved = base.appending(path: "Other")
            try manager.moveItem(at: local, to: saved)
            try manager.createSymbolicLink(at: local, withDestinationURL: saved)
            let original = try Data(contentsOf: file)
            #expect(RecentVaults(directory: local).entries.isEmpty)
            history.clear()
            #expect(history.warning != nil)
            #expect(try Data(contentsOf: file) == original)
        }
    }
}

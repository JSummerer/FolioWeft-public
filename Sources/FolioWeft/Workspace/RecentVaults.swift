import Darwin
import FolioWeftCore
import Foundation
import Observation

/// Keep just enough information to choose a folder without opening it.
/// A removable drive or network share is only contacted on an explicit open.
struct RecentVault: Codable, Identifiable, Equatable {
    let path: String
    let id: String
    let opened: Date

    var url: URL { URL(filePath: path, directoryHint: .isDirectory) }
    var name: String { url.lastPathComponent }
    var parent: String { (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath }

    /// A different directory or symlink at the old location needs a fresh
    /// choice in the picker before it can become a writable workspace.
    func matches(_ root: URL) -> Bool {
        root.path.utf8.elementsEqual(path.utf8) && VaultWriteGate.localIdentifier(root) == id
    }
}

@MainActor @Observable
final class RecentVaults {
    static let limit = 5
    private let file: URL
    private(set) var entries: [RecentVault] = []
    private(set) var warning: String?

    init(directory: URL = WorkspaceStore.directory) {
        file = directory.standardizedFileURL.appending(path: "recent-vaults.json")
        do {
            entries = try read()
        } catch {
            warning = "Couldn’t read recent vaults on this Mac."
        }
    }

    /// Called only after the new session is accepted, including any recovery
    /// or save decisions made while the target vault was loading.
    func record(_ root: URL) {
        guard !file.path.hasPrefix(root.path + "/"), let id = VaultWriteGate.localIdentifier(root) else { return }
        let newest = RecentVault(path: root.path, id: id, opened: Date())
        update { stored in
            let remaining = stored.filter { $0.id != id && $0.path != newest.path }
            return [newest] + remaining.prefix(Self.limit - 1)
        }
    }

    func remove(_ entry: RecentVault) {
        update { $0.filter { $0.id != entry.id } }
    }

    func clear() { update { _ in [] } }

    func restore(_ previous: [RecentVault]) {
        update { stored in
            // Never undo a more recent open in another copy of FolioWeft.
            if stored == entries { return previous }
            let missing = previous.filter { old in !stored.contains { $0.path == old.path } }
            return Array((stored + missing).prefix(Self.limit))
        }
    }

    private func read() throws -> [RecentVault] {
        guard file.isFileURL, file.resolvingSymlinksInPath().path == file.path else {
            throw WorkspaceStore.Failure.unavailable
        }
        let stored: [RecentVault]
        do {
            stored = try WorkspaceStore.readPrivate([RecentVault].self, from: file) ?? []
        } catch is DecodingError {
            // A damaged history must never prevent a fresh folder choice.
            return []
        }
        var seen = Set<String>()
        return Array(stored.filter {
            $0.path.hasPrefix("/") && !$0.path.contains("\0") && !$0.id.isEmpty && seen.insert($0.id).inserted
        }.prefix(Self.limit))
    }

    private func update(_ change: ([RecentVault]) -> [RecentVault]) {
        do {
            let fd = try WorkspaceStore.lockDirectory(file.deletingLastPathComponent(), files: [file.lastPathComponent])
            defer { close(fd) }
            let values = change(try read())
            if values.isEmpty {
                try WorkspaceStore.remove(file)
            } else {
                try WorkspaceStore.writePrivate(values, to: file)
            }
            entries = values
            warning = nil
        } catch {
            warning = "Couldn’t update recent vaults on this Mac."
        }
    }
}

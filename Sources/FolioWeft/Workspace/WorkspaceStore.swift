import Darwin
import FolioWeftCore
import Foundation

/// Local to one Mac and one vault directory. These files stay outside the
/// portable vault, its index or the model's evidence.
final class WorkspaceStore: Sendable {
    static let cleanupWarning = "Couldn’t remove the local recovery copy. It may still be on this Mac. Check the permissions in FolioWeft’s Application Support folder."

    static var directory: URL {
        URL.applicationSupportDirectory.appending(path: "FolioWeft/Workspaces", directoryHint: .isDirectory)
    }

    enum File: String, CaseIterable {
        case workspace = "workspace.json", drafts = "drafts.json", passages = "passages.json"
        case graph = "graph.json"
    }
    enum Failure: Error { case unavailable, inUse }

    private let root: URL
    private let folder: URL
    private let identifier: String
    private let descriptor: Int32

    init(root: URL, directory: URL) throws {
        self.root = try VaultWriteGate.verifiedRoot(root)
        guard let key = VaultWriteGate.localIdentifier(self.root) else { throw Failure.unavailable }
        identifier = key
        let local = directory.standardizedFileURL.appending(path: key, directoryHint: .isDirectory)
        guard !local.path.hasPrefix(self.root.path + "/"), local.path != self.root.path else { throw Failure.unavailable }
        folder = local
        descriptor = try Self.lockDirectory(local, files: File.allCases.map(\.rawValue))
    }

    deinit { close(descriptor) }

    // Per-vault recovery holds its lock for the session. Recent folders only
    // need the parent directory locked for one read-modify-write.
    static func lockDirectory(_ directory: URL, files: [String]) throws -> Int32 {
        var local = directory
        guard local.isFileURL, local.resolvingSymlinksInPath().path == local.path else { throw Failure.unavailable }
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(local.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        do {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
                throw Failure.unavailable
            }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.inUse }
            // A killed process may leave one unfinished replacement. The
            // previous complete file is authoritative until rename succeeds.
            for name in files {
                try remove(local.appending(path: name + ".tmp"))
            }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try local.setResourceValues(values)
        } catch {
            close(fd)
            throw error
        }
        return fd
    }

    private func checkedFile(_ file: File) throws -> URL {
        var current = stat(), opened = stat()
        guard VaultWriteGate.localIdentifier(root) == identifier,
              lstat(folder.path, &current) == 0, fstat(descriptor, &opened) == 0,
              current.st_ino == opened.st_ino, current.st_dev == opened.st_dev,
              current.st_mode & 0o077 == 0 else { throw Failure.unavailable }
        return folder.appending(path: file.rawValue)
    }

    func read<T: Decodable>(_ type: T.Type, from file: File) throws -> T? {
        try Self.readPrivate(type, from: checkedFile(file))
    }

    static func readPrivate<T: Decodable>(_ type: T.Type, from url: URL) throws -> T? {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid(),
              info.st_mode & 0o077 == 0 else { throw Failure.unavailable }
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    func write<T: Encodable>(_ value: T, to file: File) throws {
        try Self.writePrivate(value, to: checkedFile(file))
    }

    static func writePrivate<T: Encodable>(_ value: T, to url: URL) throws {
        let bytes = try JSONEncoder().encode(value)
        let scratch = url.appendingPathExtension("tmp")
        let fd = Darwin.open(scratch.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { try? remove(scratch) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: bytes)
        try file.close()
        guard rename(scratch.path, url.path) == 0 else { throw Failure.unavailable }
    }

    func removeDrafts() throws { try removePrivate(.drafts) }
    func removeGraph() throws { try removePrivate(.graph) }

    private func removePrivate(_ file: File) throws {
        let url = try checkedFile(file)
        try Self.remove(url.appendingPathExtension("tmp"))
        try Self.remove(url)
    }

    static func remove(_ url: URL) throws {
        guard unlink(url.path) == 0 || errno == ENOENT else { throw Failure.unavailable }
    }
}

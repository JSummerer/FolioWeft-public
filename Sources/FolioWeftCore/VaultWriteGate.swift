import Darwin
import Foundation

public enum VaultWriteGate {
    /// Local settings and recovery belong to this directory, even if a different
    /// vault later appears at the same path. Preserve the existing history key.
    package static func localIdentifier(_ root: URL) -> String? {
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        let value = "\(root.path)\n\(info.st_ino)\n\(info.st_birthtimespec.tv_sec).\(info.st_birthtimespec.tv_nsec)"
        return SourceObservation.digest(of: Data(value.utf8))
    }

    /// Opening a workspace can recover interrupted writes and publish an index.
    /// It requires the same marked development root as later app-initiated writes.
    public static func verifiedRoot(_ root: URL) throws -> URL {
        guard root.isFileURL else { throw VaultConventionError.missingDisposableMarker }
        let canonical = root.resolvingSymlinksInPath().standardizedFileURL
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard !isProtected(canonical, home: home) else { throw VaultConventionError.protectedVaultPath }
        let metadata = canonical.appendingPathComponent(".folioweft", isDirectory: true)
        let marker = metadata.appendingPathComponent("disposable", isDirectory: false)
        guard let directory = try? metadata.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              directory.isDirectory == true, directory.isSymbolicLink == false,
              let file = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              file.isRegularFile == true, file.isSymbolicLink == false else {
            throw VaultConventionError.missingDisposableMarker
        }
        return canonical
    }

    static func isProtected(_ canonical: URL, home: URL) -> Bool {
        let path = canonical.path.lowercased()
        let locations = ["Documents", "Desktop", "Library/Mobile Documents", "Library/CloudStorage/iCloudDrive"]
        return locations.contains { location in
            let restricted = home.appendingPathComponent(location).resolvingSymlinksInPath().standardizedFileURL
                .path.lowercased()
            return path == restricted || path.hasPrefix(restricted + "/")
        }
    }
}

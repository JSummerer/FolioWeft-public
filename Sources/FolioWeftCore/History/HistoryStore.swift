import CryptoKit
import Darwin
import Foundation
import GRDB

package enum HistoryLevel: Int, Codable, Sendable {
    case off, shown, candidates, passages

    package var includesCandidates: Bool { self == .candidates || self == .passages }
}

struct HistorySettings: Codable {
    let level: HistoryLevel
    let epoch: UUID
    let seed: Data

    init(level: HistoryLevel, seed: Data? = nil) {
        self.level = level
        self.epoch = UUID()
        self.seed = seed ?? SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    var key: HistoryKey { HistoryKey(seed) }
}

/// Independent of the owner's log, graph, model inputs and rebuildable vault SQLite file.
struct HistoryStore: Sendable {
    let file: URL
    private let root: URL
    private let rootID: String?
    let now: @Sendable () -> Date

    init(root: URL, directory: URL?, now: @escaping @Sendable () -> Date) {
        self.root = root
        let local = directory ?? URL.applicationSupportDirectory
            .appending(path: "FolioWeft/SuggestionHistory", directoryHint: .isDirectory)
        rootID = VaultWriteGate.localIdentifier(root)
        file = local.appendingPathComponent((rootID ?? "unavailable") + ".sqlite3")
        self.now = now
    }

    // A Finder replacement can keep a session and its absolute path alive.
    // Consent belongs to the original directory, even before the next launch.
    func checkRoot() throws {
        guard let rootID, VaultWriteGate.localIdentifier(root) == rootID else { throw EvidenceError.stale }
    }

    func open(create: Bool = false) throws -> DatabaseQueue? {
        try checkRoot()
        let manager = FileManager.default
        var folder = file.deletingLastPathComponent()
        if !create && !manager.fileExists(atPath: file.path) { return nil }
        let destination = folder.resolvingSymlinksInPath().standardizedFileURL.path
        let vault = root.standardizedFileURL.path
        guard destination == folder.standardizedFileURL.path, destination != vault,
              !destination.hasPrefix(vault + "/") else { throw EvidenceError.unavailable }
        if create {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            let fd = Darwin.open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            if fd >= 0 { close(fd) }
            else if errno != EEXIST { throw EvidenceError.unavailable }
        }
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw EvidenceError.unavailable }
        var configuration = Configuration()
        configuration.busyMode = .timeout(2)
        configuration.prepareDatabase { db in
            try db.execute(sql: "PRAGMA secure_delete = ON")
        }
        let queue = try DatabaseQueue(path: file.path, configuration: configuration)
        if create {
            try queue.write { db in
                try db.execute(sql: """
                    CREATE TABLE IF NOT EXISTS settings (id INTEGER PRIMARY KEY CHECK(id=1), value BLOB NOT NULL);
                    CREATE TABLE IF NOT EXISTS presentation (
                        seq INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL, created REAL NOT NULL,
                        tracked INTEGER NOT NULL, receipt BLOB NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS expiry ON presentation(created);
                    CREATE TABLE IF NOT EXISTS revision (key BLOB PRIMARY KEY, passages BLOB NOT NULL) WITHOUT ROWID;
                    CREATE TABLE IF NOT EXISTS period (
                        note BLOB NOT NULL, first INTEGER NOT NULL, last INTEGER,
                        revision BLOB REFERENCES revision(key) NOT NULL, PRIMARY KEY(note, first)
                    ) WITHOUT ROWID;
                    CREATE UNIQUE INDEX IF NOT EXISTS current_note ON period(note) WHERE last IS NULL;
                    """)
            }
        }
        return queue
    }

    static func settings(_ db: Database) throws -> HistorySettings? {
        try Data.fetchOne(db, sql: "SELECT value FROM settings WHERE id=1").map {
            try JSONDecoder().decode(HistorySettings.self, from: $0)
        }
    }

    func configure(_ level: HistoryLevel, clear: Bool = false) throws {
        guard let queue = try open(create: level != .off) else { return }
        try queue.write { db in
            if clear {
                try db.execute(sql: "DELETE FROM presentation; DELETE FROM period; DELETE FROM revision; DELETE FROM settings")
            } else {
                try expire(db)
                let updated = try HistorySettings(level: level, seed: Self.settings(db)?.seed)
                try db.execute(sql: "INSERT OR REPLACE INTO settings VALUES (1, ?)",
                               arguments: [try JSONEncoder().encode(updated)])
            }
            try checkRoot()
        }
    }

    /// Keep a revision while at least one retained search refers to it.
    func expire(_ db: Database) throws {
        let cutoff = now().addingTimeInterval(-90 * 86_400).timeIntervalSince1970
        try db.execute(sql: "DELETE FROM presentation WHERE created < ?", arguments: [cutoff])
        if db.changesCount > 0 {
            try db.execute(sql: """
                DELETE FROM period WHERE NOT EXISTS (
                    SELECT 1 FROM presentation WHERE tracked AND seq >= period.first
                    AND (period.last IS NULL OR seq <= period.last)
                );
                DELETE FROM revision WHERE key NOT IN (SELECT revision FROM period);
                """)
        }
    }
}

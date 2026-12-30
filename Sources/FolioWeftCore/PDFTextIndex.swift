import Foundation
import GRDB
import PDFKit

/// Extraction runs off the workspace actor and never shares the reader's
/// mutable PDFDocument. A textless page keeps its physical page number.
package protocol PDFTextExtractor: Sendable {
    func extract(_ bytes: Data) throws -> PDFPageText
}

package struct PDFPageText: Sendable {
    let count: Int
    let pages: [(number: Int, words: String)]
    let problem: String?
}

package struct PDFKitTextExtractor: PDFTextExtractor {
    package init() {}

    package func extract(_ bytes: Data) throws -> PDFPageText {
        guard let document = PDFDocument(data: bytes), !document.isLocked, document.pageCount > 0 else {
            return PDFPageText(count: 0, pages: [], problem: "Unreadable or locked PDF")
        }
        guard document.allowsCopying else {
            return PDFPageText(count: document.pageCount, pages: [], problem: "Copying is restricted")
        }
        var result: [(Int, String)] = []
        for i in 0..<document.pageCount {
            try Task.checkCancellation()
            let text = autoreleasepool { document.page(at: i)?.string }
            if let text, text.contains(where: { !$0.isWhitespace }) {
                result.append((i + 1, text.precomposedStringWithCanonicalMapping))
            }
        }
        return PDFPageText(count: document.pageCount, pages: result,
                           problem: result.isEmpty ? "No selectable text" : nil)
    }
}

/// A second publication phase of the same immutable index. Content is
/// extracted once per SHA-256, including when two paths share identical bytes.
enum PDFTextIndex {
    /// One opaque local checkpoint for a complete publication. A digest
    /// stored in the vault itself would let an imported index vouch for
    /// its own contents. Use the same inode and high-resolution change
    /// stamps as a warm refresh. No paths or extracted pages go in settings.
    /// Bump this identifier for any schema or extraction change.
    static func checkpoint(_ database: VaultTransaction.FileStamp, _ inventory: VaultTransaction.Inventory) -> String? {
        guard !inventory.sources.isEmpty, database.supportsReuse else { return nil }
        func key(_ stamp: VaultTransaction.FileStamp) -> String {
            "\(stamp.device):\(stamp.inode):\(stamp.size):\(stamp.seconds):\(stamp.nanos)"
        }
        var bytes = Data("source-use-3\0\(ProcessInfo.processInfo.operatingSystemVersionString)\0\(key(database))".utf8)
        for path in inventory.sources {
            guard let stamp = inventory.sourceStamps[path], stamp.supportsReuse else { return nil }
            bytes.append(contentsOf: "\0\(path.value)\0\(key(stamp))".utf8)
        }
        return SourceObservation.digest(of: bytes)
    }

    struct Prepared {
        let path: VaultPath
        let stamp: VaultTransaction.FileStamp
        let digest: String
        let text: PDFPageText?
    }

    static func createSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE pdf_text (
                digest TEXT PRIMARY KEY, page_count INTEGER NOT NULL, searchable INTEGER NOT NULL, problem TEXT
            ) WITHOUT ROWID;
            CREATE TABLE pdf_file (
                path TEXT PRIMARY KEY, digest TEXT NOT NULL REFERENCES pdf_text(digest)
            ) WITHOUT ROWID;
            CREATE INDEX pdf_digest ON pdf_file(digest);
            CREATE TABLE pdf_page (
                id INTEGER PRIMARY KEY, digest TEXT NOT NULL REFERENCES pdf_text(digest),
                number INTEGER NOT NULL, UNIQUE(digest, number)
            );
            CREATE VIRTUAL TABLE pdf_fts USING fts5(words);
            """)
    }

    static func invalidate(_ paths: [VaultPath], in db: Database) throws {
        for path in paths {
            guard let digest = try String.fetchOne(db, sql: "SELECT digest FROM pdf_file WHERE path = ?",
                                                   arguments: [path.value]) else { continue }
            try db.execute(sql: "DELETE FROM pdf_file WHERE path = ?", arguments: [path.value])
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM pdf_file WHERE digest = ?)",
                                    arguments: [digest]) == false else { continue }
            try db.execute(sql: "DELETE FROM pdf_fts WHERE rowid IN (SELECT id FROM pdf_page WHERE digest = ?)",
                           arguments: [digest])
            try db.execute(sql: "DELETE FROM pdf_page WHERE digest = ?", arguments: [digest])
            try db.execute(sql: "DELETE FROM pdf_text WHERE digest = ?", arguments: [digest])
        }
    }

    static func prepare(_ paths: [(VaultPath, VaultTransaction.FileStamp)], in storage: VaultTransaction,
                        index: VaultIndex, extractor: any PDFTextExtractor) throws -> [Prepared] {
        var known = try index.readSnapshot { try Set(String.fetchAll($0, sql: "SELECT digest FROM pdf_text")) }
        var result: [Prepared] = []
        var size = 0
        for (path, stamp) in paths {
            try Task.checkCancellation()
            let item = try autoreleasepool { () throws -> Prepared in
                guard try storage.fileStamp(at: path) == stamp, let bytes = try storage.read(path),
                      try storage.fileStamp(at: path) == stamp else {
                    throw EvidenceError.stale
                }
                let digest = SourceObservation.digest(of: bytes)
                let text = try known.insert(digest).inserted ? extractor.extract(bytes) : nil
                return Prepared(path: path, stamp: stamp, digest: digest, text: text)
            }
            result.append(item)
            size += item.text?.pages.reduce(0) { $0 + $1.words.utf8.count } ?? 0
            // Do not keep a vault's worth of extracted text in memory.
            if size >= 8 * 1024 * 1024 { break }
        }
        return result
    }

    static func write(_ prepared: [Prepared], to scratch: URL) throws {
        let queue = try DatabaseQueue(path: scratch.path)
        try queue.write { db in
            let page = try db.makeStatement(sql: "INSERT INTO pdf_page(digest, number) VALUES (?, ?)")
            let words = try db.makeStatement(sql: "INSERT INTO pdf_fts(rowid, words) VALUES (?, ?)")
            for item in prepared {
                try Task.checkCancellation()
                if let text = item.text {
                    try db.execute(sql: "INSERT INTO pdf_text(digest, page_count, searchable, problem) VALUES (?, ?, ?, ?)",
                                   arguments: [item.digest, text.count, text.pages.count, text.problem])
                    for (number, value) in text.pages {
                        try Task.checkCancellation()
                        try page.execute(arguments: [item.digest, number])
                        try words.execute(arguments: [db.lastInsertedRowID, value])
                    }
                }
                try db.execute(sql: "INSERT INTO pdf_file(path, digest) VALUES (?, ?)",
                               arguments: [item.path.value, item.digest])
            }
        }
        try queue.close()
    }
}

extension VaultIndex {
    package struct PDFCoverage: Sendable, Equatable {
        package let pages: Int
        package let searchable: Int
        package let problem: String?
    }

    package func pdfCoverage(for source: VaultPath) throws -> PDFCoverage? {
        try readSnapshot { db in
            let path = try Self.indexedPath(source, in: db)
            guard let row = try Row.fetchOne(db, sql: """
                SELECT page_count, searchable, problem FROM pdf_file JOIN pdf_text USING(digest)
                 WHERE path = ?
                """, arguments: [path.value]) else { return nil }
            return try PDFCoverage(pages: row.decode(forColumn: "page_count"),
                                   searchable: row.decode(forColumn: "searchable"),
                                   problem: row.decode(forColumn: "problem"))
        }
    }
}

import CryptoKit
import Foundation

public struct SourceObservation: Equatable, Sendable {
    public let path: VaultPath
    public let sha256: String

    public init(path: VaultPath, bytes: Data) {
        self.path = path
        self.sha256 = Self.digest(of: bytes)
    }

    init(path: VaultPath, sha256: String) {
        self.path = path
        self.sha256 = sha256
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    static func digest(of bytes: Data) -> String {
        let digest = SHA256.hash(data: bytes)
        var hex = [UInt8]()
        hex.reserveCapacity(SHA256.Digest.byteCount * 2)
        for byte in digest {
            hex.append(hexDigits[Int(byte >> 4)])
            hex.append(hexDigits[Int(byte & 0x0f)])
        }
        return String(decoding: hex, as: UTF8.self)
    }
}

public struct SourceRecord: Codable, Equatable, Sendable {
    public let id: UUID
    public let path: VaultPath
    public let sha256: String

    public init(id: UUID, observation: SourceObservation) {
        self.id = id
        self.path = observation.path
        self.sha256 = observation.sha256
    }
}

public struct SourceQuestion: Codable, Equatable, Sendable {
    public let source: SourceRecord
    public let matchingPaths: [VaultPath]
}

public struct SourceCatalog: Codable, Equatable, Sendable {
    package static func read(from files: VaultTransaction) throws -> SourceCatalog {
        guard let bytes = try files.read(VaultPath(".folioweft/sources.json")!) else { return try SourceCatalog() }
        return try JSONDecoder().decode(SourceCatalog.self, from: bytes)
    }

    public enum Resolution: Equatable, Sendable {
        case atRecordedPath(SourceRecord)
        case renamed(SourceRecord)
        case needsChoice(SourceQuestion)
    }

    public let sources: [SourceRecord]
    // Keep this out of SourceRecord, which is also embedded in capture receipts and repair questions.
    private let previousSHA256ByID: [String: [String]]

    /// Oldest first, one fingerprint per observed change. The same bytes can return later.
    /// These observations cannot date a link or establish that a new edition was published.
    public func previousSHA256(for sourceID: UUID) -> [String] {
        previousSHA256ByID[sourceID.uuidString] ?? []
    }

    public init(sources: [SourceRecord] = []) throws {
        try self.init(sources: sources, history: [:])
    }

    private init(sources: [SourceRecord], history: [String: [String]]) throws {
        func validDigest(_ value: String) -> Bool {
            value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        let ids = Set(sources.map { $0.id.uuidString })
        guard ids.count == sources.count, ids.isSuperset(of: history.keys),
              Set(sources.map(\.path)).count == sources.count else { throw VaultConventionError.invalidSourceCatalog }
        for source in sources {
            guard !source.path.isMetadata, source.path.name.lowercased().hasSuffix(".pdf"),
                  validDigest(source.sha256) else { throw VaultConventionError.invalidSourceCatalog }
            var next = source.sha256
            for prior in (history[source.id.uuidString] ?? []).reversed() {
                guard validDigest(prior), prior != next else { throw VaultConventionError.invalidSourceCatalog }
                next = prior
            }
        }
        self.sources = sources
        previousSHA256ByID = history
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            sources: container.decode([SourceRecord].self, forKey: .sources),
            history: container.decodeIfPresent([String: [String]].self, forKey: .previousSHA256ByID) ?? [:]
        )
    }

    /// Persist the old fingerprint in the same transaction that replaces it.
    func encodedUpdating(_ records: [SourceRecord]) throws -> Data {
        let prior = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.sha256) })
        var history = previousSHA256ByID
        for record in records {
            if let digest = prior[record.id], digest != record.sha256 {
                history[record.id.uuidString, default: []].append(digest)
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(SourceCatalog(sources: records, history: history)) + Data([10])
    }

    /// Each entry is resolved against the same set of currently present PDFs.
    public func resolutions(in observations: [SourceObservation]) -> [Resolution] {
        let current = Dictionary(observations.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let byHash = Dictionary(grouping: current.values, by: \.sha256)
        let missing = Dictionary(grouping: sources.filter { current[$0.path] == nil }, by: \.sha256)
        let registeredPaths = Set(sources.map(\.path))

        return sources.map { source in
            if let atPath = current[source.path] {
                return .atRecordedPath(SourceRecord(id: source.id, observation: atPath))
            }
            let matches = byHash[source.sha256] ?? []
            if matches.count == 1, missing[source.sha256]?.count == 1,
               let match = matches.first, !registeredPaths.contains(match.path) {
                return .renamed(SourceRecord(id: source.id, observation: match))
            }
            return .needsChoice(.init(source: source, matchingPaths: matches.map(\.path).sorted()))
        }
    }
}

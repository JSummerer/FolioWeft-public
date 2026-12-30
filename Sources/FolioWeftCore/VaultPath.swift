import Foundation

/// A portable path relative to the vault, without traversal components.
public struct VaultPath: Hashable, Codable, Comparable, Sendable, CustomStringConvertible {
    public let value: String
    private static let controls = CharacterSet.controlCharacters

    public init?(_ value: String) {
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".."
                && !$0.contains("\\") && !$0.unicodeScalars.contains(where: Self.controls.contains)
        }) else { return nil }
        self.value = value
    }

    public var description: String { value }
    public var name: String {
        guard let separator = value.range(of: "/", options: .backwards) else { return value }
        return String(value[separator.upperBound...])
    }

    public var parent: VaultPath? {
        guard let separator = value.range(of: "/", options: .backwards) else { return nil }
        return VaultPath(String(value[..<separator.lowerBound]))
    }

    public var isMetadata: Bool { value.split(separator: "/").first?.lowercased() == ".folioweft" }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        guard let path = Self(value) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid vault path")
        }
        self = path
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    public func relativeLink(from note: VaultPath, fragment: String? = nil) -> String {
        let source = note.folderComponents
        let target = value.components(separatedBy: "/")
        let common = zip(source, target.dropLast()).prefix(while: { $0.0 == $0.1 }).count
        let parts = Array(repeating: "..", count: source.count - common) + Array(target.dropFirst(common))
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let path = parts.map { $0.addingPercentEncoding(withAllowedCharacters: allowed)! }.joined(separator: "/")
        return path + (fragment.map { "#" + $0 } ?? "")
    }

    static func resolveLink(_ destination: String, from note: VaultPath) -> (path: VaultPath, fragment: String?)? {
        let parts = destination.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let rawPath = parts.first else { return nil }
        let fragment = parts.count == 2 ? String(parts[1]) : nil
        if rawPath.isEmpty { return fragment == nil ? nil : (note, fragment) }
        guard !rawPath.hasPrefix("/"), !rawPath.contains("?"),
              rawPath.split(separator: "/", maxSplits: 1).first?.contains(":") != true else { return nil }

        var resolved = note.folderComponents
        for component in rawPath.split(separator: "/", omittingEmptySubsequences: false) {
            guard let part = component.removingPercentEncoding else { return nil }
            switch part {
            case ".": continue
            case "..":
                guard !resolved.isEmpty else { return nil }
                resolved.removeLast()
            default:
                guard VaultPath(part) != nil, !part.contains("/") else { return nil }
                resolved.append(part)
            }
        }

        guard let path = VaultPath(resolved.joined(separator: "/")), !path.isMetadata else { return nil }
        return (path, fragment)
    }

    private var folderComponents: [String] {
        Array(value.components(separatedBy: "/").dropLast())
    }
}

public enum VaultConventionError: LocalizedError, Equatable {
    case invalidUTF8(VaultPath)
    case invalidPassage
    case invalidSourceCatalog
    case invalidActivityLog
    case conflictingActivityID
    case missingDisposableMarker
    case protectedVaultPath
    case occupiedDestination(VaultPath)
    case noteMovedAgain

    public var errorDescription: String? {
        switch self {
        case .invalidPassage: "A passage needs a PDF page and a reason on one line."
        case .occupiedDestination(let path): "“\(path.value)” already exists."
        case .noteMovedAgain: "The note has already moved again."
        default: nil
        }
    }
}

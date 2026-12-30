import Foundation

/// The editor, index and move planner agree on one inventory. A literal .pdf
/// suffix always names a PDF, even if a note happens to end in .pdf.md.
struct NoteRelationshipResolver {
    struct Reference {
        let kind: IndexedEdge.Kind
        let origin: IndexedEdge.Origin
        let target: VaultPath?
        let destination: String
        let fragment: String?
        let ambiguous: Bool
        let page: Int?
        let markupRange: Range<String.Index>?

        /// The dependency survives even if no target currently exists. A trailing
        /// "." or ".." in a relative wikilink can change the effective filename.
        func lookupName(from source: VaultPath) -> String? {
            if let target { return target.name }
            if origin == .wikilink, NoteRelationshipResolver.isRelativeWikiDestination(destination) {
                return NoteRelationshipResolver.resolveRelativeWikiPath(destination, from: source)?.name
            }
            return VaultPath(destination)?.name
        }
    }

    enum Match: Equatable {
        case unique(VaultPath)
        case ambiguous

        var target: VaultPath? {
            if case .unique(let target) = self { return target }
            return nil
        }
    }

    private let paths: Set<VaultPath>
    private let basenames: [String: Match]
    private let pdfBasenames: [String: Match]
    private let pathStems: [String: Match]

    init(notePaths: Set<VaultPath>) {
        paths = notePaths.filter { !$0.isMetadata && (Self.hasMarkdownExtension($0.value) || Self.isPDF($0.value)) }
        var basenames: [String: Match] = [:]
        var pdfBasenames: [String: Match] = [:]
        var pathStems: [String: Match] = [:]
        for path in paths {
            if Self.isPDF(path.value) {
                Self.record(path, as: path.name, in: &pdfBasenames)
                continue
            }
            Self.record(path, as: path.name, in: &basenames)
            let basename = String(path.name.dropLast(3))
            if !Self.hasMarkdownExtension(basename) {
                Self.record(path, as: basename, in: &basenames)
            }
            Self.record(path, as: String(path.value.dropLast(3)), in: &pathStems)
        }
        self.basenames = basenames
        self.pdfBasenames = pdfBasenames
        self.pathStems = pathStems
    }

    func references(in note: NoteDocument) -> [Reference] {
        note.wikilinks.map { link in
            let match = wikiTarget(link.destination, from: note.path)
            let page = match?.target.flatMap { link.link(to: $0, in: note.markdown).pdfPage }
            return Reference(
                kind: page == nil ? .ordinary : .citation, origin: .wikilink, target: match?.target,
                destination: link.destination, fragment: link.fragment, ambiguous: match == .ambiguous,
                page: page, markupRange: link.markupRange
            )
        } + note.reasoningSpans.map { span in
            Reference(
                kind: span.kind == .supports ? .supports : .contradicts, origin: .frontMatter,
                target: reasoningTarget(span.destination), destination: span.destination,
                fragment: nil, ambiguous: false, page: nil, markupRange: nil
            )
        }
    }

    func wikiTarget(_ destination: String, from source: VaultPath) -> Match? {
        if destination.isEmpty { return canonicalPath(source).map(Match.unique) }
        if !destination.contains("/") {
            return Self.isPDF(destination) ? pdfBasenames[destination] : basenames[destination]
        }

        let path: VaultPath?
        if Self.isRelativeWikiDestination(destination) {
            path = Self.resolveRelativeWikiPath(destination, from: source)
        } else {
            path = VaultPath(destination)
        }
        guard let path, !path.isMetadata else { return nil }
        if Self.hasMarkdownExtension(path.value) || Self.isPDF(path.value) {
            return canonicalPath(path).map(Match.unique)
        }
        return pathStems[path.value]
    }

    func reasoningTarget(_ destination: String) -> VaultPath? {
        guard Self.hasMarkdownExtension(destination) else { return nil }
        return VaultPath(destination).flatMap(canonicalPath)
    }

    static func isPDF(_ path: String) -> Bool {
        path.suffix(4).lowercased() == ".pdf"
    }

    static func hasMarkdownExtension(_ path: String) -> Bool {
        path.suffix(3).lowercased() == ".md"
    }

    static func isRelativeWikiDestination(_ destination: String) -> Bool {
        destination.hasPrefix("./") || destination.hasPrefix("../")
    }

    private func canonicalPath(_ path: VaultPath) -> VaultPath? {
        paths.firstIndex(of: path).map { paths[$0] }
    }

    static func resolveRelativeWikiPath(_ destination: String, from source: VaultPath) -> VaultPath? {
        var components = source.value.split(separator: "/").dropLast()
        for part in destination.split(separator: "/", omittingEmptySubsequences: false) {
            switch part {
            case "": return nil
            case ".": continue
            case "..":
                guard !components.isEmpty else { return nil }
                components.removeLast()
            default: components.append(part)
            }
        }
        return VaultPath(components.joined(separator: "/"))
    }

    private static func record(_ path: VaultPath, as key: String, in lookup: inout [String: Match]) {
        lookup[key] = lookup[key] == nil ? .unique(path) : .ambiguous
    }
}

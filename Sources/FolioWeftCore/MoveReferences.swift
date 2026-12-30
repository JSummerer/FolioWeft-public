import Foundation

/// A move warning locates the problem without reproducing the owner's prose.
public struct ReferenceRisk: Equatable, Sendable {
    public let path: VaultPath
    public let line: Int
    public let kind: String
}

/// These are warning candidates only. They never create edges or edits.
private struct MoveReference {
    let start: String.Index
    let kind: String
    let destination: String
    let isWiki: Bool

    func address(from path: VaultPath) -> VaultPath? {
        if isWiki {
            if NoteRelationshipResolver.isRelativeWikiDestination(destination) {
                return NoteRelationshipResolver.resolveRelativeWikiPath(destination, from: path)
            }
            return VaultPath(destination)
        }
        if destination.hasPrefix("/") {
            return VaultPath.resolveLink(String(destination.dropFirst()), from: VaultPath("Root.md")!)?.path
        }
        return VaultPath.resolveLink(destination, from: path)?.path
    }

    static let wiki = try! NSRegularExpression(pattern: #"!?\[\[([^\[\]\r\n]+)\]\]"#)
    static let definition = try! NSRegularExpression(pattern: #"\[[^\[\]]+\]:[ \t]*(?:<([^>]+)>|(\S+))"#)
    static let html = try! NSRegularExpression(
        pattern: #"<[a-z][^>]*?\s(?:href|src|data)\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))"#,
        options: .caseInsensitive
    )
    // A handwritten destination may contain spaces or parentheses outside <...>.
    static let inline = try! NSRegularExpression(
        pattern: #"\[[^\[\]]*\]\(([^\[\]<>]+?\.(?:md|pdf)(?:#[^\s)]*)?)\)"#, options: .caseInsensitive
    )
    // Any address behind a bracket, even inside another link. Far too broad to stop a move.
    static let address = try! NSRegularExpression(
        pattern: #"\](?=\([ \t]*<?([^<>\r\n]{1,1024}?\.(?:md|pdf))[\s)>#?])"#, options: .caseInsensitive
    )
}

extension NoteDocument {
    /// Include potential inbound links in the index's selective move scan.
    /// The actual decision always uses the current bytes and complete inventory.
    var moveReferenceNames: Set<String> {
        Set(moveReferences.compactMap { $0.address(from: path).map { VaultIndexSnapshot.nameKey($0.name) } })
    }

    var unsupportedMarkdownTargets: Set<VaultPath> {
        Set(moveReferences.compactMap { $0.isWiki ? nil : $0.address(from: path) })
    }

    /// The Markdown projection has no reliable end range for an HTML link's label.
    var hasHTMLNoteReference: Bool {
        body.contains("<") && moveReferences.contains { reference in
            guard reference.kind == "HTML link", reference.start >= body.startIndex,
                  let target = reference.address(from: path) else { return false }
            return NoteRelationshipResolver.hasMarkdownExtension(target.name)
        }
    }

    /// Embeds, definitions and other unhandled markup remain in prose.
    /// Check for sensitive destinations without treating these as links
    /// FolioWeft knows how to navigate or rewrite.
    var possibleProseReferences: (paths: [VaultPath], wiki: [String]) {
        let bodyReferences = moveReferences.filter { $0.start >= body.startIndex }
        // Holding back one label too many does no harm here, so look everywhere, even inside other links.
        func destinations(_ pattern: NSRegularExpression) -> [String] {
            pattern.matches(in: markdown, range: NSRange(body.startIndex..., in: markdown)).compactMap { match in
                Range(match.range(at: 1), in: markdown).map { String(markdown[$0]) }
            }
        }
        let addresses: [VaultPath] = body.contains("](") ? destinations(MoveReference.address).compactMap { text in
            let address = text.replacingOccurrences(of: #"\\([!-/:-@\[-`{-~])"#, with: "$1", options: .regularExpression)
            return MoveReference(start: body.startIndex, kind: "", destination: address, isWiki: false).address(from: path)
        } : []
        let names: [String] = body.contains("[[") ? destinations(MoveReference.wiki).map { text in
            text.prefix { $0 != "#" && $0 != "|" }.trimmingCharacters(in: CharacterSet(charactersIn: "\\ "))
        } : []
        return (bodyReferences.compactMap { $0.isWiki ? nil : $0.address(from: path) } + addresses,
                bodyReferences.compactMap { $0.isWiki ? $0.destination : nil } + names)
    }

    func referencesAtRisk(
        afterMovingTo relocated: VaultPath, prior: NoteRelationshipResolver, after: NoteRelationshipResolver,
        moves: [VaultPath: VaultPath], markdownTargets: [VaultPath: VaultPath]
    ) -> [ReferenceRisk] {
        var risks = [ReferenceRisk]()
        func warn(at offset: String.Index, _ kind: String) {
            let line = 1 + markdown[..<offset].lazy.filter(\.isNewline).count
            risks.append(.init(path: path, line: line, kind: kind))
        }
        // A bare name can silently switch from two possible files to the
        // remaining one. Only the owner can tell which file they meant.
        for link in wikilinks where prior.wikiTarget(link.destination, from: path) == .ambiguous {
            if after.wikiTarget(link.destination, from: relocated)?.target != nil {
                warn(at: link.markupRange.lowerBound, "ambiguous wikilink")
            }
        }
        for reference in moveReferences {
            if reference.isWiki {
                let old = prior.wikiTarget(reference.destination, from: path)
                let new = after.wikiTarget(reference.destination, from: relocated)
                if let target = old?.target {
                    if new?.target != (moves[target] ?? target) { warn(at: reference.start, reference.kind) }
                } else if old == .ambiguous && new?.target != nil {
                    warn(at: reference.start, "ambiguous \(reference.kind)")
                } else if NoteRelationshipResolver.isRelativeWikiDestination(reference.destination),
                          reference.address(from: path) != reference.address(from: relocated) {
                    // Relative embeds can point outside the note/PDF inventory.
                    warn(at: reference.start, reference.kind)
                }
            } else if let target = reference.address(from: path),
                      reference.address(from: relocated) != (markdownTargets[target] ?? target) {
                warn(at: reference.start, reference.kind)
            }
        }
        return risks
    }

    private var moveReferences: [MoveReference] {
        var result = [MoveReference]()
        func scan(_ line: Substring, header: Bool, skipping protected: IndexSet) {
            let range = NSRange(line.startIndex..<line.endIndex, in: markdown)
            func collect(_ pattern: NSRegularExpression, kind: String, wiki: Bool = false) {
                for match in pattern.matches(in: markdown, range: range) {
                    guard !protected.contains(match.range.location),
                          let start = Range(match.range, in: markdown)?.lowerBound,
                          !WikiLinkSpan.escaped(start, in: markdown),
                          let group = (1..<match.numberOfRanges).first(where: { match.range(at: $0).location != NSNotFound }),
                          let capture = Range(match.range(at: group), in: markdown) else { continue }
                    var destination = markdown[capture]
                    var description = kind
                    if wiki {
                        if !header, markdown[start] == "!" { description = "embed" }
                        destination = destination.prefix { $0 != "#" && $0 != "|" }
                        if destination.last == "\\" { destination = destination.dropLast() }
                    }
                    let value = destination.trimmingCharacters(in: .whitespaces)
                    guard !value.isEmpty else { continue }
                    result.append(.init(start: start, kind: description, destination: value, isWiki: wiki))
                }
            }
            if line.contains("[[") { collect(MoveReference.wiki, kind: header ? "property link" : "table link", wiki: true) }
            if line.contains("](") { collect(MoveReference.inline, kind: "inline link") }
            if line.contains("]:") { collect(MoveReference.definition, kind: "reference definition") }
            if line.contains("<") { collect(MoveReference.html, kind: "HTML link") }
        }
        if let header = frontMatter, header.contains("[") || header.contains("<") {
            for line in header.split(whereSeparator: \.isNewline) where line.drop(while: \.isWhitespace).first != "#" {
                scan(line, header: true, skipping: [])
            }
        }
        guard body.contains("![[") || body.contains(#"\|"#) || body.contains("](")
            || body.contains("]:") || body.contains("<") else { return result }
        var protected = IndexSet()
        for link in editorLinks {
            // The text can hold an address of its own, such as a thumbnail.
            protected.insert(integersIn: link.markup.location..<NSMaxRange(link.markup))
            protected.remove(integersIn: link.label.location..<NSMaxRange(link.label))
            // An address from the vault's root is a link, but no repair rewrites it.
            guard let start = Range(link.markup, in: markdown)?.lowerBound,
                  let destination = Range(link.destination, in: markdown).map({ markdown[$0] }), destination.hasPrefix("/") else { continue }
            result.append(.init(start: start, kind: "inline link", destination: String(destination), isWiki: false))
        }
        for range in editorWikiLinks + editorMultilineCode {
            protected.insert(integersIn: range.location..<NSMaxRange(range))
        }
        visitLinkableLines { range in
            let line = markdown[range]
            guard line.contains("[") || line.contains("<") else { return }
            if line.contains("`") {
                for code in WikiLinkSpan.codeSpans(in: markdown, paragraph: NSRange(range, in: markdown)) {
                    protected.insert(integersIn: code.location..<NSMaxRange(code))
                }
            }
            scan(line, header: false, skipping: protected)
        }
        return result
    }
}

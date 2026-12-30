import Foundation
import PDFKit

/// Local receipt only. Offsets refer to PDFKit's UTF-16 page text. Keep a
/// bounded window on either side to distinguish repeated quotations after edits.
public struct QuoteLocation: Codable, Equatable, Sendable {
    let page: Int
    let range: NSRange
    let before: String
    let after: String

    private init?(page: Int, range: NSRange, text: String) {
        let count = text.utf16.count
        guard page > 0, range.location >= 0, range.location < count, range.length > 0,
              range.length <= count - range.location, let indices = Range(range, in: text) else { return nil }
        self.page = page
        self.range = range
        before = String(text.unicodeScalars[..<indices.lowerBound].suffix(36))
        after = String(text.unicodeScalars[indices.upperBound...].prefix(36))
    }

    static func capture(in bytes: Data, page: Int, quote: String, preferred: NSRange?) -> Self? {
        guard !quote.allSatisfy(\.isWhitespace), page > 0,
              let pdf = PDFDocument(data: bytes), !pdf.isLocked, pdf.allowsCopying, page <= pdf.pageCount,
              let text = pdf.page(at: page - 1)?.string else { return nil }
        return capture(in: text, page: page, quote: quote, preferred: preferred)
    }

    static func capture(in text: String, page: Int, quote: String, preferred: NSRange?) -> Self? {
        guard !quote.isEmpty else { return nil }
        if let preferred, let candidate = Self(page: page, range: preferred, text: text),
           (text as NSString).substring(with: preferred).utf8.elementsEqual(quote.utf8) { return candidate }
        let result = locate(in: text, page: page, quote: quote, recorded: nil, sameEdition: false)
        return result.range.flatMap { Self(page: page, range: $0, text: text) }
    }

    /// Markdown collapses CRLF to one line break. Search the same text but
    /// always return the offsets of the original PDFKit page for highlighting.
    private struct Lines {
        let text: NSString
        let offsets: [Int]

        init(_ value: String) {
            guard value.unicodeScalars.contains(where: { $0 != "\n" && CharacterSet.newlines.contains($0) }) else {
                text = value as NSString
                offsets = []
                return
            }
            var positions = [0]
            var normalized = ""
            var position = 0
            for character in value {
                let width = character.utf16.count
                if character.isNewline {
                    normalized.append("\n")
                    position += width
                    positions.append(position)
                } else {
                    normalized.append(character)
                    for _ in 0..<width {
                        position += 1
                        positions.append(position)
                    }
                }
            }
            text = normalized as NSString
            offsets = positions
        }

        func original(_ range: NSRange) -> NSRange {
            guard !offsets.isEmpty else { return range }
            let start = offsets[range.location]
            return NSRange(location: start, length: offsets[NSMaxRange(range)] - start)
        }
    }

    /// The original offset is authoritative only for the original bytes and
    /// matching context. A changed PDF must disambiguate by text on this page.
    static func locate(in text: String, page: Int, quote: String, recorded: Self?, sameEdition: Bool)
        -> (match: QuoteEvidence.Match, range: NSRange?) {
        guard !quote.isEmpty, !text.isEmpty else { return (.unavailable, nil) }
        let body = text as NSString
        if let recorded, sameEdition, let candidate = Self(page: page, range: recorded.range, text: text),
           candidate == recorded {
            // Markdown stores line breaks as LF, including PDFKit CR or CRLF.
            let selected = body.substring(with: recorded.range)
            let normalized = selected.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                .joined(separator: "\n")
            if normalized.utf8.elementsEqual(quote.utf8) { return (.located, recorded.range) }
        }

        let normalized = Lines(text)
        let phrase = Lines(quote).text as String
        var first: NSRange?
        var multiple = false
        var contextual: NSRange?
        var start = 0
        while start < normalized.text.length {
            let found = normalized.text.range(of: phrase, options: .literal,
                                             range: NSRange(location: start, length: normalized.text.length - start))
            guard found.location != NSNotFound else { break }
            let hit = normalized.original(found)
            // Advance just one unit so overlaps, e.g. "aa" in "aaa", count too.
            start = found.location + 1
            guard let candidate = Self(page: page, range: hit, text: text) else { continue }
            if first == nil { first = hit } else { multiple = true }
            guard let recorded else {
                if multiple { return (.ambiguous, nil) }
                continue
            }
            if candidate.before.utf8.elementsEqual(recorded.before.utf8),
               candidate.after.utf8.elementsEqual(recorded.after.utf8) {
                guard contextual == nil else { return (.ambiguous, nil) }
                contextual = hit
            }
        }
        if let contextual { return (.located, contextual) }
        guard let first else { return (.missing, nil) }
        if multiple { return (.ambiguous, nil) }
        return (recorded == nil ? .textOnly : .nearbyTextChanged, first)
    }
}

/// Byte identity and text location answer different questions. An annotation
/// can change the former while leaving the exact words and their context intact.
public struct QuoteEvidence: Codable, Equatable, Sendable {
    public enum Edition: String, Codable, Sendable {
        case unchanged, changed, unknown, unavailable
    }

    public enum Match: String, Codable, Sendable {
        case located, textOnly, nearbyTextChanged, ambiguous, missing
        case edited, citationChanged, pageOnly, unavailable
    }

    public let edition: Edition
    public let match: Match
    public let capturedSHA256: String?
    public let currentSHA256: String?
    public let range: NSRange?

    static func check(receipt: VaultActivity?, noteID: UUID?, capturedAt: Date?, quote: String?,
                      source: VaultPath?, sourceID: UUID?, page: Int?, digest: String?,
                      pageText: @autoclosure () -> String?) -> Self {
        var record: SourceRecord?
        var original: NoteDocument?
        if let receipt, case .capture(let id, let path, let markdown, let saved) = receipt.event, id == noteID,
           let note = try? NoteDocument(path: path, bytes: Data(markdown.utf8)),
           note.metadata.isPassage, note.metadata.id == id, note.metadata.capturedAt == capturedAt {
            original = note
            if let saved, saved.path == note.primaryCitation?.target,
               (try? SourceCatalog(sources: [saved])) != nil {
                record = saved
            }
        }
        let edition: Edition
        if digest == nil { edition = .unavailable }
        else if let record { edition = record.sha256 == digest ? .unchanged : .changed }
        else { edition = .unknown }
        func result(_ match: Match, range: NSRange? = nil) -> Self {
            Self(edition: edition, match: match, capturedSHA256: record?.sha256,
                 currentSHA256: digest, range: range)
        }
        guard let source, let page, page > 0, digest != nil else { return result(.unavailable) }
        if let original {
            guard original.primaryCitation?.pdfPage == page else { return result(.citationChanged) }
            if let record {
                if let sourceID, sourceID != record.id { return result(.citationChanged) }
                if sourceID == nil, source != record.path { return result(.citationChanged) }
            } else if original.primaryCitation?.target != source { return result(.citationChanged) }
            guard original.quote?.utf8.elementsEqual((quote ?? "").utf8) ?? (quote == nil) else {
                return result(.edited)
            }
        }
        guard let quote, !quote.isEmpty else { return result(.pageOnly) }
        guard let pageText = pageText(), !pageText.isEmpty else { return result(.unavailable) }
        let saved = record == nil ? nil : receipt?.quoteLocation
        let hit = QuoteLocation.locate(in: pageText, page: page, quote: quote,
                                       recorded: saved?.page == page ? saved : nil, sameEdition: edition == .unchanged)
        return result(hit.match, range: hit.range)
    }
}

extension VaultIndex {
    package func verifyQuote(in note: NoteDocument, source: VaultPath, sourceID: UUID?,
                             digest: String, page: Int, text: String?) throws -> QuoteEvidence? {
        let files = try VaultTransaction(root: root)
        guard note.metadata.isPassage, let citation = note.primaryCitation, citation.pdfPage == page,
              try files.resolvedPath(at: citation.target) == source else { return nil }
        let log = try captureHistory(for: files.read(VaultActivityFile.path) ?? Data())
        let receipt = try note.metadata.id.flatMap { id -> VaultActivity? in
            let notes = try self.notes(withID: id)
            guard notes.count == 1, notes[0].path == note.path else { return nil }
            return log.captureReceipt(id)
        }
        return QuoteEvidence.check(receipt: receipt, noteID: note.metadata.id, capturedAt: note.metadata.capturedAt,
                                   quote: note.quote, source: source, sourceID: sourceID, page: page,
                                   digest: digest, pageText: text)
    }
}

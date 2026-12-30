import Foundation

/// A view over simple, pipe-bordered Markdown, never a second text store.
/// Keep literal editing for ambiguous pipes, very large grids and partial rows.
struct PreviewTable {
    let range: NSRange
    let rows: [[NSRange]]

    private static let pipe: unichar = 124
    private static let limit = 66

    /// A column width can change when a bordering line is added or removed.
    /// Include the adjacent pipe rows when repainting, even for broken tables.
    static func surrounding(_ lines: NSRange, in text: NSString) -> NSRange {
        var region = lines
        for _ in 0..<limit {
            guard region.location > 0 else { break }
            let before = text.lineRange(for: NSRange(location: region.location - 1, length: 0))
            guard text.character(at: before.location) == pipe else { break }
            region = NSUnionRange(before, region)
        }
        for _ in 0..<limit {
            let next = NSMaxRange(region)
            guard next < text.length, text.character(at: next) == pipe else { break }
            region = NSUnionRange(region, text.lineRange(for: NSRange(location: next, length: 0)))
        }
        return region
    }

    init?(_ projection: MarkdownProjection, at location: Int) {
        let text = projection.visible as NSString
        guard location >= 0, location < text.length else { return nil }
        let line = text.lineRange(for: NSRange(location: location, length: 0))
        guard line.length > 0, text.character(at: line.location) == Self.pipe,
              let syntax = projection.syntax else { return nil }
        let extent = Self.surrounding(line, in: text)
        let raw = projection.sourceRange(for: extent)
        guard raw.length == extent.length, raw.location >= syntax.bodyStart,
              !syntax.fences.contains(raw.location),
              !syntax.multilineCode.intersects(integersIn: raw.location..<NSMaxRange(raw)) else { return nil }
        var rows = [[NSRange]]()
        var start = extent.location
        while start < NSMaxRange(extent) {
            var end = 0, next = 0
            text.getLineStart(nil, end: &next, contentsEnd: &end, for: NSRange(location: start, length: 0))
            let length = end - start
            guard rows.count < Self.limit, (3...2048).contains(length), text.character(at: end - 1) == Self.pipe else {
                return nil
            }
            let row = NSRange(location: start, length: length)
            guard text.rangeOfCharacter(from: Self.ambiguous, options: [], range: row).location == NSNotFound else {
                return nil
            }
            var cells = [NSRange]()
            var left = start + 1
            for right in left..<end where text.character(at: right) == Self.pipe {
                let cell = NSRange(location: left, length: right - left)
                guard cells.count < 8, cell.length >= 2, text.character(at: left) == 32,
                      text.character(at: right - 1) == 32 else { return nil }
                if rows.count == 1, text.substring(with: cell).wholeMatch(of: /[ ]+:?-{3,}:?[ ]+/) == nil { return nil }
                cells.append(cell)
                left = right + 1
            }
            guard rows.first == nil || cells.count == rows[0].count else { return nil }
            rows.append(cells)
            start = next
        }
        guard rows.count >= 3 else { return nil }
        self.rows = rows
        range = extent
    }

    private static let ambiguous = CharacterSet(charactersIn: "\\`[]\t")

    /// Only coordinates in the current presentation. The host checks a fresh
    /// selection before jumping, including after any mode or document change.
    struct Cell: Equatable {
        let row: Int
        let column: Int
        let headings: [String]
        let destinations: [NSRange]
        let header: NSRange
        let first: NSRange
        let last: NSRange
        let bodyCount: Int

        static let letters = Array("ABCDEFGH")
        var address: String { "\(Self.letters[column])\(row + 1)" }
        var detail: String {
            let position = row == 0 ? "Header" : "Body row \(row) of \(bodyCount)"
            return "\(position), column \(column + 1) of \(headings.count)"
        }
    }

    func cell(at selection: NSRange, in text: NSString) -> Cell? {
        for (index, row) in rows.enumerated() where index != 1 {
            guard let column = row.firstIndex(where: { $0.encloses(selection) }) else { continue }
            let headings = rows[0].map { String(text.substring(with: $0).trimmingCharacters(in: .whitespaces).prefix(40)) }
            let destinations = row.enumerated().map { i, range in
                destination(in: range, generatedHeader: index == 0 ? i + 1 : nil, text: text)
            }
            return Cell(row: index == 0 ? 0 : index - 1, column: column, headings: headings, destinations: destinations,
                        header: destination(in: rows[0][column], generatedHeader: column + 1, text: text),
                        first: destination(in: rows[2][column], text: text),
                        last: destination(in: rows[rows.count - 1][column], text: text), bodyCount: rows.count - 2)
        }
        return nil
    }

    /// Tab skips the separator. Select generated headings, never authored
    /// content. At the outer edges leave the caret outside the last cell.
    func destination(from selection: NSRange, backwards: Bool, in text: NSString) -> NSRange? {
        guard range.encloses(selection) else { return nil }
        let cells = rows[0] + rows.dropFirst(2).joined()
        // A selected separator or a range crossing columns still belongs
        // to the grid. A literal Tab here would overwrite its structure.
        let index: Int
        if let current = cells.firstIndex(where: { $0.encloses(selection) }) {
            index = current + (backwards ? -1 : 1)
        } else if backwards {
            index = cells.lastIndex { NSMaxRange($0) <= selection.location } ?? -1
        } else {
            index = cells.firstIndex { $0.location >= NSMaxRange(selection) } ?? cells.count
        }
        guard cells.indices.contains(index) else {
            return NSRange(location: backwards ? range.location : NSMaxRange(cells.last!) + 1, length: 0)
        }
        return destination(in: cells[index], generatedHeader: index < rows[0].count ? index + 1 : nil, text: text)
    }

    private func destination(in cell: NSRange, generatedHeader: Int? = nil, text: NSString) -> NSRange {
        if let generatedHeader, text.substring(with: cell) == " Column \(generatedHeader) " {
            return NSRange(location: cell.location + 1, length: cell.length - 2)
        }
        let last = text.rangeOfCharacter(from: .whitespaces.inverted, options: .backwards, range: cell)
        let caret = last.location == NSNotFound ? cell.location + cell.length / 2
            : NSMaxRange(text.rangeOfComposedCharacterSequence(at: last.location))
        return NSRange(location: caret, length: 0)
    }
}

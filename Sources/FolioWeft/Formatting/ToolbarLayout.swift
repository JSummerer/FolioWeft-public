import Foundation

/// A toolbar slot may invoke a Markdown edit, open a chooser or operate on
/// the current tab. Headings remain accessible via Paragraph Style at any width.
enum FormatTool: Hashable, Identifiable {
    case command(MarkdownCommand)
    case undo, redo, painter, wikiLink, table

    var id: String {
        switch self {
        case .command(.heading(let level)): "h\(level)"
        case .command(let command): String(describing: command)
        case .undo: "undo"
        case .redo: "redo"
        case .painter: "painter"
        case .wikiLink: "wiki-link"
        case .table: "table"
        }
    }

    var title: String {
        switch self {
        case .command(.paragraph): "Paragraph Style"
        case .command(.link): "Link"
        case .command(.callout): "Callout"
        case .command(let command): command.title
        case .undo: "Undo"
        case .redo: "Redo"
        case .painter: "Format Painter"
        case .wikiLink: "Insert Wikilink…"
        case .table: "Insert Table…"
        }
    }

    var symbol: String {
        switch self {
        case .command(let command): command.symbol
        case .undo: "arrow.uturn.backward"
        case .redo: "arrow.uturn.forward"
        case .painter: "paintbrush.pointed"
        case .wikiLink: "text.badge.plus"
        case .table: "tablecells"
        }
    }

    static let standard: [Self] = ([MarkdownCommand.paragraph] + MarkdownCommand.groups.joined()).map(Self.command)
    static let standardHidden = "outdent,indent,fence,divider,toggleTask,callout"

    enum Row: Int, CaseIterable {
        case text, blocks

        var title: String { self == .text ? "Text" : "Blocks and links" }

        // More takes the last column of the text row. Both rows form
        // groups of 4 / 5 / 6 columns, or 4 / 2 / 6 on a narrow panel.
        func groups(compact: Bool = false) -> [[FormatTool]] {
            let headings: [FormatTool] = [.command(.heading(1)), .command(.heading(2)), .command(.heading(3))]
            let quotes: [FormatTool] = [.command(.quote), .command(.callout)]
            let inserts: [FormatTool] = [.command(.link), .wikiLink, .table]
            let extra: [FormatTool] = [.command(.fence), .command(.divider)]
            let indents: [FormatTool] = [.command(.outdent), .command(.indent)]
            switch self {
            case .text:
                return [[.undo, .redo, .painter, .command(.clear)],
                        [.command(.paragraph)] + (compact ? [] : headings),
                        MarkdownCommand.inline.map(FormatTool.command)]
            case .blocks:
                return [[.command(.bullet), .command(.number), .command(.task), .command(.toggleTask)],
                        compact ? indents : indents + quotes,
                        compact ? quotes + inserts : inserts + extra]
            }
        }
    }

    static let advanced = Row.allCases.flatMap { $0.groups().joined() }
}

/// Store only the named tools in each row, never command payloads. A missing
/// tool gets its default position. Duplicated or retired names do no harm.
struct AdvancedLayout: RawRepresentable, Equatable {
    private(set) var order = FormatTool.advanced
    private(set) var hidden = Set<FormatTool>()

    init() {}

    init(rawValue: String) {
        // Restore Defaults used to persist a literal copy of the old rows.
        // Match only that intact preset. A deliberate reorder can still put
        // links first because custom layouts now have a version prefix.
        if rawValue == "undo,redo,painter,clear,paragraph,h1,h2,h3,bold,italic,strike,highlight,code,"
            + "link,wiki-link,bullet,number,task,toggleTask,outdent,indent,quote,callout,table,fence,divider" {
            return
        }
        let saved = rawValue.split(separator: ",")
        var remaining = Dictionary(uniqueKeysWithValues: FormatTool.advanced.map { ($0.id, $0) })
        order = []
        for id in saved {
            let off = id.first == "-"
            guard let item = remaining.removeValue(forKey: String(id.dropFirst(off ? 1 : 0))) else { continue }
            order.append(item)
            if off { hidden.insert(item) }
        }
        order += FormatTool.advanced.filter { remaining[$0.id] != nil }
    }

    var rawValue: String {
        if hidden.isEmpty && order == FormatTool.advanced { return "" }
        return "v2," + order.map { (hidden.contains($0) ? "-" : "") + $0.id }.joined(separator: ",")
    }

    func items(in row: FormatTool.Row) -> [FormatTool] {
        let include = Set(row.groups().joined())
        return order.filter(include.contains)
    }

    mutating func show(_ item: FormatTool, _ visible: Bool) {
        if visible { hidden.remove(item) } else { hidden.insert(item) }
    }

    mutating func hideAll() { hidden = Set(order) }

    mutating func move(_ row: FormatTool.Row, from indices: IndexSet, to position: Int) {
        var tools = items(in: row)
        guard (0...tools.count).contains(position), !indices.isEmpty, indices.allSatisfy(tools.indices.contains) else { return }
        let moved = indices.map { tools[$0] }
        for index in indices.reversed() { tools.remove(at: index) }
        tools.insert(contentsOf: moved, at: position - indices.count(in: 0..<position))
        order = FormatTool.Row.allCases.flatMap { $0 == row ? tools : items(in: $0) }
    }
}

/// Both rows use the same column pitch. Only the available width and
/// customization affect geometry. Selection and menu state never do.
struct ToolbarLayout {
    struct Slot: Identifiable {
        let tool: FormatTool
        let width: CGFloat
        let gap: CGFloat
        var id: String { tool.id }
        var span: CGFloat { width + gap }
    }

    let rows: [[Slot]]
    let overflow: [FormatTool]
    let moreWidth: CGFloat
    static let inset: CGFloat = 4
    private static let minimum: CGFloat = 30

    init(width: CGFloat, standardHidden: String, advanced: AdvancedLayout?) {
        let room = max(0, width - 2 * Self.inset)
        let compact = advanced != nil && room < 15 * Self.minimum + 20
        // On small windows the style menu covers all six levels. Keep the
        // inline tools and the table picker on the bar with 12 columns.
        let columns: CGFloat = compact ? 12 : 15
        let gap = compact ? max(3, min(10, (room - columns * Self.minimum) / 2)) : 10
        let pitch = max(Self.minimum, (room - 2 * gap) / columns)
        let hidden = Set(standardHidden.split(separator: ",").map(String.init))
        var fitted = [[Slot]]()
        var more = Self.minimum
        for row in FormatTool.Row.allCases where row == .text || advanced != nil {
            let tools: [FormatTool]
            let groups: [[FormatTool]]
            if let advanced {
                let order = advanced.items(in: row)
                // An explicit order takes priority over automatic grouping.
                // Keep a complete row usable if its style menu was hidden.
                let canFold = row == .text ? !advanced.hidden.contains(.command(.paragraph))
                                           : advanced.hidden.isDisjoint(with: order)
                let fold = compact && canFold && order == Array(row.groups().joined())
                groups = row.groups(compact: fold)
                tools = (fold ? Array(groups.joined()) : order).filter { !advanced.hidden.contains($0) }
            } else {
                tools = FormatTool.standard.filter { !hidden.contains($0.id) }
                groups = [[.command(.paragraph)], (MarkdownCommand.inline + [.link]).map(FormatTool.command),
                          [.bullet, .number, .task, .toggleTask, .quote, .callout, .outdent, .indent].map(FormatTool.command),
                          [.command(.fence), .command(.divider), .command(.clear)]]
            }

            // Fit custom orders against the minimum hit area first. Share
            // spare width across the row without stretching a sparse layout.
            var slots = [Slot]()
            var units: CGFloat = row == .text ? 1 : 0
            var gaps: CGFloat = 0
            var previous: Int?
            for tool in tools {
                let count: CGFloat
                switch tool {
                case .command(.paragraph): count = 2
                case .command(.callout) where advanced != nil, .table: count = compact ? 1.5 : 2
                default: count = 1
                }
                let group = groups.firstIndex { $0.contains(tool) }
                let before = previous == nil || previous == group ? 0 : gap
                guard (units + count) * Self.minimum + gaps + before <= room else { continue }
                units += count
                gaps += before
                slots.append(Slot(tool: tool, width: count, gap: before))
                previous = group
            }
            let unit = min(max(pitch, 46), (room - gaps) / max(1, units))
            if row == .text { more = unit }
            fitted.append(slots.map { Slot(tool: $0.tool, width: $0.width * unit, gap: $0.gap) })
        }
        moreWidth = more
        rows = fitted
        let seen = Set(fitted.joined().map(\.tool))
        overflow = (advanced == nil ? FormatTool.standard : FormatTool.advanced).filter { !seen.contains($0) }
    }
}

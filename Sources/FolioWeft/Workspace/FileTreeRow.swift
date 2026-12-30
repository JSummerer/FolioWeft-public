import FolioWeftCore
import SwiftUI

struct FolderRow: View {
    let path: VaultPath
    let depth: Int
    let width: CGFloat
    let guide: Int?
    let expanded: Bool
    let current: Bool
    let isEmpty: Bool
    let files: Int
    let previewsHover: Bool
    let toggle: () -> Void
    let menu: FolderMenu

    var body: some View {
        VStack(spacing: 0) {
            let metrics = FileTreeMetrics(width: width, depth: depth)
            FileTreeRow(path: path, room: metrics.nameRoom, previewsHover: previewsHover, newNote: menu.newNote,
                        menu: menu) { hovered, covered in
                Button(action: toggle) {
                    FileTreeLabel(title: path.name, glyph: glyph, tint: tint, metrics: metrics, guide: guide,
                                  disclosure: .init(expanded: expanded, faint: isEmpty, current: current), covered: covered) {
                        if !expanded && files > 0 && metrics.nameRoom >= FileTreeMetrics.roomForCount {
                            Text(verbatim: files.formatted())
                                .font(WorkspaceTheme.metadata)
                                .foregroundStyle(WorkspaceTheme.muted)
                                .fixedSize()
                        }
                    }
                }
                .buttonStyle(FileTreeRowStyle(hovered: hovered))
                .help([path.value, fileCount].compactMap { $0 }.joined(separator: "\n"))
                .accessibilityLabel(path.name)
                .accessibilityValue([expanded ? "Expanded" : "Collapsed", isEmpty ? "Empty" : nil, fileCount,
                                     current ? "Contains the active file" : nil]
                    .compactMap { $0 }.joined(separator: ", "))
                .accessibilityIdentifier("folder-\(path.value)")
            }

            if expanded && isEmpty {
                let child = FileTreeMetrics(width: width, depth: depth + 1)
                Text("Empty folder")
                    .font(.caption)
                    .foregroundStyle(WorkspaceTheme.muted)
                    .padding(.leading, child.nameStart)
                    .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
                    .background { FolderGuides(metrics: child, accented: guide) }
                    .contentShape(Rectangle())
                    .contextMenu { menu }
                    .accessibilityHidden(true)
            }
        }
    }

    private var fileCount: String? {
        files == 0 ? nil : files == 1 ? "1 file" : "\(files.formatted()) files"
    }

    // The vault's own two folders. A nested folder with the same name is an ordinary one.
    private var glyph: PixelGlyph {
        if path.value == "Inbox" { return .tray }
        if isEmpty { return .folder }
        return expanded ? .openFolder : .filledFolder
    }

    private var tint: Color {
        if isEmpty { return WorkspaceTheme.muted }
        if path.value == "Inbox" { return WorkspaceTheme.mint }
        if path.value == "Sources" { return WorkspaceTheme.gold }
        return WorkspaceTheme.periwinkle
    }
}

struct FileRow: View {
    let node: IndexedNode
    let depth: Int
    let width: CGFloat
    let guide: Int?
    let selected: Bool
    let inReader: Bool
    let previewsHover: Bool
    let open: () -> Void
    let menu: FileMenu

    var body: some View {
        let isNote = node.kind == .note
        let name = (node.path.name as NSString).deletingPathExtension
        let metrics = FileTreeMetrics(width: width, depth: depth)
        FileTreeRow(path: node.path, room: metrics.nameRoom,
                    previewsHover: previewsHover, menu: menu) { hovered, covered in
            Button(action: open) {
                FileTreeLabel(title: name, glyph: isNote ? .note : .pdf,
                              tint: isNote ? WorkspaceTheme.muted : WorkspaceTheme.gold,
                              metrics: metrics, guide: guide, selected: selected, covered: covered) {
                    if inReader {
                        PixelGlyph.split
                            .foregroundStyle(WorkspaceTheme.gold)
                            .help("Open in PDF reader")
                            .accessibilityHidden(true)
                    }
                }
            }
            .buttonStyle(FileTreeRowStyle(hovered: hovered))
            .help(node.path.value)
            .accessibilityLabel(name)
            // The glyph is silent, so VoiceOver needs the kind in words.
            .accessibilityValue(isNote ? "" : inReader ? "PDF, open in PDF reader" : "PDF")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("open-\(node.path.value)")
        }
    }
}

private struct FileTreeMetrics {
    let width: CGFloat
    let depth: Int

    static let maximumVisibleDepth = 8
    static let tool: CGFloat = 22
    static let toolInset: CGFloat = 4

    // On a narrow or deep row the name comes first. Every action stays in the right-click menu.
    private static let minimumName: CGFloat = 60
    static let roomForCount = minimumName + 16
    static let roomForMore = minimumName + tool + toolInset
    static let roomForNewNote = roomForMore + tool

    // Narrow the whole tree's steps together so guides still meet the chevrons.
    // Even at 182 pt, keep at least 60 pt of the deepest row for its name.
    var step: CGFloat { min(14, max(7, floor((width - 112) / CGFloat(Self.maximumVisibleDepth)))) }
    var levels: Int { min(depth, Self.maximumVisibleDepth) }
    var indent: CGFloat { CGFloat(levels) * step }
    // Leading inset, disclosure slot, glyph and two gaps.
    var nameStart: CGFloat { indent + 40 }
    var nameRoom: CGFloat { width - nameStart - 7 }
}

/// Holds the pointer state of one row, so moving the pointer doesn't redraw the others.
private struct FileTreeRow<Items: View, Row: View>: View {
    let path: VaultPath
    let room: CGFloat
    let previewsHover: Bool
    var newNote: (() -> Void)?
    let menu: Items
    /// Takes the hover state and the width the tools cover at the trailing edge.
    @ViewBuilder let row: (Bool, CGFloat) -> Row
    @State private var pointerInside = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let hovered = isEnabled && (pointerInside || previewsHover)
        let showsMore = room >= FileTreeMetrics.roomForMore
        let width = FileTreeMetrics.tool * (roomyNewNote == nil ? 1 : 2) + FileTreeMetrics.toolInset
        row(hovered, hovered && showsMore ? width : 0)
            .contextMenu { menu }
            .overlay(alignment: .trailing) {
                if showsMore {
                    // Removing a Menu while it is open breaks it, so hovering only hides the tools.
                    tools
                        .opacity(hovered ? 1 : 0)
                        .allowsHitTesting(hovered)
                        .accessibilityHidden(!hovered)
                }
            }
            .onHover { pointerInside = $0 }
    }

    private var roomyNewNote: (() -> Void)? {
        room >= FileTreeMetrics.roomForNewNote ? newNote : nil
    }

    private var tools: some View {
        HStack(spacing: 0) {
            if let newNote = roomyNewNote {
                Button(action: newNote) { tool(.smallPlus) }
                    .buttonStyle(WorkspaceToolStyle())
                    .help("New Note Here")
                    .accessibilityLabel("New Note Here")
                    .accessibilityIdentifier("new-note-here-\(path.value)")
            }
            Menu { menu } label: {
                tool(.more).accessibilityElement(children: .ignore)
            }
            .menuStyle(.button)
            .buttonStyle(WorkspaceToolStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More actions")
            .accessibilityLabel("More actions")
            .accessibilityIdentifier("more-\(path.value)")
        }
        .padding(.trailing, FileTreeMetrics.toolInset)
        .contextMenu { menu }
    }

    private func tool(_ glyph: PixelGlyph) -> some View {
        glyph
            .frame(width: FileTreeMetrics.tool, height: FileTreeMetrics.tool)
            .contentShape(Rectangle())
    }
}

/// WorkspaceToolStyle keeps its own hover state, which would drop out over the row's tools.
private struct FileTreeRowStyle: ButtonStyle {
    let hovered: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(configuration.isPressed ? WorkspaceTheme.accent.opacity(0.26)
                        : hovered ? WorkspaceTheme.muted.opacity(0.13) : .clear, in: PixelPlate())
            .contentShape(PixelPlate())
    }
}

private struct FileTreeLabel<Trailing: View>: View {
    struct Disclosure {
        let expanded: Bool
        let faint: Bool
        let current: Bool
    }

    let title: String
    let glyph: PixelGlyph
    let tint: Color
    let metrics: FileTreeMetrics
    let guide: Int?
    var disclosure: Disclosure?
    var selected = false
    let covered: CGFloat
    @ViewBuilder let trailing: Trailing

    private var nameColor: Color {
        if selected { return WorkspaceTheme.text }
        if let disclosure, disclosure.current && !disclosure.expanded { return WorkspaceTheme.accent }
        return WorkspaceTheme.text.opacity(0.78)
    }

    var body: some View {
        HStack(spacing: 5) {
            chevron
                .frame(width: 10, height: 12)
                .accessibilityHidden(true)
            glyph
                .foregroundStyle(selected ? WorkspaceTheme.accent : tint)
                .frame(width: 14)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(.system(size: 13, weight: selected ? .semibold : disclosure == nil ? .regular : .medium))
                .foregroundStyle(nameColor)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if covered == 0 { trailing }
        }
        .padding(.leading, 6 + metrics.indent)
        // Keep icons and the start of the name anchored. Truncate in the
        // remaining space so the tools never cover a distinguishing suffix.
        .padding(.trailing, max(7, covered + 4))
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .background(selected ? WorkspaceTheme.selection : Color.clear,
                    in: PixelPlate())
        .overlay(alignment: .leading) {
            if selected {
                Rectangle()
                    .fill(WorkspaceTheme.accent)
                    .frame(width: 3, height: 18)
                    .accessibilityHidden(true)
            }
        }
        .background { FolderGuides(metrics: metrics, accented: guide) }
        .contentShape(Rectangle())
    }

    @ViewBuilder private var chevron: some View {
        if let disclosure {
            PixelGlyph.chevron
                .foregroundStyle(WorkspaceTheme.muted.opacity(disclosure.faint ? 0.45 : 1))
                // Scoped to the turn, so a row that also moves doesn't trail its chevron.
                .animation(.easeOut(duration: 0.12)) {
                    $0.rotationEffect(.degrees(disclosure.expanded ? 0 : -90))
                }
        } else {
            Color.clear
        }
    }
}

private struct FolderGuides: View {
    let metrics: FileTreeMetrics
    let accented: Int?

    var body: some View {
        if metrics.levels > 0 {
            Canvas { context, size in
                for level in 0..<metrics.levels {
                    let x = 11 + CGFloat(level) * metrics.step
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: 0))
                    line.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(line, with: .color(level == accented ? WorkspaceTheme.accent.opacity(0.55)
                                                      : WorkspaceTheme.line), lineWidth: 1)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

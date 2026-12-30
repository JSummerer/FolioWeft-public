import SwiftUI

struct AdvancedToolbarOption: View {
    @AppStorage("advancedFormatBar") private var advanced = false
    @AppStorage("formatBarVisible") private var visible = false

    var body: some View {
        Toggle("Advanced Toolbar", isOn: Binding {
            advanced
        } set: { enabled in
            advanced = enabled
            if enabled { visible = true }
        })
    }
}

extension CalloutKind {
    var tint: Color {
        switch self {
        case .note, .example: WorkspaceTheme.accent
        case .tip, .success: WorkspaceTheme.mint
        case .important, .warning: WorkspaceTheme.gold
        case .question: WorkspaceTheme.periwinkle
        }
    }
}

struct CalloutChoices: View {
    let editor: MarkdownEditorConnection
    let tab: UUID
    let status: FormattingStatus

    var body: some View {
        ForEach(CalloutKind.allCases, id: \.self) { kind in
            Button {
                editor.host?.chooseCallout(kind, tab: tab)
            } label: {
                Label(kind.title, systemImage: status.callout == kind ? "checkmark" : kind.symbol)
            }
            .disabled(status.callout == kind || (status.callout == nil && !status[.callout].enabled))
        }
        if status.callout != nil {
            Divider()
            Button("Remove Callout") { editor.host?.chooseCallout(nil, tab: tab) }
                .disabled(!status.canRemoveCallout)
                .help("Select the whole callout to remove its markers.")
        }
    }
}

/// Navigation stays available when wrapping puts the header out of view.
struct TableNavigationItems: View {
    let editor: MarkdownEditorConnection
    let tab: UUID
    let cell: PreviewTable.Cell

    var body: some View {
        Text(cell.detail)
        Button("Go to Column Header") { jump(cell.header) }.disabled(cell.row == 0)
        Button("Go to First Body Row") { jump(cell.first) }.disabled(cell.row == 1)
        if cell.bodyCount > 1 {
            Button("Go to Last Row") { jump(cell.last) }.disabled(cell.row == cell.bodyCount)
        }
        Divider()
        ForEach(cell.headings.indices, id: \.self) { i in
            let name = cell.headings[i].isEmpty ? "Column \(i + 1)" : cell.headings[i]
            Button {
                jump(cell.destinations[i])
            } label: {
                let title = "\(PreviewTable.Cell.letters[i])   \(name)"
                if i == cell.column { Label(title, systemImage: "checkmark") }
                else { Text(verbatim: title) }
            }
            .disabled(i == cell.column)
        }
    }

    private func jump(_ range: NSRange) {
        editor.host?.jumpToCell(range, from: cell, tab: tab)
    }
}

/// Also present actions that were hidden in settings or displaced by a split.
struct ExtraFormattingItems: View {
    let editor: MarkdownEditorConnection
    let tab: UUID
    let tools: [FormatTool]

    var body: some View {
        let status = editor.status.tab == tab ? editor.status : FormattingStatus()
        let controls = editor.toolbar.tab == tab ? editor.toolbar : ToolbarState()
        if tools.contains(.undo) {
            Button(controls.undo ?? "Undo") { editor.host?.toolbarHistory(.undo, tab: tab) }
                .disabled(controls.undo == nil)
        }
        if tools.contains(.redo) {
            Button(controls.redo ?? "Redo") { editor.host?.toolbarHistory(.redo, tab: tab) }
                .disabled(controls.redo == nil)
        }
        if tools.contains(.painter) {
            if controls.brush != nil {
                Button("Apply Copied Formatting") { editor.host?.finishPaint(in: tab, apply: true) }
                    .disabled(!controls.canApply)
                Button("Cancel Format Painter") { editor.host?.finishPaint(in: tab, apply: false) }
            } else {
                Button("Format Painter", systemImage: FormatTool.painter.symbol) { editor.host?.startPaint(in: tab) }
                    .disabled(status.brush == nil)
            }
        }
        if tools.contains(.wikiLink) {
            Button(status.wikiTitle, systemImage: FormatTool.wikiLink.symbol) { editor.host?.showWikiLink(in: tab) }
                .disabled(!status.wikiLink.enabled)
                .help(status.wikiLink.reason ?? status.wikiTitle)
        }
        if tools.contains(.command(.callout)) {
            Menu("Callout") { CalloutChoices(editor: editor, tab: tab, status: status) }
                .disabled(status.callout == nil && !status[.callout].enabled)
        }
        if let cell = status.tableCell, tools.contains(.table) || tools.contains(.command(.paragraph)) {
            Menu("Table Navigation") { TableNavigationItems(editor: editor, tab: tab, cell: cell) }
        } else if tools.contains(.table) {
            Button("Insert Table…", systemImage: FormatTool.table.symbol) { editor.host?.chooseTable(in: tab) }
                .disabled(!status.table.enabled)
                .help(status.table.reason ?? "Choose the number of columns and rows.")
        }
    }
}

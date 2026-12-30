import SwiftUI

extension View {
    /// Prefer the button itself. With a custom or hidden bar, the invoking
    /// menu is represented by More or the permanent Format toggle.
    func tablePicker(_ editor: MarkdownEditorConnection, anchor: Bool) -> some View {
        popover(item: Binding {
            anchor ? editor.tableRequest : nil
        } set: { request in
            if anchor { editor.tableRequest = request }
        }) { request in
            TableSizePicker(editor: editor, request: request)
        }
    }
}

/// A click inserts the highlighted rectangle. The header is additional,
/// so a three-column, two-row choice always leaves two blank body rows.
struct TableSizePicker: View {
    let editor: MarkdownEditorConnection
    let request: MarkdownSelectionRequest
    @State private var columns = 3
    @State private var rows = 2
    @State private var stale = false
    @FocusState private var focused: Bool
    private let sizes = 1...8

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Insert Table").font(.headline)
                Spacer()
                Text("\(columns) × \(rows)")
                    .font(.body.monospacedDigit().weight(.medium))
                    .foregroundStyle(WorkspaceTheme.accent)
                    .accessibilityLabel(label(columns, rows))
                    .accessibilityIdentifier("table-dimensions")
            }
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(sizes, id: \.self) { row in
                    GridRow {
                        ForEach(sizes, id: \.self) { column in
                            cell(column, row)
                        }
                    }
                }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onMoveCommand { direction in
                switch direction {
                case .left: columns = max(1, columns - 1)
                case .right: columns = min(sizes.upperBound, columns + 1)
                case .up: rows = max(1, rows - 1)
                case .down: rows = min(sizes.upperBound, rows + 1)
                default: break
                }
            }
            HStack {
                Text(stale ? "Note changed. Reopen the picker." : "Plus a header row")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Insert") { insert(columns, rows) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(stale)
                    .accessibilityIdentifier("table-apply")
            }
            if !request.sourceMode {
                Text("Tab and Shift-Tab move between cells.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(width: 224)
        .padding(16)
        .onAppear { focused = true }
        .onExitCommand { editor.tableRequest = nil }
    }

    private func label(_ columns: Int, _ rows: Int) -> String {
        "\(columns) \(columns == 1 ? "column" : "columns"), \(rows) \(rows == 1 ? "row" : "rows") plus a header"
    }

    private func cell(_ column: Int, _ row: Int) -> some View {
        let active = column <= columns && row <= rows
        return Button {
            insert(column, row)
        } label: {
            RoundedRectangle(cornerRadius: 3)
                .fill(active ? WorkspaceTheme.accent.opacity(0.23) : WorkspaceTheme.panel.opacity(0.55))
                .strokeBorder(active ? WorkspaceTheme.accent : WorkspaceTheme.line, lineWidth: 1)
                .padding(2)
                .frame(width: 28, height: 21)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { columns = column; rows = row }
        }
        .disabled(stale)
        .accessibilityLabel(label(column, row))
        .accessibilityIdentifier("table-size-\(column)-\(row)")
    }

    private func insert(_ columns: Int, _ rows: Int) {
        if editor.host?.insertTable(columns: columns, rows: rows, for: request) != true { stale = true }
    }
}

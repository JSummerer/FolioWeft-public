import SwiftUI

struct FormattingSettings: View {
    @AppStorage("hiddenFormatTools") private var hidden = FormatTool.standardHidden
    @AppStorage("formatBarVisible") private var visible = false
    @AppStorage("advancedFormatBar") private var advanced = false
    @AppStorage("advancedFormatLayout") private var layout = AdvancedLayout()
    @AppStorage("editorPointSize") private var pointSize = EditorTypography.standard

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("Note text").font(.headline)
                Spacer()
                Stepper("\(pointSize) pt", value: $pointSize, in: EditorTypography.sizes)
                    .monospacedDigit()
                    .fixedSize()
                    .accessibilityLabel("Note text size")
                    .accessibilityIdentifier("settings-note-size")
                Button("Reset") { pointSize = EditorTypography.standard }
                    .disabled(pointSize == EditorTypography.standard)
                    .accessibilityIdentifier("settings-size-reset")
            }
            Divider()
            HStack {
                Toggle("Show the formatting bar", isOn: $visible)
                    .font(.headline)
                    .accessibilityIdentifier("settings-format-visible")
                Spacer()
                Picker("Toolbar", selection: Binding {
                    advanced
                } set: { choice in
                    advanced = choice
                    visible = true
                }) {
                    Text("Standard").tag(false).accessibilityIdentifier("settings-standard")
                    Text("Advanced").tag(true).accessibilityIdentifier("settings-advanced")
                }
                .labelsHidden()
                .accessibilityLabel("Formatting toolbar")
                .pickerStyle(.segmented)
                .frame(width: 194)
            }
            if advanced {
                Text("Drag to reorder each row. When space is tight, extra tools move to More (…).")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 16) {
                    toolList(.text)
                    toolList(.blocks)
                }
            } else {
                Text("Choose the tools to show above a note. All commands remain in the Format menu.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                LazyVGrid(columns: [.init(.flexible(), alignment: .leading), .init(.flexible(), alignment: .leading)],
                          alignment: .leading, spacing: 12) {
                    ForEach(FormatTool.standard) { item in
                        Toggle(item == .command(.callout) ? MarkdownCommand.callout.title : item.title,
                               isOn: standardBinding(item))
                            .accessibilityIdentifier("settings-format-\(item.id)")
                    }
                }
            }
            Divider()
            HStack {
                Button("Hide All") {
                    if advanced { layout.hideAll() }
                    else { hidden = FormatTool.standard.map(\.id).joined(separator: ",") }
                }
                .accessibilityIdentifier("settings-hide-all")
                Spacer()
                Button("Restore Defaults") {
                    if advanced { layout = AdvancedLayout() }
                    else { hidden = FormatTool.standardHidden }
                }
                .help(advanced ? "Restore the two Advanced rows" : "Restore the Standard row")
                .accessibilityIdentifier("settings-restore")
            }
        }
        .padding(22)
        .frame(width: 528)
    }

    private func toolList(_ row: FormatTool.Row) -> some View {
        let tools = layout.items(in: row)
        return VStack(alignment: .leading, spacing: 6) {
            Text(row.title).font(.headline)
            List {
                ForEach(tools) { item in
                    HStack(spacing: 7) {
                        Toggle(item.title, isOn: Binding {
                            !layout.hidden.contains(item)
                        } set: { shown in
                            layout.show(item, shown)
                        })
                        .labelsHidden()
                        .accessibilityLabel(item.title)
                        .accessibilityIdentifier("settings-advanced-\(item.id)")
                        Image(systemName: item.symbol)
                            .frame(width: 18)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(item.title).lineLimit(1)
                        Spacer(minLength: 1)
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                    .contextMenu {
                        Button("Move to First Position") {
                            if let index = tools.firstIndex(of: item) {
                                layout.move(row, from: IndexSet(integer: index), to: 0)
                            }
                        }
                        .disabled(item == tools.first)
                    }
                }
                .onMove { from, to in layout.move(row, from: from, to: to) }
            }
            .listStyle(.bordered)
            .frame(height: 365)
            .accessibilityLabel(row.title)
        }
    }

    private func standardBinding(_ item: FormatTool) -> Binding<Bool> {
        Binding {
            !hidden.split(separator: ",").contains(Substring(item.id))
        } set: { shown in
            var ids = Set(hidden.split(separator: ",").map(String.init))
            if shown { ids.remove(item.id) } else { ids.insert(item.id) }
            hidden = FormatTool.standard.filter { ids.contains($0.id) }.map(\.id).joined(separator: ",")
        }
    }
}

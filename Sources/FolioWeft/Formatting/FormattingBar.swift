import SwiftUI

struct FormattingToggle: View {
    @Binding var isShown: Bool
    @Bindable var editor: MarkdownEditorConnection
    @AppStorage("advancedFormatBar") private var advanced = false

    var body: some View {
        Button {
            isShown.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isShown ? "chevron.down" : "chevron.forward")
                    .font(.system(size: 9, weight: .semibold))
                Text("Format")
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 7)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle(selected: isShown))
        .fixedSize()
        .help(isShown ? "Hide Formatting Bar (⇧⌘T)" : "Show Formatting Bar (⇧⌘T)")
        .accessibilityLabel("Format")
        .accessibilityValue(isShown ? "Shown" : "Hidden")
        .accessibilityIdentifier("toggle-format-bar")
        .tablePicker(editor, anchor: !isShown || !advanced)
    }
}

extension View {
    /// Keep a gap outside the scroll view. The document's own top inset
    /// scrolls away when reading later paragraphs in either window.
    func writingHeader(pointSize: Int) -> some View {
        frame(maxWidth: EditorTypography.width(for: pointSize), alignment: .leading)
            .padding(.horizontal, EditorTypography.inset)
            .padding(.top, 14)
            .padding(.bottom, 8)
    }
}

struct FormattingBar: View {
    let editor: MarkdownEditorConnection
    let tab: UUID
    @AppStorage("hiddenFormatTools") private var hidden = FormatTool.standardHidden
    @AppStorage("advancedFormatBar") private var advanced = false
    @AppStorage("advancedFormatLayout") private var layout = AdvancedLayout()
    @State private var explainingRestriction = false

    private var status: FormattingStatus { editor.barStatus(for: tab) }
    private var controls: ToolbarState { editor.barControls(for: tab) }

    var body: some View {
        GeometryReader { area in
            let fitted = ToolbarLayout(width: area.size.width, standardHidden: hidden, advanced: advanced ? layout : nil)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    slots(fitted.rows[0])
                    Spacer(minLength: 0)
                    overflow(fitted.overflow)
                        .frame(width: fitted.moreWidth)
                }
                .frame(height: 34)
                if hasSecondRow {
                    Rectangle().fill(WorkspaceTheme.line.opacity(0.75)).frame(height: 1).padding(.horizontal, 4)
                    HStack(spacing: 0) {
                        if let brush = controls.brush {
                            paintPrompt(brush)
                        } else {
                            slots(fitted.rows[1])
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(height: 34)
                }
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(WorkspaceTheme.muted)
            .padding(.horizontal, ToolbarLayout.inset)
            .frame(width: area.size.width, height: area.size.height)
            .background(WorkspaceTheme.panel.opacity(0.80), in: RoundedRectangle(cornerRadius: 7))
        }
        .frame(height: hasSecondRow ? 69 : 34)
        .onChange(of: advanced) { if !advanced { cancelPaint() } }
        .onDisappear { cancelPaint() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(advanced ? "Advanced Formatting" : "Formatting")
        .accessibilityIdentifier("format-bar")
    }

    private var hasSecondRow: Bool {
        advanced && (controls.brush != nil || layout.items(in: .blocks).contains { !layout.hidden.contains($0) })
    }

    private func slots(_ items: [ToolbarLayout.Slot]) -> some View {
        ForEach(items) { slot in
            if slot.gap > 0 {
                Rectangle().fill(WorkspaceTheme.line).frame(width: 1, height: 15).frame(width: slot.gap)
            }
            slotContent(slot).frame(width: slot.width)
        }
    }

    @ViewBuilder private func slotContent(_ slot: ToolbarLayout.Slot) -> some View {
        let item = slot.tool
        let wide = slot.width >= 64
        switch item {
        case .command(.paragraph):
            styles(width: slot.width)
        case .command(.callout) where advanced:
            let kind = status.callout
            let enabled = kind != nil || status[.callout].enabled
            Menu {
                CalloutChoices(editor: editor, tab: tab, status: status)
            } label: {
                menuLabel(
                    symbol: slot.width >= 86 || !wide ? (kind?.symbol ?? item.symbol) : nil,
                    title: wide ? "Callout" : nil
                )
                .foregroundStyle(kind?.tint ?? WorkspaceTheme.text)
                .frame(width: slot.width - 4, height: 26)
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(FormatButtonStyle(active: kind != nil, enabled: enabled))
            .menuIndicator(.hidden)
            .disabled(!enabled)
            .help(kind == nil ? status[.callout].reason ?? "Insert Callout" : "Change Callout Type")
            .accessibilityLabel("Callout")
            .accessibilityValue(kind?.title ?? "")
            .accessibilityIdentifier("format-callout")
        case .table:
            Button {
                editor.host?.chooseTable(in: tab)
            } label: {
                menuLabel(symbol: wide && slot.width < 86 ? nil : item.symbol, title: wide ? "Table" : nil)
                    .frame(width: slot.width - 3, height: 26).contentShape(Rectangle())
            }
            .buttonStyle(FormatButtonStyle(active: false, enabled: status.table.enabled))
            .disabled(!status.table.enabled)
            .help(status.table.reason ?? "Insert Table…")
            .accessibilityHint(status.table.reason ?? "Choose the number of columns and rows.")
            .accessibilityLabel(item.title)
            .accessibilityIdentifier("format-table")
            .tablePicker(editor, anchor: true)
        case .command(let command):
            button(slot, state: status[command], title: status.title(command), hint: command.keyHint) { perform(command) }
        case .undo, .redo:
            let undo = item == .undo
            let title = undo ? controls.undo : controls.redo
            button(slot, state: title != nil ? .off : .unavailable("Nothing to \(undo ? "undo" : "redo")."),
                   title: title ?? item.title, hint: undo ? " (⌘Z)" : " (⇧⌘Z)") {
                editor.host?.toolbarHistory(undo ? .undo : .redo, tab: tab)
            }
        case .painter:
            let armed = controls.brush != nil
            let state: MarkdownState = armed ? .on : status.brush == nil
                ? .unavailable("Start in a heading or in text with a consistent style.") : .off
            button(slot, state: state, title: armed ? "Cancel Format Painter" : item.title,
                   hint: status.brush.map { armed ? "" : "\nCopy \($0.title), then drag over text." } ?? "") {
                if armed { cancelPaint() }
                else { editor.host?.startPaint(in: tab) }
            }
        case .wikiLink:
            button(slot, state: status.wikiLink, title: status.wikiTitle) {
                editor.host?.showWikiLink(in: tab)
            }
        }
    }

    private func button(_ slot: ToolbarLayout.Slot, state: MarkdownState, title: String, hint: String = "",
                        action: @escaping () -> Void) -> some View {
        let item = slot.tool
        return Button(action: action) {
            Group {
                switch item {
                case .command(.heading(let level)):
                    Text("H\(level)").font(.system(size: 12, weight: .semibold))
                case .wikiLink:
                    HStack(spacing: 3) { Text(verbatim: "[["); Text(verbatim: "]]") }
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .tracking(-0.8).fixedSize()
                case .command(.highlight) where advanced:
                    Image(systemName: item.symbol).offset(y: -1)
                        .overlay(alignment: .bottom) {
                            if state != .mixed {
                                Capsule().fill(WorkspaceTheme.gold).frame(width: 14, height: 2).offset(y: 2)
                            }
                        }
                default: Image(systemName: item.symbol)
                }
            }
            .frame(width: max(30, min(38, slot.width - 4)), height: 26)
            .contentShape(Rectangle())
            .overlay(alignment: .bottom) {
                if state == .mixed { Capsule().fill(WorkspaceTheme.accent).frame(width: 10, height: 2) }
            }
        }
        .buttonStyle(FormatButtonStyle(active: state == .on || state == .mixed, enabled: state.enabled))
        .disabled(!state.enabled)
        .help(title + hint + (state.reason.map { "\n" + $0 } ?? ""))
        .accessibilityLabel(title)
        .accessibilityHint(state.reason ?? hint)
        .accessibilityValue(state == .mixed ? "Mixed" : state == .on ? "On" : "")
        .accessibilityAddTraits(state == .on ? .isSelected : [])
        .accessibilityIdentifier("format-\(item.id)")
    }

    private func menuLabel(symbol: String?, title: String?) -> some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol) }
            if let title { Text(title).font(.system(size: 12, weight: .medium)) }
            Image(systemName: "chevron.down").font(.system(size: 9))
        }
    }

    private func cancelPaint() { editor.host?.finishPaint(in: tab, apply: false) }

    private func paintPrompt(_ brush: MarkdownBrush) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "paintbrush.pointed.fill")
            Text(brush.title).fontWeight(.semibold).lineLimit(1)
            ViewThatFits(in: .horizontal) {
                Text("Drag over text, or select it and click Apply.").fixedSize()
                Text("Drag to apply").fixedSize()
                EmptyView()
            }
            Spacer(minLength: 2)
            Button("Cancel", action: cancelPaint)
                .accessibilityIdentifier("paint-cancel").help("Cancel Format Painter (Esc)")
            Button("Apply") { editor.host?.finishPaint(in: tab, apply: true) }
                .disabled(!controls.canApply)
                .help("Apply to the selected text. Dragging over text applies the style immediately.")
                .accessibilityIdentifier("paint-apply")
        }
        .padding(.horizontal, 6)
        .font(.system(size: 12))
        .foregroundStyle(WorkspaceTheme.accent)
        .controlSize(.small)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("paint-prompt")
    }

    private func overflow(_ remaining: [FormatTool]) -> some View {
        let commands = remaining.compactMap { item -> MarkdownCommand? in
            guard case .command(let command) = item else { return nil }
            // Heading shortcuts are already covered by the style menu,
            // whether that menu is on the bar or here in More.
            if case .heading = command { return nil }
            if command == .callout && advanced { return nil }
            return command
        }
        return Menu {
            AdvancedToolbarOption()
            SettingsLink { Text("Customize Formatting Bar…") }
            if !remaining.isEmpty || status.restriction != nil { Divider() }
            if let restriction = status.restriction { Text(restriction) }
            if advanced {
                ExtraFormattingItems(editor: editor, tab: tab, tools: remaining)
            }
            FormattingMenuItems(status: status, actions: commands, shortcuts: false, perform: perform)
        } label: {
            Image(systemName: "ellipsis").frame(width: 30, height: 26).contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(FormatButtonStyle(active: false, enabled: true))
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 30, height: 26)
        .help("More Formatting and Toolbar Options")
        .accessibilityLabel("More Formatting")
        .accessibilityIdentifier("format-more")
        .tablePicker(editor, anchor: advanced && remaining.contains(.table))
    }

    private func perform(_ command: MarkdownCommand) {
        editor.perform(command, tabID: tab)
    }

    @ViewBuilder
    private func styles(width: CGFloat) -> some View {
        let compact = width < 86
        if let activity = status.activity {
            let label = switch activity {
            case .inspecting: "Checking…"
            case .typingLink: "Wikilink"
            case .linking: "Tab to link"
            }
            HStack(spacing: 5) {
                Image(systemName: activity == .inspecting ? "clock" : "link")
                if !compact { Text(label).lineLimit(1) }
            }
            .font(.system(size: 12, weight: .medium))
            .frame(width: width - 4, height: 26)
            .accessibilityElement(children: .ignore)
            .help(status.restriction ?? "")
            .accessibilityLabel(status.restriction ?? "")
        } else if let message = status.restriction {
            Button { explainingRestriction = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: "lock")
                    if !compact { Text("Protected").lineLimit(1) }
                }
                .font(.system(size: 12, weight: .medium))
                .frame(width: width - 4, height: 26)
                .background(WorkspaceTheme.gold.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.gold))
            .help(message)
            .accessibilityLabel("Formatting unavailable. " + message)
            .accessibilityIdentifier("format-explanation")
            .popover(isPresented: $explainingRestriction) {
                Text(message).frame(width: 240, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding()
            }
        } else if advanced, let cell = status.tableCell {
            Menu {
                TableNavigationItems(editor: editor, tab: tab, cell: cell)
            } label: {
                menuLabel(symbol: nil, title: compact ? cell.address : "Cell \(cell.address)")
                    .monospacedDigit().lineLimit(1)
                    .frame(width: width - 4, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(FormatButtonStyle(active: true, enabled: true))
            .menuIndicator(.hidden)
            .help("\(cell.detail). Jump to the header, another row or column.")
            .accessibilityLabel("Table navigation")
            .accessibilityValue(cell.address)
            .accessibilityHint(cell.detail)
            .accessibilityIdentifier("format-table-cell")
        } else {
            styleMenu(width: width)
        }
    }

    private func styleMenu(width: CGFloat) -> some View {
        let current = MarkdownCommand.styles.first { status[$0] == .on }
        let mixed = MarkdownCommand.styles.contains { status[$0] == .mixed }
        let enabled = MarkdownCommand.styles.contains { status[$0].enabled }
        let label = switch current {
        case .paragraph: "Body"
        case .heading(let level): "H\(level)"
        default: mixed ? "Mixed" : "Style"
        }
        let value = current?.title ?? label
        return Menu {
            ForEach(MarkdownCommand.styles, id: \.self) { command in
                Button {
                    perform(command)
                } label: {
                    if current == command { Label(command.title, systemImage: "checkmark") }
                    else { Text(command.title) }
                }
                .disabled(!status[command].enabled)
                .help(command.title + command.keyHint)
            }
        } label: {
            menuLabel(symbol: nil, title: label)
                .lineLimit(1)
                .frame(width: min(62, width - 4), height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(FormatButtonStyle(active: false, enabled: enabled))
        .menuIndicator(.hidden)
        .disabled(!enabled)
        .help(status[.paragraph].reason ?? "Choose Body Text or Heading 1–6 (⌥⌘0–6)")
        .accessibilityLabel("Paragraph Style")
        .accessibilityValue(value)
        .accessibilityIdentifier("format-style")
    }
}

private struct FormatButtonStyle: ButtonStyle {
    let active: Bool
    let enabled: Bool
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(active ? WorkspaceTheme.accent : WorkspaceTheme.text)
            .opacity(enabled ? 1 : 0.38)
            .background {
                RoundedRectangle(cornerRadius: 5)
                    .fill(WorkspaceTheme.accent.opacity(configuration.isPressed ? 0.24 :
                        active ? 0.15 : hovered && enabled ? 0.09 : 0))
            }
            .onHover { hovered = $0 }
    }
}

import AppKit
import FolioWeftCore
import SwiftUI

/// AppKit can consume these equivalents before SwiftUI resolves the main menu.
/// The native responder uses the same scene bindings as the visible controls.
struct EditorControls {
    enum Command {
        case save, find, move, toggleFormatting, zoom(Int)
        var repeats: Bool {
            if case .zoom = self { return true }
            return false
        }
    }

    @Binding var formatting: Bool
    @Binding var size: Int
    let save: () -> Void
    let move: () -> Void

    func resize(by delta: Int) {
        let limits = EditorTypography.sizes
        size = delta == 0 ? EditorTypography.standard : min(limits.upperBound, max(limits.lowerBound, size + delta))
    }

    static func command(_ key: String?, modifiers: NSEvent.ModifierFlags) -> Command? {
        if modifiers == [.command, .option] {
            if key == "f" { return .find }
            if key == "e" { return .move }
        }
        if modifiers == [.command, .shift], key == "t" { return .toggleFormatting }
        if modifiers == .command {
            if key == "s" { return .save }
            if key == "-" { return .zoom(-1) }
            if key == "0" { return .zoom(0) }
        }
        if modifiers == .command || modifiers == [.command, .shift], key == "+" || key == "=" {
            return .zoom(1)
        }
        return nil
    }
}

extension MarkdownCommand {
    var symbol: String {
        switch self {
        case .paragraph, .heading: "textformat.size"
        case .bold: "bold"
        case .italic: "italic"
        case .strike: "strikethrough"
        case .highlight: "highlighter"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .link: "link"
        case .quote: "text.quote"
        case .bullet: "list.bullet"
        case .number: "list.number"
        case .task: "checklist"
        case .toggleTask: "checkmark.square"
        case .callout: "text.bubble"
        case .indent: "increase.indent"
        case .outdent: "decrease.indent"
        case .fence: "curlybraces.square"
        case .divider: "minus"
        case .clear: "eraser"
        }
    }

    var shortcut: KeyboardShortcut? {
        switch self {
        case .paragraph: KeyboardShortcut("0", modifiers: [.command, .option])
        case .heading(let level): KeyboardShortcut(KeyEquivalent(Character(String(level))), modifiers: [.command, .option])
        case .bold: KeyboardShortcut("b")
        case .italic: KeyboardShortcut("i", modifiers: [.command, .shift])
        case .strike: KeyboardShortcut("x", modifiers: [.command, .shift])
        case .highlight: KeyboardShortcut("m", modifiers: [.command, .shift])
        case .code: KeyboardShortcut("e", modifiers: [.command, .shift])
        case .link: KeyboardShortcut("k", modifiers: [.command, .shift])
        case .quote: KeyboardShortcut("l", modifiers: [.command, .shift])
        case .bullet: KeyboardShortcut("8", modifiers: [.command, .shift])
        case .number: KeyboardShortcut("7", modifiers: [.command, .shift])
        case .task: KeyboardShortcut("9", modifiers: [.command, .shift])
        case .toggleTask: KeyboardShortcut(.return, modifiers: [.command])
        case .indent: KeyboardShortcut("]")
        case .outdent: KeyboardShortcut("[")
        case .clear: KeyboardShortcut("\\")
        case .fence, .divider, .callout: nil
        }
    }

    var keyHint: String {
        guard let shortcut else { return "" }
        let option = shortcut.modifiers.contains(.option) ? "⌥" : ""
        let shift = shortcut.modifiers.contains(.shift) ? "⇧" : ""
        let key = shortcut.key == .return ? "↩" : String(shortcut.key.character).uppercased()
        return "  \(option)\(shift)⌘\(key)"
    }

    static func matching(_ event: NSEvent) -> MarkdownCommand? {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control, .function])
        guard flags.contains(.command) else { return nil }
        let character = event.charactersIgnoringModifiers?.lowercased()
        return all.first { command in
            guard let shortcut = command.shortcut,
                  flags.contains(.shift) == shortcut.modifiers.contains(.shift),
                  flags.contains(.option) == shortcut.modifiers.contains(.option),
                  !flags.contains(.control), !flags.contains(.function) else { return false }
            let key = String(shortcut.key.character)
            return key == character || (shortcut.key.character.isNumber && key == event.characters(byApplyingModifiers: []))
        }
    }
}

/// Only the main menu installs key equivalents. Toolbars, context menus and
/// overflow show the same actions without registering competing shortcuts.
struct FormattingMenuItems: View {
    let status: FormattingStatus
    let actions: [MarkdownCommand]
    let shortcuts: Bool
    let perform: (MarkdownCommand) -> Void

    var body: some View {
        if actions.contains(.paragraph) {
            Menu("Paragraph Style") {
                ForEach(MarkdownCommand.styles, id: \.self) { command in item(command) }
            }
        }
        ForEach(MarkdownCommand.groups.indices, id: \.self) { index in
            let commands = MarkdownCommand.groups[index].filter(actions.contains)
            if !commands.isEmpty {
                Divider()
                ForEach(commands, id: \.self) { command in item(command) }
            }
        }
    }

    private func item(_ command: MarkdownCommand) -> some View {
        let state = status[command]
        return Button {
            perform(command)
        } label: {
            let icon = state == .on ? "checkmark" : state == .mixed ? "minus" : command.symbol
            Label(status.title(command), systemImage: icon)
        }
        .keyboardShortcut(shortcuts ? command.shortcut : nil)
        .disabled(!state.enabled)
        .help(state.reason ?? status.title(command) + command.keyHint)
    }
}

struct FormatCommands: Commands {
    @FocusedValue(\.noteActions) private var note
    @AppStorage("formatBarVisible") private var visible = false
    @AppStorage("advancedFormatBar") private var advanced = false
    @AppStorage("editorPointSize") private var pointSize = EditorTypography.standard

    var body: some Commands {
        CommandMenu("Format") {
            let tab = note?.tab
            let status = note?.editor.status ?? FormattingStatus()
            Button(visible ? "Hide Formatting Bar" : "Show Formatting Bar") { visible.toggle() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(tab == nil || status.tab != tab)
            AdvancedToolbarOption()
            Divider()
            FormattingMenuItems(status: status, actions: MarkdownCommand.all, shortcuts: true) { command in
                guard let note else { return }
                note.editor.perform(command, tabID: note.tab)
            }
            .disabled(tab == nil || status.tab != tab)
            if let note {
                Divider()
                ExtraFormattingItems(editor: note.editor, tab: note.tab,
                                     tools: (advanced && visible ? [.painter] : []) + [.wikiLink, .command(.callout), .table])
            }
            Divider()
            Button("Larger Text") { pointSize += 1 }
                .keyboardShortcut("+")
                .disabled(tab == nil || status.tab != tab || pointSize >= EditorTypography.sizes.upperBound)
            Button("Smaller Text") { pointSize -= 1 }
                .keyboardShortcut("-")
                .disabled(tab == nil || status.tab != tab || pointSize <= EditorTypography.sizes.lowerBound)
            Button("Actual Size") { pointSize = EditorTypography.standard }
                .keyboardShortcut("0")
                .disabled(tab == nil || status.tab != tab || pointSize == EditorTypography.standard)
            Divider()
            SettingsLink { Text("Customize Formatting Bar…") }
        }
    }
}

extension MarkdownTextView {
    override func menu(for event: NSEvent) -> NSMenu? {
        guard !isComposing else { return super.menu(for: event) }
        cancelPaint()
        checkLinks?()
        let span = link(at: convert(event.locationInWindow, from: nil))
        let standard = super.menu(for: event)
        guard let standard, let status = formattingStatus?() else { return standard }
        // A rendered alias isn't a system URL. Its open and copy commands
        // must use the clicked reference, even if a different word is selected.
        let menu = span?.isRendered == true ? NSMenu() : standard
        let format = NSMenu(title: "Format")
        for group in [MarkdownCommand.styles] + MarkdownCommand.groups {
            if !format.items.isEmpty { format.addItem(.separator()) }
            for command in group {
                let item = format.addItem(withTitle: status.title(command), action: #selector(chooseFormat(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = command
                item.isEnabled = status[command].enabled
                item.state = status[command] == .on ? .on : status[command] == .mixed ? .mixed : .off
                item.toolTip = status[command].reason ?? status.title(command) + command.keyHint
            }
        }
        format.autoenablesItems = false
        let root = NSMenuItem(title: "Format", action: nil, keyEquivalent: "")
        root.submenu = format
        menu.insertItem(root, at: 0)
        menu.insertItem(.separator(), at: 1)
        if let span, span.isRendered {
            for (name, action) in [("Cut", #selector(cut(_:))), ("Copy", #selector(copy(_:))), ("Paste", #selector(paste(_:)))] {
                menu.addItem(withTitle: name, action: action, keyEquivalent: "").target = self
            }
            if status[.link] == .on && span.visibleRange.encloses(selectedRange()) {
                let edit = NSMenuItem(title: "Edit Link…", action: #selector(chooseFormat(_:)), keyEquivalent: "")
                edit.target = self
                edit.representedObject = MarkdownCommand.link
                menu.insertItem(edit, at: 0)
            }
        }
        if let span, quickEditLink != nil, let link = resolve(span), link.target.name.lowercased().hasSuffix(".md") {
            let item = NSMenuItem(title: "Open Linked Note in Quick Edit",
                                  action: #selector(editReference(_:)), keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "arrow.up.right.square", accessibilityDescription: nil)
            item.target = self
            item.representedObject = link
            item.toolTip = link.target.value
            menu.insertItem(item, at: 0)
        }
        if let span, span.isRendered, let markdown = markdownForSelection?([span.visibleRange]) {
            let copy = NSMenuItem(title: "Copy Link as Markdown", action: #selector(copyReference(_:)), keyEquivalent: "")
            copy.target = self
            copy.representedObject = (markdown: markdown, range: span.visibleRange)
            menu.insertItem(copy, at: 0)
            let open = NSMenuItem(title: "Open Link", action: #selector(openReference(_:)), keyEquivalent: "")
            open.target = self
            open.representedObject = span
            menu.insertItem(open, at: 0)
        }
        return menu
    }

    @objc private func copyReference(_ sender: NSMenuItem) {
        guard let link = sender.representedObject as? (markdown: String, range: NSRange) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link.markdown, forType: .string)
        didCopy?(.general, [link.range])
    }

    @objc private func openReference(_ sender: NSMenuItem) {
        guard let span = sender.representedObject as? MarkdownProjection.Link, !isComposing else { return }
        open(span)
    }

    @objc private func editReference(_ sender: NSMenuItem) {
        guard let link = sender.representedObject as? NoteLink, !isComposing else { return }
        quickEditLink?(link)
    }

    @objc private func chooseFormat(_ sender: NSMenuItem) {
        if let command = sender.representedObject as? MarkdownCommand { formatCommand?(command) }
    }
}

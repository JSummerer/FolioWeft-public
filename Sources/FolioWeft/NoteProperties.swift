import AppKit
import FolioWeftCore
import SwiftUI

struct NoteProperties: View {
    enum Shortcut {
        case saveNote
        case savePassage
        case history(MarkdownHistoryAction)
    }

    enum StructureChange {
        case addProperty(String)
        case removeProperty(Int)
        case addTag(String, row: Int)
        case removeTag(Int, row: Int)
    }

    struct Layout: Hashable {
        private struct Row: Hashable {
            enum Fields: Hashable {
                case scalar
                case list(Int)
                case readOnly
            }

            let name: String?
            let fields: Fields
        }

        private let rows: [Row]

        init(_ properties: EditableProperties) {
            rows = properties.rows.map { row in
                let fields: Row.Fields = switch row.value {
                case .scalar: .scalar
                case .list(let items): .list(row.canEditTags ? items.count : max(1, items.count))
                case .source, .identity: .readOnly
                }
                return Row(name: row.name, fields: fields)
            }
        }
    }

    struct Field: Hashable {
        let row: Int
        let item: Int?
    }

    let properties: EditableProperties
    let performShortcut: (Shortcut) -> Bool
    let changeValue: (EditableProperties.Row, Int?, String, UUID) -> Void
    let changeStructure: (StructureChange) -> String?
    @Binding var requestedFocus: Field?
    @FocusState private var focusedField: Field?
    @State private var lastEditedField: Field?
    @State private var editingSession = UUID()
    @State private var tableHeight: CGFloat?
    private static let maximumTableHeight: CGFloat = 164

    var body: some View {
        let initialHeight = min(CGFloat(max(1, properties.rows.count)) * 30 + 6, Self.maximumTableHeight)
        VStack(alignment: .leading) {
            if properties.rows.isEmpty {
                Text("No properties")
                    .foregroundStyle(WorkspaceTheme.muted)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        table
                            .fixedSize(horizontal: false, vertical: true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                let clamped = min(height, Self.maximumTableHeight)
                                if tableHeight != clamped { tableHeight = clamped }
                            }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: tableHeight ?? initialHeight)
                    .task(id: requestedFocus) {
                        guard let field = requestedFocus else { return }
                        await Task.yield()
                        guard !Task.isCancelled, requestedFocus == field else { return }
                        proxy.scrollTo(field)
                        focusedField = field
                        requestedFocus = nil
                    }
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkspaceTheme.panel.opacity(0.80), in: RoundedRectangle(cornerRadius: 7))
        .background {
            FocusedPropertyShortcuts(perform: focusedField == nil ? nil : performShortcut)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Note properties")
        .accessibilityIdentifier("note-properties")
        .onChange(of: focusedField) { editingSession = UUID() }
    }

    private var table: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 7) {
            ForEach(properties.rows) { row in
                if let name = row.name {
                    GridRow(alignment: .top) {
                        Text(name)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(idealWidth: 105, maxWidth: 136, alignment: .leading)
                            .padding(.vertical, 3)
                            .help(name)
                        VStack(alignment: .leading, spacing: 5) {
                            value(row, name: name)
                            if row.canEditTags {
                                AddPropertyButton(.tag) { changeStructure(.addTag($0, row: row.id)) }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if row.canRemove {
                            removeButton("trash", label: "Remove \(name) property", id: "remove-note-property-\(name)") {
                                _ = changeStructure(.removeProperty(row.id))
                            }
                        }
                    }
                } else if case .source(let source) = row.value {
                    sourceText(source)
                }
            }
        }
    }

    @ViewBuilder
    private func value(_ row: EditableProperties.Row, name: String) -> some View {
        switch row.value {
        case .scalar(let scalar):
            HStack(spacing: 5) {
                valueField(scalar, row: row, name: name)
                if row.canEditTags, !scalar.isEmpty {
                    removeTag(scalar, at: 0, row: row)
                }
            }
        case .identity(let value):
            let captureTime = name == "captured_at"
            HStack(spacing: 5) {
                Image(systemName: "lock")
                    .accessibilityHidden(true)
                sourceText(value)
            }
            .foregroundStyle(.secondary)
            .help(captureTime ? "Keep this time to verify the saved passage." : "This ID connects the note to its FolioWeft history.")
            .accessibilityLabel(captureTime ? "Capture time, \(value)" : "Note history ID, \(value)")
            .accessibilityIdentifier(captureTime ? "note-capture-time" : "note-history-id")
        case .list(let items):
            let values = items.isEmpty && !row.canEditTags ? [""] : items
            VStack(alignment: .leading, spacing: 4) {
                ForEach(values.indices, id: \.self) { index in
                    HStack(spacing: 5) {
                        valueField(values[index], row: row, name: name, item: index, emptyList: items.isEmpty)
                        if row.canEditTags {
                            removeTag(values[index], at: index, row: row)
                        }
                    }
                }
            }
        case .source(let source):
            sourceText(source)
                .help("Edit this value in Source mode")
        }
    }

    private func removeTag(_ tag: String, at index: Int, row: EditableProperties.Row) -> some View {
        let label = tag.isEmpty ? "Remove tag \(index + 1)" : "Remove tag \(tag)"
        return removeButton("xmark", label: label, id: "remove-note-tag-\(index)") {
            _ = changeStructure(.removeTag(index, row: row.id))
        }
    }

    private func removeButton(_ icon: String, label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle())
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    private func valueField(
        _ value: String, row: EditableProperties.Row, name: String, item: Int? = nil, emptyList: Bool = false
    ) -> some View {
        let label = item.map { "\(name) item \($0 + 1)" } ?? "\(name) value"
        let identifier = item.map { "note-property-value-\(name)-\($0)" } ?? "note-property-value-\(name)"
        let field = Field(row: row.id, item: item)
        let binding = Binding(get: { value }, set: { updated in
            if lastEditedField != field {
                lastEditedField = field
                editingSession = UUID()
            }
            changeValue(row, item, updated, editingSession)
        })
        let prompt = emptyList ? Text("Add first item") : nil
        return TextField(label, text: binding, prompt: prompt)
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)
            .autocorrectionDisabled()
            .id(field)
            .focused($focusedField, equals: field)
            .accessibilityLabel(label)
            .accessibilityIdentifier(identifier)
    }

    private func sourceText(_ text: String) -> some View {
        Text(text)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

struct AddPropertyButton: View {
    enum Kind {
        case property
        case tag

        var title: String { self == .property ? "Add property" : "Add tag" }
        var identifier: String { self == .property ? "note-property" : "note-tag" }
        var fieldLabel: String { self == .property ? "Property name" : "Tag" }
        var fieldIdentifier: String { self == .property ? "new-note-property-name" : "new-note-tag" }
    }

    let kind: Kind
    let offersTags: Bool
    let add: (String) -> String?
    @State private var inputShown = false

    init(_ kind: Kind, offersTags: Bool = false, add: @escaping (String) -> String?) {
        self.kind = kind
        self.offersTags = offersTags
        self.add = add
    }

    var body: some View {
        Button {
            inputShown = true
        } label: {
            Label(kind.title, systemImage: "plus")
                .padding(.horizontal, 7)
                .frame(height: 24)
                .contentShape(Rectangle())
        }
        .font(.system(size: 12, weight: .medium))
        .buttonStyle(WorkspaceToolStyle())
        .accessibilityIdentifier("add-\(kind.identifier)")
        .popover(isPresented: $inputShown, arrowEdge: .bottom) {
            PropertyInput(kind: kind, offersTags: offersTags) { value in
                guard inputShown else { return nil }
                if let error = add(value) { return error }
                inputShown = false
                return nil
            }
            .onExitCommand { inputShown = false }
        }
    }
}

private struct PropertyInput: View {
    let kind: AddPropertyButton.Kind
    let offersTags: Bool
    let submit: (String) -> String?
    @State private var value = ""
    @State private var error: String?
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(kind.fieldLabel, text: $value)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .focused($inputFocused)
                    .onSubmit { error = submit(value) }
                    .accessibilityIdentifier(kind.fieldIdentifier)
                Button("Add") { error = submit(value) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("confirm-add-\(kind.identifier)")
            }
            if offersTags {
                Button {
                    error = submit("tags")
                } label: {
                    Label("Tags", systemImage: "tag")
                }
                .buttonStyle(.borderless)
                .help("Add a tags property")
                .accessibilityIdentifier("add-tags-property")
            }
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(WorkspaceTheme.gold)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("add-\(kind.identifier)-error")
            }
        }
        .padding(12)
        .frame(width: 268)
        .onAppear { inputFocused = true }
    }
}

/// The native field editor can intercept save shortcuts and has its own text
/// history. Route these keys through the note while a property is being edited.
private struct FocusedPropertyShortcuts: NSViewRepresentable {
    typealias Action = (NoteProperties.Shortcut) -> Bool

    let perform: Action?

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.perform = perform
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.perform = nil
    }

    final class MonitorView: NSView {
        var perform: Action? { didSet { updateMonitor() } }
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateMonitor()
        }

        private func updateMonitor() {
            if window != nil && perform != nil {
                guard monitor == nil else { return }
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    self?.handle(event) == true ? nil : event
                }
            } else if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, window.isKeyWindow, event.window === window,
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, !editor.hasMarkedText(),
                  let key = event.charactersIgnoringModifiers?.lowercased(), let perform else { return false }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
            switch (key, modifiers) {
            case ("s", .command): return event.isARepeat || perform(.saveNote)
            case ("s", [.command, .shift]): return event.isARepeat || perform(.savePassage)
            case ("z", .command): return perform(.history(.undo))
            case ("z", [.command, .shift]): return perform(.history(.redo))
            default: return false
            }
        }
    }
}

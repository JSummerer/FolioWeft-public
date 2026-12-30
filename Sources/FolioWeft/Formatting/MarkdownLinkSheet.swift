import SwiftUI
import FolioWeftCore

struct MarkdownLinkSheet: View {
    private enum Field { case label, destination }
    let request: MarkdownSelectionRequest
    let targets: [MarkdownLinkTarget]
    let editor: MarkdownEditorConnection
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Field?
    @State private var draft: MarkdownLinkDraft
    @State private var query = ""
    @State private var selected = 0
    @State private var searching = false
    @State private var picked: MarkdownLinkTarget?
    @State private var alternateAddress = ""
    @State private var message: String?

    init(request: MarkdownSelectionRequest, session: VaultSession, editor: MarkdownEditorConnection) {
        self.request = request
        self.editor = editor
        var initial = MarkdownLinkDraft(request.selection, existing: request.selection.editableLink)
        if request.preferWiki && initial.original == nil { initial.style = .wiki }
        _draft = State(initialValue: initial)
        var choices: [MarkdownLinkTarget] = []
        if let source = session.reader.source, session.reader.page > 0, session.reader.page <= session.reader.pageCount {
            choices.append(.page(source, session.reader.page))
        }
        choices += NoteNavigation.linkableHeadings(in: request.selection.syntax).map(MarkdownLinkTarget.heading)
        choices += session.graph.nodes.map(\.path).sorted().map(MarkdownLinkTarget.file)
        targets = choices
    }

    private var path: VaultPath { request.selection.syntax.document.path }
    private var wiki: Bool { draft.style == .wiki }

    private var title: String {
        if draft.original == nil { return wiki ? "Insert Wikilink" : "Insert Link" }
        return wiki ? "Edit Wikilink" : "Edit Link"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(title)
                    .font(.title2.weight(.semibold))
                Spacer()
                if draft.original == nil && !draft.hasColumnSeparator {
                    Picker("Link format", selection: style) {
                        Text("Markdown").tag(MarkdownLinkDraft.Style.markdown).accessibilityIdentifier("link-markdown")
                        Text("Wikilink").tag(MarkdownLinkDraft.Style.wiki).accessibilityIdentifier("link-wiki")
                    }
                    .pickerStyle(.segmented).fixedSize().labelsHidden()
                    .controlSize(.small)
                    .accessibilityIdentifier("link-format")
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    Text(wiki ? "Alias" : "Label")
                    TextField(wiki ? "Use the destination" : "Link text", text: $draft.label)
                        .focused($focused, equals: .label)
                        .accessibilityLabel(wiki ? "Alias" : "Label")
                        .accessibilityIdentifier("link-label")
                }
                GridRow {
                    Text("Destination")
                    TextField(wiki ? "Note, file or #heading" : "URL or relative path", text: $draft.destination)
                        .focused($focused, equals: .destination)
                        .accessibilityLabel("Destination")
                        .accessibilityIdentifier("link-destination")
                }
            }
            .onSubmit(apply)
            Divider()
            vaultFiles
            HStack {
                if let message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(draft.original == nil ? title : "Apply", action: apply)
                    .keyboardShortcut(searching ? nil : .defaultAction)
                    .disabled(draft.change() == nil)
                    .accessibilityIdentifier("link-apply")
            }
            .frame(height: 34)
        }
        .padding(22)
        .frame(width: 440)
        .background(WorkspaceTheme.panel)
        .onAppear { focused = draft.label.isEmpty ? .label : .destination }
    }

    private func apply() {
        guard draft.change() != nil else { return }
        if !editor.apply(draft, for: request) {
            message = "Check the address or reopen the link editor if the note changed."
        }
    }

    // Keep typed addresses independently. Only a choice from this picker
    // can be safely expressed in the other notation without asking again.
    private var style: Binding<MarkdownLinkDraft.Style> {
        Binding { draft.style } set: { next in
            guard draft.original == nil, next != draft.style else { return }
            if let picked, draft.destination == picked.address(draft.style, from: path) {
                draft.style = next
                choose(picked)
            } else {
                let current = draft.destination
                draft.destination = alternateAddress
                alternateAddress = current
                draft.style = next
                message = nil
            }
        }
    }

    private func choose(_ target: MarkdownLinkTarget) {
        guard let address = target.address(draft.style, from: path) else {
            message = "This file name needs a Markdown link."
            draft.destination = ""
            return
        }
        draft.suggest(label: target.label)
        draft.destination = address
        picked = target
        message = nil
        focused = .destination
    }

    // The result area stays the same height as the query changes.
    private var vaultFiles: some View {
        let matches = query.isEmpty ? targets : targets.filter { $0.title.localizedStandardContains(query) }
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                WorkspaceSearchField(text: $query, focusOnAppear: false, prompt: "Find a note, PDF or #heading",
                                     identifier: "link-vault-search", editing: { searching = $0 },
                                     move: { step in
                    if !matches.isEmpty { selected = (selected + step + matches.count) % matches.count }
                }, submit: {
                    if matches.indices.contains(selected) { choose(matches[selected]) }
                }, cancel: { dismiss() })
            }
            .padding(.horizontal, 8).frame(height: 26)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .onChange(of: query) { selected = 0 }
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(matches.indices, id: \.self) { index in
                            result(matches[index], active: searching && index == selected)
                        }
                        if matches.isEmpty { Text("No matching destinations").foregroundStyle(.secondary).padding(5) }
                    }
                }
                .onChange(of: selected) { reader.scrollTo(selected) }
                .onChange(of: query) { if !matches.isEmpty { reader.scrollTo(0, anchor: .top) } }
            }
            .frame(height: 116)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 5))
        }
    }

    private func result(_ target: MarkdownLinkTarget, active: Bool) -> some View {
        Button { choose(target) } label: {
            HStack(spacing: 8) {
                Image(systemName: target.symbol).frame(width: 18).foregroundStyle(WorkspaceTheme.accent)
                Text(target.title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if active { Image(systemName: "return").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 7).frame(height: 28)
            .background(active ? WorkspaceTheme.accent.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(target.title)
        .accessibilityLabel(target.title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier(target.identifier)
    }
}

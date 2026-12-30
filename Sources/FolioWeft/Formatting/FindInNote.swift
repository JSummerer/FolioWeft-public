import SwiftUI

struct FindInNoteButton: View {
    let editor: MarkdownEditorConnection
    let tab: UUID

    var body: some View {
        let open = editor.navigation?.tab == tab
        Button {
            if open { editor.finishFind() }
            else { editor.find(in: tab) }
        } label: {
            Image(systemName: "text.magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 28).contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle(selected: open))
        .help("Find in Note and Jump to Heading (⌥⌘F)")
        .accessibilityLabel("Find in Note and Jump to Heading")
        .accessibilityIdentifier("find-in-note")
    }
}

extension View {
    /// Keep the query and editor in the same key window. A transient popover
    /// can go away while the user is still typing into its field.
    func noteFinder(_ editor: MarkdownEditorConnection, tab: UUID, sourceMode: Bool) -> some View {
        overlay {
            if let navigation = editor.navigation, navigation.tab == tab, navigation.sourceMode == sourceMode {
                @Bindable var editor = editor
                GeometryReader { area in
                    ZStack(alignment: .topTrailing) {
                        Color.clear.contentShape(Rectangle()).onTapGesture { editor.finishFind() }
                        FindInNote(navigation: navigation, height: area.size.height - 16,
                                   close: { editor.finishFind() },
                                   choose: { result in
                                       if editor.navigation?.id == navigation.id { editor.finishFind(choosing: result) }
                                   }, query: $editor.findQuery)
                            .frame(width: min(358, max(0, area.size.width - 32)))
                            .background(WorkspaceTheme.canvas, in: RoundedRectangle(cornerRadius: 10))
                            .overlay { RoundedRectangle(cornerRadius: 10).stroke(WorkspaceTheme.line, lineWidth: 1) }
                            .shadow(color: .black.opacity(0.14), radius: 11, y: 5)
                            .padding(.trailing, 16)
                            .padding(.top, 6)
                    }
                }
                .id(navigation.id)
                .onDisappear {
                    if editor.navigation?.id == navigation.id { editor.navigation = nil }
                }
            }
        }
    }
}

private struct FindInNote: View {
    let navigation: NoteNavigation
    let height: CGFloat
    let close: () -> Void
    let choose: (NoteNavigation.Result) -> Void
    @Binding var query: String
    @State private var matches: [NoteNavigation.Result] = []
    @State private var completed: String?
    @State private var pendingReturn: String?
    @State private var selected = 0
    @State private var hoveredRow: Int?
    @State private var focusRequest = 0

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(WorkspaceTheme.muted)
                WorkspaceSearchField(text: $query, focusRequest: focusRequest, prompt: "Find in note or jump to heading",
                                     identifier: "note-find-query", move: step, submit: go, cancel: close)
                if !query.isEmpty {
                    Button { query = ""; focusRequest += 1 } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(WorkspaceTheme.muted)
                        .accessibilityLabel("Clear search")
                        .accessibilityIdentifier("clear-note-find")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .workspaceField(focused: true, radius: 6)
            HStack {
                Text(query.isEmpty ? "Headings" : "Matches")
                    .fontWeight(.medium)
                Spacer()
                if completed == query && !matches.isEmpty {
                    Text("\(selected + 1) of \(matches.count)").monospacedDigit()
                        .accessibilityIdentifier("note-find-count")
                    direction("Previous", arrow: "up", step: -1)
                    direction("Next", arrow: "down", step: 1)
                }
                Button { close() } label: {
                    Text("Done").padding(.horizontal, 6).frame(height: 22)
                }
                .buttonStyle(WorkspaceToolStyle())
                .help("Close Find (Esc)")
                .accessibilityIdentifier("close-note-find")
            }
            .font(.callout)
            .foregroundStyle(WorkspaceTheme.muted)
            .padding(.horizontal, 4)
            .frame(height: 22)
            results
        }
        .padding(12)
        .onExitCommand(perform: close)
        .task(id: query) {
            let search = query
            let job = Task.detached(priority: .userInitiated) { [navigation] in navigation.results(search) }
            let items = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard !Task.isCancelled, search == query else { return }
            matches = items
            selected = items.firstIndex(where: { $0.range.location >= navigation.caret }) ?? 0
            completed = search
            // Return can beat a large search. Honour it only for the exact
            // query still in the field and never jump on an old result.
            if pendingReturn == search, items.indices.contains(selected) {
                choose(items[selected])
            }
            pendingReturn = nil
        }
        .onChange(of: query) { if pendingReturn != query { pendingReturn = nil } }
    }

    @ViewBuilder private var results: some View {
        if query != completed || matches.isEmpty {
            Text(query != completed ? "Searching…" : query.isEmpty ? "No headings. Type to find text." : "No matches in this view.")
                .foregroundStyle(WorkspaceTheme.muted).frame(maxWidth: .infinity, minHeight: min(62, max(30, height - 93)))
        } else {
            ScrollViewReader { reader in
                ScrollView {
                    // ForEach already supplies scroll identities. An extra .id on each
                    // button made a jump to the last match build all preceding rows.
                    LazyVStack(spacing: 1) {
                        ForEach(matches.indices, id: \.self) { index in
                            result(matches[index], index: index)
                        }
                    }
                }
                .frame(height: min(CGFloat(min(matches.count, 7)) * 30, max(30, height - 93)))
                .onChange(of: selected, initial: true) { reader.scrollTo(selected, anchor: .center) }
            }
        }
    }

    private func result(_ item: NoteNavigation.Result, index: Int) -> some View {
        let snippet = navigation.snippet(item)
        return Button {
            selected = index
            go()
        } label: {
            HStack(spacing: 8) {
                if let level = item.level {
                    Text("H\(level)").font(.caption.monospaced()).foregroundStyle(WorkspaceTheme.muted)
                        .padding(.leading, CGFloat(level - 1) * 9)
                }
                Text("\(Text(snippet.0).foregroundStyle(WorkspaceTheme.muted))\(Text(snippet.1).fontWeight(.medium))\(Text(snippet.2).foregroundStyle(WorkspaceTheme.muted))")
                    .lineLimit(1)
                Spacer(minLength: 0)
                if selected == index {
                    Image(systemName: "return").font(.caption).foregroundStyle(WorkspaceTheme.accent)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 29)
            .background(index == selected ? WorkspaceTheme.accent.opacity(0.14)
                        : hoveredRow == index ? WorkspaceTheme.muted.opacity(0.10) : .clear,
                        in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { hoveredRow = index }
            else if hoveredRow == index { hoveredRow = nil }
        }
        .accessibilityAddTraits(index == selected ? .isSelected : [])
        .accessibilityIdentifier("note-find-result-\(index)")
    }

    private func direction(_ label: String, arrow: String, step delta: Int) -> some View {
        Button { step(delta) } label: {
            Image(systemName: "chevron." + arrow).frame(width: 22, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle())
        .help("\(label) match (\(arrow == "up" ? "↑" : "↓"))")
        .accessibilityLabel(label)
        .accessibilityIdentifier("note-find-" + arrow)
    }

    private func step(_ delta: Int) {
        guard completed == query, !matches.isEmpty else { return }
        selected = (selected + delta + matches.count) % matches.count
    }

    private func go() {
        guard completed == query else {
            pendingReturn = query
            return
        }
        guard matches.indices.contains(selected) else { return }
        choose(matches[selected])
    }
}

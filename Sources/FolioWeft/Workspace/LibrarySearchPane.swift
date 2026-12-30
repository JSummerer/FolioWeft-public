import FolioWeftCore
import SwiftUI

/// A field editor is shared by all NSTextFields in a window. Remember its
/// client, not the editor that Search itself is about to borrow.
@Observable @MainActor
final class LibrarySearchFocus {
    var request = 0
    @ObservationIgnored private weak var previous: NSView?

    init() {
        let view = NSApp.keyWindow?.firstResponder as? NSView
        if let field = view as? NSTextView, field.isFieldEditor {
            previous = field.delegate as? NSView
        } else {
            previous = view
        }
    }

    func restore() {
        // Wait for the covered controls to become enabled again.
        DispatchQueue.main.async { [weak previous] in
            guard let previous, let window = previous.window, window.isKeyWindow,
                  !previous.isHiddenOrHasHiddenAncestor else { return }
            window.makeFirstResponder(previous)
        }
    }
}

struct LibrarySearchPane: View {
    @Bindable var search: LibrarySearch
    let session: VaultSession
    let focus: LibrarySearchFocus
    let exit: () -> Void
    let didOpenItem: (IndexedNode) -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme
    @State private var focused = false
    @State private var choosingFilter = false
    @State private var choosingProperty = false
    @State private var showSkipped = false
    @State private var resultHeight: CGFloat = 180
    private var tools = WorkspaceTools()

    var body: some View {
        let request = search.request
        GeometryReader { area in
            ZStack(alignment: .top) {
                Color.black.opacity(scheme == .light ? 0.16 : 0.42)
                    .onTapGesture(perform: exit)
                    .accessibilityHidden(true)
                VStack(spacing: 0) {
                    header
                    WorkspaceTheme.line.frame(height: 1)
                    results
                        .frame(maxWidth: .infinity, maxHeight: visibleResults.rows.isEmpty ? 136 : resultHeight)
                    WorkspaceTheme.line.frame(height: 1)
                    footer
                }
                .frame(maxWidth: 800)
                .background(WorkspaceTheme.searchPanel)
                .clipShape(PixelPlate(step: 4))
                .overlay { PixelPlate(step: 4).stroke(WorkspaceTheme.line).allowsHitTesting(false) }
                .shadow(color: .black.opacity(scheme == .light ? 0.18 : 0.40), radius: 26, y: 12)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Search vault")
                .accessibilityIdentifier("vault-search")
                .padding(.horizontal, 32)
                // Keep the field still while the results grow downwards.
                .padding(.top, min(120, area.size.height * 0.12))
                .padding(.bottom, 32)
            }
        }
        .onExitCommand(perform: cancel)
        .onChange(of: choosingProperty || showSkipped) {
            if choosingProperty || showSkipped { search.endNavigation() }
            else { focus.request += 1 }
        }
        .onChange(of: scenePhase) { if scenePhase != .active { search.endNavigation() } }
        .onDisappear { search.dismiss() }
        .task(id: request) {
            guard search.pending else { return }
            if !search.browsing && search.rows.isEmpty {
                do { try await Task.sleep(for: .milliseconds(65)) }
                catch { return }
            }
            if let node = await search.load(request), focused, scenePhase == .active {
                open(node, from: request)
            }
        }
    }

    private func open(_ node: IndexedNode, from request: UUID) {
        let location = search.selectedLocation
        if search.open(node, from: request, using: { session.openSearchResult($0, at: location) }) {
            didOpenItem(node)
        }
    }

    private func cancel() {
        if showSkipped { showSkipped = false }
        else if !choosingProperty { exit() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                field
                Button(action: exit) {
                    key("Esc")
                        .frame(width: 42, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceToolStyle())
                .help("Close Search (Esc)")
                .accessibilityLabel("Close Search")
                .accessibilityIdentifier("close-search")
            }
            .padding(.leading, 22)
            .padding(.trailing, 16)
            .frame(height: 60)
            WorkspaceTheme.line.frame(height: 1)
            HStack(spacing: 8) {
                if tools.searchFilters {
                    filters
                    if !search.properties.isEmpty { propertyFilters }
                }
                Spacer(minLength: 0)
                if search.filtered && tools.searchFilters {
                    Button {
                        search.clearFilters()
                        focus.request += 1
                    } label: {
                        Text("Clear filters")
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                    }
                    .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                    .fixedSize()
                    .accessibilityIdentifier("clear-search-filters")
                }
                heading
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.leading, 12)
            .padding(.trailing, 22)
            .frame(height: tools.searchFilters ? 42 : 34)
            if !search.browsing && !search.filtered {
                Group {
                    if let warning = session.pdfIndexWarning {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(WorkspaceTheme.gold)
                    } else if session.remainingPDFs > 0 {
                        Label("Indexing page text · \(session.remainingPDFs) PDFs left", systemImage: "doc.text.magnifyingglass")
                            .foregroundStyle(WorkspaceTheme.muted)
                    }
                }
                .font(.callout)
                .padding(.horizontal, 23)
                .padding(.bottom, 10)
            }
        }
    }

    private var field: some View {
        HStack(spacing: 12) {
            PixelGlyph.search
                .foregroundStyle(focused ? WorkspaceTheme.accent : WorkspaceTheme.muted)
                .frame(width: 16)
                .accessibilityHidden(true)
            WorkspaceSearchField(text: $search.query, focusRequest: focus.request, fontSize: 19,
                                 prompt: "Search notes and PDFs", identifier: "search-field", editing: { active in
                focused = active
                if !active { search.endNavigation() }
            }, move: search.move, submit: {
                if let node = search.submit() { open(node, from: search.request) }
            }, cancel: cancel)
            .accessibilityHint("Use arrow keys to select a result and Return to open it.")
            .help(search.query.isEmpty ? "Search Vault (⌘F)" : search.query)
            if !search.query.isEmpty {
                Button {
                    search.query = ""
                    focus.request += 1
                } label: {
                    PixelGlyph.close
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceToolStyle())
                .help("Clear search text")
                .accessibilityLabel("Clear search text")
                .accessibilityIdentifier("clear-search")
            }
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { if !focused { focus.request += 1 } }
    }

    @ViewBuilder private var filters: some View {
        Button { choosingFilter = true } label: {
            HStack(spacing: 7) {
                PixelGlyph.filter.frame(width: 16)
                Text(search.filter.title)
                PixelGlyph.chevron
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
        }
        .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text, selected: search.filter != .all))
        .background(SearchFilterMenu(presented: $choosingFilter, selection: $search.filter))
        .keyboardShortcut("f", modifiers: [.command, .shift])
        .fixedSize()
        .accessibilityLabel("Filter search")
        .accessibilityValue(search.filter.title)
        .accessibilityIdentifier("search-filter")
        .help("Filter search (⇧⌘F) · \(search.filter.hint)")
        .onChange(of: search.filter) { focus.request += 1 }
        WorkspaceTheme.line.frame(width: 1, height: 14)
        Button { choosingProperty = true } label: {
            HStack(spacing: 7) {
                PixelGlyph.tag
                Text("Property")
            }
            .fixedSize()
            .padding(.horizontal, 8)
            .frame(height: 28)
        }
        .buttonStyle(WorkspaceToolStyle())
        .keyboardShortcut("p", modifiers: [.command, .shift])
        .help("Filter by property or tag (⇧⌘P)")
        .accessibilityLabel("Filter by property or tag")
        .accessibilityIdentifier("add-property-filter")
        .popover(isPresented: $choosingProperty) {
            PropertyFilterPicker(search: search) { field in
                choosingProperty = false
                search.addProperty(field)
            }
        }
    }

    private var propertyFilters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(search.properties, id: \.self) { field in
                    let label = field.value.map { field.name == "tags" ? "#\($0)" : "\(field.name) = \($0)" }
                        ?? "Has \(field.name)"
                    Button {
                        search.removeProperty(field)
                        focus.request += 1
                    } label: {
                        HStack(spacing: 6) {
                            Text(verbatim: label).lineLimit(1).truncationMode(.middle).frame(maxWidth: 200)
                            PixelGlyph.close
                        }
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                    }
                    .buttonStyle(WorkspaceToolStyle(selected: true))
                    .help("Remove filter · \(label)")
                    .accessibilityLabel("Remove filter · \(label)")
                    .accessibilityIdentifier("remove-filter-\(field.name)-\(field.value ?? "")")
                }
            }
        }
        .defaultScrollAnchor(.trailing)
        .frame(height: 28)
    }

    private var visibleResults: LibrarySearch.Results { search.previous ?? search.results }

    @ViewBuilder private var results: some View {
        let list = visibleResults
        if search.failed {
            status("Search is unavailable. Refresh the vault and try again.")
        } else if list.rows.isEmpty {
            if search.pending {
                DelayedSearchProgress()
            } else if search.terms.count == 1, let term = search.terms.first, term.count < 3 {
                status("Keep typing to match the start of a word. Shorter words need an exact match.")
            } else if !search.properties.isEmpty {
                status("No notes match all filters. Remove a filter to broaden the search.")
            } else if search.browsing {
                status(search.filter.empty)
            } else {
                status(search.filter == .all
                    ? "No results. Try another word or the start of a word."
                    : "No matches in this filter. Clear it to search the whole vault.")
            }
        } else {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(list.items) { item in
                            LibraryRow(item: item, session: session, results: list) { location in
                                if search.open(item.match.node, from: list.id, using: {
                                    session.openSearchResult($0, at: location)
                                }) { didOpenItem(item.match.node) }
                            }
                        }
                        if list.hasMore {
                            Button(action: search.showMore) {
                                HStack {
                                    PixelGlyph.chevron
                                    Text("Show more results")
                                }
                                .font(.system(size: 13, weight: .medium))
                                .frame(maxWidth: .infinity, minHeight: 36)
                            }
                            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                            .disabled(search.pending)
                            .accessibilityIdentifier("more-search-results")
                        }
                    }
                    .padding(8)
                    .onGeometryChange(for: CGFloat.self) { min(540, max(112, ceil($0.size.height))) } action: {
                        resultHeight = $0
                    }
                }
                .onChange(of: search.results.cursor, initial: true) {
                    if let target = search.results.cursor { reader.scrollTo(target) }
                }
                .onChange(of: focused) {
                    if focused, let target = search.results.cursor { reader.scrollTo(target) }
                }
            }
            .disabled(search.previous != nil)
            .accessibilityHidden(search.previous != nil)
            .accessibilityIdentifier("vault-search-results")
        }
    }

    private var heading: some View {
        let count = search.rows.count
        return Group {
            if search.previous != nil {
                Text("Searching…")
            } else if search.showingRecents && count > 0 {
                Text("Recent captures")
            } else if count > 0 {
                Text(count == 1 ? "1 result" : "\(count)\(search.hasMore ? "+" : "") results")
            }
        }
        .font(.system(size: 12, weight: .medium))
        .monospacedDigit()
        .foregroundStyle(WorkspaceTheme.muted)
        .fixedSize()
        .accessibilityAddTraits(.isHeader)
    }

    private var footer: some View {
        HStack(spacing: 18) {
            HStack(spacing: 12) {
                PixelGlyph.book.frame(width: 16).foregroundStyle(WorkspaceTheme.accent).accessibilityHidden(true)
                Text(verbatim: session.root.lastPathComponent).lineLimit(1).truncationMode(.middle)
            }
            .help(session.root.path)
            if !session.skippedNotes.isEmpty {
                SkippedNotesButton(paths: session.skippedNotes, showing: $showSkipped)
            }
            Spacer()
            if let match = search.selectedMatch {
                if match.hits.count > 1 {
                    let action = search.results.extraHits(for: match) == 0 ? "Expand" : "Collapse"
                    Button { search.toggleMatches(for: match.path) } label: {
                        HStack(spacing: 7) {
                            key("⌘↩")
                            Text(action)
                        }
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: .command)
                    .fixedSize()
                    .accessibilityLabel("Command Return · \(action) matches")
                    .accessibilityIdentifier("search-matches-hint")
                }
                let hint = match.openHint(at: search.selectedLocation)
                HStack(spacing: 7) {
                    key("↩")
                    Text(hint)
                }
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Return · \(hint)")
                .accessibilityIdentifier("search-open-hint")
            }
            if search.selectedMatch != nil || search.previous != nil {
                HStack(spacing: 4) {
                    key("↑")
                    key("↓")
                    Text("Select").padding(.leading, 3)
                }
                .fixedSize()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Up and down arrows select a result")
                .accessibilityIdentifier("search-arrow-hint")
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(WorkspaceTheme.muted)
        .padding(.horizontal, 22)
        .frame(height: 42)
        .background(WorkspaceTheme.panel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("search-footer")
    }

    private func key(_ label: String) -> some View {
        Text(verbatim: label)
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .padding(.horizontal, 6)
            .frame(minWidth: 22, minHeight: 21)
            .background(WorkspaceTheme.searchPanel, in: PixelPlate(step: 1))
            .overlay { PixelPlate(step: 1).stroke(WorkspaceTheme.muted.opacity(0.42)) }
    }

    private func status(_ text: String) -> some View {
        Text(text)
            .font(.body)
            .foregroundStyle(WorkspaceTheme.muted)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("search-status")
    }
}

/// A SwiftUI Menu ignores the key equivalent of its label. Anchor the same
/// native menu to the button for both a click and Shift-Command-F.
private struct SearchFilterMenu: NSViewRepresentable {
    @Binding var presented: Bool
    @Binding var selection: LibraryFilter

    final class Anchor: NSView {
        private var choice: LibraryFilter?

        func pick(_ current: LibraryFilter) -> LibraryFilter? {
            let menu = NSMenu()
            for filter in LibraryFilter.allCases {
                let item = menu.addItem(withTitle: filter.title, action: #selector(choose), keyEquivalent: "")
                item.target = self
                item.representedObject = filter
                item.state = filter == current ? .on : .off
            }
            choice = nil
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -3), in: self)
            return choice
        }

        @objc private func choose(_ sender: NSMenuItem) {
            choice = sender.representedObject as? LibraryFilter
        }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ anchor: Anchor, context: Context) {
        guard presented else { return }
        DispatchQueue.main.async { [weak anchor] in
            guard presented, let anchor, anchor.window != nil else { return }
            presented = false
            if let picked = anchor.pick(selection) { selection = picked }
        }
    }
}

private extension LibraryFilter {
    var title: String {
        switch self {
        case .all: "All items"
        case .quickCaptures: "Quick captures"
        case .savedPassages: "Saved passages"
        case .pdfCitations: "Cites a PDF page"
        case .unresolved: "Unresolved links"
        case .noBacklinks: "No backlinks"
        }
    }

    var hint: String {
        switch self {
        case .all: "Browse recent captures or add words or properties to search the vault."
        case .quickCaptures: "Text and links saved with Quick Capture."
        case .savedPassages: "Passages and pages saved from the PDF reader."
        case .pdfCitations: "Indexed Markdown links ending in #page=N, including passages. Excludes selection links and PDF wikilinks."
        case .unresolved: "Open Connections to inspect missing, ambiguous or unreadable targets and unsupported paths."
        case .noBacklinks: "Notes with no incoming link from another note. Self-links don’t count."
        }
    }

    var empty: String {
        switch self {
        case .all: "Type a title or a few words from a note or PDF."
        case .quickCaptures: "No quick captures yet."
        case .savedPassages: "No saved passages yet."
        case .pdfCitations: "No indexed PDF page citations."
        case .unresolved: "No unresolved links in indexed notes."
        case .noBacklinks: "No notes without backlinks."
        }
    }
}

private struct DelayedSearchProgress: View {
    @State private var visible = false

    var body: some View {
        Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if visible { ProgressView("Searching…").controlSize(.small).padding(14) }
            }
            .task {
                do { try await Task.sleep(for: .milliseconds(220)) }
                catch { return }
                visible = true
            }
    }
}

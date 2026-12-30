import AppKit
import FolioWeftCore
import SwiftUI

struct EditorFocus: Equatable {
    private let id = UUID()
    let tabID: UUID
    var offset: Int?
    var fragment: String?
    var paragraph: NSRange?
    var expectedText: String?
}

enum MarkdownHistoryAction {
    case undo
    case redo
}

/// The workspace menu and the note controls share one live editing target.
@MainActor
@Observable
final class MarkdownEditorConnection {
    // Both windows borrow the same text view and undo stack for a given tab.
    // Each has its own focused command target, sheet and formatting state.
    @MainActor
    final class Tabs {
        fileprivate var editors: [UUID: MarkdownTabEditor] = [:]
        var pendingPositions: [UUID: EditorReadingPosition] = [:]
        /// The last text copied from a note of this vault, for the clipboard and for a drag.
        fileprivate var copied: [NSPasteboard.Name: (change: Int, markdown: CopiedMarkdown)] = [:]

        func readingPosition(for id: UUID) -> EditorReadingPosition? {
            pendingPositions[id] ?? editors[id]?.readingPosition()
        }

        func keep(_ open: Set<UUID>) {
            for (id, editor) in editors where !open.contains(id) { editor.discardHistory() }
            editors = editors.filter { open.contains($0.key) }
            pendingPositions = pendingPositions.filter { open.contains($0.key) }
        }
    }

    struct DocumentChrome: Equatable {
        struct CitationKey: Equatable {
            let target: VaultPath
            let page: Int
        }

        let tab: UUID
        let path: VaultPath
        let frontMatter: Data?
        let primaryCitation: CitationKey?
        let pdfCitations: [CitationKey]
        let hasPassageEnd: Bool
        let needsReason: Bool

        init(tab: UUID, document: NoteDocument) {
            self.tab = tab
            path = document.path
            frontMatter = document.frontMatter.map { Data($0.utf8) }
            primaryCitation = document.primaryCitation.flatMap { link in
                link.pdfPage.map { CitationKey(target: link.target, page: $0) }
            }
            pdfCitations = document.links.compactMap { link in
                link.pdfPage.map { CitationKey(target: link.target, page: $0) }
            }
            hasPassageEnd = document.passageEnd != nil
            needsReason = document.metadata.isPassage && document.reason == nil
                && document.body.first?.isNewline == true
        }
    }

    let tabs: Tabs
    init(tabs: Tabs = Tabs()) { self.tabs = tabs }

    @ObservationIgnored weak var host: MarkdownEditorHost?
    var status = FormattingStatus() {
        didSet { if activeTab != status.tab { activeTab = status.tab } }
    }
    var linkRequest: MarkdownSelectionRequest?
    var tableRequest: MarkdownSelectionRequest?
    var toolbar = ToolbarState() {
        didSet {
            let next = toolbar.brush != nil ? toolbar.canApply : nil
            if paintReady != next { paintReady = next }
        }
    }
    /// Narrow menu-validation triggers so caret formatting changes don't
    /// invalidate root window commands on every selection move.
    private(set) var activeTab: UUID?
    private(set) var paintReady: Bool?
    var navigation: NoteNavigation?
    var findQuery = ""
    var linkFocus: EditorFocus?
    var notice: String?

    /// A search result may have asked for a paragraph of this tab already.
    func focus(_ tab: UUID) {
        if linkFocus?.tabID != tab { linkFocus = EditorFocus(tabID: tab) }
    }

    @ObservationIgnored private(set) var parsed: (tab: UUID, document: NoteDocument)?
    @ObservationIgnored private var pendingSyncTab: UUID?
    private(set) var chrome: DocumentChrome?
    private var parseSettled: UInt64 = 0

    func present(_ document: NoteDocument, in tab: UUID) {
        let sameParsed = parsed?.tab == tab && parsed?.document.path == document.path
            && parsed?.document.markdown.sameUTF8(document.markdown) == true
        if !sameParsed { parsed = (tab, document) }
        let next = DocumentChrome(tab: tab, document: document)
        if chrome != next { chrome = next }
        if pendingSyncTab == tab {
            pendingSyncTab = nil
            parseSettled &+= 1
        }
    }

    func hasPassageEnd(for tab: UUID) -> Bool {
        if let chrome, chrome.tab == tab { return chrome.hasPassageEnd }
        return parsed?.tab == tab && parsed?.document.passageEnd != nil
    }

    /// A returning tab already owns its parse before the next status update.
    /// Observe only chrome-visible metadata so ordinary body typing never
    /// invalidates the surrounding SwiftUI workspace; if the view renders
    /// before a deferred parse catches up, subscribe once to `parseSettled`.
    func parsedDocument(for tab: UUID, path: VaultPath, text: String) -> NoteDocument? {
        _ = chrome
        if let document = tabs.editors[tab]?.document,
           document.path.value.sameUTF8(path.value),
           document.markdown.sameUTF8(text) {
            if pendingSyncTab == tab { pendingSyncTab = nil }
            return document
        }
        guard let published = parsed, published.tab == tab,
              published.document.path.value.sameUTF8(path.value) else {
            _ = parseSettled
            pendingSyncTab = tab
            return nil
        }
        if published.document.markdown.sameUTF8(text) {
            if pendingSyncTab == tab { pendingSyncTab = nil }
        } else {
            _ = parseSettled
            pendingSyncTab = tab
        }
        return published.document
    }

    // SwiftUI can draw the destination before AppKit transfers first responder.
    // Keep its selection visible for that frame. Commands still require target().
    func barStatus(for tab: UUID) -> FormattingStatus {
        if status.tab == tab { return status }
        guard status.tab != nil, let last = tabs.editors[tab]?.lastFormatting else { return FormattingStatus() }
        return last
    }

    func barControls(for tab: UUID) -> ToolbarState {
        if toolbar.tab == tab { return toolbar }
        return ToolbarState(tab: tab, view: toolbar.tab == nil ? nil : tabs.editors[tab]?.textView)
    }

    func forgetClosedTabs(keeping open: Set<UUID>) {
        if let tab = parsed?.tab, !open.contains(tab) { parsed = nil }
        if let tab = chrome?.tab, !open.contains(tab) { chrome = nil }
        if let tab = navigation?.tab, !open.contains(tab) { navigation = nil }
        if let tab = linkRequest?.tab, !open.contains(tab) { linkRequest = nil }
        if let tab = tableRequest?.tab, !open.contains(tab) { tableRequest = nil }
        if let tab = toolbar.tab, !open.contains(tab) { toolbar = ToolbarState() }
        if let tab = linkFocus?.tabID, !open.contains(tab) { linkFocus = nil }
        if let tab = status.tab, !open.contains(tab) { status = FormattingStatus() }
    }

    func endTyping() {
        host?.endTyping()
    }

    var canMove: Bool { linkRequest == nil && tableRequest == nil && host?.isComposing != true }

    func prepareToMove() {
        navigation = nil
        host?.endTyping(moving: true)
    }

    func find(in tab: UUID) {
        guard linkRequest == nil, tableRequest == nil else { return }
        findQuery = ""
        navigation = host?.navigation(tab)
    }

    func isEditing(_ tab: UUID) -> Bool { host?.isEditing(tab) == true }

    func finishFind(choosing result: NoteNavigation.Result? = nil) {
        guard let search = navigation else { return }
        navigation = nil
        host?.finishFind(search, choosing: result)
    }

    func perform(_ command: MarkdownCommand, tabID: UUID) {
        host?.perform(command, tabID: tabID)
    }

    func apply(_ draft: MarkdownLinkDraft, for request: MarkdownSelectionRequest) -> Bool {
        guard linkRequest?.id == request.id, host?.apply(draft, for: request) == true else { return false }
        linkRequest = nil
        return true
    }

    func updateDraft(tabID: UUID, before: String, after: String, group: UUID, name: String) {
        host?.updateDraft(tabID: tabID, before: before, after: after, group: group, name: name)
    }

    /// Connections and both comparison previews enter the same tab history.
    func addLink(to match: RelatedNote, in session: VaultSession) -> EditorFocus? {
        guard let tab = session.tabID(for: match.anchor), let host, !host.isComposing,
              tabs.editors[tab] != nil, let text = session.linkDraft(match) else { return nil }
        host.updateDraft(tabID: tab, before: session.editorText, after: text, group: UUID(), name: "Add Link")
        session.editorText = text
        return EditorFocus(tabID: tab, offset: text.utf16.count)
    }

    func performHistory(_ action: MarkdownHistoryAction, tabID: UUID) -> Bool {
        host?.performHistory(action, tabID: tabID) ?? false
    }
}

struct MarkdownEditor: NSViewRepresentable {
    let id: UUID
    let path: VaultPath
    let text: String
    let sourceMode: Bool
    let focus: EditorFocus?
    let textChanged: (String) -> Void
    let follow: (NoteLink) -> Void
    var connection: MarkdownEditorConnection? = nil
    var isActive = true
    var isCurrent: ((String) -> Bool)?
    var controls: EditorControls?
    var pointSize = EditorTypography.standard
    var ownsTab: (() -> Bool)?
    var vaultFiles: (() -> Set<VaultPath>)?
    var history: (() -> VaultMoves.WorkspaceHistory?)?
    /// Asks the disk. The index can be behind a change in Finder.
    var fileExists: ((VaultPath) -> Bool)?
    var quickEditLink: ((NoteLink) -> Void)?
    var openedDocument: NoteDocument?
    var pdfDrop: PDFDrop?

    func makeNSView(context: Context) -> MarkdownEditorHost {
        MarkdownEditorHost()
    }

    func updateNSView(_ host: MarkdownEditorHost, context: Context) {
        host.display(self)
    }

    static func dismantleNSView(_ host: MarkdownEditorHost, coordinator: ()) {
        host.releaseEditor()
    }
}

/// Keeps one undo stack, selection and scroll view for each open tab.
final class MarkdownEditorHost: NSView {
    private var tabs = MarkdownEditorConnection.Tabs()
    private var editors: [UUID: MarkdownTabEditor] { tabs.editors }
    // Closing a tab can prune the shared registry before this host updates.
    // Keep hold of its actual view until we remove it or another host takes it.
    private var attached: MarkdownTabEditor?
    var isComposing: Bool { attached?.textView.isComposing == true }
    var writingColumn: NSRect? {
        guard let editor = attached, editor.scrollView.superview === self else { return nil }
        return bounds.insetBy(dx: editor.textView.textContainerInset.width, dy: 0)
    }
    private var visibleTab: UUID?
    private var lastFocus: EditorFocus?
    private var isActive = true
    private weak var connection: MarkdownEditorConnection?
    private var vaultFiles: (() -> Set<VaultPath>)?
    private var updateScheduled = false
    private var inspecting: Task<Void, Never>?
    private var pendingFocus: (() -> Void)?
    private var focusScheduled = false

    // SwiftUI can construct the replacement host a run-loop turn before it
    // has either a window or a usable frame. Wait for AppKit's actual layout.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Moving focus between windows can leave AppKit's first responder
        // unchanged. Revalidate toolbar and menu state on return.
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didEndSheetNotification] {
            center.removeObserver(self, name: name, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(windowFocusChanged), name: name, object: window)
            }
        }
        scheduleFocus()
    }

    @objc private func windowFocusChanged(_ notification: Notification) {
        scheduleStatus()
        scheduleFocus()
    }

    override func layout() {
        super.layout()
        scheduleFocus()
    }

    private func scheduleFocus() {
        guard pendingFocus != nil, !focusScheduled else { return }
        focusScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.focusScheduled = false
            // A new note is mounted before its creation sheet finishes
            // closing. Keep the requested template cursor until then.
            guard let window = self.window, window.attachedSheet == nil, !self.bounds.isEmpty,
                  let focus = self.pendingFocus else { return }
            self.pendingFocus = nil
            focus()
        }
    }

    private func currentEditor(_ id: UUID) -> MarkdownTabEditor? {
        guard visibleTab == id, let editor = attached, editor.scrollView.superview === self, !editor.textView.isComposing,
              let source = editor.source, editor.acceptsEdit?(source) == true else { return nil }
        return editor
    }

    private func target(_ id: UUID, applyingSheet: Bool = false) -> MarkdownTabEditor? {
        guard let window, let editor = currentEditor(id),
              applyingSheet || (connection?.tableRequest == nil && connection?.linkRequest == nil),
              applyingSheet || (window.firstResponder === editor.textView && window.isKeyWindow
                                && window.attachedSheet == nil && NSApp.modalWindow == nil)
        else { return nil }
        return editor
    }

    func isEditing(_ id: UUID) -> Bool { target(id) != nil }

    private func scheduleStatus() {
        inspecting?.cancel()
        inspecting = nil
        guard connection != nil, !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateScheduled = false
            guard let connection = self.connection, connection.host === self else { return }
            let id = self.visibleTab
            if let id, let document = self.editors[id]?.document { connection.present(document, in: id) }
            let editor = id.flatMap { self.target($0) }
            if editor == nil, self.attached?.scrollView.superview === self {
                self.attached?.textView.suggestions = nil
                self.attached?.textView.cancelPaint()
            }
            let toolbar = ToolbarState(tab: id, view: editor?.textView)
            if connection.toolbar != toolbar { connection.toolbar = toolbar }
            // A status update is passive. Never force a synchronous parse as a
            // side effect of moving the caret during a burst of typing.
            if let editor, editor.document == nil {
                if let id, connection.status.activity == .linking {
                    connection.status = FormattingStatus(tab: id, activity: .typingLink)
                }
                return
            }
            if let editor, let id {
                if self.updateSuggestions(editor, tab: id) { return }
                self.inspecting = editor.inspectLongSelection(in: id) { [weak self, weak connection, weak editor] status in
                    guard let self, let connection, let editor, connection.host === self,
                          self.target(id) === editor else { return }
                    editor.lastFormatting = status
                    if connection.status != status { connection.status = status }
                }
                if self.inspecting != nil {
                    let pending = FormattingStatus(tab: id, activity: .inspecting)
                    if pending != connection.status { connection.status = pending }
                    return
                }
            }
            let status = FormattingStatus(tab: editor == nil ? nil : id, selection: editor?.selection())
            editor?.lastFormatting = status
            if status != connection.status { connection.status = status }
        }
    }

    private func updateSuggestions(_ editor: MarkdownTabEditor, tab: UUID) -> Bool {
        let view = editor.textView
        guard let suggestions = view.suggestions, let vaultFiles, let projection = editor.projection else { return false }
        let caret = view.selectedRange()
        let start = suggestions.start
        let choices = suggestions.inventory(vaultFiles)
        inspecting = Task { [weak self, weak suggestions, weak editor] in
            let results = await choices.matches(in: projection, start: start, caret: caret)
            guard !Task.isCancelled, let self, let editor, let suggestions, self.target(tab) === editor,
                  let connection = self.connection, connection.host === self, editor.textView.suggestions === suggestions,
                  editor.textView.selectedRange() == caret, editor.source?.utf8.elementsEqual(projection.source.utf8) == true
            else { return }
            guard let results else { editor.textView.suggestions = nil; return }
            suggestions.show(results, in: editor.textView) { [weak self, weak suggestions] choice in
                guard let self, let suggestions, let live = self.target(tab), live.textView.suggestions === suggestions,
                      live.textView.selectedRange() == caret, live.source?.utf8.elementsEqual(projection.source.utf8) == true,
                      let current = live.wikiCompletion() else { return }
                live.textView.suggestions = nil
                if case .file(let path) = choice, self.vaultFiles?().contains(path) != true {
                    self.connection?.notice = "That note is no longer available."
                    return
                }
                guard let draft = current.draft(for: choice), let change = draft.change(),
                      live.apply(change, to: current.selection, name: "Insert Wikilink", link: draft) else {
                    self.connection?.notice = "This link would change existing markup. Edit it directly in Source."
                    return
                }
            }
            let status = FormattingStatus(tab: tab, activity: suggestions.isShowing ? .linking : .typingLink)
            if connection.status != status { connection.status = status }
        }
        return true
    }

    func endTyping(moving: Bool = false) {
        if let editor = attached, editor.scrollView.superview === self {
            if moving {
                editor.textView.cancelPaint()
                editor.textView.suggestions = nil
                editor.lastLocation = editor.scrollView.location()
            }
            editor.endTypingGroup()
        }
    }

    func releaseEditor() {
        pendingFocus = nil
        inspecting?.cancel()
        inspecting = nil
        if let editor = attached, editor.scrollView.superview === self {
            editor.releaseCallbacks()
            editor.scrollView.removeFromSuperview()
        }
        if connection?.host === self { connection?.host = nil }
        attached = nil
        visibleTab = nil
    }

    func perform(_ command: MarkdownCommand, tabID: UUID) {
        guard let editor = target(tabID), let selection = editor.selection() else { return }
        editor.textView.cancelPaint()
        let plan = selection.plan(command)
        guard plan.state.enabled else { return }
        if command == .link {
            connection?.linkRequest = MarkdownSelectionRequest(tab: tabID, selection: selection, sourceMode: editor.sourceMode)
        } else {
            commit(plan, in: editor, to: selection, name: command.title)
        }
    }

    private func commit(_ plan: MarkdownPlan, in editor: MarkdownTabEditor, to selection: MarkdownSelection, name: String) {
        if let reason = plan.state.reason {
            connection?.notice = reason
        } else if let change = plan.change, !editor.apply(change, to: selection, name: name) {
            connection?.notice = "This change would alter a link, code block, saved passage or note property. Edit it directly in Source."
        }
    }

    func chooseCallout(_ kind: CalloutKind?, tab: UUID) {
        guard let editor = target(tab), let selection = editor.selection() else { return }
        editor.textView.cancelPaint()
        if let kind {
            commit(selection.chooseCallout(kind), in: editor, to: selection, name: "\(kind.title) Callout")
        } else if let current = selection.calloutKind {
            let removal = selection.plan(.callout, kind: current)
            guard removal.state == .on else { return }
            commit(removal, in: editor, to: selection, name: "Remove Callout")
        }
    }

    func showWikiLink(in tab: UUID) {
        guard let editor = target(tab), let item = editor.selection(),
              item.wikiLinkState(for: item.plan(.link).state).enabled else { return }
        editor.textView.cancelPaint()
        connection?.linkRequest = MarkdownSelectionRequest(tab: tab, selection: item,
                                                            sourceMode: editor.sourceMode, preferWiki: true)
    }

    func jumpToCell(_ range: NSRange, from cell: PreviewTable.Cell, tab: UUID) {
        guard let editor = target(tab), editor.selection()?.tableCell == cell else { return }
        editor.textView.cancelPaint()
        editor.reveal(range)
    }

    func chooseTable(in tab: UUID) {
        guard let editor = target(tab), let item = editor.selection(),
              item.tableState.enabled else { return }
        editor.textView.cancelPaint()
        connection?.tableRequest = MarkdownSelectionRequest(tab: tab, selection: item, sourceMode: editor.sourceMode)
    }

    func insertTable(columns: Int, rows: Int, for request: MarkdownSelectionRequest) -> Bool {
        guard connection?.tableRequest?.id == request.id, let editor = target(request.tab, applyingSheet: true),
              editor.sourceMode == request.sourceMode, let current = editor.selection(), request.matches(current),
              let change = current.tablePlan(columns: columns, rows: rows).change,
              editor.apply(change, to: current, name: "Insert Table") else { return false }
        // Showing only the selected header can hide the entire new table
        // below the fold. Reveal the block first, then prioritize the caret
        // if it is taller than a compact Quick Edit window.
        if let projection = editor.projection {
            let inserted = NSRange(location: change.range.location, length: change.replacement.utf16.count)
            editor.textView.scrollRangeToVisible(projection.visibleRange(for: inserted))
            editor.textView.scrollRangeToVisible(editor.textView.selectedRange())
        }
        connection?.tableRequest = nil
        return true
    }

    func toolbarHistory(_ action: MarkdownHistoryAction, tab: UUID) {
        // Property fields also participate in the tab's history. Unlike
        // their shortcuts, these buttons require the note responder itself.
        guard let editor = target(tab) else { return }
        editor.textView.cancelPaint()
        _ = performHistory(action, tabID: tab)
        scheduleStatus()
    }

    func startPaint(in tab: UUID) {
        guard let editor = target(tab), let selection = editor.selection(),
              let brush = MarkdownBrush(sampling: selection) else { return }
        editor.textView.beginPaint(brush)
    }

    func finishPaint(in tab: UUID, apply: Bool) {
        guard visibleTab == tab, let view = editors[tab]?.textView, view.superview != nil,
              editors[tab]?.scrollView.superview === self, let brush = view.brush else { return }
        let changed = view.hasPaintTarget
        view.cancelPaint()
        guard apply, changed, let editor = target(tab), let selection = editor.selection() else { return }
        commit(brush.plan(for: selection), in: editor, to: selection, name: "Paint \(brush.title)")
    }

    func navigation(_ tab: UUID) -> NoteNavigation? {
        guard let editor = target(tab, applyingSheet: true), window?.attachedSheet == nil else { return nil }
        // Never let a query replace the note selection between attaching the
        // field and making it first responder.
        pendingFocus = nil
        if window?.firstResponder === editor.textView { window?.makeFirstResponder(nil) }
        return editor.navigation(tab)
    }

    func beginComment(in tab: UUID) {
        guard let editor = target(tab, applyingSheet: true), window?.attachedSheet == nil,
              let view = editor.navigation(tab) else { return }
        let projection = view.projection
        let end = NSRange(location: projection.visible.utf16.count, length: 0)
        guard let change = projection.commentStart, let selection = MarkdownSelection(projection: projection, visible: end) else {
            connection?.notice = "Finish any open code block and check the saved passage before adding a comment."
            return
        }
        window?.makeFirstResponder(editor.textView)
        if change.replacement.isEmpty {
            editor.endTypingGroup()
            editor.focus(atSourceOffset: change.selection.location)
        } else if !editor.apply(change, to: selection, name: "Add Comment") {
            connection?.notice = "Adding a paragraph would change the saved passage. Check it in Source."
        }
    }

    func finishFind(_ search: NoteNavigation, choosing result: NoteNavigation.Result?) {
        guard let editor = target(search.tab, applyingSheet: true), window?.attachedSheet == nil,
              editor.sourceMode == search.sourceMode,
              editor.source?.utf8.elementsEqual(search.projection.source.utf8) == true else { return }
        window?.makeFirstResponder(editor.textView)
        if let result { editor.reveal(result.range) }
    }

    func apply(_ draft: MarkdownLinkDraft, for request: MarkdownSelectionRequest) -> Bool {
        guard let editor = target(request.tab, applyingSheet: true), editor.sourceMode == request.sourceMode,
              let current = editor.selection(), request.matches(current), let change = draft.change() else { return false }
        return editor.apply(change, to: current, name: draft.original == nil ? "Insert Link" : "Edit Link", link: draft)
    }

    func updateDraft(tabID: UUID, before: String, after: String, group: UUID, name: String) {
        editors[tabID]?.updateDraft(before: before, after: after, group: group, name: name)
    }

    func performHistory(_ action: MarkdownHistoryAction, tabID: UUID) -> Bool {
        guard let editor = currentEditor(tabID)?.textView else { return false }
        switch action {
        case .undo: editor.undo(nil)
        case .redo: editor.redo(nil)
        }
        return true
    }

    func display(_ state: MarkdownEditor) {
        // A refresh queued before a tab handoff or a draft edit can arrive
        // late. Syncing those old bytes would discard the tab's Undo stack.
        // An inactive editor still needs its transition into the graph view.
        guard state.ownsTab?() != false else { return }
        guard state.isActive else {
            let wasActive = isActive
            if wasActive, let editor = attached, editor.scrollView.superview === self {
                editor.lastLocation = editor.scrollView.location()
                editor.endTypingGroup()
                if window?.firstResponder === editor.textView { window?.makeFirstResponder(nil) }
            }
            // A queued graph update can carry the last saved bytes. Never
            // invalidate the hidden tab's history from such a snapshot.
            pendingFocus = nil
            isActive = false
            if wasActive { scheduleStatus() }
            return
        }
        guard state.isCurrent?(state.text) != false else { return }
        connection = state.connection
        connection?.host = self
        if let connection { tabs = connection.tabs }
        vaultFiles = state.vaultFiles
        let returning = !isActive
        isActive = true
        let switchedTabs = visibleTab != state.id || editors[state.id]?.scrollView.superview !== self
        let previous = switchedTabs && attached?.scrollView.superview === self ? attached : nil
        previous?.releaseCallbacks()
        let editor = editors[state.id] ?? MarkdownTabEditor()
        tabs.editors[state.id] = editor
        attached = editor
        let previousScroll = returning || switchedTabs ? editor.lastLocation ?? editor.scrollView.location() : nil
        if returning || switchedTabs { editor.lastLocation = nil }
        if switchedTabs {
            editor.endTypingGroup()
            // Prepare the destination at its new width while the old page is still in place.
            editor.scrollView.removeFromSuperview()
            editor.scrollView.frame = bounds
            editor.scrollView.autoresizingMask = [.width, .height]
        }
        visibleTab = state.id
        let id = state.id
        editor.acceptsEdit = { [weak self, weak editor, ownsTab = state.ownsTab, isCurrent = state.isCurrent] source in
            guard let self, let editor, self.isActive, self.visibleTab == id, self.connection?.navigation == nil,
                  self.editors[id] === editor, editor.scrollView.superview === self, ownsTab?() != false else { return false }
            return isCurrent?(source) != false
        }
        editor.formattingChanged = { [weak self] in self?.scheduleStatus() }
        editor.textView.formatCommand = { [weak self] command in self?.perform(command, tabID: id) }
        editor.textView.paintSelection = { [weak self] in self?.finishPaint(in: id, apply: true) }
        editor.textView.controlCommand = { [weak self, controls = state.controls] command in
            guard let self, let controls, self.target(id) != nil else { return false }
            switch command {
            case .toggleFormatting: controls.formatting.toggle()
            case .save: controls.save()
            case .find: self.connection?.find(in: id)
            case .move: controls.move()
            case .zoom(let adjustment): controls.resize(by: adjustment)
            }
            return true
        }
        editor.textView.continueList = { [weak self] in
            guard let target = self?.target(id), let item = target.selection(),
                  let change = item.continuation() else { return false }
            return target.apply(change, to: item, name: "Continue List")
        }
        editor.textChanged = state.textChanged
        editor.textView.pdfDrop = state.pdfDrop
        editor.textView.didCopy = { [weak tabs, weak editor, history = state.history] board, ranges in
            tabs?.copied[board.name] = editor?.copied(ranges, history: history?()).map { (board.changeCount, $0) }
        }
        editor.textView.copiedText = { [weak tabs, weak editor, history = state.history, exists = state.fileExists] board in
            guard let copied = tabs?.copied[board.name], copied.change == board.changeCount, let exists else { return nil }
            return editor?.adapted(copied.markdown, history: history?(), exists: exists)
        }
        editor.textView.followLink = { [weak self, follow = state.follow] link in
            guard self?.currentEditor(id) != nil else { return }
            follow(link)
        }
        editor.textView.resolveWiki = { [weak editor, files = state.vaultFiles] position in
            guard let editor, let files else { return nil }
            return editor.document?.editorWikiLink(at: position, files: files())
        }
        editor.textView.unresolvedWiki = { [weak self] in
            self?.connection?.notice = "This link has no unique destination in the vault. Check the note name or folder in Source."
        }
        editor.textView.quickEditLink = state.quickEditLink.map { open in
            { [weak self] link in
                guard self?.target(id) != nil else { return }
                open(link)
            }
        }
        editor.sync(path: state.path, text: state.text, sourceMode: state.sourceMode,
                    pointSize: state.pointSize, openedDocument: state.openedDocument)

        let resumed = tabs.pendingPositions.removeValue(forKey: id).flatMap(editor.resume)
        if let previousScroll = resumed ?? previousScroll {
            // Restore as part of this layout, even when focus moves to a different
            // control. A zero-sized scroll view retains the location until layout.
            editor.scrollView.layoutSubtreeIfNeeded()
            editor.scrollView.restore(previousScroll)
        }
        if let previous {
            replaceSubview(previous.scrollView, with: editor.scrollView)
        } else if switchedTabs {
            addSubview(editor.scrollView)
        }
        let request = state.connection?.linkFocus
        let focus = request?.tabID == id ? request : (state.focus?.tabID == id ? state.focus : nil)
        if isActive && (returning || switchedTabs || (focus != nil && focus != lastFocus)) {
            let offset = focus != lastFocus ? focus?.offset : nil
            let responder = window?.firstResponder
            pendingFocus = { [weak self, weak editor, weak responder] in
                guard let self, let editor, let window = self.window, self.currentEditor(id) === editor,
                      self.connection?.linkRequest == nil, self.connection?.tableRequest == nil,
                      NSApp.modalWindow == nil else { return }
                // A field or another pane may have claimed focus since the tab was selected.
                if window.firstResponder === responder || window.firstResponder === window || window.firstResponder == nil {
                    window.makeFirstResponder(editor.textView)
                }
                if let focus, self.connection?.linkFocus == focus { self.connection?.linkFocus = nil }
                if let paragraph = focus?.paragraph {
                    editor.showParagraph(paragraph, expectedText: focus?.expectedText)
                } else if let fragment = focus?.fragment {
                    guard let view = editor.navigation(id),
                          let found = NoteNavigation.anchor(fragment, in: view.projection) else {
                        self.connection?.notice = "Couldn’t find a unique heading or block named “\(fragment)” in this note."
                        return
                    }
                    editor.reveal(found)
                } else if let offset {
                    editor.focus(atSourceOffset: offset)
                }
            }
            scheduleFocus()
        }
        lastFocus = focus
        if switchedTabs || returning { scheduleStatus() }
    }
}

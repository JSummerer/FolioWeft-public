import AppKit
import FolioWeftCore
import SwiftUI
import Testing
@testable import FolioWeft

/// Clicks in the Files pane, sent to an invisible window of this process.
/// Needs no Accessibility permission and leaves the pointer alone.
/// Never click More: an open menu ends the test process early with exit code 0.
/// Only the line "Test run with … passed" counts.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_WINDOW"] == "1"))
struct FilesPaneClickTests {
    @MainActor @Observable final class Record {
        var expanded: Set<VaultPath>
        var newNotes: [VaultPath?] = []
        var opened: [VaultPath] = []

        init(expanded: Set<VaultPath>) { self.expanded = expanded }
    }

    private struct Pane: View {
        let session: VaultSession
        let vaults: VaultActions
        @Bindable var record: Record
        let hovered: VaultPath?

        var body: some View {
            VaultLibrary(session: session, expandedFolders: $record.expanded,
                         visibleSource: session.reader.source,
                         newNote: { record.newNotes.append($0) },
                         manage: NoteManagement(choose: { ChosenNote(path: $0, revision: nil) },
                                                rename: { _ in }, trash: { _ in }),
                         newFolder: { _ in }, vaults: vaults, didOpenItem: { record.opened.append($0.path) },
                         hoverPreview: hovered)
        }
    }

    private let projects = VaultPath("Projects")!
    private let talk = VaultPath("Projects/Talk")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!

    private func withPane(expanded: Set<VaultPath>, hovered: VaultPath? = nil,
                          width: CGFloat = WorkspaceMetrics.files.initial, extraNotes: Int = 0,
                          _ use: (VaultSession, Record, NSWindow) async throws -> Void) async throws {
        try await withWorkspaceCopy { fixture in
            for n in 0..<extraNotes {
                try Data("Observation \(n)".utf8).write(to: fixture.root.appending(path: "Projects/Talk/Entry \(n).md"))
            }
            let session = try await fixture.open()
            defer { session.stopRefreshing() }
            let vaults = VaultActions(recent: RecentVaults(directory: fixture.local.appending(path: "Recent")),
                                      choose: {}, open: { _, _ in }, close: {})
            let record = Record(expanded: expanded)
            NSApplication.shared.setActivationPolicy(.accessory)
            // SwiftUI builds its accessibility tree only for a client that asks.
            NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                         with: true as NSNumber, with: "AXEnhancedUserInterface" as NSString)
            let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: width, height: 600),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            // The real pointer must not hover a row. `sendEvent` still arrives.
            window.ignoresMouseEvents = true
            window.contentView = NSHostingView(rootView: Pane(session: session, vaults: vaults, record: record, hovered: hovered))
            window.orderFrontRegardless()
            defer { window.close() }
            try await wait { element("folder-Projects", in: window) != nil }
            // A window that has only just opened swallows its first click.
            try await Task.sleep(for: .milliseconds(800))
            #expect(record.expanded == expanded)
            try await use(session, record, window)
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(condition())
    }

    // SwiftUI's elements answer the accessibility messages without adopting NSAccessibilityProtocol.
    private func read(_ key: String, of element: NSObject) -> Any? {
        element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) : nil
    }

    private func elements(in window: NSWindow) -> [(id: String, element: NSObject)] {
        func walk(_ element: NSObject) -> [(id: String, element: NSObject)] {
            let own = (read("accessibilityIdentifier", of: element) as? String).map { [(id: $0, element: element)] } ?? []
            return own + (read("accessibilityChildren", of: element) as? [NSObject] ?? []).flatMap(walk)
        }
        return window.contentView.map(walk) ?? []
    }

    private func element(_ id: String, in window: NSWindow) -> NSObject? {
        elements(in: window).first { $0.id == id }?.element
    }

    /// In window coordinates.
    private func frame(_ id: String, in window: NSWindow) throws -> NSRect {
        let element = try #require(element(id, in: window), "\(id) is missing")
        let frame = try #require((read("accessibilityFrame", of: element) as? NSValue)?.rectValue)
        try #require(!frame.isEmpty)
        return window.convertFromScreen(frame)
    }

    private func click(_ window: NSWindow, at point: NSPoint) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        // Long enough for a second, unwanted action to show as well.
        try await Task.sleep(for: .milliseconds(400))
    }

    private func click(_ id: String, in window: NSWindow) async throws {
        let frame = try frame(id, in: window)
        try await click(window, at: NSPoint(x: frame.midX, y: frame.midY))
    }

    @Test func reopeningAFolderKeepsTheClickedRowInView() async throws {
        try await withPane(expanded: [], extraNotes: 200) { session, record, window in
            @MainActor func scrollView(in view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                for child in view.subviews {
                    if let scroll = scrollView(in: child) { return scroll }
                }
                return nil
            }
            let content = try #require(window.contentView)
            let scroll = try #require(scrollView(in: content))
            let last = try #require(session.graph.node(at: outline))
            try #require(session.open(last))
            try await wait { scroll.documentVisibleRect.minY > 2_000 }
            try await Task.sleep(for: .milliseconds(300))
            scroll.documentView?.scroll(.zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(300))
            try await wait { scroll.documentVisibleRect.minY == 0 && element("folder-Projects/Talk", in: window) != nil }
            try await click("folder-Projects/Talk", in: window)
            #expect(record.expanded == [projects])
            try await click("folder-Projects/Talk", in: window)
            #expect(record.expanded == [projects, talk])
            print("Files scroll offset observed after reopening:", scroll.documentVisibleRect.minY)
            #expect(scroll.documentVisibleRect.minY == 0)
            #expect(session.activeTabPath == outline)
        }
    }

    @Test func aClickOnAFolderTogglesOnlyThatFolder() async throws {
        try await withPane(expanded: []) { _, record, window in
            // Projects holds Talk. A click that opened everything inside would add it.
            try await click("folder-Projects", in: window)
            #expect(record.expanded == [projects])
            try await click("folder-Projects/Talk", in: window)
            #expect(record.expanded == [projects, talk])
            try await click("folder-Projects/Talk", in: window)
            #expect(record.expanded == [projects])
            #expect(record.newNotes.isEmpty && record.opened.isEmpty)
        }
    }

    @Test(arguments: [WorkspaceMetrics.files.minimum, WorkspaceMetrics.files.initial])
    func thePlusStartsANoteWithoutTogglingItsFolder(width: CGFloat) async throws {
        try await withPane(expanded: [projects], hovered: talk, width: width) { _, record, window in
            let plus = try frame("new-note-here-Projects/Talk", in: window)
            let row = try frame("folder-Projects/Talk", in: window)
            #expect(row.contains(plus), "The tool lies over its row, so a click could reach both")
            try await click("new-note-here-Projects/Talk", in: window)
            #expect(record.newNotes == [talk])
            #expect(record.expanded == [projects])

            // The same place on a row without the pointer belongs to the row.
            let other = try frame("folder-Projects", in: window)
            try await click(window, at: NSPoint(x: plus.midX, y: other.midY))
            #expect(record.newNotes == [talk])
            #expect(record.expanded.isEmpty)
        }
    }

    @Test func aClickOnANoteOpensIt() async throws {
        try await withPane(expanded: [projects, talk]) { session, record, window in
            #expect(session.activeTabPath != outline)
            try await click("open-\(outline.value)", in: window)
            #expect(session.activeTabPath == outline)
            #expect(record.opened == [outline])
            #expect(record.expanded == [projects, talk])
        }
    }

    @Test func collapsingTheActiveBranchKeepsOneVisibleFolderCue() async throws {
        try await withPane(expanded: [projects, talk]) { session, _, window in
            @MainActor func currentFolders() -> [String] {
                elements(in: window).compactMap { id, row in
                    guard id.hasPrefix("folder-"),
                          let value = read("accessibilityValue", of: row) as? String,
                          value.contains("Contains the active file") else { return nil }
                    return id
                }
            }
            try await click("open-\(outline.value)", in: window)
            #expect(currentFolders() == ["folder-Projects/Talk"])
            try await click("folder-Projects", in: window)
            #expect(currentFolders() == ["folder-Projects"])
            try await click("folder-Projects", in: window)
            #expect(currentFolders() == ["folder-Projects/Talk"])
            #expect(session.activeTabPath == outline)
        }
    }

    @Test func anAccessibilityPressTogglesOnlyThatFolder() async throws {
        try await withPane(expanded: []) { _, record, window in
            // Talk inside Projects stays closed.
            let folder = try #require(element("folder-Projects", in: window))
            _ = folder.perform(NSSelectorFromString("accessibilityPerformPress"))
            try await Task.sleep(for: .milliseconds(400))
            #expect(record.expanded == [projects])
        }
    }

    @Test func onlyTheHoveredRowExposesItsTools() async throws {
        try await withPane(expanded: [projects, talk], hovered: talk) { _, _, window in
            let elements = elements(in: window)
            #expect(elements.map(\.id).filter { $0.hasPrefix("more-") || $0.hasPrefix("new-note-here-") }.sorted()
                    == ["more-Projects/Talk", "new-note-here-Projects/Talk"])

            let files = elements.filter { $0.id.hasPrefix("open-") }
            #expect(files.contains { $0.id == "open-\(outline.value)" })
            #expect(files.allSatisfy { read("accessibilityRole", of: $0.element) as? String == "AXButton" })

            let folders = elements.filter { $0.id.hasPrefix("folder-") }
            #expect(folders.count > 2)
            for (id, folder) in folders {
                let value = read("accessibilityValue", of: folder) as? String ?? ""
                let open = ["folder-Projects", "folder-Projects/Talk"].contains(id)
                #expect(value.contains(open ? "Expanded" : "Collapsed"), "\(id): \(value)")
                #expect(read("accessibilityRole", of: folder) as? String == "AXButton")
            }
        }
    }
}

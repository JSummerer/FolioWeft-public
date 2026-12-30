import AppKit
import FolioWeftCore
import SwiftUI
import Testing
@testable import FolioWeft

/// The real workspace in a real window, driven from inside its own process.
/// The test sends clicks to an invisible window without moving the pointer.
/// Never post events to the desktop. Tracking controls can block or exit early
/// with code 0. The filter check schedules a selection inside its own menu loop.
/// Check the final "Test run with … passed" line.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_WINDOW"] == "1"))
struct WindowTests {
    private func withWindow(files: [String: String], _ use: (VaultSession, WritingWindows, NSWindow) async throws -> Void) async throws {
        try await withWorkspaceCopy { fixture in
            for (name, text) in files { try Data(text.utf8).write(to: fixture.root.appending(path: name)) }
            let writing = WritingWindows(), session = try await fixture.open(writing: writing)
            defer { session.stopRefreshing() }
            let vaults = VaultActions(recent: RecentVaults(directory: fixture.local.appending(path: "Recent")),
                                      choose: {}, open: { _, _ in }, close: {})
            NSApplication.shared.setActivationPolicy(.accessory)
            // Ask SwiftUI to expose the controls so we can click their actual frames.
            NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                         with: true as NSNumber, with: "AXEnhancedUserInterface" as NSString)
            let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 1420, height: 900),
                                  styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.contentView = NSHostingView(rootView: ReaderWorkspace(session: session, vaults: vaults,
                                                                         addPDF: { false }, writing: writing))
            window.orderFrontRegardless()
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(800))
            try await use(session, writing, window)
        }
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition(), .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(condition())
    }

    private func frame(_ id: String, in item: NSObject) -> CGRect? {
        func read(_ key: String) -> Any? {
            item.responds(to: NSSelectorFromString(key)) ? item.value(forKey: key) : nil
        }
        if read("accessibilityIdentifier") as? String == id {
            return (read("accessibilityFrame") as? NSValue)?.rectValue
        }
        for child in read("accessibilityChildren") as? [NSObject] ?? [] {
            if let frame = frame(id, in: child) { return frame }
        }
        return nil
    }

    private func click(_ id: String, in window: NSWindow) async throws {
        let content = try #require(window.contentView)
        try await wait { frame(id, in: content) != nil }
        let target = try #require(frame(id, in: content), "\(id) missing")
        let rect = window.convertFromScreen(target)
        try #require(!rect.isEmpty && content.bounds.contains(rect))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: rect.midX, y: rect.midY), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
    }

    @Test func refiningTheSameResultsKeepsThePanelStill() async throws {
        let files = Dictionary(uniqueKeysWithValues: (1...24).map {
            ("Tide \($0).md", "# Tide \($0)\n\nWe recorded the tide at station \($0).\n")
        })
        try await withWindow(files: files) { session, _, window in
            let search = session.librarySearch
            let content = try #require(window.contentView)
            try await click("show-search", in: window)
            search.query = "tid"
            try await wait { !search.pending && search.rows.count >= 24 }
            try await Task.sleep(for: .milliseconds(200))
            let before = try #require(frame("search-footer", in: content))
            search.query = "tide"
            try await Task.sleep(for: .milliseconds(30))
            let during = try #require(frame("search-footer", in: content))
            try await wait { !search.pending && search.rows.count >= 24 }
            try await Task.sleep(for: .milliseconds(150))
            let after = try #require(frame("search-footer", in: content))
            print("Footer positions observed before, during and after refining:", before.minY, during.minY, after.minY)
            #expect(before.minY == during.minY && before.minY == after.minY)

            let field = try #require(views(WorkspaceSearchField.Field.self, in: content).first)
            let editor = try #require(field.currentEditor() as? NSTextView)
            @MainActor func visible(_ id: String) -> Bool {
                guard let viewport = frame("vault-search-results", in: content),
                      let row = frame(id, in: content) else { return false }
                return viewport.insetBy(dx: -1, dy: -1).contains(row)
            }
            let last = try #require(search.rows.last?.path)
            editor.doCommand(by: #selector(NSResponder.moveUp(_:)))
            #expect(search.selection == last)
            try await wait { visible("open-\(last.value)") }
            search.toggleMatches(for: last)
            editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
            #expect(search.results.cursor == LibrarySearch.Target(path: last, hit: 1))
            try await wait { visible("open-passage-1-\(last.value)") }
            editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
            let first = try #require(search.rows.first?.path)
            #expect(search.selection == first)
            try await wait { visible("open-\(first.value)") }
            editor.doCommand(by: #selector(NSResponder.moveUp(_:)))
            #expect(search.results.cursor == LibrarySearch.Target(path: last, hit: 1))
            try await wait { visible("open-passage-1-\(last.value)") }
        }
    }

    @Test func searchShortcutsReachFiltersWithoutChangingTheQuery() async throws {
        try await withWindow(files: [:]) { session, _, window in
            try await click("show-search", in: window)
            let content = try #require(window.contentView)
            let search = session.librarySearch
            search.query = "talk"
            try await wait { frame("search-filter", in: content) != nil && !search.pending }
            // Choose inside AppKit's tracking loop, after it begins accepting events.
            @MainActor final class Observer: NSObject {
                @objc func stop(_ notice: Notification) {
                    guard let menu = notice.object as? NSMenu else { return }
                    perform(#selector(choose), with: menu, afterDelay: 0, inModes: [.eventTracking])
                }
                @objc private func choose(_ menu: NSMenu) {
                    let index = menu.indexOfItem(withTitle: "Cites a PDF page")
                    if index >= 0 { menu.performActionForItem(at: index) }
                    menu.cancelTrackingWithoutAnimation()
                }
            }
            let observer = Observer()
            NotificationCenter.default.addObserver(observer, selector: #selector(Observer.stop(_:)),
                                                   name: NSMenu.didBeginTrackingNotification, object: nil)
            defer { NotificationCenter.default.removeObserver(observer) }
            @MainActor func shortcut(_ key: String, code: UInt16) throws {
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
                let accepted = window.performKeyEquivalent(with: event)
                try #require(accepted)
            }
            try shortcut("f", code: 3)
            try await wait { search.filter == .pdfCitations && !search.pending }
            #expect(search.query == "talk" && search.rows.count == 1)
            try shortcut("p", code: 35)
            try await wait { window.childWindows?.contains { child in
                views(WorkspaceSearchField.Field.self, in: child.contentView).contains { $0.controls?.identifier == "find-property" }
            } == true }
        }
    }

    @Test func keyboardCanOpenTheSecondMatchingParagraph() async throws {
        let body = """
        Transect at the west bank. [West](Sources/Field%20Reading%20Notes.pdf#page=1)

        Transect at the east bank. [East](Sources/Field%20Reading%20Notes.pdf#page=2)
        """
        try await withWindow(files: ["Survey.md": body]) { session, _, window in
            let search = session.librarySearch
            try await click("show-search", in: window)
            search.query = "transect"
            try await wait { search.selectedMatch?.hits.count == 2 }
            let content = try #require(window.contentView)
            try await wait { frame("search-matches-hint", in: content) != nil }
            let field = try #require(views(WorkspaceSearchField.Field.self, in: window.contentView).first)
            let editor = try #require(field.currentEditor() as? NSTextView)
            let commandReturn = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            try #require(window.performKeyEquivalent(with: commandReturn))
            try await wait { !search.results.expanded.isEmpty }
            #expect(search.selectedLocation?.page?.number == 1)
            editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
            #expect(search.selectedLocation?.page?.number == 2)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await wait { session.activeTabPath?.value == "Survey.md" && session.reader.page == 2 }
        }
    }

    @Test func returnUsesTheDestinationShownForTheSelectedFile() async throws {
        try await withWindow(files: [:]) { session, _, window in
            let search = session.librarySearch
            let passage = "Inbox/A recognizable observation.md"
            try await click("show-search", in: window)
            search.query = "Where was that passage for my talk?"
            try await wait { search.selectedMatch?.path.value == passage && search.rows.count == 3 }
            let field = try #require(views(WorkspaceSearchField.Field.self, in: window.contentView).first)
            let editor = try #require(field.currentEditor() as? NSTextView)
            let content = try #require(window.contentView)
            try await wait { frame("search-arrow-hint", in: content) != nil }
            let arrows = try #require(frame("search-arrow-hint", in: content))
            #expect(search.selectedMatch?.openHint == "Open note and PDF")
            editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
            #expect(search.selectedMatch?.path.value == "Projects/Talk/Opening outline.md")
            #expect(search.selectedMatch?.openHint == "Open note")
            try await wait { frame("search-matches-hint", in: content) == nil }
            #expect(frame("search-arrow-hint", in: content)?.minX == arrows.minX)
            editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
            #expect(search.selectedMatch?.openHint == "Open PDF")
            editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
            #expect(search.selectedMatch?.path.value == passage)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await wait { session.activeTabPath?.value == passage && session.reader.page == 1 }
        }
    }

    @Test func aSearchRowScrollsToItsMatch() async throws {
        let filler = (1...80).map { "Paragraph \($0) about something else.\n\n" }.joined()
        try await withWindow(files: ["Long.md": filler + "The estuary at the end.\n\n" + filler]) { session, _, window in
            @MainActor func shown() -> String {
                guard let text = views(MarkdownTextView.self, in: window.contentView).first,
                      let layout = text.layoutManager, let container = text.textContainer else { return "" }
                let glyphs = layout.glyphRange(forBoundingRect: text.visibleRect, in: container)
                return (text.string as NSString).substring(with: layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
            }
            try await click("show-search", in: window)
            session.librarySearch.query = "estuary"
            try await wait { session.librarySearch.rows.first?.path.value == "Long.md" }
            try await Task.sleep(for: .milliseconds(500))
            #expect(session.activeTabPath?.value == "Long.md" && !shown().contains("estuary"))
            try await click("open-Long.md", in: window)
            try await wait { shown().contains("estuary") && window.firstResponder is MarkdownTextView }
            // Once more, after scrolling away.
            let text = try #require(views(MarkdownTextView.self, in: window.contentView).first)
            text.scroll(.zero)
            try await wait { !shown().contains("estuary") }
            try await click("show-search", in: window)
            try await wait { views(WorkspaceSearchField.Field.self, in: window.contentView).count == 1 }
            try await click("open-Long.md", in: window)
            try await wait { shown().contains("estuary") }
        }
    }
}

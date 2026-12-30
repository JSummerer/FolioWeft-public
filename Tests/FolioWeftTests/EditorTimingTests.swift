import AppKit
@testable import FolioWeft
import FolioWeftCore
import Testing

/// A local diagnostic. Measure the next-turn cost separately from the time to
/// settle all preview work. Excludes SwiftUI, disk, the window server and event injection.
@MainActor
@Suite(.serialized)
struct EditorTimingTests {
    /// Measure editor work against an in-memory path inventory. This does
    /// not create or index a 20,000-file vault on disk.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_EDITOR_QUERIES"] == "1"))
    func completeInLargeNote() throws {
        let paths = Set((1...20_000).map { VaultPath("Records/Area \($0 % 20)/Field observation \($0).md")! })
        let path = VaultPath("Notes/Journal.md")!
        let prefix = String(repeating: "At the inlet, record the `sampling time` and the observer’s name, then compare the results.\n\n",
                               count: 15_000)
        let text = prefix + "See [[observation 19999"
        let view = MarkdownProjection(text, at: path, sourceMode: false)
        let start = prefix.utf16.count + 4
        let end = NSRange(location: text.utf16.count, length: 0)
        print("Completion fixture \(text.utf8.count) bytes, \(paths.count) paths.")
        let item = try #require(WikiCompletion(projection: view, start: start, caret: end))
        let targets = WikiCompletion.noteChoices(from: paths, excluding: path)
        func measure(_ name: String, _ operation: () -> Int) {
            var elapsed = [Double]()
            var result = 0
            for _ in 0..<7 {
                let begin = ProcessInfo.processInfo.systemUptime
                result = operation()
                elapsed.append((ProcessInfo.processInfo.systemUptime - begin) * 1_000)
            }
            print(String(format: "Completion %@ median %.2f ms (%d)", name, elapsed.sorted()[3], result))
        }
        measure("check typed range") { WikiCompletion(projection: view, start: start, caret: end)?.query.count ?? 0 }
        measure("prepare file choices") { WikiCompletion.noteChoices(from: paths, excluding: path).count }
        measure("narrow results") { item.matches(in: targets, limit: 5).count }
        let target = try #require(item.matches(in: targets, limit: 5).first)
        #expect(target == .file(VaultPath("Records/Area 19/Field observation 19999.md")!))
    }

    /// Exercise the same expected-bytes transaction and on-disk index as
    /// the editor, without AX or window-server time in either measurement.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_EDITOR_SAVE_LINES"] != nil))
    func saveLargeNote() async throws {
        let count = try #require(Int(ProcessInfo.processInfo.environment["FOLIOWEFT_EDITOR_SAVE_LINES"] ?? ""))
        try #require(count > 0)
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("EditorTiming-\(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        let vault = directory.appendingPathComponent("Disposable")
        try manager.createDirectory(at: vault.appendingPathComponent(".folioweft"), withIntermediateDirectories: true)
        try Data().write(to: vault.appendingPathComponent(".folioweft/disposable"))
        let path = VaultPath("Archive.md")!
        let note = vault.appendingPathComponent(path.value)
        let original = (1...count).map {
            "Compare sample \($0) with [the log](Reading%20checklist.md#entry-\($0)) before recording the result.\n"
        }.joined()
        try Data(original.utf8).write(to: note)
        try Data("Log\n".utf8).write(to: vault.appendingPathComponent("Reading checklist.md"))
        let session = try await VaultSession.open(root: vault, model: nil,
                                                  historyDirectory: directory.appendingPathComponent("History"))
        try #require(session.activeTabPath == path)
        let now = { ProcessInfo.processInfo.systemUptime }
        let revised = original + "An observation.\n"
        session.editorText = revised
        let start = now()
        try #require(session.saveEditor())
        print(String(format: "Save including editor refresh %.2f ms (%d links)", 1000 * (now() - start), count))
        #expect(try Data(contentsOf: note) == Data(revised.utf8))
        let next = revised + "Another observation.\n"
        session.editorText = next
        let command = now()
        try #require(session.saveAndContinueEditing(path))
        let committed = now()
        #expect(try Data(contentsOf: note) == Data(next.utf8))
        session.editorText = next + "Further typing"
        var maxGap = 0.0
        while !session.indexingEdits.isEmpty && session.error == nil && now() - committed < 15 {
            let sample = now()
            try await Task.sleep(for: .milliseconds(5))
            maxGap = max(maxGap, now() - sample)
        }
        try #require(session.indexingEdits.isEmpty && session.error == nil)
        #expect(session.editorText == next + "Further typing")
        #expect(session.activeNote?.markdown == next)
        print(String(format: "Write and continue %.2f ms, remaining publication %.2f ms, longest 5ms poll %.2f ms",
                     1000 * (committed - command), 1000 * (now() - committed), 1000 * maxGap))
        let writer = try VaultWriter(root: vault)
        let index = try VaultIndex(root: vault)
        let listing = try WorkspaceListing(index: index, folders: index.refresh())
        let write = now()
        try writer.saveMarkdown(at: path, text: original, expected: Data(next.utf8))
        let refresh = now()
        _ = try listing.refreshed(index: index)
        let read = now()
        _ = try NoteDocument(path: path, bytes: Data(contentsOf: note))
        let display = now()
        _ = try index.connections(of: path, includingBodies: false)
        print(String(format: "Write %.2f ms, listing %.2f ms, read and parse %.2f ms, connections %.2f ms",
                     1000 * (refresh - write), 1000 * (read - refresh), 1000 * (display - read),
                     1000 * (now() - display)))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOLIOWEFT_EDITOR_TIMING"] == "1"))
    func editLinkedNotes() async throws {
        _ = NSApplication.shared
        let sizes = ProcessInfo.processInfo.environment["FOLIOWEFT_EDITOR_LINES"]?
            .split(separator: ",").compactMap { Int($0) }.filter { $0 > 0 } ?? [2, 600]
        let accented = ProcessInfo.processInfo.environment["FOLIOWEFT_EDITOR_UNICODE"] == "1"
        let subject = accented ? "Fluß, cafe\u{301} 🌊" : "this entry"
        for lines in sizes {
            let path = VaultPath("Notes/Observations.md")!
            let text = (1...lines).map {
                "Check \($0) against [\(subject)](../Log%20Book.md#item-\($0)) before citing it.\n"
            }.joined()
            let host = MarkdownEditorHost(frame: NSRect(x: 0, y: 0, width: 680, height: 650))
            let tab = UUID()
            let connection = MarkdownEditorConnection()
            var draft = text
            let opening = ProcessInfo.processInfo.systemUptime
            host.display(MarkdownEditor(
                id: tab, path: path, text: draft, sourceMode: false,
                focus: nil, textChanged: { draft = $0 }, follow: { _ in }, connection: connection
            ))
            let scroll = try #require(host.subviews.first as? NSScrollView)
            let editor = try #require(scroll.documentView as? NSTextView)
            let point = (editor.string as NSString).range(of: "before", options: .backwards).location
            editor.setSelectedRange(NSRange(location: point, length: 0))
            editor.scrollRangeToVisible(editor.selectedRange())
            print(String(format: "Open and reveal end %d links %.2f ms", lines,
                         1000 * (ProcessInfo.processInfo.systemUptime - opening)))
            var times = [Double]()
            var synchronous = [Double]()
            for _ in 0..<13 {
                let start = ProcessInfo.processInfo.systemUptime
                editor.insertText("a", replacementRange: editor.selectedRange())
                synchronous.append(1000 * (ProcessInfo.processInfo.systemUptime - start))
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
                scroll.layoutSubtreeIfNeeded()
                editor.layoutManager?.ensureLayout(for: editor.textContainer!)
                times.append(1000 * (ProcessInfo.processInfo.systemUptime - start))
            }
            #expect(draft.utf8.count == text.utf8.count + times.count)
            #expect(draft.hasSuffix("aaaaaaaaaaaaabefore citing it.\n"))
            let measured = times.dropFirst().sorted()
            print(String(format: "Native insertion %d links, %d bytes, upper median %.2f ms, max %.2f ms",
                         lines, text.utf8.count, measured[6], measured.last!))
            print(String(format: "Insert before next-turn layout, upper median %.2f ms",
                         synchronous.dropFirst().sorted()[6]))
            let settle = ProcessInfo.processInfo.systemUptime
            while connection.parsed?.document.markdown != draft && ProcessInfo.processInfo.systemUptime - settle < 10 {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(connection.parsed?.document.markdown == draft)
            editor.layoutManager?.ensureLayout(for: editor.textContainer!)
            print(String(format: "Remaining preview work after burst %.2f ms",
                         1000 * (ProcessInfo.processInfo.systemUptime - settle)))
            if lines >= 1_000 {
                let preview = editor.string
                for raw in [true, false] {
                    let start = ProcessInfo.processInfo.systemUptime
                    host.display(MarkdownEditor(
                        id: tab, path: path, text: draft, sourceMode: raw, focus: nil,
                        textChanged: { draft = $0 }, follow: { _ in }, connection: connection
                    ))
                    scroll.layoutSubtreeIfNeeded()
                    editor.layoutManager?.ensureLayout(for: editor.textContainer!)
                    print(String(format: "Switch to %@ with layout %.2f ms", raw ? "Source" : "Live Preview",
                                 1000 * (ProcessInfo.processInfo.systemUptime - start)))
                    #expect(editor.string.utf8.elementsEqual((raw ? draft : preview).utf8))
                }
            }
            let projection = MarkdownProjection(text, at: path, sourceMode: false)
            let pointRange = NSRange(location: point, length: 6)
            let whole = NSRange(location: 0, length: projection.visible.utf16.count)
            let doc = try #require(projection.syntax?.document)
            func measure(_ label: String, _ operation: () throws -> Int) rethrows {
                var elapsed = [Double]()
                var result = 0
                for _ in 0..<7 {
                    let start = ProcessInfo.processInfo.systemUptime
                    result = try operation()
                    elapsed.append(1000 * (ProcessInfo.processInfo.systemUptime - start))
                }
                print(String(format: "%@ median %.2f ms (%d)", label, elapsed.sorted()[3], result))
            }
            try measure("Parse") { try NoteDocument(path: path, bytes: Data(text.utf8)).links.count }
            measure("Map and apply one edit") {
                let edit = MarkdownProjection.Edit(range: NSRange(location: point, length: 0), replacement: "x")
                return projection.applying([edit])?.source.utf8.count ?? 0
            }
            measure("Editor syntax") { MarkdownSyntax(doc).protectedLinks.count }
            measure("Projection including parse") { MarkdownProjection(text, at: path, sourceMode: false).visible.utf16.count }
            for selection in [pointRange, whole] {
                measure("Update formatting states, selection \(selection.length)") {
                    let item = MarkdownSelection(projection: projection, visible: selection)
                    let status = FormattingStatus(tab: tab, selection: item)
                    return MarkdownCommand.all.filter { status[$0].enabled }.count
                }
            }
            if lines == 600 {
                measure("Prepare selection") {
                    MarkdownSelection(projection: projection, visible: whole)?.lines.count ?? 0
                }
                let full = try #require(MarkdownSelection(projection: projection, visible: whole))
                for commands in [MarkdownCommand.styles, MarkdownCommand.inline, [.quote, .bullet, .task, .number, .indent, .outdent]] {
                    measure("Commands from \(commands[0].title)") {
                        commands.filter { full.plan($0).state.enabled }.count
                    }
                }
            }
            let item = try #require(MarkdownSelection(projection: projection, visible: pointRange))
            let change = try #require(item.plan(.bold).change)
            measure("Bold including validation and projection") {
                item.applying(change, sourceMode: false)?.visible.utf16.count ?? 0
            }
            if lines >= 1_000 {
                let search = NoteNavigation(tab: tab, projection: projection, sourceMode: false, caret: 0)
                measure("Literal case-insensitive search for e") { search.results("e").count }
                for (location, field) in [(0, "start"), (lines / 2, "middle")] {
                    let start = (editor.string as NSString).range(of: "Check \(location + 1) ").location
                    editor.setSelectedRange(NSRange(location: start, length: 0))
                    editor.scrollRangeToVisible(editor.selectedRange())
                    var costs = [Double]()
                    for _ in 0..<13 {
                        let time = ProcessInfo.processInfo.systemUptime
                        editor.insertText("a", replacementRange: editor.selectedRange())
                        await withCheckedContinuation { continuation in
                            DispatchQueue.main.async { continuation.resume() }
                        }
                        scroll.layoutSubtreeIfNeeded()
                        editor.layoutManager?.ensureLayout(for: editor.textContainer!)
                        costs.append(1000 * (ProcessInfo.processInfo.systemUptime - time))
                    }
                    let measured = costs.dropFirst().sorted()
                    print(String(format: "Native insertion at %@, %d links, upper median %.2f ms, max %.2f ms",
                                 field, lines, measured[6], measured.last!))
                }
                #expect(draft.utf8.count == text.utf8.count + 39)
            }
        }
    }
}

import Foundation
import Testing
@testable import FolioWeft
@testable import FolioWeftCore

@MainActor
struct GraphMemoryTests {
    private let home = VaultPath("Reading checklist.md")!
    private let position = CGPoint(x: -432.25, y: 915.75)

    private func show(_ session: VaultSession, on stage: GraphStage, scope: GraphScope = .global,
                      filter: GraphFilter = .init(), animate: Bool = false) async throws -> GraphStage.Picture {
        let request = GraphLayout.Request(graph: session.graph, scope: scope, activeNotePath: home, depth: 1, filter: filter)
        await stage.show(request, active: home, appearance: .init(), animate: animate,
                         memory: session.workspace?.graphMemory)
        return try #require(stage.picture)
    }

    private func move(_ picture: GraphStage.Picture, to point: CGPoint) throws {
        picture.motion.drag(try #require(picture.scene.index(of: home)), to: point)
        picture.motion.release()
    }

    private func locations(_ picture: GraphStage.Picture) -> [VaultPath: CGPoint] {
        Dictionary(uniqueKeysWithValues: zip(picture.scene.nodes.map(\.id), picture.motion.centers))
    }

    @Test func aWeekAwayAndImportsKeepTheExpandedMapWithoutReplayingTheLayout() async throws {
        try await withWorkspaceCopy { vault in
            let url = vault.workspace.appending(path: "graph.json")
            let before: [VaultPath: CGPoint]
            do {
                let session = try await vault.open()
                #expect(!FileManager.default.fileExists(atPath: url.path))
                session.showGraph(.global)
                session.workspace?.graphExpanded = true
                let stage = GraphStage()
                let shown = try await show(session, on: stage)
                try move(shown, to: position)
                before = locations(shown)
                #expect(session.finishWorkspace() == nil)
                let bytes = try Data(contentsOf: url)
                let json = String(decoding: bytes, as: UTF8.self)
                #expect(!json.contains("Reading checklist"))
                #expect(!json.contains("Projects"))
                #expect(!json.contains("listeners have already seen"))
                #expect(try JSONDecoder().decode(GraphMap.self, from: bytes).locations.count == before.count)
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                #expect(attributes[.posixPermissions] as? Int == 0o600)
            }
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7 * 86400)],
                                                  ofItemAtPath: url.path)
            let interrupted = url.appendingPathExtension("tmp")
            try Data("unfinished".utf8).write(to: interrupted)
            for index in 0..<90 {
                let text = "# Survey \(index)\n\n[[Reading checklist]]\n"
                try Data(text.utf8).write(to: vault.root.appending(path: "000 Survey \(index).md"))
            }
            let session = try await vault.open()
            #expect(session.graphTab.isSelected && session.graphScope == .global)
            #expect(session.workspace?.graphExpanded == true)
            #expect(!FileManager.default.fileExists(atPath: interrupted.path))
            let stage = GraphStage()
            let restored = try await show(session, on: stage, animate: true)
            #expect(!restored.motion.isRunning)
            let after = locations(restored)
            #expect(after.count == before.count + 90)
            for (file, point) in before { #expect(after[file] == point) }
            #expect(after[home] == position)
            #expect(session.finishWorkspace() == nil)
            #expect(try JSONDecoder().decode(GraphMap.self, from: Data(contentsOf: url)).locations.count == after.count)
        }
    }

    @Test func aFilterOrALocalGraphCannotReplaceTheGlobalMap() async throws {
        try await withWorkspaceCopy { vault in
            let url = vault.workspace.appending(path: "graph.json")
            let session = try await vault.open()
            let stage = GraphStage()
            let global = try await show(session, on: stage)
            try move(global, to: position)
            var filter = GraphFilter()
            filter.query = "Reading checklist"
            let filtered = try await show(session, on: stage, filter: filter)
            try #require(!filtered.layout.isComplete)
            try move(filtered, to: .zero)
            let local = try await show(session, on: stage, scope: .local)
            try move(local, to: CGPoint(x: 125, y: 123))
            session.workspace?.graphMemory.finish()
            let map = try JSONDecoder().decode(GraphMap.self, from: Data(contentsOf: url))
            #expect(map.locations.count == session.graph.nodes.count)
            let nextTab = GraphStage()
            let restored = try await show(session, on: nextTab)
            #expect(locations(restored)[home] == position)
            // A delayed disappearance of the older tab cannot win.
            try move(global, to: .zero)
            session.workspace?.graphMemory.capture(from: stage)
            session.workspace?.graphMemory.finish()
            #expect(try locations(await show(session, on: GraphStage()))[home] == position)
        }
    }

    @Test func turningOffWorkspaceRestoreForgetsEvenAQueuedMoveAndStaysOffAcrossLaunches() async throws {
        try await withWorkspaceCopy { vault in
            let url = vault.workspace.appending(path: "graph.json")
            do {
                let session = try await vault.open()
                let stage = GraphStage()
                try move(try await show(session, on: stage), to: position)
                session.configureWorkspace(rememberTabs: false, keepDrafts: false)
                #expect(!FileManager.default.fileExists(atPath: url.path))
                session.finishWorkspace()
            }
            try Data("a stale file after an interrupted opt-out".utf8).write(to: url)
            let session = try await vault.open()
            let stage = GraphStage()
            let fresh = try await show(session, on: stage)
            #expect(locations(fresh)[home] != position)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            try move(fresh, to: .zero)
            session.workspace?.graphMemory.finish()
            #expect(!FileManager.default.fileExists(atPath: url.path))
            session.configureWorkspace(rememberTabs: true, keepDrafts: false)
            session.finishWorkspace()
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test func failureOfTheLastWriteReachesTheNormalCloseGuard() async throws {
        try await withWorkspaceCopy { vault in
            let session = try await vault.open()
            let stage = GraphStage()
            let picture = try await show(session, on: stage)
            session.workspace?.graphMemory.finish()
            let url = vault.workspace.appending(path: "graph.json")
            let kept = try Data(contentsOf: url)
            let temporary = url.appendingPathExtension("tmp")
            try Data("interrupted".utf8).write(to: temporary)
            try move(picture, to: position)
            #expect(session.finishWorkspace() != nil)
            #expect(try Data(contentsOf: url) == kept)
            #expect(FileManager.default.fileExists(atPath: vault.layout.path))
            try FileManager.default.removeItem(at: temporary)
            #expect(session.finishWorkspace() == nil)
            #expect(try Data(contentsOf: url) != kept)
        }
    }

    @Test func anInterruptedDropFollowedByARenameCanStillBeSavedAndReopened() async throws {
        try await withWorkspaceCopy { vault in
            let destination = VaultPath("Projects/Water levels.md")!
            do {
                let session = try await vault.open()
                let first = try session.createNote(named: "Tide gauges", in: VaultPath("Projects"))
                await session.refresh()
                let stage = GraphStage()
                let shown = try await show(session, on: stage)
                session.workspace?.graphMemory.finish()
                let temporary = vault.workspace.appending(path: "graph.json.tmp")
                try Data("interrupted".utf8).write(to: temporary)
                try move(shown, to: position)
                try session.renameNote(first, to: "Water levels", revision: session.revision(of: first))
                #expect(session.finishWorkspace() != nil)
                try FileManager.default.removeItem(at: temporary)
                #expect(session.finishWorkspace() == nil)
                let presented = try await show(session, on: GraphStage())
                #expect(locations(presented)[home] == position)
                #expect(locations(presented)[destination] == locations(shown)[first])
                #expect(session.finishWorkspace() == nil)
            }
            let session = try await vault.open()
            let shown = try await show(session, on: GraphStage())
            #expect(locations(shown)[home] == position)
        }
    }

    @Test func firstRenameOfAnOrdinaryNoteSurvivesAClosedGraphAndANewSession() async throws {
        try await withWorkspaceCopy { vault in
            let destination = VaultPath("Projects/Water levels.md")!
            do {
                let session = try await vault.open()
                let first = try session.createNote(named: "Tide gauges", in: VaultPath("Projects"))
                await session.refresh()
                try #require(session.graph.node(at: first)?.documentID == nil)
                do {
                    let stage = GraphStage()
                    let shown = try await show(session, on: stage)
                    shown.motion.drag(try #require(shown.scene.index(of: first)), to: position)
                    shown.motion.release()
                }
                try session.renameNote(first, to: "Water levels", revision: session.revision(of: first))
                #expect(session.finishWorkspace() == nil)
            }
            let session = try await vault.open()
            let shown = try await show(session, on: GraphStage())
            #expect(locations(shown)[destination] == position)
        }
    }

    @Test func unreadableGraphLeavesTheTabAndOtherWorkspaceDataIntact() async throws {
        try await withWorkspaceCopy { vault in
            let url = vault.workspace.appending(path: "graph.json")
            do {
                let session = try await vault.open()
                session.showGraph(.global)
                session.finishWorkspace()
            }
            let invalid = Data(#"{"locations":[],"version":1000}"#.utf8)
            try WorkspaceStore.writePrivate(JSONDecoder().decode(GraphMap.self, from: invalid), to: url)
            let bytes = try Data(contentsOf: url)
            let session = try await vault.open()
            #expect(session.graphTab.isSelected)
            let stage = GraphStage()
            let picture = try await show(session, on: stage)
            #expect(picture.scene.nodes.count == session.graph.nodes.count)
            #expect(session.workspace?.graphMemory.warning != nil)
            session.finishWorkspace()
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test func anotherWorkspaceCannotReplaceOrClearTheOpenMap() async throws {
        try await withWorkspaceCopy { vault in
            let session = try await vault.open()
            let stage = GraphStage()
            try move(try await show(session, on: stage), to: position)
            #expect(session.finishWorkspace() == nil)
            let url = vault.workspace.appending(path: "graph.json")
            let first = try Data(contentsOf: url)
            var other = WorkspaceResume.load(root: vault.root, directory: vault.local)
            let secondary = WorkspaceContinuity(writing: WritingWindows(), directory: vault.local, choose: { _ in .cancel })
            try secondary.begin(&other)
            #expect(!secondary.available && secondary.warning != nil)
            #expect(!secondary.graphMemory.enabled)
            secondary.configure(rememberTabs: false, keepDrafts: false)
            secondary.graphMemory.finish()
            #expect(try Data(contentsOf: url) == first)
        }
    }

    @Test func blockedCleanupKeepsRestoreOffUntilTheMapCanBeRemoved() async throws {
        try await withWorkspaceCopy { vault in
            let session = try await vault.open()
            let directory = vault.workspace.appending(path: "graph.json")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            session.configureWorkspace(rememberTabs: false, keepDrafts: false)
            let workspace = try #require(session.workspace)
            #expect(!workspace.rememberTabs && !workspace.graphMemory.enabled && workspace.warning != nil)
            session.configureWorkspace(rememberTabs: true, keepDrafts: false)
            #expect(!workspace.rememberTabs && !workspace.graphMemory.enabled && workspace.warning != nil)
            try FileManager.default.removeItem(at: directory)
            session.configureWorkspace(rememberTabs: true, keepDrafts: false)
            #expect(workspace.rememberTabs && workspace.graphMemory.enabled && workspace.warning == nil)
        }
    }

    @Test func aReopenWithoutAnyChangesDoesNotRewriteTheMap() async throws {
        try await withWorkspaceCopy { vault in
            let url = vault.workspace.appending(path: "graph.json")
            do {
                let session = try await vault.open()
                let stage = GraphStage()
                try move(try await show(session, on: stage), to: position)
                #expect(session.finishWorkspace() == nil)
            }
            let earlier = Date(timeIntervalSince1970: 1_600_000_000)
            try FileManager.default.setAttributes([.modificationDate: earlier], ofItemAtPath: url.path)
            let session = try await vault.open()
            let stage = GraphStage()
            let shown = try await show(session, on: stage)
            #expect(locations(shown)[home] == position)
            stage.steering.move(to: .init(zoom: 1.6))
            #expect(session.finishWorkspace() == nil)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(attributes[.modificationDate] as? Date == earlier)
        }
    }

    @Test func aPDFRenameFollowsTheFileThroughAnInactiveTabAndALaterLaunch() async throws {
        try await withWorkspaceCopy { vault in
            let pdf = VaultPath("Sources/Field Reading Notes.pdf")!
            let renamed = VaultPath("Sources/Field logs.pdf")!
            do {
                let session = try await vault.open()
                let stage = GraphStage()
                let initial = try await show(session, on: stage)
                initial.motion.drag(try #require(initial.scene.index(of: pdf)), to: position)
                initial.motion.release()
                try #require(session.open(try #require(session.graph.node(at: pdf)), page: 2))
                session.renameCurrentPDF(to: "Field logs")
                try #require(session.reader.source == renamed)
                session.workspace?.graphMemory.capture(from: stage)
                let returned = try await show(session, on: stage)
                #expect(locations(returned)[renamed] == position)
                #expect(locations(returned)[pdf] == nil)
                #expect(session.finishWorkspace() == nil)
            }
            let session = try await vault.open()
            let shown = try await show(session, on: GraphStage())
            #expect(locations(shown)[renamed] == position)
        }
    }
}

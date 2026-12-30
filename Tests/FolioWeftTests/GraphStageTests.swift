@testable import FolioWeft
@testable import FolioWeftCore
import Foundation
import Testing

/// Reproduces the owner's sequence: arrange the graph, change a file, look again.
@MainActor
struct GraphStageTests {
    private func node(_ name: String, title: String? = nil, revision: String = "") -> IndexedNode {
        IndexedNode(path: VaultPath(name)!, kind: name.hasSuffix(".pdf") ? .source : .note, title: title ?? name,
                    body: "", documentID: nil, revision: revision, reason: nil, quote: nil, capturedAt: nil,
                    isTextCapture: false, capturedWith: nil, source: nil, page: nil)
    }

    private func link(_ from: String, _ to: String) -> IndexedEdge {
        IndexedEdge(from: VaultPath(from)!, to: VaultPath(to)!, kind: .ordinary, origin: .markdown,
                    page: nil, fragment: nil)
    }

    /// Three hubs with four notes each. Hubs form a chain.
    private func vault(extra: [IndexedNode] = [], links: [IndexedEdge] = []) -> IndexedGraph {
        var nodes: [IndexedNode] = [], edges: [IndexedEdge] = []
        for hub in 0..<3 {
            nodes.append(node("Hub \(hub).md"))
            if hub > 0 { edges.append(link("Hub \(hub - 1).md", "Hub \(hub).md")) }
            for leaf in 0..<4 {
                nodes.append(node("Hub \(hub) note \(leaf).md"))
                edges.append(link("Hub \(hub).md", "Hub \(hub) note \(leaf).md"))
            }
        }
        return IndexedGraph(nodes: nodes + extra, edges: edges + links)
    }

    private func request(_ graph: IndexedGraph, local: String? = nil, depth: Int = 2,
                         filter: GraphFilter = .init()) -> GraphLayout.Request {
        GraphLayout.Request(graph: graph, scope: local == nil ? .global : .local,
                            activeNotePath: local.map { VaultPath($0)! }, depth: depth, filter: filter)!
    }

    private func show(_ request: GraphLayout.Request, on stage: GraphStage) async {
        await stage.show(request, active: request.anchor, appearance: .init(), animate: false)
    }

    private func positions(_ stage: GraphStage) throws -> [VaultPath: CGPoint] {
        let picture = try #require(stage.picture)
        return Dictionary(uniqueKeysWithValues: zip(picture.scene.nodes.map(\.id), picture.motion.centers))
    }

    private func drag(_ name: String, to point: CGPoint, on stage: GraphStage) throws {
        let picture = try #require(stage.picture)
        picture.motion.drag(try #require(picture.scene.index(of: VaultPath(name)!)), to: point)
        picture.motion.release()
    }

    @Test func savingTextKeepsEveryNodeInPlace() async throws {
        try await withWorkspaceCopy { fixture in
            let session = try await fixture.open()
            let stage = GraphStage()
            await show(request(session.graph), on: stage)
            let path = try #require(session.activeTabPath)
            try drag(path.value, to: CGPoint(x: 900, y: -640), on: stage)
            let before = try positions(stage)
            let scene = try #require(stage.picture).scene.id

            session.editorText += "\nOne more sentence, no link.\n"
            #expect(session.saveEditor())
            await session.refresh()
            let next = request(session.graph)
            #expect(try #require(stage.picture).layout.matches(next) == false)
            await show(next, on: stage)

            let picture = try #require(stage.picture)
            #expect(picture.layout.matches(next))
            #expect(picture.scene.id == scene, "The canvas was rebuilt")
            #expect(try positions(stage) == before)
        }
    }

    @Test func aRenamedHeadingUpdatesTheLabelWithoutMovingAnything() async throws {
        let stage = GraphStage()
        let old = vault()
        await show(request(old), on: stage)
        try drag("Hub 1.md", to: CGPoint(x: -500, y: 700), on: stage)
        let before = try positions(stage)
        let renamed = old.updating(node("Hub 1.md", title: "Tide gauges", revision: "2"),
                                   outgoing: old.edges.filter { $0.from.value == "Hub 1.md" })
        await show(request(renamed), on: stage)
        #expect(try positions(stage) == before)
        #expect(stage.picture?.scene.node(at: VaultPath("Hub 1.md")!)?.title == "Tide gauges")
    }

    /// The first rename gives the note its ID, later ones and moves find it by that.
    @Test func aRenamedOrMovedNoteKeepsItsPlace() async throws {
        try await withWorkspaceCopy { fixture in
            let session = try await fixture.open()
            let stage = GraphStage()
            let first = try session.createNote(named: "Tide gauges", in: VaultPath("Projects"))
            await session.refresh()
            try #require(session.openSearchResult(try #require(session.graph.node(at: first))))
            session.editorText += "\nCompare the gauges on both sides of the estuary.\n"
            try #require(session.saveEditor())
            await session.refresh()
            try #require(session.graph.node(at: first)?.documentID == nil)
            await show(request(session.graph), on: stage)
            try drag(first.value, to: CGPoint(x: 900, y: -640), on: stage)
            let before = try positions(stage)
            let place = try #require(before[first]), others = before.filter { $0.key != first }

            @MainActor func check(_ path: VaultPath) async throws {
                await session.refresh()
                await show(request(session.graph), on: stage)
                let after = try positions(stage)
                #expect(after[path] == place)
                #expect(after.filter { $0.key != path } == others)
            }
            try session.renameNote(first, to: "Water levels", revision: session.revision(of: first))
            try await check(VaultPath("Projects/Water levels.md")!)
            try session.renameNote(VaultPath("Projects/Water levels.md")!, to: "Levels",
                                   revision: session.revision(of: VaultPath("Projects/Water levels.md")!))
            try await check(VaultPath("Projects/Levels.md")!)
            try #require(session.openSearchResult(try #require(session.graph.node(at: VaultPath("Projects/Levels.md")!))))
            session.moveActiveNote(to: VaultPath("Thesis")!)
            try await check(VaultPath("Thesis/Levels.md")!)
        }
    }

    /// The usual way: the graph tab is closed or in the back while the note gets its new name.
    @Test func aNoteRenamedWhileTheGraphIsAwayKeepsItsPlace() async throws {
        let stage = GraphStage()
        let links = [link("Hub 1.md", "A.md")]
        await show(request(vault(extra: [note("A.md", nil), note("B.md", UUID())], links: links)), on: stage)
        try drag("A.md", to: CGPoint(x: 900, y: -640), on: stage)
        let place = try #require(try positions(stage)[VaultPath("A.md")!])
        await stage.show(nil, active: nil, appearance: .init(), animate: false)
        await show(request(vault(extra: [note("C.md", UUID()), note("B.md", UUID())], links: [link("Hub 1.md", "C.md")])), on: stage)
        #expect(try positions(stage)[VaultPath("C.md")!] == place)
    }

    private func note(_ name: String, _ id: UUID?) -> IndexedNode {
        IndexedNode(path: VaultPath(name)!, kind: .note, title: name, body: "", documentID: id, revision: "",
                    reason: nil, quote: nil, capturedAt: nil, isTextCapture: false, capturedWith: nil, source: nil, page: nil)
    }

    @Test func exchangedPathsAndChangedIdentitiesHaveTheSameMeaningLiveAndOnDisk() async throws {
        let a = UUID(), b = UUID(), copy = UUID()
        let old = vault(extra: [note("A.md", a), note("B.md", b), note("C.md", copy),
                                note("D.md", copy), note("E.md", UUID()), note("F.md", nil)])
        let stage = GraphStage()
        await show(request(old), on: stage)
        let before = try #require(stage.picture)
        let map = GraphMap(scene: before.scene, centers: before.motion.centers)
        let next = vault(extra: [note("A.md", b), note("B.md", a), note("C.md", copy),
                                 note("G.md", copy), note("E.md", UUID()), note("F.md", UUID())])
        let match = try #require(map.matching(next.nodes))
        func at(_ name: String) throws -> CGPoint? {
            match.centers[try #require(next.nodeOffset(at: VaultPath(name)!))]
        }
        let oldPoints = try positions(stage)
        #expect(try at("A.md") == oldPoints[VaultPath("B.md")!])
        #expect(try at("B.md") == oldPoints[VaultPath("A.md")!])
        #expect(try at("C.md") == oldPoints[VaultPath("C.md")!])
        #expect(try at("G.md") == nil)
        #expect(try at("E.md") == nil)
        #expect(try at("F.md") == oldPoints[VaultPath("F.md")!])
        await show(request(next), on: stage)
        let now = try positions(stage)
        for index in next.nodes.indices where match.centers[index] != nil {
            #expect(now[next.nodes[index].path] == match.centers[index])
        }
        let disjoint = [note("New.md", UUID())]
        #expect(map.matching(disjoint) == nil)
    }

    @Test func aBiggerNewHubChangesScanOrderWhileKeepingTheOldLandmarkColors() async throws {
        let extras = (0..<300).map { node("Sample \($0).md") }
        let prior = vault(extra: extras)
        let stage = GraphStage()
        await show(request(prior), on: stage)
        let before = try #require(stage.picture)
        let map = GraphMap(scene: before.scene, centers: before.motion.centers)
        let newHub = "000 New hub.md"
        let graph = vault(extra: [node(newHub)] + extras, links: extras.prefix(100).map {
            link(newHub, $0.path.value)
        } + [link(newHub, "Hub 1.md")])
        let reopened = try #require(await GraphLayoutWorker.shared.picture(
            request(graph), continuing: nil, returningTo: nil, partial: false,
            active: nil, appearance: .init(), saved: map))
        await show(request(graph), on: stage)
        let live = try #require(stage.picture)
        try #require(!before.scene.hubs.landmarks.isEmpty)
        for scene in [reopened.layout.scene, live.scene] {
            #expect(scene.hubs.ranked.first == scene.index(of: VaultPath(newHub)!))
            let known = before.scene.hubs.landmarks.map { before.scene.nodes[$0].id }
            #expect(scene.hubs.landmarks.prefix(known.count).map { scene.nodes[$0].id } == known)
            for old in before.scene.hubs.landmarks {
                let new = try #require(scene.index(of: before.scene.nodes[old].id))
                #expect(scene.hubs.landmarks.contains(new))
                #expect(scene.hubs.swatches[new] == before.scene.hubs.swatches[old])
            }
        }
        #expect(reopened.carried == live.motion.arrangement)
    }

    /// One link less and one more hide a note and show another. Neither was renamed, even if one is a copy of the other.
    @Test(arguments: [false, true])
    func aNoteHiddenByAFilterKeepsItsPlaceWhenAnotherAppears(isCopy: Bool) async throws {
        let stage = GraphStage(), id = UUID()
        let notes = [note("A.md", isCopy ? id : nil), note("B.md", id)]
        await show(request(vault(extra: notes, links: [link("Hub 1.md", "A.md")])), on: stage)
        try drag("A.md", to: CGPoint(x: 900, y: -640), on: stage)
        let place = try #require(try positions(stage)[VaultPath("A.md")!])
        var linked = GraphFilter()
        linked.showOrphans = false
        await show(request(vault(extra: notes, links: [link("Hub 1.md", "A.md")]), filter: linked), on: stage)
        let edited = vault(extra: notes, links: [link("Hub 1.md", "B.md")])
        await show(request(edited, filter: linked), on: stage)
        #expect(try positions(stage)[VaultPath("A.md")!] == nil)
        #expect(try positions(stage)[VaultPath("B.md")!] != place)
        await show(request(edited), on: stage)
        #expect(try positions(stage)[VaultPath("A.md")!] == place)
    }

    /// With two candidates nothing tells which one was renamed.
    @Test func aNoteNeverTakesThePlaceOfAnotherOne() async throws {
        func finds(_ old: [IndexedNode], as new: IndexedNode) throws -> Bool {
            let before = vault(extra: old), after = vault(extra: [new]), scene = GraphLayout(request(after)).scene
            let previous = GraphArrangement(scene: GraphLayout(request(before)).scene, vault: before, centers: [], bounds: .zero)
            return GraphOrigins.indices(of: scene, in: previous, vault: after)[try #require(scene.index(of: new.path))] != nil
        }
        let id = UUID()
        #expect(try finds([note("A.md", id)], as: note("C.md", id)))
        #expect(try finds([note("A.md", nil)], as: note("C.md", id)))
        #expect(try !finds([note("A.md", id), note("B.md", id)], as: note("C.md", id)))
        #expect(try !finds([note("A.md", nil), note("B.md", nil)], as: note("C.md", id)))
        #expect(try !finds([note("A.md", nil)], as: note("C.md", nil)))
        #expect(try !finds([note("A.md", UUID())], as: note("C.md", id)))
        #expect(try !finds([node("A.pdf")], as: note("C.md", id)))
    }

    @Test func aNewNoteAppearsBesideItsLinkAndNothingElseMoves() async throws {
        let stage = GraphStage()
        await show(request(vault()), on: stage)
        try drag("Hub 2.md", to: CGPoint(x: 1_400, y: 300), on: stage)
        let before = try positions(stage)
        let grown = vault(extra: [node("New idea.md"), node("Loose thought.md")], links: [link("New idea.md", "Hub 2.md")])
        await show(request(grown), on: stage)

        let after = try positions(stage)
        #expect(after.count == before.count + 2)
        for (path, point) in before { #expect(after[path] == point) }
        let idea = try #require(after[VaultPath("New idea.md")!])
        #expect(hypot(idea.x - 1_400, idea.y - 300) < 3 * GraphScene.overviewSpacing)
        // Both new markers need a free spot, not one on top of an existing file.
        for name in ["New idea.md", "Loose thought.md"] {
            let point = try #require(after[VaultPath(name)!])
            let nearest = after.filter { $0.key.value != name }.values.map { hypot($0.x - point.x, $0.y - point.y) }.min()
            #expect(try #require(nearest) > 0.4 * GraphScene.overviewSpacing)
        }
        // At fit, the new files are inside the view.
        let picture = try #require(stage.picture)
        #expect(picture.motion.bounds.contains(idea))
        #expect(picture.motion.bounds.contains(try #require(after[VaultPath("Loose thought.md")!])))
    }

    @Test func aRemovedNoteAndANewLinkLeaveTheRestAlone() async throws {
        let stage = GraphStage()
        let old = vault()
        await show(request(old), on: stage)
        let before = try positions(stage)
        let gone = VaultPath("Hub 0 note 3.md")!
        let smaller = old.inducedSubgraph { $0 != gone }
        let linked = IndexedGraph(nodes: smaller.nodes, edges: smaller.edges + [link("Hub 0 note 0.md", "Hub 2 note 1.md")])
        await show(request(linked), on: stage)
        let after = try positions(stage)
        #expect(after.count == before.count - 1)
        for (path, point) in after { #expect(before[path] == point) }
    }

    @Test func clearingAFilterOrLeavingLocalRestoresTheGlobalArrangement() async throws {
        let stage = GraphStage()
        let graph = vault()
        await show(request(graph), on: stage)
        try drag("Hub 0.md", to: CGPoint(x: -1_100, y: -900), on: stage)
        let before = try positions(stage)

        var filter = GraphFilter()
        filter.query = "Hub 1 note"
        await show(request(graph, filter: filter), on: stage)
        #expect(stage.picture?.scene.nodes.count == 4)
        await show(request(graph), on: stage)
        #expect(try positions(stage) == before)

        await show(request(graph, local: "Hub 1.md", depth: 1), on: stage)
        #expect(stage.picture?.scene.anchorIndex != nil)
        await show(request(graph), on: stage)
        #expect(try positions(stage) == before)
    }

    /// The owner arranged the notes around this one. A filter or a look at the whole vault is a detour.
    @Test func clearingAFilterOrLeavingGlobalRestoresTheLocalArrangement() async throws {
        let stage = GraphStage()
        let graph = vault(), local = request(graph, local: "Hub 1.md", depth: 1)
        await show(local, on: stage)
        try drag("Hub 1 note 2.md", to: CGPoint(x: 700, y: -500), on: stage)
        let before = try positions(stage)

        var filter = GraphFilter()
        filter.query = "nothing has this name"
        await show(request(graph, local: "Hub 1.md", depth: 1, filter: filter), on: stage)
        #expect(stage.picture?.scene.nodes.count == 1)
        await show(local, on: stage)
        #expect(try positions(stage) == before)

        await show(request(graph), on: stage)
        await show(local, on: stage)
        #expect(try positions(stage) == before)
        // Another note or another depth isn't the same view.
        await show(request(graph, local: "Hub 2.md", depth: 1), on: stage)
        #expect(try positions(stage)[VaultPath("Hub 1.md")!] != before[VaultPath("Hub 1.md")!])
    }

    /// What the owner moved last counts, not an older look at more links.
    @Test func anotherDepthOrADeletedFileKeepsTheLatestDrag() async throws {
        let stage = GraphStage()
        let hub = VaultPath("Hub 1.md")!, graph = vault()
        for depth in [2, 1] { await show(request(graph, local: "Hub 0.md", depth: depth), on: stage) }
        try drag("Hub 0 note 2.md", to: CGPoint(x: 700, y: -500), on: stage)
        await show(request(graph, local: "Hub 0.md", depth: 2), on: stage)
        #expect(try positions(stage)[VaultPath("Hub 0 note 2.md")!] == CGPoint(x: 700, y: -500))

        let more = vault(extra: [node("Paper.pdf"), node("Far.pdf")], links: [link(hub.value, "Paper.pdf"), link("Hub 2.md", "Far.pdf")])
        var filter = GraphFilter()
        await show(request(more, local: hub.value, depth: 1), on: stage)
        filter.showPDFs = false
        await show(request(more, local: hub.value, depth: 1, filter: filter), on: stage)
        try drag("Hub 1 note 3.md", to: CGPoint(x: -640, y: 480), on: stage)
        await show(request(vault(), local: hub.value, depth: 1, filter: filter), on: stage)
        #expect(try positions(stage)[VaultPath("Hub 1 note 3.md")!] == CGPoint(x: -640, y: 480))

        // The first depth hides nothing here, the second hides a PDF.
        await show(request(more, local: "Hub 0.md", depth: 1, filter: filter), on: stage)
        await show(request(more, local: "Hub 0.md", depth: 2, filter: filter), on: stage)
        try drag("Hub 0 note 1.md", to: CGPoint(x: 500, y: 620), on: stage)
        await show(request(more, local: "Hub 0.md", depth: 1, filter: filter), on: stage)
        #expect(try positions(stage)[VaultPath("Hub 0 note 1.md")!] == CGPoint(x: 500, y: 620))
    }

    /// With most files still there, a filter is the same picture with gaps. A move in it counts.
    @Test(arguments: ["Hub 1.md", nil])
    func aDragUnderALightFilterStaysWhenHiddenFilesReturn(local: String?) async throws {
        let stage = GraphStage()
        let paper = node("Paper.pdf"), late = node("Late.md")
        let graph = vault(extra: [paper], links: [link("Hub 1.md", "Paper.pdf")])
        var filter = GraphFilter()
        filter.showPDFs = false
        await show(request(graph, local: local, depth: 1), on: stage)
        try drag("Paper.pdf", to: CGPoint(x: 900, y: 900), on: stage)
        await show(request(graph, local: local, depth: 1, filter: filter), on: stage)
        try drag("Hub 1 note 0.md", to: CGPoint(x: -640, y: 480), on: stage)
        let grown = vault(extra: [paper, late], links: [link("Hub 1.md", "Paper.pdf"), link("Hub 1.md", "Late.md")])
        await show(request(grown, local: local, depth: 1, filter: filter), on: stage)
        try drag("Late.md", to: CGPoint(x: 820, y: -560), on: stage)
        let before = try positions(stage)

        await show(request(grown, local: local, depth: 1), on: stage)
        let after = try positions(stage)
        #expect(after[paper.path] == CGPoint(x: 900, y: 900))
        for (path, point) in before { #expect(after[path] == point, "\(path.value)") }
    }

    @Test(arguments: ["Hub 1.md", nil])
    func aFilterSetInTheOtherScopeStillShowsTheSameArrangement(local: String?) async throws {
        let stage = GraphStage()
        let graph = vault(extra: [node("Paper.pdf")], links: [link("Hub 1.md", "Paper.pdf")])
        let other: String? = local == nil ? "Hub 1.md" : nil
        var filter = GraphFilter()
        filter.showPDFs = false
        await show(request(graph, local: local, depth: 1), on: stage)
        try drag("Hub 1 note 0.md", to: CGPoint(x: -640, y: 480), on: stage)
        await show(request(graph, local: other, depth: 1), on: stage)
        await show(request(graph, local: other, depth: 1, filter: filter), on: stage)
        await show(request(graph, local: local, depth: 1, filter: filter), on: stage)
        #expect(try positions(stage)[VaultPath("Hub 1 note 0.md")!] == CGPoint(x: -640, y: 480))
        try drag("Hub 1 note 1.md", to: CGPoint(x: 700, y: 500), on: stage)
        let before = try positions(stage)
        await show(request(graph, local: local, depth: 1), on: stage)
        let after = try positions(stage)
        for (path, point) in before { #expect(after[path] == point, "\(path.value)") }
    }

    /// Narrowed too far to follow the arrangement, a local graph moves on from its last picture.
    @Test(arguments: ["tide", "tid"])
    func aDragWhileALocalSearchIsRefinedStays(query: String) async throws {
        let stage = GraphStage()
        let names = ["Tide 1", "Tide 2", "Tide 3", "Tidal 4", "Tidal 5", "Stone 6", "Stone 7", "Stone 8", "Stone 9"].map { "\($0).md" }
        let graph = IndexedGraph(nodes: [node("Hub.md")] + names.map { node($0) }, edges: names.map { link("Hub.md", $0) })
        await show(request(graph, local: "Hub.md", depth: 1), on: stage)
        var before: CGPoint?
        for (term, count) in [("tide", 4), ("tid", 6), ("", 10)] {
            var filter = GraphFilter()
            filter.query = term
            await show(request(graph, local: "Hub.md", depth: 1, filter: filter), on: stage)
            #expect(stage.picture?.scene.nodes.count == count)
            if let before { #expect(try positions(stage)[VaultPath("Tide 2.md")!] == before, "Lost with “\(term)”") }
            if term == query {
                before = CGPoint(x: 660, y: -420)
                try drag("Tide 2.md", to: before!, on: stage)
            }
        }
    }

    /// So can one that a filter showed again before the other.
    @Test func filesHiddenTogetherNeverReturnOnTopOfEachOther() async throws {
        let stage = GraphStage()
        let names = ["Amber.md", "Tidal.md"]
        let graph = IndexedGraph(nodes: [node("Amber.md"), node("Hub.md"), node("Tidal.md"), node("Tide.md")],
                                 edges: [link("Hub.md", "Tide.md")] + names.map { link("Tide.md", $0) })
        for depth in [1, 2] { await show(request(graph, local: "Hub.md", depth: depth), on: stage) }
        for term in ["tide", "tid", ""] {
            var filter = GraphFilter()
            filter.query = term
            await show(request(graph, local: "Hub.md", depth: 2, filter: filter), on: stage)
        }
        let after = try names.map { try #require(try positions(stage)[VaultPath($0)!]) }
        #expect(after.count == 2 && hypot(after[0].x - after[1].x, after[0].y - after[1].y) > 0.29 * GraphScene.overviewSpacing)
    }

    /// A new file can take the free spot of one that is hidden.
    @Test(arguments: ["Hub 1.md", nil])
    func aHiddenFileNeverReturnsOnTopOfANewOne(local: String?) async throws {
        let stage = GraphStage()
        let paper = node("Paper.pdf"), late = node("Late.md")
        await show(request(vault(), local: local, depth: 1), on: stage)
        let graph = vault(extra: [paper], links: [link("Hub 1.md", "Paper.pdf")])
        await show(request(graph, local: local, depth: 1), on: stage)
        var filter = GraphFilter()
        filter.showPDFs = false
        await show(request(graph, local: local, depth: 1, filter: filter), on: stage)
        let grown = vault(extra: [paper, late], links: [link("Hub 1.md", "Paper.pdf"), link("Hub 1.md", "Late.md")])
        await show(request(grown, local: local, depth: 1, filter: filter), on: stage)
        let place = try positions(stage)[late.path]
        await show(request(grown, local: local, depth: 1), on: stage)
        let after = try positions(stage)
        let first = try #require(after[paper.path]), second = try #require(after[late.path])
        #expect(second == place)
        #expect(hypot(first.x - second.x, first.y - second.y) > 0.4 * GraphScene.overviewSpacing)
    }

    /// Hiding isolated files is a detour. A link brings one back to where the owner had put it.
    @Test func anIsolatedNoteReturnsToItsPlaceOnceItIsLinked() async throws {
        let stage = GraphStage()
        let loose = node("Loose thought.md")
        await show(request(vault(extra: [loose])), on: stage)
        try drag(loose.path.value, to: CGPoint(x: 1_200, y: 900), on: stage)
        var filter = GraphFilter()
        filter.showOrphans = false
        await show(request(vault(extra: [loose]), filter: filter), on: stage)
        #expect(stage.picture?.scene.index(of: loose.path) == nil)
        await show(request(vault(extra: [loose], links: [link("Hub 1.md", loose.path.value)]), filter: filter), on: stage)
        #expect(try positions(stage)[loose.path] == CGPoint(x: 1_200, y: 900))
    }

    /// Local has nothing to show until a note is open.
    @Test func localWithoutAnOpenNoteKeepsTheGlobalArrangement() async throws {
        let stage = GraphStage(), graph = vault()
        await show(request(graph), on: stage)
        try drag("Hub 0.md", to: CGPoint(x: -1_100, y: -900), on: stage)
        let before = try positions(stage)
        func leave() async { await stage.show(nil, active: nil, appearance: .init(), animate: false) }
        await leave()
        #expect(stage.picture == nil)
        await show(request(graph), on: stage)
        #expect(try positions(stage) == before)

        await leave()
        await show(request(graph, local: "Hub 1.md", depth: 1), on: stage)
        #expect(stage.picture?.scene.anchorIndex != nil)
        await show(request(graph), on: stage)
        #expect(try positions(stage) == before)
    }

    @Test func aDifferentLocalNoteStartsAtTheCenter() async throws {
        let stage = GraphStage()
        let graph = vault()
        await show(request(graph, local: "Hub 0.md"), on: stage)
        await show(request(graph, local: "Hub 1.md"), on: stage)
        let picture = try #require(stage.picture)
        #expect(picture.motion.centers[try #require(picture.scene.anchorIndex)] == .zero)
        #expect(picture.reading.activePath?.value == "Hub 1.md")
    }

    /// Two notes that link to each other share one local graph. Only the center differs.
    @Test func theSameFilesAroundAnotherNoteGetTheirOwnCenter() async throws {
        let stage = GraphStage()
        let pair = IndexedGraph(nodes: [node("A.md"), node("B.md")], edges: [link("A.md", "B.md"), link("B.md", "A.md")])
        await show(request(pair, local: "A.md"), on: stage)
        let first = try #require(stage.picture).scene.id
        await show(request(pair, local: "B.md"), on: stage)
        let picture = try #require(stage.picture)
        #expect(picture.scene.id != first)
        #expect(picture.motion.centers[try #require(picture.scene.index(of: VaultPath("B.md")!))] == .zero)
    }

    @Test func aSaveWhileNodesMoveNeitherStopsNorRestartsThem() async throws {
        let clock = GraphClock(runs: false)
        let stage = GraphStage(clock: clock)
        let old = vault()
        await stage.show(request(old), active: nil, appearance: .init(), animate: true)
        let motion = try #require(stage.picture).motion
        #expect(motion.isRunning)
        let retitled = old.updating(node("Hub 0.md", title: "Moorings"),
                                    outgoing: old.edges.filter { $0.from.value == "Hub 0.md" })
        await stage.show(request(retitled), active: nil, appearance: .init(), animate: true)
        #expect(stage.picture?.motion === motion)
        #expect(motion.isRunning)

        // Advance the solver rather than depending on how long other
        // graph tests keep the shared layout worker busy.
        let opening = motion.remaining
        for tick in 0..<120 where motion.remaining == opening {
            clock.tick(at: Double(tick) / 60)
            try await Task.sleep(for: .milliseconds(1))
        }
        let left = motion.remaining
        #expect(left < opening && left > 0)
        let grown = vault(extra: [node("New idea.md")], links: [link("New idea.md", "Hub 2.md")])
        await stage.show(request(grown), active: nil, appearance: .init(), animate: true)
        let next = try #require(stage.picture).motion
        #expect(next !== motion)
        #expect(next.isRunning && next.remaining <= left, "The opening movement started over")
        motion.stop()
        next.stop()
    }

    @Test func anotherActiveNoteChangesPagesButNotTheGlobalGraph() async throws {
        let stage = GraphStage()
        let book = VaultPath("Tides.pdf")!, first = VaultPath("Hub 0.md")!, second = VaultPath("Hub 2.md")!
        let cited = vault(extra: [node("Tides.pdf")], links: [(first, 2), (second, 8)].map {
            IndexedEdge(from: $0.0, to: book, kind: .citation, origin: .markdown, page: $0.1, fragment: nil)
        })
        await stage.show(request(cited), active: first, appearance: .init(), animate: false)
        #expect(stage.picture?.reading.pages[book] == 2)
        let before = try positions(stage), scene = try #require(stage.picture).scene.id
        await stage.read(for: second)
        #expect(stage.picture?.reading.activePath == second)
        #expect(stage.picture?.reading.pages[book] == 8)
        #expect(stage.picture?.scene.id == scene)
        #expect(try positions(stage) == before)
    }

    /// Closing a tab during a refresh activates another note. Whichever result
    /// comes last, the picture must end up with that note's pages, or no click opens.
    @Test func switchingNotesDuringARefreshEndsOnTheLatestNote() async throws {
        let first = VaultPath("Hub 0.md")!, second = VaultPath("Hub 2.md")!
        for round in 0..<30 {
            let stage = GraphStage()
            await stage.show(request(vault()), active: first, appearance: .init(), animate: false)
            let refresh = Task { await stage.show(request(vault()), active: first, appearance: .init(), animate: false) }
            // At least one turn, so the refresh is under way.
            for _ in 0...(round % 6) { await Task.yield() }
            var tinted = GraphAppearance()
            tinted.groups = [GraphColorGroup(query: "Hub 1", color: .red)]
            await stage.read(for: second)
            await stage.color(tinted)
            await refresh.value
            #expect(stage.picture?.reading.activePath == second)
            #expect(stage.picture?.colors.isEmpty == false)
        }
    }

    /// Hiding PDFs in a vault without any returns the same files. Clearing that
    /// filter must not fall back to a layout from before the owner's drags.
    @Test func aFilterThatHidesNothingKeepsDragsBeforeAndDuringIt() async throws {
        let stage = GraphStage()
        let graph = vault()
        await show(request(graph), on: stage)
        try drag("Hub 0.md", to: CGPoint(x: -1_100, y: -900), on: stage)
        var filter = GraphFilter()
        filter.showPDFs = false
        await show(request(graph, filter: filter), on: stage)
        #expect(try positions(stage)[VaultPath("Hub 0.md")!] == CGPoint(x: -1_100, y: -900))
        try drag("Hub 1.md", to: CGPoint(x: 1_300, y: 800), on: stage)
        let before = try positions(stage)
        await show(request(graph), on: stage)
        #expect(try positions(stage) == before)
    }

    /// Relaxing a search step by step reaches the whole vault while a filter is still on.
    @Test func aFilterRelaxedInStepsReturnsToTheOwnersArrangement() async throws {
        let stage = GraphStage()
        let graph = vault()
        await show(request(graph), on: stage)
        try drag("Hub 0.md", to: CGPoint(x: -1_100, y: -900), on: stage)
        let before = try positions(stage)
        var filter = GraphFilter()
        for (query, count) in [("Hub 1 note", 4), ("Hub", 15), ("", 15)] {
            filter.query = query
            await show(request(graph, filter: filter), on: stage)
            #expect(stage.picture?.scene.nodes.count == count)
            if count == 15 { #expect(try positions(stage) == before, "Lost with the query “\(query)”") }
        }
    }

    @Test func aLinkAddedUnderSuchAFilterDoesNotBringBackTheOldArrangement() async throws {
        let stage = GraphStage()
        await show(request(vault()), on: stage)
        var filter = GraphFilter()
        filter.showPDFs = false
        await show(request(vault(), filter: filter), on: stage)
        let linked = vault(links: [link("Hub 0 note 0.md", "Hub 2 note 1.md")])
        await show(request(linked, filter: filter), on: stage)
        try drag("Hub 1.md", to: CGPoint(x: 1_300, y: 800), on: stage)
        let before = try positions(stage)
        await show(request(linked), on: stage)
        #expect(try positions(stage) == before)
    }

    /// Glance at another note and return before its pages were ready.
    @Test func aCancelledReadingNeverReplacesTheCurrentOne() async throws {
        let first = VaultPath("Hub 0.md")!, second = VaultPath("Hub 2.md")!
        // Enough links that a reading is still being prepared when it is cancelled.
        let others = (0..<400).map { "Other \($0).md" }
        let large = vault(extra: others.map { node($0) },
                          links: others.indices.flatMap { i in (1...40).map { link(others[i], others[(i + $0) % 400]) } })
        let stage = GraphStage()
        await stage.show(request(large), active: first, appearance: .init(), animate: false)
        for round in 0..<60 {
            let glance = Task { await stage.read(for: second) }
            try await Task.sleep(for: .microseconds(100 * round))
            glance.cancel()
            await stage.read(for: first)
            await glance.value
            #expect(stage.picture?.reading.activePath == first)
        }
    }

    @Test func manyNewNotesOnOneHubEachGetTheirOwnSpot() async throws {
        let stage = GraphStage()
        let old = (0..<64).map { node("Old \($0).md") }
        await show(request(vault(extra: old)), on: stage)
        let leaves = (0..<64).map { node("Leaf \($0).md") }
        let grown = vault(extra: old + leaves, links: leaves.map { link($0.path.value, "Hub 0.md") })
        await show(request(grown), on: stage)
        let after = try positions(stage)
        #expect(after[VaultPath("Old 1.md")!] != nil)
        #expect(stage.picture?.motion.centers != stage.picture?.scene.centers, "Expected the arrangement to carry over")
        let points = leaves.compactMap { after[$0.path] }
        for (index, point) in points.enumerated() {
            for other in points.dropFirst(index + 1) {
                #expect(hypot(point.x - other.x, point.y - other.y) > 0.2 * GraphScene.overviewSpacing)
            }
        }
    }

    @Test func aLargeImportKeepsTheOriginalMapAndAvoidsPilingUpNewFiles() async throws {
        let stage = GraphStage()
        await show(request(vault()), on: stage)
        try drag("Hub 0.md", to: CGPoint(x: -520, y: 920), on: stage)
        let before = try positions(stage)
        let imported = (0..<200).map { node("Import \($0).md") }
        await show(request(vault(extra: imported)), on: stage)
        let after = try positions(stage)
        #expect(before.allSatisfy { after[$0.key] == $0.value })
        #expect(Set(after.values.map { SIMD2(Double($0.x), Double($0.y)) }).count == after.count)

        // Nothing in common with the previous picture.
        let other = IndexedGraph(nodes: [node("X.md"), node("Y.md")], edges: [link("X.md", "Y.md")])
        await show(request(other), on: stage)
        #expect(stage.picture?.motion.centers == stage.picture?.scene.centers)
    }

    @Test func aRoundTripThroughAFilterPreservesEvenCloseNeighbors() async throws {
        let stage = GraphStage()
        let graph = vault(extra: [node("Reference.pdf")] + (0..<300).map { node("Sample \($0).md") })
        await show(request(graph), on: stage)
        let hub = try #require(try positions(stage)[VaultPath("Hub 0.md")!])
        try drag("Reference.pdf", to: CGPoint(x: hub.x + 32, y: hub.y), on: stage)
        let kept = try positions(stage)
        var filter = GraphFilter()
        filter.showPDFs = false
        await show(request(graph, filter: filter), on: stage)
        await show(request(graph), on: stage)
        #expect(try positions(stage) == kept)
    }

    @Test(arguments: [false, true])
    func recalculatingAPartialLayoutCannotReplaceTheGlobalMap(force: Bool) async throws {
        let stage = GraphStage(clock: GraphClock(runs: false))
        let graph = vault(extra: [node("Reference.pdf")] + (0..<300).map { node("Sample \($0).md") })
        await show(request(graph), on: stage)
        try drag("Hub 0.md", to: CGPoint(x: -632, y: 540), on: stage)
        let kept = try positions(stage)
        var filter = GraphFilter()
        filter.showPDFs = false
        await show(request(graph, filter: filter), on: stage)
        let shown = try #require(stage.picture)
        var forces = GraphForces()
        if force { forces.distance = 1.4 }
        shown.motion.configure(scene: shown.scene, settings: .init(visible: true, animate: !force, forces: forces))
        if force {
            for _ in 0..<500 where shown.motion.isRunning { try await Task.sleep(for: .milliseconds(2)) }
            try #require(!shown.motion.isRunning)
        } else {
            shown.motion.startLayout()
        }
        #expect(shown.motion.arrangement != shown.scene.nodes.compactMap { kept[$0.id] })
        await show(request(graph), on: stage)
        #expect(try positions(stage) == kept)
    }

    @Test(arguments: ["chain", "star", "isolated"])
    func addingABatchDoesNotShrinkTheFamiliarMapToASpeck(shape: String) async throws {
        let stage = GraphStage()
        let old = (0..<800).map { node("Old \($0).md") }
        await show(request(vault(extra: old)), on: stage)
        let before = try positions(stage)
        let bounds = try #require(stage.picture).motion.bounds
        let extra = (0..<500).map { node("New \($0).md") }
        var links = [IndexedEdge]()
        for i in extra.indices where shape != "isolated" {
            let parent = shape == "star" || i == 0 ? "Hub 0.md" : extra[i - 1].path.value
            links.append(link(parent, extra[i].path.value))
        }
        // Put the imports first. Array offsets are deliberately all different.
        let grown = vault(extra: extra + old, links: links)
        await show(request(grown), on: stage)
        let after = try positions(stage)
        let final = try #require(stage.picture).motion.bounds
        #expect(before.allSatisfy { after[$0.key] == $0.value })
        #expect(Set(after.values.map { SIMD2(Double($0.x), Double($0.y)) }).count == after.count)
        #expect(max(final.width, final.height) < 1.8 * max(bounds.width, bounds.height))
        #expect(after.values.allSatisfy(final.contains))
    }

    @Test func aZoomedViewStaysPutWhenTheVaultGrows() async throws {
        let stage = GraphStage()
        await show(request(vault()), on: stage)
        let close = GraphCamera(offset: CGSize(width: 120, height: -40), zoom: 1.8)
        stage.steering.move(to: close)
        func view(_ picture: GraphStage.Picture) -> [CGPoint] {
            let camera = stage.steering.camera
            let pane = GraphViewport(size: CGSize(width: 900, height: 600), bounds: picture.motion.bounds,
                                     zoom: camera.zoom, offset: camera.offset)
            return (0..<3).map { pane.point(picture.motion.centers[picture.scene.index(of: VaultPath("Hub \($0).md")!)!]) }
        }
        let before = view(try #require(stage.picture))
        await show(request(vault(extra: [node("Loose thought.md")])), on: stage)
        #expect(stage.steering.camera == close)
        #expect(view(try #require(stage.picture)) == before)
    }

    /// Up to 30 files have a lower limit. Zoom In must never lead out.
    @Test func aVaultThatShrinksKeepsTheZoomWithinItsLimit() async throws {
        let stage = GraphStage()
        let many = (0..<16).map { node("Loose \($0).md") }
        await show(request(vault(extra: many)), on: stage)
        #expect(stage.picture?.scene.nodes.count == 31)
        stage.steering.move(to: GraphCamera(offset: CGSize(width: 80, height: 40), zoom: 4))
        await show(request(vault(extra: Array(many.dropLast()))), on: stage)
        let limit = try #require(stage.picture).scene.maximumZoom
        #expect(limit == 2.5 && stage.steering.destination.zoom == limit)
        #expect(stage.steering.destination.offset == CGSize(width: 50, height: 25))
    }
}

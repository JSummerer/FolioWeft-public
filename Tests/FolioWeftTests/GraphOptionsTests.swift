@testable import FolioWeft
@testable import FolioWeftCore
import Foundation
import SwiftUI
import Testing

struct GraphOptionsTests {
    private let talk = VaultPath("Inbox/A recognizable observation.md")!
    private let methods = VaultPath("Inbox/The sampling window.md")!
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!
    private let checklist = VaultPath("Reading checklist.md")!

    @Test
    func reasoningDescribesTheRecordedDirectionAndPropertyWithoutAssumingAuthorship() {
        let support = IndexedEdge(from: talk, to: checklist, kind: .supports, origin: .frontMatter,
                                  page: nil, fragment: nil)
        let counter = IndexedEdge(from: checklist, to: talk, kind: .contradicts, origin: .frontMatter,
                                  page: nil, fragment: nil)
        let ordinary = IndexedEdge(from: checklist, to: talk, kind: .ordinary, origin: .wikilink,
                                   page: nil, fragment: "Intro")
        #expect(GraphReading.detail(support, inspecting: talk) == "Supports active note · Note property")
        #expect(GraphReading.detail(counter, inspecting: talk) == "Active note contradicts this · Note property")
        #expect(GraphReading.detail(ordinary, inspecting: talk) == "Linked from active note · #Intro")
    }

    @Test
    func filtersByGraphLabelOrPathWithoutChangingTheIndex() throws {
        try withGraph { index, graph in
            #expect(GraphFilter().apply(to: graph, anchor: nil) == graph)
            #expect(GraphFilter(query: " \n ").apply(to: graph, anchor: nil) == graph)
            let byLabel = GraphFilter(query: "  FOR MY TALK ").apply(to: graph, anchor: nil)
            #expect(byLabel.nodes.map(\.path) == [talk])
            #expect(byLabel.edges.isEmpty)
            let byPath = GraphFilter(query: "PROJECTS/TALK").apply(to: graph, anchor: nil)
            #expect(byPath.nodes.map(\.path) == [outline])

            let local = GraphFilter(query: "field reading notes").apply(to: graph, anchor: talk)
            #expect(Set(local.nodes.map(\.path)) == [talk, source])
            #expect(local.edges == graph.edges.filter { $0.from == talk && $0.to == source })
            #expect(local.edges.map(\.page) == [1])
            let reloaded = try index.graph()
            #expect(reloaded == graph)
        }
    }

    @Test
    func dropsOrphansAfterFilteringAndKeepsTheLocalAnchor() throws {
        try withGraph { _, graph in
            #expect(graph.neighborhood(of: talk).nodes.contains { $0.path == methods })
            let hiddenPDFs = GraphFilter(showPDFs: false, showOrphans: false)
                .apply(to: graph, anchor: talk)
            #expect(!hiddenPDFs.nodes.contains { $0.path == source || $0.path == checklist })
            #expect(hiddenPDFs.edges == graph.edges.filter { $0.to != source })
            #expect(Set(hiddenPDFs.neighborhood(of: talk).nodes.map(\.path)) == [talk, outline])

            let hiddenLinks = GraphFilter(query: "for my talk", showOrphans: false)
            #expect(hiddenLinks.apply(to: graph, anchor: nil).nodes.isEmpty)
            let local = hiddenLinks.apply(to: graph, anchor: methods).neighborhood(of: methods)
            #expect(local.nodes.map(\.path) == [methods])
            #expect(local.edges.isEmpty)
            for filter in [GraphFilter(showPDFs: false, showOrphans: false), hiddenLinks,
                           GraphFilter(query: "reading")] {
                let accepted = graph.localView(of: talk, depth: 2, including: filter.matchingNodes())
                #expect(accepted.graph == filter.apply(to: graph, anchor: talk).neighborhood(of: talk))
            }
        }
    }

    @Test
    func hidingTheSharedSourceLeavesDiscoveryAndPreparedModelBytesAlone() throws {
        try withGraph { index, graph in
            func comparison() throws -> PreparedModelRequest {
                let pair = try index.explanation(first: talk, second: methods)
                #expect(pair.sharedSources.map(\.path) == [source])
                return try ModelContextBuilder().explanation(
                    pair, question: ExplanationService.compareUseQuestion, relationships: .included,
                    modelID: "test", budget: ModelContextBudget(contextTokens: 8192)
                ).request
            }
            func discovery() throws -> Data {
                let answer = try index.discoveryEvidence(to: checklist, focus: "sampling window",
                                                         limit: 5, maxBytes: 16_384)
                #expect(answer.matches.contains { $0.path == methods })
                return try answer.json()
            }
            let before = try comparison()
            let candidates = try discovery()
            let request = try #require(GraphLayout.Request(graph: graph, scope: .local, activeNotePath: talk,
                                                           depth: 2, filter: GraphFilter(showPDFs: false)))
            let visible = GraphLayout(request)
            #expect(visible.scene.node(at: source) == nil)
            #expect(visible.scene.node(at: methods) == nil)
            let reading = GraphReading(layout: visible, active: talk)
            #expect(reading.local?.indirectRoute(from: methods) == [])
            #expect(reading.pages[source] == nil)
            #expect(try comparison() == before)
            #expect(try discovery() == candidates)
        }
    }

    @Test
    func hidingIsolatedItemsDropsSelfOnlyNotesAndKeepsLoopsOnConnectedNotes() throws {
        try withGraph { _, graph in
            let paths = [checklist, talk, outline]
            let nodes = graph.nodes.filter { paths.contains($0.path) }
            let edges = [(checklist, checklist), (talk, talk), (talk, outline)].map { from, to in
                IndexedEdge(from: from, to: to, kind: .ordinary, origin: .wikilink, page: nil, fragment: nil)
            }
            let example = IndexedGraph(nodes: nodes, edges: edges)
            let filter = GraphFilter(showOrphans: false)
            #expect(filter.apply(to: example, anchor: nil).edges == Array(edges.dropFirst()))
            #expect(filter.apply(to: example, anchor: checklist).edges == edges)
            #expect(GraphFilter().apply(to: example, anchor: nil) == example)
        }
    }

    @Test
    func systemReduceMotionTakesPrecedenceWithoutOverwritingGraphPreference() {
        var appearance = GraphAppearance()
        #expect(appearance.allowsMotion(reduceMotion: false))
        #expect(!appearance.allowsMotion(reduceMotion: true))
        #expect(appearance.motionEnabled)
        appearance.motionEnabled = false
        #expect(!appearance.allowsMotion(reduceMotion: false))
        #expect(!appearance.allowsMotion(reduceMotion: true))
    }

    @Test
    func usesTheFirstColorGroupWithTheSameLabelAndPathMatching() throws {
        try withGraph { _, graph in
            let node = try #require(graph.nodes.firstIndex { $0.path == talk })
            var appearance = GraphAppearance(groups: [
                GraphColorGroup(query: " ", color: .orange),
                GraphColorGroup(query: "  FOR MY TALK ", color: .blue),
                GraphColorGroup(query: "INBOX/", color: .purple),
                GraphColorGroup(query: "PROJECTS/TALK", color: .teal),
            ])
            let palette = appearance.colors(for: graph.nodes)
            let expected: [VaultPath: Color] = [talk: .blue, methods: .purple, outline: .teal]
            for (index, item) in graph.nodes.enumerated() {
                #expect(palette[index] == expected[item.path])
            }
            appearance.groups.swapAt(1, 2)
            let priorityColors = appearance.colors(for: graph.nodes)
            #expect(priorityColors[node] == .purple)
            appearance.labelThreshold = 0.25
            appearance.motionEnabled = false
            appearance.forces.distance = 2
            #expect(appearance.colors(for: graph.nodes) == priorityColors)
            appearance.groups = [GraphColorGroup(query: "No such note", color: .orange)]
            #expect(appearance.colors(for: graph.nodes).isEmpty)
            #expect(GraphAppearance().colors(for: graph.nodes).isEmpty)
        }
    }

    private func withGraph(_ check: (VaultIndex, IndexedGraph) throws -> Void) throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("FolioWeftOptions-\(UUID())", isDirectory: true)
        let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Examples/Reading Vault", isDirectory: true)
        try files.copyItem(at: example, to: root)
        defer { try? files.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent(".folioweft/disposable"))
        let index = try VaultIndex(root: root)
        try index.rebuild()
        try check(index, index.graph())
    }
}

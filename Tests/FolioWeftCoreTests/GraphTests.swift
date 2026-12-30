import Foundation
import PDFKit
import Testing
@testable import FolioWeftCore

struct GraphTests {
    private let talk = VaultPath("Inbox/A recognizable observation.md")!
    private let methods = VaultPath("Inbox/The sampling window.md")!
    private let source = VaultPath("Sources/Field Reading Notes.pdf")!
    private let outline = VaultPath("Projects/Talk/Opening outline.md")!
    private let protocolNote = VaultPath("Thesis/Methods/Observation protocol.md")!
    private let checklist = VaultPath("Reading checklist.md")!

    @Test func globalGraphSharesTheIndexAndIncludesIsolatedNodes() throws {
        try DisposableVaultFixture.withCopy { root in
            let isolatedSource = VaultPath("Sources/Isolated reader.pdf")!
            try FileManager.default.copyItem(at: root.appendingPathComponent(source.value),
                                             to: root.appendingPathComponent(isolatedSource.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let graph = try index.graph()

            #expect(graph.nodes == (try index.nodes()))
            #expect(graph.edges == (try index.edges()))
            #expect(graph.nodes.contains { $0.path == isolatedSource && $0.kind == .source })
            #expect(graph.nodes.contains { $0.path == checklist && $0.kind == .note })
            #expect(graph.distances(from: isolatedSource) == [isolatedSource: 0])
            #expect(graph.citedPage(for: isolatedSource, preferredNote: talk) == nil)
            #expect(graph.neighborhood(of: checklist).nodes.map(\.path) == [checklist])
            #expect(graph.neighborhood(of: checklist).edges.isEmpty)
        }
    }

    @Test func twoHopsFollowTheSharedPDFWithoutInventingAnEdge() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let graph = try index.graph()

            let oneHop = graph.neighborhood(of: talk, depth: 1)
            #expect(Set(oneHop.nodes.map(\.path)) == [talk, source, outline])
            let local = graph.localView(of: talk, depth: 2)
            #expect(local.distances == [talk: 0, outline: 1, source: 1, methods: 2])
            #expect(local.indirectRoute(from: methods) == [methods, source, talk])
            #expect(local.indirectRoute(from: outline).isEmpty)
            #expect(local.indirectRoute(from: protocolNote).isEmpty)
            #expect(graph.localView(of: talk, depth: 3).indirectRoute(from: protocolNote)
                    == [protocolNote, methods, source, talk])
            #expect(local.citedPages[source] == 1)
            let twoHops = local.graph
            #expect(Set(twoHops.nodes.map(\.path)) == [talk, source, outline, methods])
            #expect(!twoHops.edges.contains { $0.from == talk && $0.to == methods })
            #expect(twoHops.edges.contains { $0.from == outline && $0.to == talk && $0.kind == .ordinary })
            #expect(twoHops.edges.contains {
                $0.from == methods && $0.to == source && $0.kind == .citation &&
                    $0.origin == .markdown && $0.page == 2 && $0.fragment == "page=2"
            })
            #expect(graph.distances(from: talk)[protocolNote] == 3)
            #expect(graph.distances(from: talk)[checklist] == nil)
            #expect(graph.neighborhood(of: VaultPath("Missing.md")!).nodes.isEmpty)
        }
    }

    @Test func sourceNavigationUsesTheOpenOrClosestNoteWhenThePageIsKnown() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let graph = try index.graph()

            #expect(graph.citedPage(for: source, preferredNote: talk) == 1)
            #expect(graph.citedPage(for: source, preferredNote: methods) == 2)
            #expect(graph.citedPage(for: source, preferredNote: outline) == 1)
            #expect(graph.citedPage(for: source, preferredNote: protocolNote) == 2)
            #expect(graph.citedPage(for: source, preferredNote: checklist) == 1)
            #expect(graph.citedPage(for: source, preferredNote: nil) == 1)
            #expect(graph.neighborhood(of: talk, depth: 1).citedPage(for: source, preferredNote: nil) == 1)
        }
    }

    @Test func visibleDestinationsRespectPrimaryPagesAndDisconnectedSources() throws {
        try DisposableVaultFixture.withCopy { root in
            let extra = VaultPath("Sources/Extra.pdf")!
            let unused = VaultPath("Sources/Unused.pdf")!
            for path in [extra, unused] {
                try FileManager.default.copyItem(at: root.appendingPathComponent(source.value),
                                                 to: root.appendingPathComponent(path.value))
            }
            let note = VaultPath("Comparison.md")!
            let text = """
            [Primary](Sources/Extra.pdf#page=2)
            [Earlier](Sources/Extra.pdf#page=1)
            [No page](Sources/Unused.pdf)
            [Loop](Comparison.md)
            """
            try Data(text.utf8).write(to: root.appendingPathComponent(note.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let graph = try index.graph()

            #expect(graph.citedPages(preferredNote: note) == [extra: 2, source: 1])
            #expect(graph.citedPages(preferredNote: protocolNote) == [extra: 1, source: 2])
            #expect(graph.citedPages(preferredNote: nil) == [extra: 1, source: 1])
            let visible = graph.inducedSubgraph { $0 != extra }
            #expect(visible.citedPages(preferredNote: note) == [source: 1])
            #expect(visible.neighborhood(of: note).citedPages(preferredNote: note).isEmpty)

            #expect(graph.neighbors(of: note) == [extra, unused])
            #expect(graph.neighbors(of: extra) == [note])
            #expect(graph.neighbors(of: talk) == [source, outline])
            #expect(graph.neighbors(of: checklist).isEmpty)
            #expect(visible.neighbors(of: extra).isEmpty)
            #expect(visible.neighbors(of: note) == [unused])
            #expect(graph.edges.contains { $0.from == note && $0.to == note })
            #expect(graph.distances(from: note) == [note: 0, extra: 1, unused: 1])
        }
    }

    @Test func tiedSourceCitationsOpenTheLowestCitedPage() throws {
        try DisposableVaultFixture.withCopy { root in
            let sourceURL = root.appendingPathComponent(source.value)
            let pdf = try #require(PDFDocument(url: sourceURL))
            let extraDocument = try #require(PDFDocument(url: sourceURL))
            let extraPage = try #require(extraDocument.page(at: 0))
            pdf.insert(extraPage, at: pdf.pageCount)
            try #require(pdf.dataRepresentation()).write(to: sourceURL, options: .atomic)
            #expect(PDFDocument(url: sourceURL)?.pageCount == 3)

            let talkURL = root.appendingPathComponent(talk.value)
            let markdown = try String(contentsOf: talkURL, encoding: .utf8)
                .replacingOccurrences(of: "p. 1]", with: "p. 3]")
                .replacingOccurrences(of: "#page=1", with: "#page=3")
            try Data(markdown.utf8).write(to: talkURL)
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let graph = try index.graph()

            #expect(graph.edges.filter { $0.to == source }.compactMap(\.page) == [3, 2])
            #expect(graph.citedPage(for: source, preferredNote: checklist) == 2)
            #expect(graph.citedPage(for: source, preferredNote: nil) == 2)
            #expect(graph.citedPage(for: source, preferredNote: talk) == 3)
            #expect(graph.citedPage(for: source, preferredNote: outline) == 3)
        }
    }

    @Test func graphLabelsUseTheReasonThenTheStartOfTheQuote() throws {
        try DisposableVaultFixture.withCopy { root in
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let before = try index.graph()
            let note = try #require(before.nodes.first { $0.path == talk })
            #expect(note.graphLabel == "For my talk, I want an opening example the audience can recognize.")
            #expect(before.nodes.first { $0.path == checklist }?.graphLabel == "Reading checklist")

            let original = try String(contentsOf: root.appendingPathComponent(talk.value), encoding: .utf8)
            try VaultWriter(root: root).setReason("", at: talk, expectedMarkdown: original)
            try index.rebuild()
            let updated = try #require(index.graph().nodes.first { $0.path == talk })
            #expect(updated.graphLabel == "A talk can begin with the observation the audience already recognizes.")
        }
    }
}

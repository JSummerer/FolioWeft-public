import FolioWeftCore
import SwiftUI

enum GraphScope: String, CaseIterable, Codable, Sendable {
    case global = "Global"
    case local = "Local"
}

/// Projection is independent of which files and edges belong to the graph.
enum GraphDimension: String, Codable, Sendable {
    case flat = "2D"
    case spatial = "3D"
}

struct GraphLayout: Sendable {
    struct Request: Equatable, Sendable {
        let anchor: VaultPath?
        let depth: Int
        let filter: GraphFilter
        let graph: IndexedGraph

        init?(graph: IndexedGraph, scope: GraphScope, activeNotePath: VaultPath?, depth: Int,
              filter: GraphFilter = GraphFilter()) {
            switch scope {
            case .global:
                anchor = nil
                self.depth = 0
            case .local:
                guard let activeNotePath else { return nil }
                anchor = activeNotePath
                self.depth = depth
            }
            self.graph = graph
            self.filter = filter
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.hasSameView(as: rhs) && lhs.graph.identity == rhs.graph.identity
        }

        /// The same scope, depth and filter, perhaps over a newer read of the vault.
        func hasSameView(as other: Self) -> Bool {
            anchor == other.anchor && depth == other.depth && filter == other.filter
        }
    }

    let request: Request
    let local: IndexedGraph.LocalView?
    let graph: IndexedGraph
    let scene: GraphScene
    /// The whole vault or everything around a note. Includes a filter that happens to hide nothing.
    let isComplete: Bool

    /// - Parameter overview: Taken instead of the previous scene if this one is complete.
    init(_ request: Request, continuing previous: GraphScene? = nil, returningTo overview: GraphScene? = nil,
         landmarks: [Int: GraphHubs.Landmark] = [:]) {
        self.request = request
        // A reachable non-anchor always has a visible link. Only Global
        // needs the separate pass to find isolated notes.
        local = request.anchor.map {
            request.graph.localView(of: $0, depth: request.depth, including: request.filter.matchingNodes())
        }
        let graph = local?.graph ?? request.filter.apply(to: request.graph, anchor: nil)
        self.graph = graph
        isComplete = graph.nodes.count == request.graph.nodes.count || request.anchor.map {
            request.filter == GraphFilter()
                || request.graph.localView(of: $0, depth: request.depth).graph.nodes.count == graph.nodes.count
        } == true
        scene = GraphScene(graph: graph, anchor: request.anchor,
                           continuing: isComplete ? overview ?? previous : previous,
                           landmarks: isComplete && request.anchor == nil ? landmarks : [:])
    }

    func matches(_ current: Request?) -> Bool { request == current }
}

/// Row indices belong to a single Find popover and its visible graph.
struct GraphMatches: Sendable {
    static let empty = GraphMatches(term: "", indices: [])
    let term: String
    // Keep scene order for refinement and hub ranking. Find puts every
    // exact heading first, even inside a folder with the same name.
    let indices: [Int]
    let rows: [Int]
    let exactTitle: Int?

    init(term: String, indices: [Int], exact: [Int] = []) {
        self.term = term
        self.indices = indices
        exactTitle = exact.first
        if indices.starts(with: exact) {
            rows = indices
        } else {
            let pinned = Set(exact)
            rows = exact + indices.filter { !pinned.contains($0) }
        }
    }
}

actor GraphLayoutWorker {
    static let shared = GraphLayoutWorker()

    /// Everything the canvas needs for its first frame, from one snapshot.
    struct Picture: Sendable {
        let layout: GraphLayout
        /// The arrangement to start from, where one still makes sense.
        let carried: [CGPoint]?
        /// Whether that takes up the saved arrangement and not only what was on screen.
        let returns: Bool
        let origins: GraphOrigins
        let reading: GraphReading
        let colors: GraphPalette
    }

    /// - Parameter overview: The arrangement to come back to, unless the previous picture is newer.
    /// - Parameter partial: Whether the previous picture is that arrangement with some files hidden.
    func picture(_ request: GraphLayout.Request, continuing previous: GraphArrangement?,
                 returningTo overview: GraphArrangement?, partial: Bool, active: VaultPath?,
                 appearance: GraphAppearance, saved: GraphMap? = nil) -> Picture? {
        guard !Task.isCancelled else { return nil }
        let match = request.anchor == nil ? saved?.matching(request.graph.nodes) : nil
        guard !Task.isCancelled else { return nil }
        let layout = GraphLayout(request, continuing: previous?.scene, returningTo: overview?.scene,
                                 landmarks: match?.landmarks ?? [:])
        guard !Task.isCancelled else { return nil }
        let origins = GraphOrigins(of: layout.scene, in: previous, vault: request.graph)
        let whole = layout.isComplete && request.anchor == nil
        let onScreen = previous?.placing(layout.scene, origins: origins.kept, wholeVault: whole && partial)
        // A local graph resumes only what would otherwise be laid out anew, or gets hidden files back.
        // The whole vault also returns from a narrow filter that has a layout of its own.
        let resumes = onScreen == nil || layout.isComplete && (partial || request.anchor == nil)
        let returned = !resumes ? nil : overview?.placing(
            layout.scene, origins: GraphOrigins.indices(of: layout.scene, in: overview, vault: request.graph),
            wholeVault: whole,
            under: partial ? previous.map { ($0, origins.kept) } : nil)
        let restored = whole && returned == nil ? match.flatMap { GraphArrangement.complete($0.centers, in: layout.scene) } : nil
        guard !Task.isCancelled else { return nil }
        return Picture(layout: layout, carried: returned ?? restored ?? onScreen,
                       returns: returned != nil || restored != nil, origins: origins,
                       reading: GraphReading(layout: layout, active: active),
                       colors: appearance.colors(for: layout.graph.nodes))
    }

    func reading(_ layout: GraphLayout, active: VaultPath?) -> GraphReading? {
        guard !Task.isCancelled else { return nil }
        return GraphReading(layout: layout, active: active)
    }

    func colors(_ appearance: GraphAppearance, in graph: IndexedGraph) -> GraphPalette {
        guard !Task.isCancelled else { return .empty }
        return appearance.colors(for: graph.nodes)
    }

    func matches(_ term: String, in nodes: [IndexedNode], refining previous: GraphMatches,
                 within orderedIndices: [Int]? = nil) -> GraphMatches {
        guard !term.isEmpty else { return .empty }
        // Literal substring matches can only narrow when the new term contains the old one.
        let candidates = !previous.term.isEmpty && term.contains(previous.term) ? previous.indices : orderedIndices
        var result: [Int] = []
        var exact = [Int]()
        for offset in 0..<(candidates?.count ?? nodes.count) {
            if Task.isCancelled { return .empty }
            let index = candidates?[offset] ?? offset
            let text = GraphNodeText(nodes[index])
            if text.contains(term) { result.append(index) }
            if text.isTitle(term) { exact.append(index) }
        }
        return GraphMatches(term: term, indices: result, exact: exact)
    }
}

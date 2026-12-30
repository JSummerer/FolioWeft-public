import FolioWeftCore
import Foundation

/// A manual walk on the displayed graph. Store the exact edge taken on each
/// step. A shortcut across the walk and parallel citations are different links.
struct GraphTrail {
    struct Step: Equatable {
        let node: Int
        let edge: Int?
    }

    enum Choices: Equatable {
        case all
        case links(to: Int)
    }

    enum Action {
        case start(Int? = nil)
        case follow(Int, via: Int? = nil)
        case back
        case choices(Choices?)
        case end
    }

    let sceneID: UUID
    private(set) var id = UUID()
    private(set) var steps: [Step] = []
    private(set) var visited: [Int: Int] = [:]
    private(set) var edges = Set<Int>()
    /// From the current file to each unvisited neighbor, in either direction.
    private(set) var branches: [Int: [Int]] = [:]
    private(set) var choices: Choices?
    private(set) var missed = false
    // A walk starting at a PDF has no arrival link. Keep its explicit
    // backlink choice on rewind, without keeping the link in the path.
    private var rootCitation: Int?
    var tip: Int? { steps.last?.node }

    init(_ layout: GraphLayout) { sceneID = layout.scene.id }

    func accepts(_ node: Int) -> Bool {
        tip == nil || visited[node] != nil || branches[node] != nil
    }

    /// A trace is an inspection, so it can also follow incoming links. Show
    /// the relationship as stored, independent of the order of the steps.
    func hint(for node: Int, in scene: GraphScene) -> String {
        guard let tip else { return "Start here" }
        if node == tip { return "Current step" }
        if let position = visited[node] { return "Go back to step \(position + 1)" }
        guard let links = branches[node], let first = links.first else { return "No direct link to this step" }
        guard links.count == 1 else { return "Choose one of \(links.count) links" }
        return scene.edges[first].from == scene.nodes[tip].id ? "Follow link" : "Follow backlink"
    }

    func offers(_ a: Int, _ b: Int) -> Bool {
        if tip == a { return branches[b] != nil }
        if tip == b { return branches[a] != nil }
        return false
    }

    func destination(via id: Int, in scene: GraphScene) -> Int? {
        guard sceneID == scene.id, let tip, scene.edges.indices.contains(id) else { return nil }
        let edge = scene.edges[id], path = scene.nodes[tip].id
        guard edge.from == path || edge.to == path,
              let destination = scene.index(of: edge.from == path ? edge.to : edge.from),
              branches[destination]?.contains(id) == true else { return nil }
        return destination
    }

    mutating func apply(_ action: Action, in layout: GraphLayout) {
        let scene = layout.scene
        guard sceneID == scene.id else { return }
        choices = nil
        missed = false
        switch action {
        case .start(let root):
            rootCitation = nil
            steps = []
            if let root, scene.nodes.indices.contains(root) { steps.append(Step(node: root, edge: nil)) }
        case .follow(let next, let edge):
            guard scene.nodes.indices.contains(next) else { return }
            if let earlier = visited[next] {
                steps.removeSubrange((earlier + 1)...)
            } else if tip == nil {
                steps.append(Step(node: next, edge: nil))
            } else if let offered = branches[next] {
                if let edge {
                    guard offered.contains(edge) else { return }
                    steps.append(Step(node: next, edge: edge))
                } else if offered.count == 1 {
                    steps.append(Step(node: next, edge: offered[0]))
                } else {
                    choices = .links(to: next)
                    return
                }
            } else {
                missed = true
                return
            }
        case .back:
            _ = steps.popLast()
        case .choices(let mode):
            choices = mode
            return
        case .end:
            steps = []
        }

        id = UUID()
        if steps.isEmpty { rootCitation = nil }
        if steps.count == 2, scene.nodes[steps[0].node].index.kind == .source {
            rootCitation = steps[1].edge
        }
        visited = Dictionary(uniqueKeysWithValues: steps.enumerated().map { ($0.element.node, $0.offset) })
        edges = Set(steps.compactMap(\.edge))
        branches = [:]
        guard let tip else { return }
        let path = scene.nodes[tip].id
        // The snapshot already deduplicates identical Markdown and wiki links.
        for offset in layout.graph.incidentOffsets(at: path) {
            let edge = scene.edges[offset]
            let other = edge.from == path ? edge.to : edge.from
            guard let index = scene.index(of: other), visited[index] == nil else { continue }
            branches[index, default: []].append(offset)
        }
    }

    /// Only a destination owns an anchor. Walking backwards to a referring
    /// note must not apply the target's heading or page to that note.
    func arrival(at index: Int, in scene: GraphScene) -> IndexedEdge? {
        guard scene.id == sceneID, let position = visited[index],
              let offset = position == 0 ? rootCitation : steps[position].edge else { return nil }
        let link = scene.edges[offset]
        return link.to == scene.nodes[index].id ? link : nil
    }

    func page(at index: Int, in scene: GraphScene, fallback: Int? = nil) -> Int? {
        guard scene.id == sceneID, scene.nodes.indices.contains(index), scene.nodes[index].index.kind == .source else { return nil }
        guard let link = arrival(at: index, in: scene) else { return fallback }
        return link.pdfDestinationPage
    }
}

extension IndexedEdge {
    var incompletePage: Bool {
        to.name.lowercased().hasSuffix(".pdf") && fragment?.hasPrefix("page=") == true && pdfDestinationPage == nil
    }

    var noteAnchor: String? {
        guard to.name.lowercased().hasSuffix(".md"), let fragment, !fragment.isEmpty else { return nil }
        return origin == .markdown ? fragment.removingPercentEncoding ?? fragment : fragment
    }
}

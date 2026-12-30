import FolioWeftCore
import SwiftUI

/// Readable landmarks in a large Global view. A neighborhood has a real file
/// at its center. Its color is a navigation aid, never a topic or an assertion.
struct GraphHubs: Sendable {
    struct Landmark: Sendable {
        let rank: Int
        let hue: Int
    }

    /// Scan lists every eligible file, even when two indexes share all their neighbors.
    let ranked: [Int]
    /// Only distinct neighborhoods need their own color and a permanent label.
    let landmarks: [Int]
    let neighborhoods: [Int?]
    let swatches: [Int?]

    static let empty = GraphHubs(ranked: [], landmarks: [], neighborhoods: [], swatches: [])

    /// Run once on the layout worker. The springs already merge directions,
    /// multiple citations and repeated links to the same neighbor.
    static func locate(in nodes: [GraphScene.Node], neighbors: [[Int]], ranked: [Int],
                       remembered: [Int: Landmark] = [:]) -> Self {
        let directory = ranked.prefix { neighbors[$0].count >= 3 }
        guard !directory.isEmpty else { return .empty }
        var owners = Array<Int?>(repeating: nil, count: nodes.count)
        func claim(_ index: Int) {
            owners[index] = index
            for other in neighbors[index] where owners[other] == nil { owners[other] = index }
        }
        func isDistinct(_ index: Int) -> Bool {
            let links = neighbors[index]
            // A small branch next to a much larger index usually reads as part
            // of it. Two comparable indexes can still have their own colors.
            if let parent = owners[index], links.count * 3 < neighbors[parent].count { return false }
            // A second-ring file can have several links within a single
            // broad branch. Let the branch keep its color in that case.
            if owners[index] == nil && links.contains(where: { neighbor in
                guard let owner = owners[neighbor] else { return false }
                return links.count * 4 < neighbors[owner].count
            }) { return false }
            return links.lazy.filter({ owners[$0] == nil }).prefix(3).count == 3
        }

        // Qualify in today's degree order even on reopen. Claiming a small
        // remembered hub early can make a skipped second-ring file qualify.
        var hubs: [Int] = []
        for index in directory where remembered[index] != nil || isDistinct(index) {
            claim(index)
            hubs.append(index)
        }

        // Familiar hubs keep first choice of labels and shared neighbors.
        if !remembered.isEmpty {
            let known = hubs.compactMap { index in remembered[index].map { (index, $0.rank) } }
            let ordered = known.sorted { $0.1 < $1.1 }.map(\.0) + hubs.filter { remembered[$0] == nil }
            if ordered != hubs {
                hubs = ordered
                owners = Array(repeating: nil, count: nodes.count)
                for index in hubs { claim(index) }
            }
        }

        // Fill a second ring only where the direct neighbors agree. Keep bridges
        // with no clear home and isolated files in the neutral note color.
        var membership = owners
        for index in nodes.indices where owners[index] == nil {
            var nearest: Int?
            for other in neighbors[index] {
                guard let owner = owners[other] else { continue }
                if let nearest, nearest != owner {
                    membership[index] = nil
                    break
                }
                nearest = owner
                membership[index] = owner
            }
        }
        var swatches = Array<Int?>(repeating: nil, count: nodes.count)
        for hub in hubs {
            if let prior = remembered[hub]?.hue, colors.indices.contains(prior) {
                swatches[hub] = prior
                continue
            }
            // A stable starting color survives unrelated additions. Prefer a
            // different color to a directly connected, already colored hub.
            let seed = nodes[hub].id.value.utf8.reduce(0) { ($0 * 31 + Int($1)) % 997 }
            let used = Set(neighbors[hub].compactMap { membership[$0].flatMap { swatches[$0] } })
            let count = colors.count
            swatches[hub] = (0..<count).lazy.map { (seed + $0) % count }.first { !used.contains($0) } ?? seed % count
        }
        for index in nodes.indices where swatches[index] == nil {
            swatches[index] = membership[index].flatMap { swatches[$0] }
        }
        return Self(ranked: Array(directory), landmarks: hubs, neighborhoods: membership, swatches: swatches)
    }

    // Pairs are sRGB in the same order as WorkspaceTheme. Leave mint and
    // gold for saved passages and PDFs.
    static let colors: [Color] = [
        (0x82BCFF, 0x2260AC), (0xC19BFF, 0x7540B5), (0x5DD9E7, 0x00798C),
        (0xFF9EC1, 0xB23C74), (0xA1B0FF, 0x4C55B5), (0xFFAA86, 0xA54825),
        (0xAFDA83, 0x53791D), (0xDF9CF7, 0x8B3C9C)
    ].map { Color(nsColor: WorkspaceTheme.ink(dark: $0.0, light: $0.1)) }
}

extension GraphScene {
    func hubColor(_ index: Int, appearance: GraphAppearance) -> Color? {
        guard appearance.colorByHub, !hubs.swatches.isEmpty, let swatch = hubs.swatches[index],
              GraphNodeKind(nodes[index].index) == .note else { return nil }
        return GraphHubs.colors[swatch]
    }
}

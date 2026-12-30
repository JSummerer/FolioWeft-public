import CryptoKit
import FolioWeftCore
import Foundation

/// A local reference to a file's place on the complete Global map.
/// Never persist titles, note text, links, queries or the reader's walk.
struct GraphMap: Codable, Equatable, Sendable {
    struct Location: Codable, Equatable, Sendable {
        let path: Data
        let note: UUID?
        let point: CGPoint
        let hue: Int?
        let rank: Int?
    }

    struct Match: Sendable {
        var centers: [CGPoint?]
        var landmarks: [Int: GraphHubs.Landmark]
    }

    let version: Int
    private(set) var locations: [Location]

    init(scene: GraphScene, centers: [CGPoint]) {
        precondition(scene.nodes.count == centers.count)
        version = 1
        let hubs = Dictionary(uniqueKeysWithValues: scene.hubs.landmarks.enumerated().map { ($1, $0) })
        locations = scene.nodes.indices.map { index in
            let node = scene.nodes[index].index
            return Location(path: Self.key(node), note: node.documentID, point: centers[index],
                            hue: hubs[index] == nil ? nil : scene.hubs.swatches[index], rank: hubs[index])
        }
    }

    // A reference key, not encryption. It keeps filenames and folder names
    // out of the local map. It must not depend on a note's current text.
    private static func key(_ node: IndexedNode) -> Data {
        let path = node.path.value.precomposedStringWithCanonicalMapping
        return Data(SHA256.hash(data: Data((node.kind.rawValue + "\0" + path).utf8)))
    }

    /// Only a confirmed app operation can teach a closed map the first
    /// identity of an ordinary note or the new path of a PDF.
    mutating func move(from before: IndexedNode, to after: IndexedNode) -> Bool {
        let former = Self.key(before), now = Self.key(after)
        guard before.kind == after.kind, former != now,
              let index = locations.firstIndex(where: { $0.path == former }),
              !locations.contains(where: { $0.path == now }) else { return false }
        let item = locations[index]
        guard item.note == nil || item.note == before.documentID else { return false }
        locations[index] = Location(path: now, note: after.documentID, point: item.point, hue: item.hue, rank: item.rank)
        return true
    }

    /// Reject unsafe values before projection or conversion to spatial grid cells.
    var isValid: Bool {
        guard version == 1 else { return false }
        var keys = Set<Data>()
        var ranks = Set<Int>()
        for item in locations {
            guard item.path.count == 32, keys.insert(item.path).inserted,
                  abs(item.point.x) <= 1e9, abs(item.point.y) <= 1e9,
                  item.hue.map({ GraphHubs.colors.indices.contains($0) }) != false,
                  (item.rank == nil) == (item.hue == nil) else { return false }
            if let rank = item.rank, !locations.indices.contains(rank) || !ranks.insert(rank).inserted { return false }
        }
        return true
    }

    /// Match unique IDs before paths so exchanged filenames work. A copied ID
    /// is not proof of a move, nor is a simultaneous deletion and addition.
    func matching(_ nodes: [IndexedNode]) -> Match? {
        let ids = GraphFileIDs(before: locations.lazy.map(\.note), now: nodes)
        var paths = [Data: Int](minimumCapacity: locations.count)
        for (index, item) in locations.enumerated() { paths[item.path] = index }
        var result = Match(centers: Array(repeating: nil, count: nodes.count), landmarks: [:])
        var any = false
        for (index, node) in nodes.enumerated() {
            let item: Location
            if let offset = ids.prior(node.documentID) {
                item = locations[offset]
            } else if let offset = paths[Self.key(node)] {
                item = locations[offset]
                guard item.note == nil || item.note == node.documentID else { continue }
            } else { continue }
            result.centers[index] = item.point
            if let hue = item.hue, let rank = item.rank { result.landmarks[index] = .init(rank: rank, hue: hue) }
            any = true
        }
        return any ? result : nil
    }
}

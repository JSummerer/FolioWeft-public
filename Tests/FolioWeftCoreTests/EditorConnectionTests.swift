import Foundation
import FolioWeftCore
import Testing

struct EditorConnectionTests {
    @Test func inspectorSkipsBodyCopiesAndRetainsEveryOrderedConnection() throws {
        try DisposableVaultFixture.withCopy { root in
            let passage = VaultPath("Inbox/A recognizable observation.md")!
            let neighbour = VaultPath("Checklist.md")!
            let references = (1...30).map { "[item](Inbox/A%20recognizable%20observation.md#item-\($0))" }
            let markdown = references.joined(separator: "\n") + "\n" + String(repeating: "A relatively long note. ", count: 1000)
            try Data(markdown.utf8).write(to: root.appendingPathComponent(neighbour.value))
            let index = try VaultIndex(root: root)
            try index.rebuild()
            let full = try index.connections(of: passage)
            let display = try index.connections(of: passage, includingBodies: false)
            let page = try index.graph(includingBodies: false)
            let id = index.publicationID
            for node in page.nodes {
                let projected = try index.inspection(of: node.path, using: page, publication: id)
                #expect(try projected.connections == index.connections(of: node.path, includingBodies: false))
            }
            let linked = display.filter { $0.node.path == neighbour }
            #expect(linked.compactMap { $0.edge?.fragment } == (1...30).map { "item-\($0)" })
            #expect(full.contains { $0.node.path == neighbour && !$0.node.body.isEmpty })
            #expect(display.allSatisfy { $0.node.body.isEmpty })
            #expect(display.contains { $0.kind == .sharedSource })
            #expect(display.map(\.kind) == full.map(\.kind))
            #expect(display.map(\.edge) == full.map(\.edge))
            #expect(display.map(\.sharedSource) == full.map(\.sharedSource))
            #expect(display.map(\.node.path) == full.map(\.node.path))
            #expect(display.map(\.node.revision) == full.map(\.node.revision))
            #expect(display.map(\.node.graphLabel) == full.map(\.node.graphLabel))
            try Data("# No longer linked".utf8).write(to: root.appendingPathComponent(neighbour.value))
            try VaultIndex(root: root).rebuild()
            let changed = try index.inspection(of: passage, using: page, publication: id)
            #expect(changed.connections.allSatisfy { $0.node.path != neighbour })
        }
    }
}

import Foundation
import FolioWeftCore
import Testing
@testable import FolioWeft

@MainActor
struct WorkspaceFixture {
    let root: URL
    let local: URL
    var workspace: URL { local.appending(path: VaultWriteGate.localIdentifier(root)!) }
    var backup: URL { workspace.appending(path: "drafts.json") }
    var layout: URL { workspace.appending(path: "workspace.json") }

    func open(model: (any LocalModelProvider)? = nil, writing: WritingWindows = WritingWindows(),
              choice: @escaping (Int) -> WorkspaceContinuity.RecoveryChoice = { _ in
        Issue.record("Unexpected recovery request")
        return .cancel
    }) async throws -> VaultSession {
        let continuity = WorkspaceContinuity(writing: writing, directory: local, choose: choice)
        let session = try await VaultSession.open(root: root, model: model,
                                                 historyDirectory: local.appending(path: "History"), workspace: continuity)
        try #require(continuity.available, "\(continuity.warning ?? "Unavailable")")
        return session
    }
}

@MainActor
func withWorkspaceCopy(_ use: (WorkspaceFixture) async throws -> Void) async throws {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: "WorkspaceTest-\(UUID())")
    let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Examples/Reading Vault")
    let item = WorkspaceFixture(root: folder.appending(path: "Vault"), local: folder.appending(path: "Local"))
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    try fm.copyItem(at: fixture, to: item.root)
    try Data().write(to: item.root.appending(path: ".folioweft/disposable"))
    try await use(item)
}

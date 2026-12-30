import FolioWeftCore
import Foundation
import Observation
import os

/// One owner per local workspace. The graph tab can disappear before the
/// workspace closes. Serialize snapshots, reopening and forgetting on one queue.
@MainActor @Observable
final class GraphMemory {
    /// Quit drains the queue on the main actor. It can inspect the result
    /// before the normal asynchronous notification gets a chance to run.
    private final class Write: Sendable {
        enum Outcome: Sendable {
            case saved, interrupted(GraphMap), unreadable
        }
        let outcome = OSAllocatedUnfairLock(initialState: Outcome.saved)
        var pending: GraphMap? {
            outcome.withLock {
                if case .interrupted(let map) = $0 { return map }
                return nil
            }
        }
    }

    private let queue = DispatchQueue(label: "FolioWeft.GraphMap", qos: .userInitiated)
    @ObservationIgnored private var store: WorkspaceStore?
    @ObservationIgnored private weak var stage: GraphStage?
    @ObservationIgnored private var saved: (id: UUID, centers: [CGPoint])?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var protected = false
    @ObservationIgnored private var last: Write?
    @ObservationIgnored private var loaded: GraphMap?
    private(set) var enabled = false
    private(set) var warning: String?

    func configure(store: WorkspaceStore, remember: Bool) throws {
        if enabled && remember, self.store === store { return }
        generation = UUID()
        saved = nil
        last = nil
        loaded = nil
        warning = nil
        protected = false
        self.store = store
        enabled = remember
        if !remember {
            // The workspace preference is committed first. A failed cleanup
            // will be retried on reopen before the old map can be used.
            try queue.sync { try store.removeGraph() }
        } else {
            capture()
        }
    }

    /// Reading follows any pending write from a previously closed graph tab.
    func open(for stage: GraphStage) async -> GraphMap? {
        self.stage = stage
        guard enabled, let store else { return nil }
        if let loaded { return loaded }
        let ticket = generation, previous = last
        let result: Result<GraphMap?, Error> = await withCheckedContinuation { reply in
            queue.async {
                reply.resume(returning: Result {
                    if let map = previous?.pending { return map }
                    let map = try store.read(GraphMap.self, from: .graph)
                    guard map?.isValid != false else { throw WorkspaceStore.Failure.unavailable }
                    return map
                })
            }
        }
        guard ticket == generation, !Task.isCancelled, self.stage === stage else { return nil }
        do {
            let map = try result.get()
            loaded = map
            protected = false
            if previous?.pending == nil { warning = nil }
            return map
        } catch {
            // It might be from a later version. Keep it intact until the
            // owner explicitly turns off workspace restoration.
            protected = true
            warning = "Couldn’t read this map. The saved copy is unchanged."
            return nil
        }
    }

    func capture(from owner: GraphStage? = nil) {
        guard enabled, !protected, let stage, !stage.needsMapReload, owner == nil || owner === stage,
              let picture = stage.picture, picture.layout.isComplete,
              picture.layout.request.anchor == nil, !picture.scene.nodes.isEmpty else { return }
        let scene = picture.scene
        let centers = picture.motion.arrangement
        guard centers.count == scene.nodes.count else { return }
        // Unchanged arrays share storage. Never encode or write while panning.
        if let saved, saved.id == scene.id && saved.centers == centers { return }
        saved = (scene.id, centers)
        let original = loaded
        loaded = nil
        write { _, _ in
            let map = GraphMap(scene: scene, centers: centers)
            guard map != original else { return nil }
            guard map.isValid else { throw WorkspaceStore.Failure.unavailable }
            return map
        }
    }

    func relocate(from previous: IndexedNode?, to next: IndexedNode?) {
        guard enabled, !protected, let previous, let next, previous.path != next.path else { return }
        capture()
        stage?.needsMapReload = true
        loaded = nil
        write { store, pending in
            guard var map = try pending ?? store.read(GraphMap.self, from: .graph), map.isValid,
                  map.move(from: previous, to: next) else { return nil }
            return map
        }
    }

    // Keep an interrupted replacement in memory until a newer complete
    // picture supersedes it or the write succeeds. A rename must update that
    // exact map, even if its tab went away before the failure was reported.
    private func write(_ update: @escaping @Sendable (WorkspaceStore, GraphMap?) throws -> GraphMap?) {
        guard let store else { return }
        let job = Write(), previous = last
        last = job
        queue.async { [weak self] in
            let pending = previous?.pending
            do {
                if let map = try update(store, pending) ?? pending {
                    do { try store.write(map, to: .graph) }
                    catch { job.outcome.withLock { $0 = .interrupted(map) } }
                }
            } catch {
                job.outcome.withLock { $0 = .unreadable }
            }
            Task { @MainActor in self?.report(job) }
        }
    }

    private func report(_ job: Write) {
        guard job === last, !protected else { return }
        switch job.outcome.withLock({ $0 }) {
        case .interrupted, .unreadable:
            warning = "Couldn’t save the Global graph layout on this Mac."
        case .saved:
            warning = nil
        }
    }

    @discardableResult
    func finish() -> String? {
        capture()
        queue.sync {}
        if last?.pending != nil {
            write { _, pending in pending }
            queue.sync {}
        }
        if let last { report(last) }
        return protected ? nil : warning
    }

    func detach() {
        generation = UUID()
        queue.sync {}
        store = nil
        stage = nil
        saved = nil
        last = nil
        loaded = nil
        enabled = false
    }
}

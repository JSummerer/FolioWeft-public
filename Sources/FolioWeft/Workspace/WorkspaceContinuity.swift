import Foundation
import FolioWeftCore
import Observation

/// Owns the lifetime of the local files. The session remains the sole
/// owner of editable text. A queued write can never follow a discard or quit.
@MainActor
@Observable
final class WorkspaceContinuity {
    enum RecoveryChoice { case recover, discard, cancel }

    let directory: URL
    weak var writing: WritingWindows?
    private let choose: (Int) -> RecoveryChoice
    private var store: WorkspaceStore?
    private var record = WorkspaceRecord()
    private(set) var warning: String?
    var available: Bool { store != nil }
    var rememberTabs: Bool { record.rememberTabs }
    var keepDrafts: Bool { record.keepDrafts }
    let graphMemory = GraphMemory()
    var graphExpanded = false

    struct PassagePreferences: Codable {
        var enabled = false
        var dismissed = ReopenDismissals()
    }

    private(set) var passages: PassagePreferences?

    func changePassages(_ change: (inout PassagePreferences) -> Void) throws {
        guard let store, var next = passages else { throw WorkspaceStore.Failure.unavailable }
        change(&next)
        try store.write(next, to: .passages)
        passages = next
    }

    private let writes = DispatchQueue(label: "FolioWeft.WorkspaceDrafts", qos: .utility)
    @ObservationIgnored private var scheduled: Task<Void, Never>?

    init(writing: WritingWindows, directory: URL = WorkspaceStore.directory,
         choose: @escaping (Int) -> RecoveryChoice) {
        self.writing = writing
        self.directory = directory
        self.choose = choose
    }

    func begin(_ resume: inout WorkspaceResume) throws {
        store = resume.store
        record = resume.record
        graphExpanded = record.layout?.expandedGraph == true
        warning = resume.warning
        if let store {
            do { try graphMemory.configure(store: store, remember: rememberTabs) }
            catch { warning = warning ?? "Couldn’t remove the old graph layout from this Mac." }
            do { passages = try store.read(PassagePreferences.self, from: .passages) ?? PassagePreferences() }
            catch {
                passages = nil
                warning = warning ?? "Couldn’t load local passage choices. Reopen suggestions are off."
            }
        }
        guard resume.drafts.count > 0 else { return }
        switch choose(resume.drafts.count) {
        case .recover: break
        case .discard:
            try store?.removeDrafts()
            resume.drafts = WorkspaceDrafts()
        case .cancel: throw CancellationError()
        }
    }

    func configure(rememberTabs: Bool, keepDrafts: Bool) {
        guard let store else { return }
        if rememberTabs && !record.rememberTabs {
            // Never revive an old map after a failed or interrupted opt-out.
            do { try graphMemory.configure(store: store, remember: false) }
            catch {
                warning = "Couldn’t clear the old map. Workspace restore is still off."
                return
            }
        }
        var next = record
        next.rememberTabs = rememberTabs
        next.keepDrafts = keepDrafts
        if !rememberTabs { next.layout = nil }
        do {
            try store.write(next, to: .workspace)
            record = next
            warning = nil
        } catch {
            warning = "Couldn’t update the workspace settings. Check the local storage on this Mac."
            return
        }
        // Persist opt-out first. An interruption during deletion must not
        // re-enable snapshots or offer the old copy on the next launch.
        do { try graphMemory.configure(store: store, remember: rememberTabs) }
        catch { warning = "Couldn’t remove the old graph layout from this Mac." }
        if !keepDrafts {
            cancelScheduled()
            do { try writes.sync { try store.removeDrafts() } }
            catch { warning = WorkspaceStore.cleanupWarning }
        }
    }

    /// Take at most one snapshot a second, even while typing continuously.
    /// Copy-on-write strings let encoding and disk I/O happen off the UI thread.
    func scheduleDrafts(_ snapshot: @escaping @MainActor () -> WorkspaceDrafts) {
        guard keepDrafts, scheduled == nil, available else { return }
        scheduled = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, let store = self.store else { return }
            scheduled = nil
            let drafts = snapshot()
            writes.async { [weak self] in
                do { try Self.write(drafts, to: store) }
                catch { Task { @MainActor in self?.draftWriteFailed() } }
            }
        }
    }

    /// Discard and Save are final decisions. Drain an older write before
    /// removing the local text so it can't come back after a relaunch.
    func updateDrafts(_ drafts: @autoclosure () -> WorkspaceDrafts) {
        guard keepDrafts, let store else { return }
        cancelScheduled()
        let current = drafts()
        do { try writes.sync { try Self.write(current, to: store) } }
        catch { draftWriteFailed() }
    }

    func finish(layout: @autoclosure () -> WorkspaceLayout, pdfCheckpoint: String?) -> String? {
        guard let store else { return nil }
        let graphWarning = graphMemory.finish()
        cancelScheduled()
        record.layout = rememberTabs ? layout() : nil
        record.pdfCheckpoint = pdfCheckpoint
        do {
            try writes.sync { try store.removeDrafts() }
        } catch {
            warning = WorkspaceStore.cleanupWarning
            return warning
        }
        do {
            try store.write(record, to: .workspace)
            warning = graphWarning
        } catch {
            warning = "Couldn’t save your tabs and reading positions on this Mac."
        }
        return warning
    }

    func detach() {
        cancelScheduled()
        graphMemory.detach()
        // Drain any queued background draft snapshot before releasing the store lock.
        writes.sync {}
        passages = nil
        store = nil
    }

    private func cancelScheduled() {
        scheduled?.cancel()
        scheduled = nil
    }

    private nonisolated static func write(_ drafts: WorkspaceDrafts, to store: WorkspaceStore) throws {
        if drafts.count == 0 { try store.removeDrafts() }
        else { try store.write(drafts, to: .drafts) }
    }

    private func draftWriteFailed() {
        warning = "Couldn’t update local recovery. Save your changes before leaving FolioWeft."
    }
}

import FolioWeftCore
import SwiftUI

/// A visit gets at most one suggestion. An edit cancels a late result
/// without rearranging an editor where the owner has started writing.
@MainActor @Observable
final class ReturnReading {
    private(set) var visible: ReopenPassage?
    private(set) var dismissed = false
    @ObservationIgnored private var lookup: Task<Void, Never>?

    func stop() {
        lookup?.cancel()
        lookup = nil
        dismissed = false
        visible = nil
    }

    func editing(_ path: VaultPath, active: VaultPath?) {
        guard lookup != nil || visible != nil else { return }
        if path == active { lookup?.cancel() }
        if let visible, path != active,
           visible.note == path || visible.witnesses.contains(path) { stop() }
    }

    func begin(in session: VaultSession) {
        stop()
        guard session.workspace?.passages?.enabled == true, let path = session.activeTabPath,
              !session.isDirty(path), session.indexingEdits.isEmpty,
              let revision = session.graph.node(at: path)?.revision else { return }
        lookup = Task { [weak session, weak self] in
            guard let session else { return }
            if session.remainingPDFs > 0 { await session.waitForPDFSearch() }
            guard !Task.isCancelled,
                  let hit = try? await session.returnPassage(for: path, revision: revision),
                  !Task.isCancelled, session.workspace?.passages?.dismissed.contains(hit) == false
            else { return }
            self?.visible = hit
        }
    }

    func waitForResult() async { await lookup?.value }

    func setDismissed(_ value: Bool, in session: VaultSession) {
        guard let visible, let workspace = session.workspace else { return }
        do {
            try workspace.changePassages {
                if value { $0.dismissed.dismiss(visible) } else { $0.dismissed.undo(visible) }
            }
            dismissed = value
        } catch {
            session.error = "Couldn’t save this passage choice on this Mac."
        }
    }
}

struct ReturnPassageBar: View {
    let session: VaultSession
    let passage: ReopenPassage
    @State private var opening = false

    var body: some View {
        let reading = session.returnReading
        let changed = passage.reason == .changedPDF
        let tint: Color = reading.dismissed ? .clear : (changed ? WorkspaceTheme.gold.opacity(0.07) : WorkspaceTheme.mint.opacity(0.06))
        HStack(spacing: 8) {
            if reading.dismissed {
                Label("Passage dismissed", systemImage: "checkmark")
                    .foregroundStyle(WorkspaceTheme.muted)
                Spacer()
                Button { reading.setDismissed(false, in: session) } label: {
                    Text("Undo").padding(.horizontal, 8).frame(height: 24)
                }
                .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                .accessibilityIdentifier("undo-dismiss-passage")
            } else {
                Button {
                    opening = true
                    Task {
                        defer { opening = false }
                        await session.followReturnPassage(passage)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: changed ? "doc.badge.clock" : "text.quote")
                            .foregroundStyle(changed ? WorkspaceTheme.gold : WorkspaceTheme.mint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: passage.explanation + " · " + passage.source.name)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(WorkspaceTheme.muted)
                            Text(verbatim: passage.excerpt)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(WorkspaceTheme.text)
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(WorkspaceTheme.accent)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceToolStyle())
                .help(passage.note.value + "\n" + passage.excerpt)
                .accessibilityIdentifier("open-return-passage")
                .disabled(opening || session.isDirty(passage.anchor))
                Button {
                    reading.setDismissed(true, in: session)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceToolStyle())
                .help("Dismiss until a note or this PDF changes")
                .accessibilityLabel("Dismiss this passage")
                .accessibilityIdentifier("dismiss-return-passage")
                .disabled(opening)
            }
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .frame(height: 48)
        .background(tint)
        .background(WorkspaceTheme.panel)
        .overlay(alignment: .top) { WorkspaceTheme.line.frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("return-passage")
    }
}

import FolioWeftCore
import SwiftUI

struct RecentActivity: View {
    let session: VaultSession
    @Environment(\.dismiss) private var dismiss
    @State private var showingSuggestions = false

    var body: some View {
        let undoableMoves = VaultMoves.undoableMoveIDs(inNewestFirst: session.recentActivity)
        VStack(alignment: .leading, spacing: 14) {
            Text("Recent Activity")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if session.recentActivity.isEmpty {
                ContentUnavailableView("Nothing Moved or Renamed Yet", systemImage: "clock.arrow.circlepath")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(session.recentActivity, id: \.id) { activity in
                            entry(activity, canUndo: undoableMoves.contains(activity.id))
                        }
                    }
                    .padding(1)
                }
            }
            HStack {
                Button("Suggestion History…") { showingSuggestions = true }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(minWidth: 540, minHeight: 320)
        .background(WorkspaceTheme.panel)
        .sheet(isPresented: $showingSuggestions) {
            SuggestionHistoryView(session: session, initialSearch: nil)
        }
    }

    @ViewBuilder private func entry(_ activity: VaultActivity, canUndo: Bool) -> some View {
        switch activity.event {
        case .move(let move):
            HStack(alignment: .top, spacing: 16) {
                entryText(move.isRename ? "Renamed \(move.from.name)" : "Moved \(move.to.name)",
                          move: move, at: activity.occurredAt)
                Spacer()
                if canUndo {
                    Button(move.isRename ? "Undo Rename" : "Undo Move") {
                        session.undoMove(activity)
                        if session.error != nil { dismiss() }
                    }
                    .accessibilityIdentifier("undo-move-\(activity.id.uuidString)")
                    .accessibilityHint(move.isRename ? "Rename \(move.to.name) back to \(move.from.name)"
                                       : "Move \(move.to.name) back to \(move.from.parent?.value ?? "the vault root")")
                }
            }
        case .undo(_, let reversal):
            entryText("Undid \(reversal.isRename ? "rename" : "move") of \(reversal.to.name)",
                      move: reversal, at: activity.occurredAt)
        default:
            EmptyView()
        }
        Divider()
    }

    private func entryText(_ title: String, move: VaultMove, at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text("\(move.from.value) → \(move.to.value)")
                .font(.callout)
            Text(date.formatted(date: .abbreviated, time: .shortened))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

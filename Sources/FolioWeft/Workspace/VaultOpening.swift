import FolioWeftCore
import SwiftUI

/// One opening owns its updates. A delayed message cannot change the
/// next vault's status or cause the workspace to redraw after opening.
@MainActor @Observable
final class VaultOpening {
    let url: URL
    private(set) var phase: VaultIndex.RebuildPhase?

    init(_ url: URL) { self.url = url }

    nonisolated func report(_ phase: VaultIndex.RebuildPhase) {
        DispatchQueue.main.async { self.phase = phase }
    }
}

struct VaultOpeningView: View {
    let opening: VaultOpening

    var body: some View {
        VStack(spacing: 12) {
            Text("Opening \(opening.url.lastPathComponent)")
                .font(.title.weight(.semibold))
                .foregroundStyle(WorkspaceTheme.text)
                .lineLimit(1)
                .truncationMode(.middle)
            switch opening.phase {
            case .none: status("Checking files")
            case .readingNotes(let completed, let total):
                status("Reading notes", count: "\(completed.formatted()) of \(total.formatted())",
                       fraction: Double(completed) / Double(total))
            case .resolvingLinks: status("Resolving links")
            case .preparingSearch: status("Building the search index")
            }
        }
        .frame(maxWidth: 350)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("opening-vault")
    }

    private func status(_ label: String, count: String? = nil, fraction: Double? = nil) -> some View {
        VStack(spacing: 8) {
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .tint(WorkspaceTheme.accent)
            HStack {
                Text(label)
                Spacer()
                if let count { Text(count).monospacedDigit() }
            }
            .font(WorkspaceTheme.metadata)
            .foregroundStyle(WorkspaceTheme.muted)
        }
    }
}

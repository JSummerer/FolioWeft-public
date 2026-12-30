import AppKit
import FolioWeftCore
import SwiftUI

struct VaultRecoverySheet: View {
    let report: VaultRecovery
    let close: () -> Void
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Read-only recovery", systemImage: "lock.doc")
                .font(.title2.weight(.semibold))
            Text(verbatim: report.root.path)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if report.needsRecovery {
                Text("First, duplicate the entire vault in Finder, including .folioweft. Press ⇧⌘. to see hidden files.")
                    .fontWeight(.medium)
                if report.damagedHistory {
                    Text("Restore the complete activity log from a trusted copy. Removing a bad line could expose a private review.")
                }
                if report.pendingTransaction {
                    Text("Close other editors. Save differing versions outside the vault before restoring a missing or changed file. A completed move needs the planned version at its destination. Keep the journal and backups in place.")
                }
            } else {
                Text("No unfinished operation or damaged activity log was found.")
            }
            List(report.files) { file in
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: file.path.value)
                        .fontWeight(.medium)
                        .textSelection(.enabled)
                    Text(verbatim: file.status)
                        .foregroundStyle(.secondary)
                    ForEach(file.versions) { version in
                        DisclosureGroup(version.name) {
                            Text(verbatim: version.text)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 6)
                        }
                    }
                }
                .padding(.vertical, 5)
            }
            .listStyle(.inset)
            Text(report.needsRecovery
                 ? "Previews stay hidden when review permissions are uncertain. Retry Opening rechecks files and resumes verified changes."
                 : "This inspection leaves the vault unchanged.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Button("Show Vault in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([report.root])
                }
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                if report.needsRecovery {
                    Button("Retry Opening", action: retry)
                }
            }
        }
        .padding(24)
        .frame(width: 710, height: 525)
        .background(WorkspaceTheme.panel)
        .accessibilityIdentifier("vault-recovery")
    }
}

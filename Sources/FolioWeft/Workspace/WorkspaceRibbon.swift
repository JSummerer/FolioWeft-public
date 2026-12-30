import SwiftUI

struct WorkspaceRibbon: View {
    let session: VaultSession
    let filesVisible: Bool
    let graphOpen: Bool
    let files: () -> Void
    let quickCapture: () -> Void
    let search: () -> Void
    let graph: () -> Void
    let importPDF: () -> Void
    let activity: () -> Void

    @AppStorage("workspaceAppearance") private var appearance = WorkspaceAppearance.dark

    var body: some View {
        let importing = session.isImportingPDF
        let refreshing = session.isRefreshing
        VStack(spacing: 6) {
            ribbonButton("Files", icon: .files, id: "show-files", selected: filesVisible,
                         hint: filesVisible ? "Hide Files (⌃⌘S)" : "Show Files (⌃⌘S)", action: files)
            ribbonButton("Search", icon: .search, id: "show-search",
                         hint: "Search vault (⌘F)", action: search)
            ribbonButton("Vault Graph", icon: .graph, id: "open-vault-graph",
                         selected: graphOpen, hint: "Vault Graph (⇧⌘G) · 3D Graph (⌥⌘G)", action: graph)
            separator
            ribbonButton("Quick Capture…", icon: .compose, id: "quick-capture",
                         hint: "Quick Capture (⌘K) · Save text or a link to Inbox", action: quickCapture)
            ribbonButton("Add PDF…", icon: .importFile, id: "add-pdf",
                         hint: importing ? "Adding PDF…" : "Import PDF (⌘I)", action: importPDF)
                .disabled(importing)
            Spacer()
            if importing || refreshing {
                ProgressView()
                    .controlSize(.small)
                    .help(importing ? "Adding PDF…" : "Refreshing vault")
                    .accessibilityLabel(importing ? "Adding PDF" : "Refreshing vault")
                    .accessibilityIdentifier("refreshing-vault")
            }
            ribbonButton("Recent Activity", icon: .history, id: "recent-activity",
                         hint: "Recent activity and undo", action: activity)
            Menu {
                Picker("Appearance", selection: $appearance) {
                    ForEach(WorkspaceAppearance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Divider()
                Button("Refresh Vault", systemImage: "arrow.clockwise", action: session.requestRefresh)
                    .accessibilityIdentifier("refresh-vault")
                SettingsLink { Text("Settings…") }
            } label: {
                PixelGlyph.sliders
                    .frame(width: 34, height: 32)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
            }
            .menuStyle(.button)
            .buttonStyle(WorkspaceToolStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(WorkspaceTheme.muted)
            .help("Workspace options & Settings (⌘,)")
            .accessibilityLabel("Workspace options")
            .accessibilityIdentifier("workspace-options")
        }
        .padding(.top, 4)
        .padding(.bottom, 7)
        .frame(width: 46)
        .background(WorkspaceTheme.rail)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Workspace navigation")
    }

    private var separator: some View {
        WorkspaceTheme.line.frame(width: 20, height: 1).padding(.vertical, 4)
    }

    private func ribbonButton(_ label: String, icon: PixelGlyph, id: String, selected: Bool = false,
                              hint: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if selected { icon.foregroundStyle(.white) } else { icon }
            }
            .frame(width: 34, height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceToolStyle())
        .background(selected ? WorkspaceTheme.violet : .clear, in: PixelPlate())
        .help(hint)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}

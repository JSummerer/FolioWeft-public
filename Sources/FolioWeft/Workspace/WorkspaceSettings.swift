import SwiftUI

/// The app owns availability. A vault never supplies executable tools or
/// overrides the owner's switches. Selections stay with the sheet or session.
struct WorkspaceTools: DynamicProperty {
    @AppStorage("showNoteTemplates") var noteTemplates = true
    @AppStorage("showSearchFilters") var searchFilters = true
}

struct WorkspaceSettings: View {
    let session: VaultSession?
    @Binding var models: ModelPreferences
    @Binding var savingProvider: Bool
    @Binding var section: Section
    private var tools = WorkspaceTools()
    enum Section { case editor, workspace, tools, models, experiments }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings", selection: $section) {
                Text("Editor").tag(Section.editor)
                Text("Workspace").tag(Section.workspace)
                Text("Optional Tools").tag(Section.tools)
                Text("Models").tag(Section.models)
                Text("Experiments").tag(Section.experiments)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 484)
            .padding(.top, 18)
            .accessibilityIdentifier("settings-section")

            switch section {
            case .editor:
                FormattingSettings()
            case .workspace:
                workspace
            case .models:
                ModelSettings(saved: $models, savingProvider: $savingProvider, session: session)
            case .experiments:
                experiments
            case .tools:
                VStack(alignment: .leading, spacing: 16) {
                    Toggle(isOn: tools.$noteTemplates) {
                        Text("Note templates").font(.headline)
                        Text("Use built-in templates or write Markdown templates in New Note. Your own templates stay in their vault.")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("settings-note-templates")
                    Divider()
                    Toggle(isOn: tools.$searchFilters) {
                        Text("Search filters").font(.headline)
                        Text("Filter by captures, links, properties and tags. Turning this off clears the filters and keeps your search text.")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("settings-search-filters")
                    Divider()
                    Text("Applies to all vaults on this Mac. Your notes stay unchanged.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .toggleStyle(.switch)
                .fixedSize(horizontal: false, vertical: true)
                .padding(22)
                .frame(width: 528)
            }
        }
        // “Customize Formatting Bar” should reopen on the editor controls.
        .onDisappear { section = .editor }
    }

    @ViewBuilder
    private var experiments: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let session {
                Text(session.root.lastPathComponent).font(.headline)
                Toggle("Blind filing checks for new PDF passages", isOn: Binding(
                    get: { session.filing.sampleBlindChecks },
                    set: { session.filing.sampleBlindChecks = $0 }
                ))
                .toggleStyle(.switch)
                .accessibilityIdentifier("settings-blind-filing-checks")
                Text("About one in five new passages will wait for your filing choice before appearing in suggestions or model requests. You can still read and search them.")
                Text("Choose a folder or leave the passage in Inbox. Only then can the local model suggest a folder for comparison. The vault log keeps the passage, folder list, choice and result.")
                Text("This switch resets when you close the vault. Turning it off stops new checks. Pending checks resume when an LM Studio model is selected for folder suggestions.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Open a vault to try blind filing checks for this session.")
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(22)
        .frame(width: 528, alignment: .leading)
    }

    @ViewBuilder
    private var workspace: some View {
        VStack(alignment: .leading, spacing: 16) {
            vaultOptions.disabled(session?.workspace?.available != true)
            Divider()
            Text("3D graph · Cloud controls").font(.headline)
            GraphCloudSettings()
        }
        .toggleStyle(.switch)
        .fixedSize(horizontal: false, vertical: true)
        .padding(22)
        .frame(width: 528, alignment: .leading)
    }

    @ViewBuilder
    private var vaultOptions: some View {
        Group {
            if let session, let preferences = session.workspace {
                Text(session.root.lastPathComponent).font(.headline)
                Toggle(isOn: Binding(get: { preferences.rememberTabs }, set: {
                    session.configureWorkspace(rememberTabs: $0, keepDrafts: preferences.keepDrafts)
                })) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Restore tabs and reading positions").font(.headline)
                        Text("Keep tabs, PDF pages and the positions of files in the Global graph on this Mac. Turning this off forgets them.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("Restore tabs and reading positions")
                .accessibilityIdentifier("settings-restore-tabs")
                Divider()
                Toggle(isOn: Binding(get: { preferences.keepDrafts }, set: {
                    session.configureWorkspace(rememberTabs: preferences.rememberTabs, keepDrafts: $0)
                })) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Recover unsaved drafts").font(.headline)
                        Text("Keep plain-text copies of edited notes and Quick Capture drafts on this Mac until you save or discard them. Turning this off removes the copies.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("Recover unsaved drafts")
                .accessibilityIdentifier("settings-recover-drafts")
                Divider()
                Toggle(isOn: Binding(get: { preferences.passages?.enabled == true },
                                     set: session.configureReopenPassages)) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Show a passage when I return").font(.headline)
                        Text("Offer one saved passage when a PDF changed or another note cites the same page. Dismissals stay on this Mac until the notes or PDF change.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(preferences.passages == nil)
                .accessibilityLabel("Show a passage when I return")
                .accessibilityIdentifier("settings-reopen-passage")
                if let warning = preferences.warning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Open a vault to choose how FolioWeft restores your workspace.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

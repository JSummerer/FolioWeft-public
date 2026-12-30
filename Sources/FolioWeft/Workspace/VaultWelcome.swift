import SwiftUI

/// The cover stays in place while the selected vault prepares its index.
struct VaultWelcome: View {
    let vaults: VaultActions
    let opening: VaultOpening?
    @State private var dropping = false
    @State private var previous: [RecentVault]?
    @State private var selectedID: String?
    @FocusState private var listFocused: Bool

    private var recent: RecentVaults { vaults.recent }
    private var pickerLabel: String { recent.entries.isEmpty ? "Open Vault" : "Open Another Vault" }

    var body: some View {
        HStack(spacing: 0) {
            FolioCover()
                .frame(maxWidth: 432, maxHeight: .infinity)
                .background(WorkspaceTheme.lavender)
            Group {
                if let opening {
                    VaultOpeningView(opening: opening)
                } else {
                    choices
                }
            }
            .padding(.horizontal, 38)
            .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
            .background(WorkspaceTheme.panel)
        }
        .frame(maxWidth: 960)
        .frame(height: 480)
        .clipShape(RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .strokeBorder(dropping ? WorkspaceTheme.accent : WorkspaceTheme.line, lineWidth: dropping ? 3 : 1)
        }
        .shadow(color: .black.opacity(0.13), radius: 32, y: 14)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WorkspaceTheme.canvas)
        .foregroundStyle(WorkspaceTheme.text)
        .dropDestination(for: URL.self) { urls, _ in
            guard opening == nil, urls.count == 1, let folder = urls.first, folder.isFileURL else { return false }
            vaults.open(folder, nil)
            return true
        } isTargeted: { dropping = $0 }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 20) {
            if recent.entries.isEmpty {
                firstVisit
            } else {
                recentList
            }

            Button(action: vaults.choose) {
                HStack(spacing: 10) {
                    PixelGlyph.files.accessibilityHidden(true)
                    Text("\(pickerLabel)…")
                    Spacer()
                    Text("⌘O").font(.system(size: 13, weight: .medium, design: .monospaced))
                }
                .font(.system(size: 15, weight: .semibold))
                .padding(.horizontal, 16)
                .frame(height: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(WorkspacePrimaryStyle())
            .keyboardShortcut(recent.entries.isEmpty ? .defaultAction : nil)
            .accessibilityLabel(pickerLabel)
            .accessibilityIdentifier("open-vault")

            if let warning = recent.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(WorkspaceTheme.gold)
            } else if let previous {
                HStack {
                    Text(recent.entries.isEmpty ? "Recent vaults cleared." : "Removed from recent vaults.")
                        .foregroundStyle(WorkspaceTheme.muted)
                    Button("Undo") {
                        recent.restore(previous)
                        self.previous = nil
                        selectedID = nil
                        listFocused = true
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(WorkspaceTheme.accent)
                    .accessibilityIdentifier("undo-recent-vaults")
                }
            }
        }
    }

    @ViewBuilder private var recentList: some View {
        let selected = selectedID ?? recent.entries.first?.id
        HStack {
            title("Recent vaults")
            Spacer()
            Button("Clear") { forget(nil) }
                .buttonStyle(.plain)
                .foregroundStyle(WorkspaceTheme.muted)
                .help("Clear this list without changing any files")
                .accessibilityLabel("Clear recent vaults")
                .accessibilityIdentifier("clear-recent-vaults")
        }
        VStack(spacing: 2) {
            ForEach(recent.entries) { entry in
                RecentVaultRow(entry: entry, selected: listFocused && selected == entry.id,
                               open: { vaults.open(entry.url, entry) }, remove: { forget(entry) })
            }
        }
        .padding(.horizontal, -10)
        // A single keyboard target also works with macOS Keyboard Navigation off.
        .focusable(true, interactions: .edit)
        .focused($listFocused)
        .focusEffectDisabled()
        .onAppear { listFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in
            listFocused = true
        }
        .onKeyPress { key in
            let entries = recent.entries
            guard let selection = entries.firstIndex(where: { $0.id == selected }) else { return .ignored }
            switch key.key {
            case .upArrow: selectedID = entries[max(selection - 1, 0)].id
            case .downArrow: selectedID = entries[min(selection + 1, entries.count - 1)].id
            case .return:
                let entry = entries[selection]
                vaults.open(entry.url, entry)
            default: return .ignored
            }
            return .handled
        }
    }

    @ViewBuilder private var firstVisit: some View {
        VStack(alignment: .leading, spacing: 10) {
            title("Open a vault")
            Text("A vault is a folder of Markdown notes and PDFs. The last five you open on this Mac will appear here.")
                .font(.system(size: 15))
                .foregroundStyle(WorkspaceTheme.muted)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        VStack(spacing: 10) {
            PixelGlyph.files
                .scaleEffect(2)
                .frame(width: 32, height: 28)
                .foregroundStyle(WorkspaceTheme.accent)
                .accessibilityHidden(true)
            Text("Drop a development vault here")
                .font(.system(size: 14, weight: .medium))
            Text("The folder must contain `.folioweft/disposable`.")
                .foregroundStyle(WorkspaceTheme.muted)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(20)
        .frame(height: 156)
        .background(WorkspaceTheme.accent.opacity(dropping ? 0.13 : 0.04), in: PixelPlate(step: 5))
        .overlay {
            PixelPlate(step: 5)
                .stroke(WorkspaceTheme.accent.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: vaults.choose)
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.system(size: 27, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func forget(_ entry: RecentVault?) {
        previous = recent.entries
        selectedID = nil
        if let entry { recent.remove(entry) } else { recent.clear() }
        listFocused = !recent.entries.isEmpty
    }
}

private struct FolioCover: View {
    private static let artwork = Bundle.main.url(forResource: "FolioWeftBook", withExtension: "png")
        .flatMap(NSImage.init(contentsOf:)).map(Image.init(nsImage:)) ?? Image(systemName: "book")

    var body: some View {
        VStack(spacing: 0) {
            Self.artwork
                .resizable()
                .interpolation(.none)
                .scaledToFit()
                .frame(maxWidth: 400, maxHeight: 228)
                .accessibilityHidden(true)
            HStack(spacing: 5) {
                PixelGlyph.folio
                PixelGlyph.weft.foregroundStyle(WorkspaceTheme.violet)
            }
            .frame(height: 69)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("FolioWeft")
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier("folioweft-wordmark")
            Text("Follow an idea back to its source.")
                .font(.system(size: 14, weight: .medium, design: .monospaced))
                .padding(.top, 6)
                .foregroundStyle(Color(red: 72/255, green: 68/255, blue: 104/255))
        }
        .foregroundStyle(WorkspaceTheme.midnight)
        .environment(\.colorScheme, .light)
        .padding(.horizontal, 12)
    }
}

private struct RecentVaultRow: View {
    let entry: RecentVault
    let selected: Bool
    let open: () -> Void
    let remove: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 6) {
            Button(action: open) {
                HStack(spacing: 12) {
                    PixelGlyph.book
                        .scaleEffect(2)
                        .frame(width: 32, height: 26)
                        .foregroundStyle(WorkspaceTheme.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: entry.name)
                            .font(.system(size: 15, weight: .semibold))
                        Text(verbatim: entry.parent)
                            .font(WorkspaceTheme.metadata)
                            .foregroundStyle(WorkspaceTheme.muted)
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(Calendar.current.isDateInToday(entry.opened)
                         ? entry.opened.formatted(date: .omitted, time: .shortened)
                         : entry.opened.formatted(date: .abbreviated, time: .omitted))
                        .font(WorkspaceTheme.metadata)
                        .foregroundStyle(WorkspaceTheme.muted)
                        .fixedSize()
                }
                .frame(height: 58)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(entry.name)
            .accessibilityValue(entry.parent)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("recent-vault-" + entry.id)
            .help(entry.path)

            Menu { actions } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 26, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help("Options for \(entry.name) in \(entry.parent)")
            .accessibilityLabel("Options for \(entry.name) in \(entry.parent)")
            .accessibilityIdentifier("recent-options-" + entry.id)
        }
        .padding(.horizontal, 10)
        .background(selected ? WorkspaceTheme.accent.opacity(0.16) : WorkspaceTheme.text.opacity(hovered ? 0.06 : 0),
                    in: PixelPlate(step: 3))
        .onHover { hovered = $0 }
        .contextMenu { actions }
    }

    @ViewBuilder private var actions: some View {
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
        Divider()
        Button("Remove from Recents", action: remove)
            .accessibilityIdentifier("forget-recent-vault")
    }
}

import FolioWeftCore
import SwiftUI

struct NewFolderLocation: Identifiable {
    let id = UUID()
    let parent: VaultPath?
}

/// Asks for the name of a file or folder.
struct NameDialog: View {
    let title: LocalizedStringKey
    let systemImage: String
    let identifier: String
    var action: LocalizedStringKey = "Rename"
    var prompt: LocalizedStringKey = "Filename"
    var place: String?
    /// Returns what went wrong. The name stays in the field for another try.
    let confirm: (String) -> String?
    @Environment(\.dismiss) private var dismiss
    @State var filename: String
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var isBlank: Bool { filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func submit() {
        guard !isBlank else { return }
        problem = confirm(filename)
        if problem == nil { dismiss() }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            NoteEntryHeader(title: title, systemImage: systemImage)
            if let place {
                Text(verbatim: place).font(.callout).foregroundStyle(WorkspaceTheme.muted)
                    .lineLimit(2).truncationMode(.middle)
            }
            WorkspaceTextInput(title: prompt, text: $filename, prompt: prompt)
                .font(.system(size: 13))
                .padding(.horizontal, 10)
                .frame(height: 32)
                .workspaceField(focused: focused)
                .focused($focused)
                .onSubmit(submit)
                .accessibilityIdentifier("\(identifier)-new-name")
            if let problem {
                Text(verbatim: problem)
                    .font(.callout)
                    .foregroundStyle(WorkspaceTheme.gold)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifier)-name-problem")
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(action, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(isBlank)
                    .accessibilityIdentifier("confirm-\(identifier)-name")
            }
        }
        .padding(20)
        .frame(width: 420)
        .background(WorkspaceTheme.panel)
        .onAppear { focused = true }
    }
}

extension NameDialog {
    /// A new folder inside `parent`, or at the top of the vault.
    init(newFolderIn parent: VaultPath?, create: @escaping (String) throws -> Void) {
        self.init(title: "New Folder", systemImage: "folder.badge.plus", identifier: "folder", action: "Create",
                  prompt: "Folder name", place: parent.map { "In “\($0.value)”" } ?? "At the top of the vault",
                  confirm: { name in
                      do { try create(name) } catch { return error.localizedDescription }
                      return nil
                  }, filename: "")
    }
}

struct MissingPDFDialog: View {
    let session: VaultSession
    let question: SourceQuestion
    let resolve: (SourceObservation?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var candidates: [SourceObservation] = []
    private var paths: [VaultPath] { candidates.map(\.path) }
    @State private var selected: VaultPath?
    @State private var loadError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            NoteEntryHeader(title: "Where is “\(question.source.path.name)”?", systemImage: "exclamationmark.triangle")
                .accessibilityIdentifier("missing-source-question")
            Text(question.source.path.value).font(.callout).foregroundStyle(WorkspaceTheme.muted)
            if let loadError {
                Text(loadError).foregroundStyle(WorkspaceTheme.gold)
            } else if paths.isEmpty {
                Text("No unclaimed PDFs are available in this vault.")
                    .foregroundStyle(WorkspaceTheme.muted)
            } else {
                VaultPathPicker(paths: paths, selected: $selected, identifierPrefix: "source-alternative",
                                matchingPaths: question.matchingPaths)
            }
            HStack {
                Button("Leave Unresolved") { resolve(nil) }
                    .accessibilityIdentifier("decline-source-relink")
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Relink PDF") {
                    if let candidate = candidates.first(where: { $0.path == selected }) { resolve(candidate) }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(selected == nil)
                .accessibilityIdentifier("confirm-source-relink")
            }
        }
        .padding(20)
        .frame(minWidth: 480, minHeight: 290)
        .background(WorkspaceTheme.panel)
        .onAppear {
            do {
                let alternatives = try session.sourceAlternatives(for: question)
                let matches = Set(question.matchingPaths)
                candidates = alternatives.filter { matches.contains($0.path) }
                    + alternatives.filter { !matches.contains($0.path) }
            } catch {
                loadError = error.localizedDescription
            }
        }
    }
}

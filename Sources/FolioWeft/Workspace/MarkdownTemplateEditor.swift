import FolioWeftCore
import SwiftUI

/// Edit a reusable Markdown outline without disturbing the new note's name or folder.
struct MarkdownTemplateEditor: View {
    let session: VaultSession
    let library: MarkdownTemplates
    let original: MarkdownTemplate?
    let cancel: () -> Void
    let commit: (MarkdownTemplates, MarkdownTemplate?) -> Void
    @State private var name = ""
    @State private var markdown = ""
    @State private var error: String?
    @State private var confirmation: Confirmation?
    @FocusState private var focus: Field?

    private enum Field { case name, body }
    private enum Confirmation { case discard, delete }

    private var changed: Bool {
        !name.utf8.elementsEqual((original?.name ?? "").utf8)
            || !markdown.utf8.elementsEqual((original?.markdown ?? "").utf8)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            NoteEntryHeader(title: original == nil ? "New Template" : "Edit Template", systemImage: "doc.text")
            WorkspaceTextInput(title: "Template name", text: $name, prompt: "Template name")
                .focused($focus, equals: .name)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .workspaceField(focused: focus == .name)
                .accessibilityIdentifier("template-name")
            VStack(alignment: .leading, spacing: 6) {
                Text("Markdown").font(.callout.weight(.medium))
                TextEditor(text: $markdown)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(WorkspaceTheme.text)
                    .scrollContentBackground(.hidden)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .body)
                    .padding(8)
                    .frame(height: 182)
                    .workspaceField(focused: focus == .body)
                    .accessibilityLabel("Template Markdown")
                    .accessibilityIdentifier("template-markdown")
                Text(verbatim: "Place {{cursor}} where typing should start. Write local links from the vault root, such as [Plan](Projects/Plan.md).")
                    .font(.callout)
                    .foregroundStyle(WorkspaceTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(WorkspaceTheme.gold)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("template-error")
            }
            actions.controlSize(.large)
        }
        .interactiveDismissDisabled(changed)
        .onAppear {
            name = original?.name ?? ""
            markdown = original?.markdown ?? ""
            focus = original == nil ? .name : .body
        }
        .onChange(of: name) { resetNotice() }
        .onChange(of: markdown) { resetNotice() }
    }

    private var actions: some View {
        HStack {
            if let confirmation {
                Text(confirmation == .delete ? "Delete this template?" : "Discard changes?")
                    .font(.callout)
                Spacer()
                Button("Keep Editing") { self.confirmation = nil }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("template-keep")
                Button(confirmation == .delete ? "Delete" : "Discard", role: .destructive) {
                    if confirmation == .delete { delete() } else { cancel() }
                }
                .accessibilityIdentifier("template-confirm")
            } else {
                if original != nil {
                    Button("Delete…", role: .destructive) { confirmation = .delete }
                        .help("Existing notes stay unchanged.")
                        .accessibilityIdentifier("template-delete")
                } else {
                    Text("This vault only").font(.callout).foregroundStyle(WorkspaceTheme.muted)
                }
                Spacer()
                Button("Cancel") {
                    if changed { confirmation = .discard } else { cancel() }
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("template-cancel")
                Button("Save Template", action: save)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Save Template (⌘Return)")
                    .buttonStyle(.borderedProminent)
                    .disabled(!changed || name.allSatisfy(\.isWhitespace) || markdown.allSatisfy(\.isWhitespace))
                    .accessibilityIdentifier("template-save")
            }
        }
    }

    private func resetNotice() {
        error = nil
        confirmation = nil
    }

    private func save() {
        do {
            let result = try session.saveTemplate(id: original?.id, named: name, markdown: markdown, in: library)
            commit(result.templates, result.saved)
        } catch { report(error) }
    }

    private func delete() {
        guard let original else { return }
        do {
            commit(try session.deleteTemplate(id: original.id, in: library), nil)
        } catch { report(error) }
    }

    private func report(_ problem: Error) {
        confirmation = nil
        if case VaultTransactionError.conflict = problem {
            error = "Templates changed on disk. Copy any edits you want to keep, then reopen New Note."
        } else {
            error = problem.localizedDescription
        }
    }
}

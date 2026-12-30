import FolioWeftCore
import SwiftUI

struct NewNoteDialog: View {
    let session: VaultSession
    let folders: [VaultPath]
    let templates: [NoteTemplate]
    let created: (VaultPath, NoteTemplate) -> Void
    private var tools = WorkspaceTools()
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editingName: Bool
    @State private var name = ""
    @State private var folder: VaultPath?
    @State private var error: String?
    @State private var library: MarkdownTemplates?
    @State private var libraryError: String?
    @State private var reload = 0
    @State private var selection = Choice.builtIn(0)
    @State private var editing: TemplateEdit?

    private enum Choice: Hashable {
        case builtIn(Int)
        case custom(UUID)
    }

    private struct TemplateEdit {
        let library: MarkdownTemplates
        let original: MarkdownTemplate?
    }

    init(session: VaultSession, initialFolder: VaultPath?, templates: [NoteTemplate],
         created: @escaping (VaultPath, NoteTemplate) -> Void) {
        self.session = session
        let folders = session.fileTree.folders
        self.folders = folders
        self.templates = templates
        self.created = created
        _folder = State(initialValue: initialFolder.flatMap { folders.contains($0) ? $0 : nil })
    }

    var body: some View {
        VStack(spacing: 0) {
            if let editing {
                MarkdownTemplateEditor(session: session, library: editing.library, original: editing.original) {
                    self.editing = nil
                } commit: { updated, selected in
                    library = updated
                    selection = selected.map { .custom($0.id) } ?? .builtIn(0)
                    self.editing = nil
                    error = nil
                }
            } else {
                noteForm
            }
        }
        .padding(20)
        .frame(width: 472)
        .background(WorkspaceTheme.panel)
        .task(id: tools.noteTemplates ? reload : nil) {
            if !tools.noteTemplates { selection = .builtIn(0) }
            libraryError = nil
            library = nil
            guard tools.noteTemplates else { return }
            do {
                let saved = try await session.loadTemplates()
                if !Task.isCancelled { library = saved }
            } catch {
                if !Task.isCancelled { libraryError = error.localizedDescription }
            }
        }
    }

    private var selected: NoteTemplate {
        guard tools.noteTemplates else { return .blank }
        switch selection {
        case .builtIn(let index): return templates[index]
        case .custom(let id):
            guard let template = library?.items.first(where: { $0.id == id }) else { return .blank }
            return .custom(template)
        }
    }

    private var needsReload: Bool {
        if case .custom = selection { return libraryError != nil }
        return false
    }

    private func createNote() {
        let template = selected
        do {
            let path = try session.createNote(named: name, in: folder, template: template)
            created(path, template)
        } catch VaultTransactionError.conflict(let path) where path == MarkdownTemplates.path {
            error = nil
            libraryError = "Templates changed on disk. Reload templates and choose one again."
        } catch {
            self.error = "Couldn’t create the note. \(error.localizedDescription)"
        }
    }

    private var noteForm: some View {
        VStack(alignment: .leading, spacing: 14) {
            NoteEntryHeader(title: "New Note", systemImage: "doc.badge.plus")
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    Text("Filename").foregroundStyle(WorkspaceTheme.muted)
                    WorkspaceTextInput(title: "Name", text: $name, prompt: "Untitled")
                        .focused($editingName)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .workspaceField(focused: editingName)
                        .accessibilityHint("You can omit the .md extension.")
                        .accessibilityIdentifier("new-note-name")
                }
                GridRow {
                    Text("Folder").foregroundStyle(WorkspaceTheme.muted)
                    Picker("Folder", selection: $folder) {
                        Text("Vault root").tag(nil as VaultPath?)
                        ForEach(folders, id: \.self) { path in
                            Text(path.value).tag(Optional(path))
                        }
                    }
                    .labelsHidden()
                    .controlSize(.large)
                    .help(folder?.value ?? "Vault root")
                    .accessibilityIdentifier("new-note-folder")
                }
                if tools.noteTemplates {
                    GridRow {
                        Text("Template").foregroundStyle(WorkspaceTheme.muted)
                        Picker("Template", selection: $selection) {
                            ForEach(templates.indices, id: \.self) { index in
                                Text(templates[index].title).tag(Choice.builtIn(index))
                            }
                            if let library, !library.items.isEmpty {
                                Divider()
                                ForEach(library.items) { item in
                                    Text(verbatim: item.name).tag(Choice.custom(item.id))
                                }
                            }
                        }
                        .labelsHidden()
                        .controlSize(.large)
                        .accessibilityIdentifier("new-note-template")
                    }
                }
            }
            if case .custom(let template) = selected, let library {
                preview(template, in: library)
            } else if let detail = selected.detail {
                Text(verbatim: detail)
                    .font(.callout)
                    .foregroundStyle(WorkspaceTheme.muted)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(detail)
                    .accessibilityIdentifier("new-note-template-detail")
            }
            if let error = error ?? libraryError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(WorkspaceTheme.gold)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if tools.noteTemplates, libraryError != nil {
                    Button("Reload templates") {
                        if needsReload { selection = .builtIn(0) }
                        reload += 1
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("reload-templates")
                } else if tools.noteTemplates, let library {
                    Button {
                        editing = TemplateEdit(library: library, original: nil)
                    } label: {
                        Label("New template…", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("new-template")
                } else {
                    Text("Markdown (.md)")
                        .font(.callout)
                        .foregroundStyle(WorkspaceTheme.muted)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Create Note", action: createNote)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(needsReload || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("create-note")
            }
            .controlSize(.large)
        }
        .onAppear { editingName = true }
        .onChange(of: selection) { error = nil }
    }

    private func preview(_ template: MarkdownTemplate, in library: MarkdownTemplates) -> some View {
        // Only the parent folder determines how relative links are written.
        let path = VaultPath((folder.map { $0.value + "/" } ?? "") + "Preview.md")!
        let text = NoteTemplate.custom(template).render(at: path).markdown
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Markdown preview").font(.callout.weight(.medium))
                Spacer()
                Button {
                    editing = TemplateEdit(library: library, original: template)
                } label: {
                    Label("Edit template…", systemImage: "pencil")
                }
                .buttonStyle(.borderless)
                .disabled(needsReload)
                .accessibilityIdentifier("edit-template")
            }
            ScrollView {
                Text(verbatim: text)
                    .font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .accessibilityIdentifier("template-preview")
            }
            .frame(height: 180)
            .workspaceField(focused: false)
        }
    }
}

private extension NoteTemplate {
    var title: String {
        switch self {
        case .blank: "Blank"
        case .question: "Question"
        case .linkedIdea: "Linked idea"
        case .readingNote: "Reading note"
        case .custom(let item): item.name
        }
    }

    var detail: String? {
        switch self {
        case .blank, .custom: nil
        case .question: "Three headings for your question, evidence and what’s still unclear."
        case .linkedIdea(let path, _): "Adds a link to \(path.value) and an Idea heading."
        case .readingNote(let source, let page, _): "Cites page \(page) of \(source.value) and adds a Notes heading."
        }
    }
}

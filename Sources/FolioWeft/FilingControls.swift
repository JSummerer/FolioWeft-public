import AppKit
import FolioWeftCore
import SwiftUI

struct FilingControls: View {
    let session: VaultSession
    @State private var choosingFolder = false
    @State private var requestedFolder: NewFolderLocation?
    @State private var newFolder: NewFolderLocation?
    @State private var createdFolder: VaultPath?
    @State private var inspected: ModelRequestInspection?

    private var otherFolders: [VaultPath] {
        session.foldersForActiveNote.filter { $0 != session.activeNote?.path.parent }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Filing")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(WorkspaceTheme.muted)
                .accessibilityAddTraits(.isHeader)
            if let model = session.filing.reviewedModel, let review = session.filing.review,
               review.path.isInInbox, !review.folders.isEmpty {
                Text(model.name + " · " + model.modelID)
                    .font(.callout).foregroundStyle(WorkspaceTheme.muted)
                Button(session.filing.manualBusy ? "Working…" : "Review Folder Request…") {
                    session.filing.reviewSuggestion()
                }
                .disabled(session.filing.manualBusy || !session.canFileActiveNote)
                .accessibilityIdentifier("review-filing-request")
            }
            if let advice = session.filing.advice {
                adviceLabel(advice.suggestion)
                    .id(advice.reviewID)
                    .onAppear { markVisible(advice) }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        markVisible(advice)
                    }
            } else if let message = session.filing.manualError ?? session.filing.suggestionIssue?.message {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(WorkspaceTheme.muted)
                    .accessibilityIdentifier("filing-suggestion-issue")
            }

            if let review = session.filing.review, !review.path.isInInbox,
               let folder = review.path.parent, review.folders.contains(folder) {
                Button("Keep in \(folder.value)") { session.chooseFiling(.folder(folder)) }
                    .accessibilityIdentifier("keep-filing-folder")
                    .disabled(!session.canFileActiveNote)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { filingActions }
                VStack(alignment: .leading, spacing: 8) { filingActions }
            }
            if session.filing.hasSuggestionRequest, let review = session.filing.review {
                Button {
                    Task {
                        let request = await review.lastSuggestionRequest
                        guard session.filing.review?.id == review.id else { return }
                        inspected = request.map { payload in
                            ModelRequestInspection(request: payload, reread: { await review.lastSuggestionRequest },
                                                   isCurrent: { session.filing.review?.id == review.id })
                        }
                        if request == nil { session.error = "This request is no longer available for inspection." }
                    }
                } label: {
                    Label("Inspect Filing Request", systemImage: "doc.text.magnifyingglass")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                }
                .buttonStyle(WorkspaceToolStyle())
                .accessibilityIdentifier("inspect-filing-request")
            }
            if let path = session.activeTabPath, session.isDirty(path) {
                Text("Save the note before filing.")
                    .font(.caption)
                    .foregroundStyle(WorkspaceTheme.muted)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkspaceTheme.panel)
        .onChange(of: session.filing.review?.id) {
            inspected = nil
            choosingFolder = false
        }
        // One sheet opens only after the other has closed.
        .sheet(isPresented: $choosingFolder, onDismiss: {
            newFolder = requestedFolder
            requestedFolder = nil
        }) {
            FilingFolderPicker(folders: otherFolders, folder: createdFolder.flatMap { otherFolders.contains($0) ? $0 : nil }) { folder in
                choosingFolder = false
                session.moveActiveNote(to: folder)
            } create: { parent in
                createdFolder = nil
                requestedFolder = NewFolderLocation(parent: parent)
                choosingFolder = false
            }
        }
        .sheet(item: $newFolder, onDismiss: offerCreatedFolder) { location in
            NameDialog(newFolderIn: location.parent) { name in
                createdFolder = try session.createFolder(named: name, in: location.parent, forFiling: true)
            }
        }
        .sheet(item: Binding(get: { session.filing.preview }, set: { if $0 == nil { session.filing.cancelPreview() } })) { preview in
            ModelRequestInspector(
                inspection: ModelRequestInspection(
                    request: preview.request,
                    reread: { await preview.currentPreview },
                    isCurrent: { session.filing.preview?.id == preview.id }),
                title: "Review folder suggestion",
                submission: .init(model: preview.destination) { session.filing.confirm(preview.id) })
                .id(preview.id)
        }
        .sheet(isPresented: Binding(get: { inspected != nil }, set: { if !$0 { inspected = nil } })) {
            if let request = inspected {
                ModelRequestInspector(inspection: request, title: "Filing Request")
            }
        }
    }

    @ViewBuilder private var filingActions: some View {
        Button("Move to Folder…") {
            createdFolder = nil
            choosingFolder = true
        }
        .accessibilityIdentifier("choose-filing-folder")
        .disabled(!session.canFileActiveNote)
        if let note = session.activeNote, session.leftInInbox == note.path,
           !session.filing.needsDecision(for: note) {
            Text("Left in Inbox")
                .font(.callout)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("left-in-inbox")
        } else if let review = session.filing.review, review.path.isInInbox || review.returnToInbox != nil {
            Button(review.path.isInInbox ? "Leave in Inbox" : "Return to Inbox") {
                session.chooseFiling(.leaveInInbox)
            }
            .accessibilityIdentifier("leave-in-inbox")
            .disabled(!session.canFileActiveNote)
        }
    }

    /// The choice stays with the owner. The new folder is only selected.
    private func offerCreatedFolder() {
        guard createdFolder != nil, let note = session.activeTabPath else { return }
        Task {
            await session.folderReadyForFiling()
            if note == session.activeTabPath, session.canFileActiveNote { choosingFolder = true }
        }
    }

    private func adviceLabel(_ suggestion: FilingSuggestion) -> some View {
        let text: String
        switch suggestion {
        case .folder(let folder): text = "Suggested folder: \(folder.value)"
        case .leaveInInbox: text = "Suggested: Leave in Inbox"
        }
        return HStack(spacing: 6) {
            Text("Model")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(WorkspaceTheme.periwinkle)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(WorkspaceTheme.periwinkle.opacity(0.14), in: Capsule())
            Text(text)
                .font(.callout.weight(.medium))
                .foregroundStyle(WorkspaceTheme.text)
                .accessibilityIdentifier("filing-suggestion")
        }
    }

    private func markVisible(_ advice: FilingAdvice) {
        guard NSApp.isActive, NSApp.keyWindow?.isVisible == true else { return }
        session.filing.markAdviceVisible(reviewID: advice.reviewID)
    }
}

extension FilingIssue {
    /// One sentence in the panel. Filing by hand works in each of these cases.
    var message: String? {
        switch self {
        // The file list shows that already. Said here, it would be missing on a blind check and give it away.
        case .noFolders: nil
        case .tooManyFolders: "There are too many folders for the model to choose from."
        case .noText: "This note has no text of its own for the model to go by."
        case .unreadableSource: "The model wasn’t asked, because this note’s PDF couldn’t be checked."
        case .changed: "The note, its PDF or your folders changed in the meantime."
        case .modelUnavailable: "The local model can’t be reached or took too long."
        case .outOfRoom: "The model ran out of room for this note."
        case .unreadableAnswer: "The model’s answer couldn’t be read."
        case .unknownFolder(let name): "The model named “\(name)”, which isn’t one of your filing folders."
        }
    }
}

private struct FilingFolderPicker: View {
    let folders: [VaultPath]
    @State var folder: VaultPath?
    let move: (VaultPath) -> Void
    let create: (VaultPath?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Move to Folder")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if folders.isEmpty {
                Text("No other folders yet.").foregroundStyle(WorkspaceTheme.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                VaultPathPicker(paths: folders, selected: $folder, identifierPrefix: "filing-folder")
            }
            HStack {
                Button("New Folder…") { create(folder) }
                    .help(folder.map { "Create a folder in “\($0.value)”" } ?? "Create a folder at the top of the vault")
                    .accessibilityIdentifier("new-filing-folder")
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Move Note") {
                    if let folder { move(folder) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(folder == nil)
                .accessibilityIdentifier("confirm-filing-move")
            }
        }
        .padding(20)
        .frame(minWidth: 430, minHeight: 290)
        .background(WorkspaceTheme.panel)
    }
}

struct VaultPathPicker: View {
    let paths: [VaultPath]
    @Binding var selected: VaultPath?
    let identifierPrefix: String
    var matchingPaths: [VaultPath] = []

    var body: some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(paths, id: \.self) { path in
                    Button { selected = path } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: selected == path ? "largecircle.fill.circle" : "circle")
                                .foregroundStyle(selected == path ? Color.accentColor : .secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(path.value)
                                if matchingPaths.contains(path) {
                                    Text("Same contents as the original")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(path.value)
                    .accessibilityValue(selected == path ? "Selected" : "")
                    .accessibilityIdentifier("\(identifierPrefix)-\(path.value)")
                }
            }
        }
    }
}

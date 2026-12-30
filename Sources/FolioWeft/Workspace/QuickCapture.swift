import FolioWeftCore
import SwiftUI

@MainActor
@Observable
final class QuickCaptureDraft: Identifiable {
    let id: UUID
    let capturedWith: VaultPath?
    /// The ID that note had when the draft was begun. Another note can have taken its name since.
    let noteID: UUID?
    @ObservationIgnored var textChanged: (() -> Void)?
    var text = "" { didSet { textChanged?() } }
    var error: String?
    var hasText: Bool { !text.allSatisfy(\.isWhitespace) }

    init(capturedWith: VaultPath?, noteID: UUID? = nil, id: UUID = UUID()) {
        self.id = id
        self.capturedWith = capturedWith
        self.noteID = noteID
    }
}

struct QuickCaptureSheet: View {
    @Bindable var draft: QuickCaptureDraft
    let save: () -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var writing: Bool
    @State private var confirmingDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            NoteEntryHeader(title: "Quick Capture", systemImage: "square.and.pencil")
            TextEditor(text: $draft.text)
                .font(.body)
                .foregroundStyle(WorkspaceTheme.text)
                .scrollContentBackground(.hidden)
                .focused($writing)
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
                .frame(height: 180)
                .workspaceField(focused: writing, radius: 10)
                .overlay(alignment: .topLeading) {
                    if draft.text.isEmpty {
                        Text("Write a thought, paste a link or add Markdown…")
                            .foregroundStyle(WorkspaceTheme.muted)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 12)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("Text or link")
                .accessibilityIdentifier("quick-capture-text")
            if let error = draft.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(WorkspaceTheme.gold)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("quick-capture-error")
            }
            HStack {
                if confirmingDiscard {
                    Label("Discard this capture?", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WorkspaceTheme.gold)
                    Spacer()
                    Button("Keep Writing") {
                        confirmingDiscard = false
                        writing = true
                    }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("keep-quick-capture")
                    Button("Discard", role: .destructive) { dismiss() }
                        .accessibilityIdentifier("discard-quick-capture")
                } else {
                    Label("Links are saved as text.", systemImage: "link")
                        .font(.callout)
                        .foregroundStyle(WorkspaceTheme.muted)
                    Spacer()
                    Button("Cancel") {
                        if draft.hasText { confirmingDiscard = true } else { dismiss() }
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("cancel-quick-capture")
                    Button(action: save) {
                        HStack(spacing: 10) {
                            Text("Save to Inbox")
                            Text("⌘↩").font(.callout).accessibilityHidden(true)
                        }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.hasText)
                    .help("Save to Inbox (⌘↩)")
                    .accessibilityLabel("Save to Inbox")
                    .accessibilityIdentifier("save-quick-capture")
                }
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 520)
        .background(WorkspaceTheme.panel)
        .onAppear { writing = true }
        .interactiveDismissDisabled(draft.hasText)
        .onChange(of: draft.text) { confirmingDiscard = false }
    }
}

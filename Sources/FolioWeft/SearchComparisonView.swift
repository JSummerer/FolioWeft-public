import FolioWeftCore
import SwiftUI

struct SearchComparisonRequest: Identifiable {
    let id = UUID()
    let path: VaultPath
    let focus: String?
}

/// A separate, explicit search. Editing either question cancels the comparison
/// and clears its actions. Nothing here changes the note or the normal ranking.
struct SearchComparisonView: View {
    let session: VaultSession
    let request: SearchComparisonRequest
    let insertLink: (RelatedNote) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var original: String
    @State private var other = ""
    @State private var choice: ConceptCue?
    @State private var mode = AlternativeMode.replacement
    @State private var catalog: ConceptChoices?
    @State private var catalogError: String?
    @State private var showGuide = false
    @State private var attempt: UUID?
    @State private var result: SearchComparison?
    @State private var notice: String?
    @FocusState private var editingOther: Bool

    init(session: VaultSession, request: SearchComparisonRequest, insertLink: @escaping (RelatedNote) -> Bool) {
        self.session = session
        self.request = request
        self.insertLink = insertLink
        _original = State(initialValue: request.focus ?? "")
    }

    private var focus: String? {
        let value = original.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private var input: AlternativeInput {
        if let choice { .concept(choice) } else { .wording(other) }
    }

    private var ready: Bool {
        !input.phrase.isEmpty && (choice.map { !session.isDirty($0.source.path) } ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                questions
                suggestions
                controls
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 16)
            .background(WorkspaceTheme.panel)
            Divider()
            content
            if let notice {
                Text(notice).font(.callout).padding(.horizontal, 22).padding(.bottom, 12)
                    .accessibilityIdentifier("comparison-notice")
            }
        }
        .frame(width: 836, height: 560)
        .foregroundStyle(WorkspaceTheme.text)
        .background(WorkspaceTheme.canvas)
        .onAppear { editingOther = true }
        .onChange(of: session.activeNote?.path) {
            if session.activeNote?.path != request.path { dismiss() }
        }
        .onChange(of: session.resultsVersion) { dismiss() }
        .onChange(of: mode) { reset() }
        .task(id: original) { await loadChoices() }
        .task(id: attempt) {
            guard let attempt else { return }
            await compare(attempt)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Compare searches").font(.title2.weight(.semibold))
            Text(verbatim: request.path.value).font(.callout)
                .foregroundStyle(WorkspaceTheme.muted).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("About terms") { showGuide.toggle() }
                .buttonStyle(.borderless)
                .popover(isPresented: $showGuide) { ConceptGuide() }
                .accessibilityIdentifier("about-concept-terms")
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("close-comparison")
        }
        .padding(.horizontal, 22)
        .frame(height: 58)
    }

    private var questions: some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Original").font(.headline)
                TextField("Original", text: Binding(get: { original }, set: {
                    guard original != $0 else { return }
                    reset()
                    if choice != nil { other = ""; choice = nil }
                    catalog = nil
                    original = $0
                }), prompt: Text("Use the saved note or enter a phrase"))
                .accessibilityIdentifier("comparison-original-phrase")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Other wording").font(.headline)
                TextField("Other wording", text: Binding(get: { other }, set: {
                    // AppKit echoes a programmatic selection into a focused
                    // field. Only a genuine edit turns it into a manual query.
                    guard other != $0 else { return }
                    reset()
                    choice = nil
                    other = $0
                }), prompt: Text("Type a different phrase"))
                .focused($editingOther)
                .accessibilityIdentifier("comparison-other-phrase")
            }
        }
        .textFieldStyle(.roundedBorder)
        .controlSize(.large)
        .onSubmit { run() }
    }

    @ViewBuilder private var suggestions: some View {
        if let catalog {
            ConceptChoicesView(catalog: catalog, selected: choice, isDirty: session.isDirty) { cue in
                reset()
                choice = cue
                other = cue.proposed.text
            }
        } else {
            Text(catalogError ?? "Checking saved terms…")
                .font(.callout).foregroundStyle(WorkspaceTheme.muted)
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Picker("Alternative search", selection: $mode) {
                Text("Other words only").tag(AlternativeMode.replacement)
                Text("Combine both").tag(AlternativeMode.combined)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .frame(width: 268)
            .accessibilityIdentifier("comparison-mode")
            if let result {
                let left = Set(result.original.evidence.matches.map(\.path))
                let right = Set(result.alternative.evidence.matches.map(\.path))
                Text("\(right.subtracting(left).count) new to preview  ·  \(left.intersection(right).count) shared  ·  \(left.subtracting(right).count) original only")
                    .foregroundStyle(WorkspaceTheme.muted).font(.callout)
                    .accessibilityIdentifier("comparison-difference")
            }
            Spacer(minLength: 0)
            if attempt != nil {
                ProgressView().controlSize(.small)
                Button("Cancel") { reset() }
            } else {
                Button("Compare") { run() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!ready)
                    .accessibilityIdentifier("run-comparison")
            }
        }
    }

    @ViewBuilder private var content: some View {
        if let result {
            ComparisonResults(pair: result, history: session.suggestionHistory,
                              open: { finish(session.openMatch($0)) },
                              link: { finish(insertLink($0)) })
                .id(result.original.id)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "rectangle.split.2x1").font(.system(size: 28))
                    .foregroundStyle(WorkspaceTheme.accent)
                Text(attempt == nil ? "Compare two previews" : "Searching saved notes…")
                    .font(.title3.weight(.medium))
                Text(mode == .replacement
                     ? "The original stays on the left. The right uses only the other words."
                     : "The right combines both rankings. Shared hits earn credit from each list.")
                    .foregroundStyle(WorkspaceTheme.muted)
                Text("Each side shows up to five notes. Already linked notes are excluded.")
                    .foregroundStyle(WorkspaceTheme.muted).font(.callout)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func finish(_ accepted: Bool) {
        if accepted {
            dismiss()
        } else {
            reset()
            notice = session.error ?? "Couldn’t use this result. Save any edits and refresh the vault."
        }
    }

    private func reset() {
        attempt = nil
        notice = nil
        result = nil
    }

    private func run() {
        guard ready, attempt == nil else { return }
        reset()
        attempt = UUID()
    }

    private func loadChoices() async {
        catalogError = nil
        do {
            if original != (request.focus ?? "") { try await Task.sleep(for: .milliseconds(180)) }
            let fresh = try await session.conceptChoices(for: request.path, focus: focus)
            if !Task.isCancelled { catalog = fresh }
        } catch {
            if !Task.isCancelled { catalogError = "Saved terms unavailable. Refresh the vault or type a phrase." }
        }
    }

    private func compare(_ token: UUID) async {
        do {
            let pair = try await session.compareSearches(for: request.path, focus: focus, input: input, mode: mode)
            guard !Task.isCancelled, token == attempt else { return }
            result = pair
        } catch {
            guard !Task.isCancelled, token == attempt else { return }
            notice = error.localizedDescription
        }
        attempt = nil
    }
}

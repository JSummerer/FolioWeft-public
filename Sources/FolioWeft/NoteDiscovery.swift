import AppKit
import FolioWeftCore
import SwiftUI

/// Discovery reads saved evidence. Only Add Link hands a proposal to the editor.
struct NoteDiscovery: View {
    let session: VaultSession
    let path: VaultPath
    let insertLink: (RelatedNote) -> Void
    let review: (UUID?) -> Void
    let compare: ((String?) -> Void)?
    @State private var focus = ""
    @State private var folder: VaultPath?
    @State private var request: DiscoveryRequest?
    @State private var attempt = UUID()
    @State private var previous: DiscoveryRequest?
    @State private var answer: DiscoveryPresentation?
    @State private var lastShown: UUID?
    @State private var recorded: UUID?
    @State private var visibleRanks: Set<Int> = []
    @State private var notice: String?
    @State private var busy = false
    @FocusState private var focusFieldFocused: Bool

    private var phrase: String? {
        let words = focus.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? nil : words
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.isDirty(path) {
                Text("Save to update connections.").font(.caption)
            } else {
                search
                if busy {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Comparing saved notes…").font(.caption)
                        Spacer()
                        Button("Cancel") { reset() }.controlSize(.small)
                    }
                }
                if let notice {
                    Text(notice).font(.caption).accessibilityIdentifier("discovery-notice")
                }
                if let answer {
                    if answer.canRecord {
                        Button("Review or report a miss") { review(answer.id) }
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .disabled(recorded != answer.id)
                            .accessibilityIdentifier("review-this-search")
                    }
                    results(answer)
                        .id(answer.id)
                        .onChange(of: visibleRanks) {
                            if !visibleRanks.isEmpty { didPresent(answer) }
                        }
                }
            }
        }
        .onChange(of: session.isDirty(path)) { reset() }
        .onChange(of: focus) { reset() }
        .onChange(of: folder) { reset() }
        .task(id: attempt) {
            guard let request else { return }
            do {
                let result = try await session.discover(request, for: path, parent: lastShown)
                guard !Task.isCancelled else { return }
                visibleRanks = []
                if result.historyUnavailable { notice = "This search couldn’t be saved to local history." }
                answer = result
            } catch {
                guard !Task.isCancelled else { return }
                notice = error.localizedDescription
            }
            busy = false
        }
    }

    private func reset() {
        request = nil
        attempt = UUID()
        previous = nil
        answer = nil
        notice = nil
        busy = false
    }

    private func didPresent(_ result: DiscoveryPresentation) {
        guard result.canRecord, answer?.id == result.id else { return }
        if result.evidence.matches.isEmpty && lastShown == result.id { return }
        lastShown = result.id
        let visible = visibleRanks
        // Opening a match immediately closes the popover. Finish the receipt
        // independently of the view once the answer actually appeared.
        Task {
            let saved = await Task.detached(priority: .utility) { [history = session.suggestionHistory] in
                try? history.recordShown(result, ranks: visible)
            }.value
            guard answer?.id == result.id else { return }
            if saved == true { recorded = result.id }
            else { notice = "This search couldn’t be saved to local history." }
        }
    }

    private func run(_ query: DiscoveryRequest) {
        if busy && query == request { return }
        if case .links = query { previous = request } else { previous = nil }
        notice = nil
        answer = nil
        busy = true
        request = query
        attempt = UUID()
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("Find related notes")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WorkspaceTheme.muted)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button(action: copyEvidence) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceToolStyle())
                .help("Copy links as JSON · Includes eligible indexed links and counts")
                .accessibilityLabel("Copy links as JSON")
                .accessibilityIdentifier("copy-relationship-evidence")
            }
            WorkspaceTextInput(title: "Focus", text: $focus, prompt: "Use the saved note or enter a phrase")
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .frame(height: 28)
                .workspaceField(focused: focusFieldFocused)
                .focused($focusFieldFocused)
                .accessibilityIdentifier("discovery-focus")
                .onSubmit { run(.words(phrase)) }
            HStack(spacing: 6) {
                Button("Find related notes") { run(.words(phrase)) }
                    .help("Find shared words. Using the saved note also checks exact web addresses.")
                    .accessibilityIdentifier("find-related-notes")
                if let compare {
                    Button { compare(phrase) } label: {
                        Text("Compare searches…")
                            .font(.system(size: 11.5, weight: .medium))
                            .padding(.horizontal, 6)
                            .frame(height: 24)
                    }
                    .buttonStyle(WorkspaceToolStyle())
                    .help("Try different words beside the original results.")
                    .accessibilityIdentifier("compare-searches")
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                Button { run(.meaning(phrase, folder: folder)) } label: {
                    Label("Compare meaning", systemImage: "sparkles")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                }
                .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.text))
                .accessibilityIdentifier("compare-meaning")
                .help("Use an available on-device sentence model. Even unrelated text can have a nearest match.")
                Picker("Compare in", selection: $folder) {
                    Text("All folders").tag(nil as VaultPath?)
                    ForEach(session.fileTree.folders, id: \.self) { path in
                        Text(path.value).tag(Optional(path))
                    }
                }
                .labelsHidden()
                .accessibilityIdentifier("meaning-folder")
            }
        }
        .controlSize(.small)
    }

    private func results(_ presentation: DiscoveryPresentation) -> some View {
        let answer = presentation.evidence
        return VStack(alignment: .leading, spacing: 7) {
            if let previous {
                Button("Back to matches") { run(previous) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("discovery-back")
            }
            if let comparison = answer.semantic {
                Text("Compared \(comparison.passages) passages on this Mac. Nearest matches can be unrelated.")
                    .accessibilityIdentifier("discovery-semantic")
                Text(verbatim: comparison.query).lineLimit(3).help(comparison.query)
            } else if answer.method == .linkedNotes {
                Text("Links through the selected note")
            } else if presentation.hasSearchableWords == false && answer.matches.isEmpty {
                Text("No searchable words. Try a more specific phrase with a word of at least three letters.")
                    .accessibilityIdentifier("discovery-no-words")
            } else if !answer.terms.isEmpty {
                Text(answer.terms.joined(separator: " · ")).lineLimit(2)
                    .help(answer.terms.joined(separator: ", "))
            }
            if answer.inputTruncated {
                Text(answer.semantic == nil ? "Only some words were searched. Enter a phrase to focus."
                     : "Only the opening passage was compared. Enter a phrase to focus.")
            }
            if answer.matches.isEmpty {
                Text(answer.omittedMatches > 0 ? "Matches exceeded the preview size." : "No new matches in this search.")
                    .whenVisible { didPresent(presentation) }
            }
            ForEach(Array(answer.matches.enumerated()), id: \.element.path) { index, match in
                Divider()
                row(match) {
                    if presentation.canRecord && self.answer?.id == presentation.id {
                        visibleRanks.insert(index + 1)
                    }
                }
            }
            if !answer.matches.isEmpty && (answer.omittedMatches > 0 || answer.hasMoreCandidates) {
                Text("Showing the first \(answer.matches.count) matches.")
            }
        }
        .font(.caption)
        .foregroundStyle(WorkspaceTheme.muted)
    }

    private func row(_ match: RelatedNote, shown: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(match.title) { _ = session.openMatch(match) }
                .buttonStyle(.plain)
                .font(.callout.weight(.medium))
                .foregroundStyle(WorkspaceTheme.accent)
                .lineLimit(2)
                .help(match.path.value)
                .accessibilityIdentifier("open-match-\(match.path.value)")
                .whenVisible(perform: shown)
            if match.basis == .sameWebAddress {
                Label("Same web address", systemImage: "link").accessibilityIdentifier("same-web-address")
            } else if let edge = match.witness?.edge {
                Text("\(edge.from.name) → \(edge.to.name) · \(edge.kind.graphLabel)")
                    .help("\(edge.from.value) → \(edge.to.value) · \(edge.origin.rawValue)")
            } else {
                Text(verbatim: match.excerpt).foregroundStyle(WorkspaceTheme.text).lineLimit(4).help(match.excerpt)
            }
            if match.location?.pageIssue == .unresolved {
                Text("Check the PDF citation in the note")
            } else if match.location?.ambiguous == true {
                Text("Multiple possible pages · Choose a citation in the note")
            } else if let page = match.location?.page {
                Text("\(page.source.name) · Opens p. \(page.number)")
            } else if match.location == nil, let source = match.source, let page = match.page {
                Text("\(source.name) · Opens p. \(page)")
            } else {
                Text(verbatim: match.path.value).lineLimit(1).truncationMode(.middle)
            }
            HStack {
                Button("Add Link") { insertLink(match) }
                    .help("Append an ordinary link to the current draft. Save to keep it.")
                    .accessibilityIdentifier("add-link-\(match.path.value)")
                if match.witness == nil {
                    Button("Follow links") { run(.links(match)) }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("follow-match-\(match.path.value)")
                }
            }
            .controlSize(.small)
        }
    }

    private func copyEvidence() {
        do {
            let evidence = try session.relationshipEvidence(for: path)
            let json = try evidence.json()
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.setData(json, forType: .string) else {
                notice = "Couldn’t copy the links."
                return
            }
            notice = "Copied \(evidence.links.count) indexed links. \(evidence.omittedLinks) omitted for size."
        } catch {
            notice = error.localizedDescription
        }
    }
}

extension View {
    /// The inspector lays out its whole VStack eagerly. Count a row only
    /// when at least half the title's height reaches the scroll viewport.
    func whenVisible(perform action: @escaping () -> Void) -> some View {
        onGeometryChange(for: Bool.self) { proxy in
            guard let clip = proxy.bounds(of: .scrollView), proxy.size.height > 0 else { return false }
            return clip.intersection(CGRect(origin: .zero, size: proxy.size)).height >= proxy.size.height / 2
        } action: { visible in
            if visible { action() }
        }
    }
}

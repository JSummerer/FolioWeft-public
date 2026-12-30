import FolioWeftCore
import SwiftUI

struct SuggestionHistoryView: View {
    private enum Destination: Equatable {
        case patterns
        case search(UUID)
    }

    let session: VaultSession
    let initialSearch: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var level: HistoryLevel = .off
    @State private var timeline: SuggestionTimeline?
    @State private var destination: Destination?
    @State private var filter = ""
    @State private var settings = false
    @State private var confirmingClear = false
    @State private var busy = false
    @State private var message: String?
    @State private var operation = UUID()
    @State private var readTask: Task<Void, Never>?
    @State private var writeTask: Task<Void, Never>?

    private var searches: [SuggestionReview] { timeline?.searches ?? [] }
    private var filtered: [SuggestionReview] {
        guard !filter.isEmpty else { return searches }
        return searches.filter { $0.anchor.value.localizedCaseInsensitiveContains(filter)
            || $0.method.title.localizedCaseInsensitiveContains(filter) }
    }
    private var configuring: Bool { settings || searches.isEmpty }
    private var selected: SuggestionReview? {
        guard case .search(let id) = destination else { return nil }
        return searches.first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "clock.arrow.circlepath").font(.title2).foregroundStyle(WorkspaceTheme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Suggestion History").font(.title2.weight(.semibold))
                    Text("\(session.root.lastPathComponent) · This Mac only · 90 days\(level == .off ? " · Recording off" : "")")
                        .foregroundStyle(.secondary).font(.callout).lineLimit(1)
                }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if !searches.isEmpty {
                    Button(settings ? "Back to history" : "Settings") { settings.toggle() }
                        .accessibilityIdentifier("history-settings")
                }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("history-done")
            }
            .padding(18)
            Divider()
            if let message {
                HStack {
                    Text(message).foregroundStyle(WorkspaceTheme.gold)
                    Spacer()
                    Button("Retry") { refresh() }
                }.padding(12)
                Divider()
            }
            Group {
                if configuring {
                    preferences
                } else {
                    HStack(spacing: 0) {
                        sidebar.frame(width: 248)
                        Divider()
                        if let selected, let timeline {
                            SearchReviewView(history: session.suggestionHistory, search: selected,
                                             targets: timeline.targets, select: { destination = .search($0) }, change: refresh)
                                .id(selected.id)
                        } else {
                            SuggestionPatterns(searches: searches)
                        }
                    }
                }
            }
            .disabled(busy)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(WorkspaceTheme.canvas)
        .frame(width: 790, height: 550)
        .onAppear {
            destination = initialSearch.map(Destination.search)
            refresh()
        }
        .onDisappear {
            // Cancel disposable reads; let any committed user mutation finish.
            readTask?.cancel()
            readTask = nil
        }
        .onChange(of: session.connectionsVersion) {
            timeline = nil
            refresh()
        }
        .alert("Clear suggestion history for this vault?", isPresented: $confirmingClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear History", role: .destructive) {
                destination = nil
                settings = false
                refresh { try $0.clear() }
            }
        } message: {
            Text("All local searches, corrections and fingerprints will be erased and recording will stop. Your notes and activity log will stay intact.")
        }
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("What to keep for this vault").font(.title3.weight(.semibold))
            VStack(alignment: .leading, spacing: 12) {
                option("Save searches and corrections", on: level != .off, id: "history-enabled",
                       detail: "Save empty searches, visible ranks and fingerprints for matching notes and excerpts. You can correct results or report a miss.") {
                    changeLevel($0 ? .shown : .off)
                }
                Divider()
                option("Include unseen matches", on: level.includesCandidates, id: "history-candidates",
                       detail: "Keep the other preview ranks and the next three. A compact filter can flag a possible match further down.") {
                    changeLevel($0 ? .candidates : .shown)
                }.disabled(level == .off)
                Divider()
                option("Remember passage revisions", on: level == .passages, id: "history-passages",
                       detail: "Keep phrase and context fingerprints for all eligible indexed passages, even in notes that never matched. This helps check edits weeks later.") {
                    changeLevel($0 ? .passages : .candidates)
                }.disabled(!level.includesCandidates)
            }
            .padding(16)
            .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 12))
            Text("No note text or focus phrases are saved here. History stays outside the vault and model requests. Turning off recording leaves past entries available until they expire.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Clear History…", role: .destructive) { confirmingClear = true }
                    .accessibilityIdentifier("history-clear")
                Spacer()
                if searches.isEmpty && level != .off {
                    Text("Run a new search in Connections to see it here.").foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 44)
    }

    private func option(_ title: String, on: Bool, id: String, detail: String,
                        set: @escaping @MainActor @Sendable (Bool) -> Void) -> some View {
        HStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle(title, isOn: Binding(get: { on }, set: set)).labelsHidden().toggleStyle(.switch)
                .accessibilityIdentifier(id)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                destination = .patterns
            } label: {
                Label("Patterns", systemImage: "chart.bar").font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(destination == .patterns ? WorkspaceTheme.raised : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("history-patterns")
            .padding(8)
            TextField("Filter by note or method", text: $filter)
                .textFieldStyle(.roundedBorder)
                .padding([.horizontal, .bottom], 10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(filtered) { search in
                        Button {
                            destination = .search(search.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(search.anchor.name).fontWeight(.medium).lineLimit(1)
                                Text("\(search.method.title) · \(search.items.count) available").font(.callout)
                                Text(search.created.formatted(date: .abbreviated, time: .standard))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(destination == .search(search.id) ? WorkspaceTheme.accent.opacity(0.18) : .clear,
                                        in: RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                        }
                        .help(search.anchor.value)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(search.id == searches.first?.id ? "history-latest" : "history-\(search.id)")
                    }
                }.padding(8)
            }
        }
        .background(WorkspaceTheme.panel)
    }

    private func changeLevel(_ level: HistoryLevel) {
        refresh { try $0.setLevel(level) }
    }

    typealias Change = @Sendable (SuggestionHistory) throws -> Void

    private func applyLoaded(mode: HistoryLevel, results: SuggestionTimeline) {
        level = mode
        timeline = results
        if destination != .patterns, selected == nil {
            destination = searches.first.map { .search($0.id) }
        }
    }

    private func refresh(_ change: Change? = nil) {
        readTask?.cancel()
        readTask = nil
        let request = UUID()
        operation = request
        busy = true
        message = nil
        let history = session.suggestionHistory
        if let change {
            // Serialize mutations and never cancel a write before it commits.
            let previous = writeTask
            writeTask = Task {
                await previous?.value
                do {
                    let (mode, results) = try await Task.detached(priority: .userInitiated) {
                        try change(history)
                        return try (history.level(), history.timeline())
                    }.value
                    guard request == operation else { return }
                    applyLoaded(mode: mode, results: results)
                } catch {
                    guard request == operation else { return }
                    timeline = nil
                    message = "Couldn’t load local history. Refresh the vault if the notes changed."
                }
                if request == operation { busy = false }
            }
            return
        }
        let pendingWrite = writeTask
        readTask = Task {
            await pendingWrite?.value
            guard !Task.isCancelled, request == operation else { return }
            do {
                let job = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return try (history.level(), history.timeline())
                }
                let (mode, results) = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: {
                    job.cancel()
                }
                guard !Task.isCancelled, request == operation else { return }
                applyLoaded(mode: mode, results: results)
            } catch is CancellationError {
                return
            } catch {
                guard request == operation else { return }
                timeline = nil
                message = "Couldn’t load local history. Refresh the vault if the notes changed."
            }
            if request == operation { busy = false }
        }
    }
}

extension DiscoveryEvidence.Method {
    var title: String {
        switch self {
        case .wordsAndAddresses: "Words and addresses"
        case .focusedWords: "Focused words"
        case .alternativeWords: "Other wording"
        case .combinedWords: "Combined wording"
        case .semantic: "Meaning"
        case .linkedNotes: "Follow links"
        }
    }
}

private struct SuggestionPatterns: View {
    let searches: [SuggestionReview]

    var body: some View {
        let reports = searches.flatMap(\.reports)
        let unresolved = reports.filter { $0.diagnosis.unresolved }.count
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Patterns").font(.title2.weight(.semibold))
                Text("\(searches.count) \(searches.count == 1 ? "search" : "searches") · \(reports.count) \(reports.count == 1 ? "report" : "reports") · \(unresolved) unresolved")
                    .accessibilityIdentifier("history-totals")
                Text("Only explicit corrections count. Silence leaves a suggestion unjudged. Results near the cutoff are easier to diagnose.")
                    .foregroundStyle(.secondary)
                if searches.contains(where: { $0.method == .alternativeWords || $0.method == .combinedWords }) {
                    Text("Each side of a comparison counts as a separate search.").foregroundStyle(.secondary)
                }
                ForEach(DiscoveryEvidence.Method.allCases, id: \.self) { method in
                    let group = searches.filter { $0.method == method }
                    if !group.isEmpty {
                        Divider()
                        Text(method.title).font(.headline)
                        Text("\(group.count) \(group.count == 1 ? "search" : "searches") · \(group.filter(\.wasEmpty).count) empty")
                        let outcomes = group.flatMap(\.reports).map(\.diagnosis)
                        if !outcomes.isEmpty {
                            let counts = Dictionary(grouping: outcomes, by: \.category)
                            ForEach(counts.keys.sorted(), id: \.self) { category in
                                Text("\(category) · \(counts[category]?.count ?? 0)").foregroundStyle(.secondary)
                            }
                        }
                        let items = group.flatMap(\.items)
                        ForEach(Set(items.map(\.id)).sorted(), id: \.self) { position in
                            let shown = items.filter { $0.id == position }
                            let corrected = shown.compactMap(\.correction)
                            HStack {
                                Text("Rank \(position)")
                                Spacer()
                                Text("\(shown.count) shown · \(corrected.count) corrected")
                            }
                            ForEach(SuggestionCorrection.allCases, id: \.self) { issue in
                                let count = corrected.filter { $0 == issue }.count
                                if count > 0 { Text("\(issue.rawValue) · \(count)").foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(22)
        }
    }
}

private extension MissDiagnosis {
    var category: String {
        switch self {
        case .retrievalMiss: "Retrieval miss"
        case .previewLimit: "Below preview cutoff"
        case .byteLimit: "Over preview size"
        case .outsideView: "No recorded exposure"
        case .shown: "Already shown"
        case .differentExcerpt: "Different passage"
        case .likelyRevision, .uncertainIdentity, .unknownRevision: "Unresolved identity"
        case .possibleCandidate, .possibleNote: "Possible matches"
        case .limitedSearch, .uncertainScope: "Unresolved coverage"
        case .noSearchableWords: "No searchable words"
        case .outsideSnapshot, .noDiagnostics, .noteOnly: "Insufficient history"
        }
    }
}

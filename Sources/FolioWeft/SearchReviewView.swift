import FolioWeftCore
import SwiftUI

struct SearchReviewView: View {
    let history: SuggestionHistory
    let search: SuggestionReview
    let targets: [HistoryTarget]
    let select: (UUID) -> Void
    let change: (@escaping SuggestionHistoryView.Change) -> Void
    @State private var reporting = false

    var body: some View {
        if reporting {
            MissingResultPicker(history: history, targets: targets.filter { $0.id != search.anchor },
                                cancel: { reporting = false }) { target, passage in
                let id = search.id
                reporting = false
                change { try $0.report(id, target: target, passage: passage) }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    heading
                    Button("Report a missing result…") { reporting = true }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("history-report")
                    if !search.reports.isEmpty {
                        Text("Reported missing").font(.headline)
                        ForEach(search.reports.reversed()) { report in
                            diagnosis(report)
                        }
                    }
                    Divider()
                    if search.wasEmpty {
                        Text("No results shown").font(.headline)
                    } else if search.items.isEmpty {
                        Text("The results shown then are no longer available.").foregroundStyle(.secondary)
                    } else {
                        Text("Results shown").font(.headline)
                    }
                    ForEach(search.items) { item in
                        suggestion(item)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(22)
            }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(search.anchor.value).font(.title3.weight(.semibold))
            Text("\(search.method.title) · \(search.created.formatted(date: .abbreviated, time: .standard))")
                .foregroundStyle(.secondary)
            if let bridge = search.via {
                Text(search.method == .linkedNotes ? "Through \(bridge.value)" : "Wording from \(bridge.value)")
                    .font(.callout)
            }
            if search.folderScoped { Text("Comparison limited to a folder").font(.callout) }
            if let parent = search.parent {
                let comparison = search.method == .alternativeWords || search.method == .combinedWords
                Button(comparison ? "Original search" : "Previous search") { select(parent) }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("history-parent")
            }
            if search.anchorChanged { Text("The starting note has changed.").foregroundStyle(WorkspaceTheme.gold) }
            if search.limited { Text("This search covered only part of its input or results.").foregroundStyle(WorkspaceTheme.gold) }
            if search.level == .shown {
                Text("Only the results shown were recorded.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func suggestion(_ item: SuggestionReview.Item) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(item.id)").font(.headline.monospacedDigit()).foregroundStyle(WorkspaceTheme.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.path.value).fontWeight(.medium)
                HStack {
                    Text(item.basis.title)
                    if let page = item.page { Text("Page \(page) at the time") }
                }
                .font(.callout).foregroundStyle(.secondary)
                if item.changed { Text("Note revised since then").font(.caption).foregroundStyle(WorkspaceTheme.gold) }
            }
            Spacer()
            Menu(item.correction?.rawValue ?? "Correct…") {
                ForEach(SuggestionCorrection.allCases, id: \.self) { issue in
                    Button(issue.rawValue) { correct(item.id, issue) }
                }
                if item.correction != nil {
                    Divider()
                    Button("Remove correction") { correct(item.id, nil) }
                }
            }
            .fixedSize()
            .accessibilityIdentifier("history-correct-\(item.id)")
        }
        .padding(.vertical, 4)
    }

    private func correct(_ rank: Int, _ correction: SuggestionCorrection?) {
        let id = search.id
        change { try $0.correct(id, rank: rank, correction: correction) }
    }

    private func diagnosis(_ report: SuggestionReview.Report) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(report.path.value).fontWeight(.medium)
                Spacer()
                Button("Retract") {
                    let id = search.id
                    change { try $0.retract(report.id, from: id) }
                }
                .buttonStyle(.link)
                .accessibilityIdentifier("history-retract")
            }
            Text(report.paragraph.map { "Passage \($0) at report time" } ?? "Whole note").font(.caption).foregroundStyle(.secondary)
            if report.changed { Text("Note revised since the report").font(.caption).foregroundStyle(WorkspaceTheme.gold) }
            Text(report.sameContentsElsewhere
                 ? "A file with identical contents was indexed then. This could be a move or a copy. We can’t tell whether this note was retrieved."
                 : report.diagnosis.explanation)
                .foregroundStyle(report.diagnosis.unresolved ? WorkspaceTheme.gold : WorkspaceTheme.mint)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("history-diagnosis")
            if let note = report.earlierNote {
                Text("Earlier note").font(.caption.weight(.semibold))
                Text(note.explanation).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 9))
    }
}

private struct MissingResultPicker: View {
    let history: SuggestionHistory
    let targets: [HistoryTarget]
    let cancel: () -> Void
    let report: (HistoryTarget, Int?) -> Void
    @State private var filter = ""
    @State private var selected: HistoryTarget?
    @State private var passages: [String]?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("What did you expect to find?").font(.headline)
                Spacer()
                Button("Cancel", action: cancel)
                    .keyboardShortcut(.cancelAction)
            }
            if let selected {
                Button("Choose another note") { self.selected = nil }.buttonStyle(.link)
                Text(selected.id.value).fontWeight(.medium)
                if let passages {
                    Button("Report whole note") { report(selected, nil) }
                        .accessibilityIdentifier("report-whole-note")
                    if !passages.isEmpty {
                        Text("Or choose a passage from the current saved note.").foregroundStyle(.secondary)
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(passages.indices, id: \.self) { i in
                                    choice(passages[i], id: "report-passage-\(i)") { report(selected, i) }
                                }
                            }
                        }
                    }
                } else if failed {
                    Text("This note changed or is unavailable. Refresh the vault and try again.")
                } else {
                    ProgressView().controlSize(.small)
                }
            } else {
                TextField("Filter eligible notes by name or path", text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("history-filter")
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(targets.filter { filter.isEmpty || $0.id.value.localizedCaseInsensitiveContains(filter) }) { target in
                            choice(target.id.value, id: "history-target-\(target.id.value)") {
                                passages = nil
                                failed = false
                                selected = target
                            }
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(22)
        .task(id: selected) {
            guard let target = selected else { return }
            let task = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return nil as [String]? }
                return try? history.passages(in: target)
            }
            let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled, target == selected else { return }
            passages = result
            failed = result == nil
        }
    }

    private func choice(_ label: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(verbatim: label).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
            .padding(10)
            .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

private extension RelatedNote.Basis {
    var title: String {
        switch self {
        case .matchingWords: "Matching words"
        case .sameWebAddress: "Same web address"
        case .similarMeaning: "Similar meaning"
        case .linkedNote: "Linked note"
        }
    }
}

extension MissDiagnosis {
    var explanation: String {
        switch self {
        case .shown(let rank): "The title was visible at rank \(rank). A preview may show only part of a passage."
        case .outsideView(let rank): "In the preview at rank \(rank). No title exposure was recorded when you reported this."
        case .previewLimit(let rank): "Retrieved at rank \(rank). It fell below the preview cutoff."
        case .byteLimit(let rank): "Retrieved at rank \(rank). The preview size limit hid it."
        case .retrievalMiss: "Retrieval miss. The note was eligible, and the complete search did not return it."
        case .possibleCandidate: "Possibly retrieved. The filter cannot confirm a match or explain why it was omitted."
        case .possibleNote: "The note may have been retrieved. The filter has no match for this passage."
        case .differentExcerpt(let rank): "The note ranked \(rank) with a different passage."
        case .noteOnly(let rank): "The note ranked \(rank). Its exact passage could not be identified."
        case .likelyRevision: "Likely revision. Shared phrases and nearby text suggest an edit. The meaning may have changed."
        case .uncertainIdentity: "Uncertain match. A change or repeated passage prevents a unique identification."
        case .unknownRevision: "The earlier revision is unknown. A check against today's wording cannot establish a miss."
        case .outsideSnapshot: "No eligible record for this note at the time. It may have been added later, moved or excluded."
        case .uncertainScope: "Eligibility is uncertain. Check the original folder, existing links and search method."
        case .limitedSearch: "The search was limited. An absent result does not establish a retrieval miss."
        case .noSearchableWords: "No searchable words survived the input filters. Try a longer or more specific phrase."
        case .noDiagnostics: "Unseen matches were not recorded for this search."
        }
    }
}

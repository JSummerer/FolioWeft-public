import FolioWeftCore
import SwiftUI

struct ComparisonResults: View {
    let pair: SearchComparison
    let history: SuggestionHistory
    let open: (RelatedNote) -> Void
    let link: (RelatedNote) -> Void
    @State private var visible = Exposure()
    @State private var failed = false

    /// A visible empty state is an observation too. A missing set means
    /// that neither a row nor an empty state came into view.
    private struct Exposure: Equatable {
        var original: Set<Int>?
        var alternative: Set<Int>?
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                column(pair.original, side: "original")
                Divider()
                column(pair.alternative, side: "alternative")
            }
            Divider()
            HStack {
                if failed || pair.original.historyUnavailable || pair.alternative.historyUnavailable {
                    Text("Some results couldn’t be recorded in local history.")
                } else if pair.original.canRecord || pair.alternative.canRecord {
                    Text("Review visible results or report a miss in Connections → History.")
                } else {
                    Text("Local search history is off.")
                }
                Spacer()
                Text("Add Link changes the draft. Save to keep it.")
            }
            .font(.caption).foregroundStyle(WorkspaceTheme.muted)
            .padding(.horizontal, 22).frame(height: 32)
        }
        .onChange(of: visible) { before, after in record(before, after) }
    }

    private func column(_ presentation: DiscoveryPresentation, side: String) -> some View {
        let answer = presentation.evidence
        let isOriginal = presentation.id == pair.original.id
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(isOriginal ? "Original" : answer.method.title).font(.headline)
                Spacer()
                Text(count(answer)).font(.callout).foregroundStyle(WorkspaceTheme.muted)
                    .accessibilityIdentifier("comparison-\(side)-count")
            }
            .padding(.bottom, 5)
            Text(detail(presentation))
                .font(.callout).foregroundStyle(WorkspaceTheme.muted)
                .lineLimit(2)
                .help(answer.method == .combinedWords
                      ? "Each list gives one point for first place, half for second, a third for third, and so on. Ties favor the other wording."
                      : detail(presentation))
                .accessibilityIdentifier("comparison-\(side)-detail")
                .padding(.bottom, 9)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if answer.matches.isEmpty {
                        Text(answer.omittedMatches > 0 ? "Matches exceeded the preview size." : "No new matches in this search.")
                            .foregroundStyle(WorkspaceTheme.muted)
                            .accessibilityIdentifier("comparison-\(side)-empty")
                            .whenVisible { show(nil, in: presentation) }
                            .padding(.top, 14)
                    }
                    ForEach(Array(answer.matches.enumerated()), id: \.element.path) { index, note in
                        if index > 0 { Divider() }
                        row(note, rank: index + 1, side: side, in: presentation)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 21).padding(.top, 16)
    }

    private func count(_ answer: DiscoveryEvidence) -> String {
        var parts = ["\(answer.matches.count) in preview"]
        if answer.omittedMatches > 0 { parts.append("\(answer.omittedMatches) omitted") }
        if answer.hasMoreCandidates { parts.append("limited pool") }
        return parts.joined(separator: " · ")
    }

    private func detail(_ presentation: DiscoveryPresentation) -> String {
        let answer = presentation.evidence
        let terms = answer.terms.joined(separator: ", ")
        var parts: [String] = []
        if answer.inputTruncated { parts.append("Some words skipped") }
        if answer.method == .combinedWords { parts.append("Both rankings · added words") }
        if answer.method == .wordsAndAddresses { parts.append("Saved words and addresses") }
        if answer.comparison?.otherHasSearchableWords == false || presentation.hasSearchableWords == false {
            parts.append(answer.comparison == nil ? "No searchable words" : "No searchable words in other phrase")
        } else if !terms.isEmpty {
            parts.append(terms)
        } else {
            parts.append("No shared terms")
        }
        return parts.joined(separator: " · ")
    }

    private func row(_ note: RelatedNote, rank: Int, side: String,
                     in presentation: DiscoveryPresentation) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("\(rank)").monospacedDigit().foregroundStyle(WorkspaceTheme.muted)
                Button { open(note) } label: {
                    Text(verbatim: note.title).lineLimit(1).font(.headline)
                        .foregroundStyle(WorkspaceTheme.accent)
                }
                .buttonStyle(.plain)
                .help("Open \(note.path.value)")
                .accessibilityIdentifier("comparison-\(side)-open-\(note.path.value)")
                .whenVisible { show(rank, in: presentation) }
                Spacer(minLength: 4)
                Button("Add Link") { link(note) }
                    .controlSize(.small)
                    .accessibilityIdentifier("comparison-\(side)-link-\(note.path.value)")
            }
            if let contribution = note.contribution {
                Text(rankDetail(contribution, note: note)).font(.caption.weight(.medium))
                    .foregroundStyle(WorkspaceTheme.accent)
                    .accessibilityIdentifier("comparison-ranks-\(note.path.value)")
            }
            if note.basis == .sameWebAddress {
                Label("Same web address", systemImage: "link")
            } else {
                Text(verbatim: note.excerpt.trimmingCharacters(in: .whitespacesAndNewlines))
                    .lineLimit(3).help(note.excerpt)
            }
            let number = note.location == nil ? note.page : note.location?.page?.number
            let source = note.location == nil ? note.source : note.location?.page?.source
            let page = number.map { " · Opens p. \($0)" } ?? ""
            Text(verbatim: (source ?? note.path).value + page)
                .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(WorkspaceTheme.muted)
        }
        .padding(.vertical, 9)
    }

    private func rankDetail(_ ranks: SearchContribution, note: RelatedNote) -> String {
        var parts: [String] = []
        if !pair.original.evidence.matches.contains(where: { $0.path == note.path }) {
            parts.append("New to preview")
        }
        if let rank = ranks.original { parts.append("Original #\(rank)") }
        if let rank = ranks.other { parts.append("Other #\(rank)") }
        return parts.joined(separator: "  ·  ")
    }

    private func show(_ rank: Int?, in presentation: DiscoveryPresentation) {
        guard presentation.canRecord else { return }
        let ranks = Set([rank].compactMap { $0 })
        if presentation.id == pair.original.id {
            visible.original = (visible.original ?? []).union(ranks)
        } else {
            visible.alternative = (visible.alternative ?? []).union(ranks)
        }
    }

    private func record(_ before: Exposure, _ after: Exposure) {
        // Finish a visible row's receipt even when opening it dismisses this sheet.
        Task {
            let ok = await Task.detached(priority: .utility) { [history, pair] in
                var success = true
                if before.original != after.original, let ranks = after.original {
                    success = (try? history.recordShown(pair.original, ranks: ranks)) == true
                }
                if before.alternative != after.alternative, let ranks = after.alternative {
                    success = (try? history.recordShown(pair.alternative, ranks: ranks)) == true && success
                }
                return success
            }.value
            if !ok { failed = true }
        }
    }
}

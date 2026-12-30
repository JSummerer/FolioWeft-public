import SwiftUI
import FolioWeftCore

struct SourceUsesView: View {
    let session: VaultSession
    let source: VaultPath

    @State private var pageOnly = false
    @State private var snapshot: (request: Request, uses: SourceUses)?
    @State private var failure: String?
    @State private var retry = 0
    @State private var jump: Task<Void, Never>?

    private struct Request: Equatable {
        let version: UUID
        let mount: UUID
        let pending: Bool
        let saving: Bool
        let retry: Int
    }

    var body: some View {
        let request = Request(version: session.connectionsVersion, mount: session.reader.mountID,
                              pending: session.remainingPDFs > 0, saving: !session.indexingEdits.isEmpty, retry: retry)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("Uses in notes").font(.headline)
                Spacer()
                scope("This PDF", page: false)
                scope("Page \(session.reader.page)", page: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            JudgmentUndoBar(session: session)
            if let failure {
                HStack {
                    Text(failure).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Retry") { retry += 1 }
                }
                .font(.callout)
                .padding(12)
                .background(WorkspaceTheme.gold.opacity(0.1))
            }
            if let snapshot, snapshot.request == request {
                contents(snapshot.uses, page: pageOnly ? session.reader.page : nil)
                    .disabled(jump != nil)
            } else if failure == nil {
                ProgressView("Finding links…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
            }
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "link").accessibilityHidden(true)
                Text("Saved Markdown and wiki links only. Plain text and citation keys aren’t counted.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 11))
            .foregroundStyle(WorkspaceTheme.muted)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .background(WorkspaceTheme.panel)
        .foregroundStyle(WorkspaceTheme.text)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("source-passages")
        .task(id: request) {
            guard !request.saving else { return }
            failure = nil
            do {
                let latest = try await session.sourceUses(of: source)
                if !Task.isCancelled { snapshot = (request, latest) }
            } catch {
                guard !Task.isCancelled else { return }
                snapshot = nil
                failure = "Couldn’t load links. " + error.localizedDescription
            }
        }
        .onDisappear { jump?.cancel() }
    }

    private func scope(_ title: String, page: Bool) -> some View {
        Button { pageOnly = page } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .frame(minWidth: 70, minHeight: 26)
        }
        .buttonStyle(WorkspaceToolStyle(selected: page == pageOnly))
        .accessibilityAddTraits(page == pageOnly ? .isSelected : [])
        .accessibilityIdentifier(page ? "pdf-scope-page" : "pdf-scope-all")
    }

    private func contents(_ uses: SourceUses, page: Int?) -> some View {
        let list = SourceUseList(uses, page: page)
        let judgments = list.saved.flatMap { session.graph.judgments(from: $0.use.note) }
        let sectionCount = [list.writing.isEmpty, list.saved.isEmpty, judgments.isEmpty, list.unmatched.isEmpty].filter { !$0 }.count
        return ScrollViewReader { proxy in
            if sectionCount > 1 {
                HStack(spacing: 12) {
                    shortcut("Places in notes", list.writing.count, proxy)
                    shortcut("Saved passages", list.saved.count, proxy)
                    shortcut("Judgments", judgments.count, proxy)
                    shortcut("Couldn’t match", list.unmatched.count, proxy)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 7) {
                    if uses.digest == nil {
                        hint("Showing this path only. PDF comparison is unavailable.")
                    } else if uses.paths.count > 1 {
                        hint("1 PDF in \(uses.paths.count) identical files")
                            .help(uses.paths.map(\.value).joined(separator: "\n"))
                    }
                    if uses.observedChanges > 0 {
                        hint("File changes recorded for this PDF · \(uses.observedChanges)")
                            .help("The file’s bytes changed. This can include annotations.")
                    }
                    if list.writing.isEmpty && list.saved.isEmpty {
                        Text(page.map { "No matched links to page \($0)" } ?? "No matched links to this PDF")
                            .font(.callout)
                            .foregroundStyle(WorkspaceTheme.muted)
                            .padding(10)
                    }
                    if !list.writing.isEmpty {
                        heading("Places in notes", count: list.writing.count, color: WorkspaceTheme.accent)
                        rows(list.writing, uses, choices: list.savedByPage)
                    }
                    if !list.saved.isEmpty {
                        heading("Saved passages", count: list.saved.count, color: WorkspaceTheme.mint)
                        rows(list.saved, uses)
                    }
                    if !judgments.isEmpty {
                        heading("Judgments", count: judgments.count, color: WorkspaceTheme.periwinkle)
                        ForEach(judgments.indices, id: \.self) { i in judgment(judgments[i], uses) }
                    }
                    if !list.unmatched.isEmpty {
                        heading("Couldn’t match", count: list.unmatched.count, color: WorkspaceTheme.gold)
                        rows(list.unmatched, uses)
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 12)
            }
            .id(page)
        }
    }

    @ViewBuilder private func shortcut(_ title: String, _ count: Int, _ proxy: ScrollViewProxy) -> some View {
        if count > 0 {
            Button { proxy.scrollTo(title, anchor: .top) } label: {
                Text("\(title) \(count)").font(.system(size: 11, weight: .medium)).lineLimit(1)
            }
            .buttonStyle(.plain)
            .foregroundStyle(WorkspaceTheme.accent)
            .accessibilityLabel("Go to \(title), \(count)")
            .accessibilityIdentifier("uses-jump-\(title)")
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(WorkspaceTheme.gold)
            .padding(.top, 8).padding(.horizontal, 3)
    }

    private func heading(_ title: String, count: Int, color: Color) -> some View {
        Text("\(title) · \(count)").font(.system(size: 12, weight: .semibold))
            .foregroundStyle(color).padding(.horizontal, 3).padding(.top, 7)
            .accessibilityAddTraits(.isHeader)
            .id(title)
    }

    private func rows(_ places: [SourceUseList.Place], _ uses: SourceUses, choices: [Int: [VaultPath]] = [:]) -> some View {
        ForEach(places) { place in
            SourcePlaceRow(session: session, uses: uses, place: place, choices: choices) { route in
                open { try await session.followUse(place.use, route: route, in: uses, pdf: source) }
            }
        }
    }

    private func judgment(_ edge: IndexedEdge, _ uses: SourceUses) -> some View {
        let status = session.judgmentStatus(edge)
        return HStack {
            Button {
                open { try await session.followJudgment(edge, in: uses, pdf: source) }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(session.title(for: edge.from) + " → " + session.title(for: edge.to))
                        .fontWeight(.medium).lineLimit(2)
                    Text(edge.kind.graphLabel + " · " + status.label)
                        .foregroundStyle(WorkspaceTheme.muted)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceToolStyle())
            .accessibilityIdentifier("open-judgment-\(edge.from.value)-\(edge.to.value)")
            JudgmentMenu(session: session, from: edge.from, to: edge.to, claim: status.claimRange, compact: false)
        }
        .font(.callout).padding(10)
        .background(WorkspaceTheme.canvas, in: RoundedRectangle(cornerRadius: 8))
    }

    private func open(_ action: @escaping @MainActor () async throws -> Void) {
        guard jump == nil else { return }
        jump = Task {
            defer { jump = nil }
            do {
                try await action()
                session.showingSourceUses = false
            } catch {
                if !Task.isCancelled { failure = "Couldn’t jump. " + error.localizedDescription }
            }
        }
    }
}

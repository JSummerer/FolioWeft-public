import FolioWeftCore
import SwiftUI

/// A one-line result stays beside the page. Digests and caveats are available
/// on demand without replacing the editor, showing a modal or changing a file.
struct QuoteVerification: View {
    let session: VaultSession
    let page: Int
    @State private var evidence: QuoteEvidence?
    @State private var failed = false
    @State private var showingDetails = false
    @State private var highlightFailed = false

    private var matches: Bool { evidence?.edition == .unchanged && evidence?.match == .located }
    private var tint: Color { matches ? WorkspaceTheme.mint : WorkspaceTheme.gold }

    var body: some View {
        let visible = evidence != nil || failed
        VStack(spacing: 0) {
            if visible {
                HStack(spacing: 8) {
                    if let evidence {
                        Button {
                            showingDetails.toggle()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: matches ? "checkmark" : "exclamationmark.triangle")
                                Text(evidence.summary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                Image(systemName: "info.circle").accessibilityHidden(true)
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                        }
                        .buttonStyle(WorkspaceToolStyle(color: tint))
                        .help("Check how this quotation compares with the captured PDF")
                        .accessibilityIdentifier("quote-verification")
                        .popover(isPresented: $showingDetails) { details(evidence) }
                        Spacer(minLength: 0)
                        if session.reader.page != page {
                            Button { session.reader.go(to: page) } label: {
                                Text("Go to p. \(page)")
                                    .padding(.horizontal, 7)
                                    .frame(height: 22)
                            }
                            .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                            .fixedSize()
                            .disabled(session.reader.pageCount < page)
                        }
                    } else if failed {
                        Label("Couldn’t compare this quote. Refresh the vault to retry.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(WorkspaceTheme.gold)
                        Spacer(minLength: 0)
                    }
                }
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(tint.opacity(0.08))
                WorkspaceTheme.line.frame(height: 1)
            }
        }
        .task {
            do {
                evidence = try await session.verifyCurrentQuote()
                markQuote()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .onChange(of: session.reader.page) { markQuote() }
        .onDisappear { session.reader.clearQuoteHighlight() }
    }

    private func markQuote() {
        guard session.reader.page == page, let range = evidence?.range else { return }
        highlightFailed = !session.reader.highlightQuote(range: range)
    }

    private func details(_ evidence: QuoteEvidence) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Page \(page) · \(evidence.matchDescription)").font(.headline)
            Text(evidence.versionDescription)
            if highlightFailed { Text("PDFKit couldn’t highlight this range on the page.") }
            fingerprint("At capture", digest: evidence.capturedSHA256)
            if evidence.edition != .unchanged { fingerprint("Open PDF", digest: evidence.currentSHA256) }
        }
        .font(.callout)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 298, alignment: .leading)
        .padding(16)
    }

    @ViewBuilder private func fingerprint(_ name: String, digest: String?) -> some View {
        if let digest {
            VStack(alignment: .leading, spacing: 3) {
                Text(name + " · SHA-256").font(.caption).foregroundStyle(WorkspaceTheme.muted)
                Text(digest).font(.system(size: 11, design: .monospaced))
            }
        }
    }
}

private extension QuoteEvidence {
    var summary: String {
        switch edition {
        case .unchanged: match == .located ? "Quote matches the text of the original PDF" : matchDescription
        case .changed: "PDF changed · " + matchDescription
        case .unknown: "Original version unknown · " + matchDescription
        case .unavailable: "PDF unavailable"
        }
    }

    var versionDescription: String {
        switch edition {
        case .unchanged: "The open PDF has the same fingerprint as the file at capture. "
            + "Its text can differ from what the page shows, for example in a scan."
        case .changed: "The file has changed since capture. Even adding an annotation can change its fingerprint. Check the page before citing it."
        case .unknown: "No unique capture record identifies the original PDF version. Any match refers to the open copy."
        case .unavailable: "The saved source could not be checked."
        }
    }

    var matchDescription: String {
        switch match {
        case .located: "Quote and nearby text match"
        case .textOnly: "Words found, original position unknown"
        case .nearbyTextChanged: "Nearby text changed"
        case .ambiguous: "More than one match"
        case .missing: "Quote not found on the cited page"
        case .edited: "Quote edited since capture"
        case .citationChanged: "Citation changed since capture"
        case .pageOnly: "Saved page without a quotation"
        case .unavailable: "Quote unavailable for comparison"
        }
    }
}

/// Searchable pages differ from the physical page count for a scanned or
/// partly scanned document. Report incomplete coverage at the source.
struct PDFSearchCoverage: View {
    let session: VaultSession
    let source: VaultPath
    @State private var warning: String?
    @State private var showingInfo = false

    var body: some View {
        Group {
            if let warning {
                Button { showingInfo.toggle() } label: {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 24, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.gold))
                .help(warning)
                .accessibilityLabel(warning)
                .accessibilityIdentifier("partial-pdf-search")
                .popover(isPresented: $showingInfo, arrowEdge: .bottom) {
                    Text(warning)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 260, alignment: .leading)
                        .padding(14)
                }
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        .task(id: session.remainingPDFs == 0) {
            warning = nil
            guard let coverage = try? await session.searchCoverage(for: source), !Task.isCancelled else { return }
            if let problem = coverage.problem {
                warning = problem + ". Search can still find the PDF by name."
            } else if coverage.searchable < coverage.pages {
                warning = "Search covers \(coverage.searchable) of \(coverage.pages) pages with selectable text."
            }
        }
    }
}

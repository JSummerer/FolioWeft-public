import SwiftUI
import FolioWeftCore

struct SourcePlaceRow: View {
    let session: VaultSession
    let uses: SourceUses
    let place: SourceUseList.Place
    let choices: [Int: [VaultPath]]
    let open: (SourceUse.Route) -> Void
    @State private var expanded = false
    @State private var choosing: String?
    @State private var hoveredSaved = false

    private var use: SourceUse { place.use }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let first = place.paths.first, first.route.isCapture, first.route.issue == nil,
               let capture = uses.captures[use.note] {
                saved(capture, path: first)
            } else {
                HStack {
                    title
                    Spacer(minLength: 0)
                    Button { expanded.toggle() } label: {
                        Text(expanded ? "Less" : "Markdown")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 6)
                            .frame(height: 22)
                    }
                    .buttonStyle(WorkspaceToolStyle())
                    .help("Show the full paragraph and link destinations")
                }
                Text(preview).font(.system(size: 13)).lineSpacing(1.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                ForEach(place.paths) { path in
                    routeButton(path)
                    if choosing == path.id, let page = path.route.page {
                        passageChoices(on: page)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hoveredSaved ? WorkspaceTheme.raised : WorkspaceTheme.canvas, in: RoundedRectangle(cornerRadius: 8))
        .help(use.note.value)
    }

    private var title: some View {
        HStack(spacing: 5) {
            Text(verbatim: use.title)
                .font(.system(size: 12, weight: .semibold)).lineLimit(2)
            if session.isDirty(use.note) {
                Text("Saved version").font(.caption).foregroundStyle(WorkspaceTheme.gold)
            }
        }
    }

    private func saved(_ capture: SourceUses.Capture, path: SourceUseList.Path) -> some View {
        Button {
            open(path.route)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    title
                    Spacer()
                    Text("Page \(capture.page)").font(.callout.monospacedDigit()).foregroundStyle(WorkspaceTheme.mint)
                }
                if let quote = capture.quote, !quote.isEmpty {
                    HStack(spacing: 8) {
                        RoundedRectangle(cornerRadius: 2).fill(WorkspaceTheme.mint).frame(width: 2)
                        Text(verbatim: quote).lineLimit(4)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let reason = capture.reason, !reason.isEmpty, reason != use.title {
                    Text("Saved for · " + reason).foregroundStyle(WorkspaceTheme.muted).lineLimit(3)
                }
                Text(capture.versionLabel).font(.caption)
                    .foregroundStyle(capture.edition == .changed ? WorkspaceTheme.gold : WorkspaceTheme.muted)
            }
            .font(.system(size: 13))
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hoveredSaved = $0 }
        .help("Resume this passage beside page \(capture.page)")
        .accessibilityLabel(use.title)
        .accessibilityValue(["Opens page \(capture.page)", capture.versionLabel, capture.quote.map { "Quote, " + $0 },
                             capture.reason.map { "Reason, " + $0 }].compactMap { $0 }.joined(separator: ". "))
        .accessibilityIdentifier(path.id)
    }

    private func routeButton(_ path: SourceUseList.Path) -> some View {
        let route = path.route
        let via = route.via
        let warning = route.issue != nil
        let destination = route.label(in: uses)
        let name = place.paths.count > 1 ? "Show link \(path.number) · \(destination)" : "Show in note · \(destination)"
        return HStack(spacing: 8) {
            Button { open(route) } label: {
                Label(name, systemImage: warning ? "exclamationmark.triangle" : "arrow.up.forward")
                    .lineLimit(2)
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(warning ? WorkspaceTheme.gold : WorkspaceTheme.accent)
            .help("Jump to this link in \(use.note.value)\n" + route.destination)
            .accessibilityLabel("Go to link in \(use.title), \(name)")
            .accessibilityValue(route.destination)
            .accessibilityIdentifier(path.id)
            Spacer(minLength: 0)
            if !warning, let via, let capture = uses.captures[via], via != use.note {
                JudgmentMenu(session: session, from: via, to: use.note, claim: use.range,
                             versions: (capture.revision, use.revision), compact: false)
            } else {
                Text(warning ? "Open to review" : (via == nil ? "Direct link" : "Version not recorded"))
                    .font(.caption).foregroundStyle(WorkspaceTheme.muted)
                    .fixedSize()
                if !warning, via == nil, let page = route.page, hasChoices(on: page) {
                    Button {
                        choosing = choosing == path.id ? nil : path.id
                    } label: {
                        Text(choosing == path.id ? "Close" : "Choose passage…")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 6)
                            .frame(height: 22)
                    }
                    .buttonStyle(WorkspaceToolStyle(color: WorkspaceTheme.accent))
                    .help("Choose a passage saved on this page to judge this claim")
                    .accessibilityIdentifier("choose-passage-" + path.id)
                }
            }
        }
    }

    // Sharing a page does not mean a particular quote supports this claim.
    // A direct link requires a separate, explicit choice of evidence.
    private func hasChoices(on page: Int) -> Bool {
        choices[page]?.contains { $0 != use.note && !place.linkedPassages.contains($0) } == true
    }

    private func passageChoices(on page: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Review this claim with a passage from page \(page)").fontWeight(.medium)
            ForEach(choices[page] ?? [], id: \.self) { path in
                if path != use.note, !place.linkedPassages.contains(path), let capture = uses.captures[path] {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: capture.title).fontWeight(.medium)
                            if let quote = capture.quote { Text(verbatim: quote) }
                            Text(capture.versionLabel).foregroundStyle(WorkspaceTheme.muted)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .help(path.value)
                        Spacer()
                        JudgmentMenu(session: session, from: path, to: use.note, claim: use.range,
                                     versions: (capture.revision, use.revision), compact: false)
                    }
                }
            }
        }
        .font(.callout)
        .padding(9)
        .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 6))
    }

    /// Keep the writer's words literal. Only shorten a recognized link
    /// for display. The exact original Markdown is always one click away.
    private var preview: AttributedString {
        let text = use.text
        var output = AttributedString()
        var cursor = text.startIndex
        for path in place.paths {
            let route = path.route
            let local = NSRange(location: route.range.location - use.range.location, length: route.range.length)
            guard let span = Range(local, in: text), span.lowerBound >= cursor else { continue }
            let prose = text[cursor..<span.lowerBound]
            if expanded { output.append(AttributedString(prose)) }
            else {
                if cursor != text.startIndex && prose.count > 168 { output.append(AttributedString(prose.prefix(70))) }
                if prose.count > 168 { output.append(AttributedString("… ")) }
                output.append(AttributedString(prose.suffix(prose.count > 168 ? 94 : 168)))
            }
            let raw = text[span]
            var label = raw
            if !expanded {
                if raw.hasPrefix("[["), raw.hasSuffix("]]") {
                    let inside = raw.dropFirst(2).dropLast(2)
                    label = inside.lastIndex(of: "|").map { inside[inside.index(after: $0)...] } ?? inside
                } else if raw.hasPrefix("["), let end = raw.range(of: "](") {
                    label = raw[raw.index(after: raw.startIndex)..<end.lowerBound]
                }
            }
            if label.isEmpty { label = raw }
            var link = AttributedString(expanded || label.count <= 90 ? String(label) : String(label.prefix(88)) + "…")
            link.backgroundColor = (route.issue != nil ? WorkspaceTheme.gold : WorkspaceTheme.accent).opacity(0.23)
            link.inlinePresentationIntent = .stronglyEmphasized
            output.append(link)
            cursor = span.upperBound
        }
        let tail = text[cursor...]
        output.append(AttributedString(expanded ? tail : tail.prefix(136)))
        if !expanded && tail.count > 136 { output.append(AttributedString(" …")) }
        return output
    }
}

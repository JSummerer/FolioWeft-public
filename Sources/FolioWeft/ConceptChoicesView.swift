import AppKit
import FolioWeftCore
import SwiftUI

struct ConceptChoicesView: View {
    let catalog: ConceptChoices
    let selected: ConceptCue?
    let isDirty: (VaultPath) -> Bool
    let choose: (ConceptCue) -> Void
    @State private var showingSource = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !catalog.cues.isEmpty {
                HStack(spacing: 10) {
                    Text("From your notes").font(.callout.weight(.medium))
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(Array(catalog.cues.enumerated()), id: \.element) { index, cue in
                                option(cue, index: index)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                    .scrollIndicators(.automatic)
                }
                if let selected {
                    HStack(spacing: 8) {
                        Text(verbatim: selected.detail)
                            .lineLimit(1).truncationMode(.middle).help(selected.detail)
                            .accessibilityIdentifier("comparison-term-source")
                        Button {
                            showingSource.toggle()
                        } label: {
                            Image(systemName: "info.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Show term source and scope")
                        .accessibilityIdentifier("comparison-source-detail")
                        .popover(isPresented: $showingSource) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(verbatim: selected.route).font(.headline)
                                Text(verbatim: selected.domain)
                                if let scope = selected.scope { Text(verbatim: scope) }
                                Divider()
                                Text(verbatim: selected.source.path.value)
                                Text("Saved revision \(selected.source.revision.prefix(12))").font(.caption.monospaced())
                            }
                            .textSelection(.enabled).padding(16).frame(width: 350, alignment: .leading)
                        }
                    }
                    .font(.callout).foregroundStyle(WorkspaceTheme.muted)
                }
            } else {
                Text("No matching saved terms. You can still type any phrase.")
                    .foregroundStyle(WorkspaceTheme.muted).font(.callout)
            }
            if let warning {
                Text(warning).font(.caption).foregroundStyle(WorkspaceTheme.muted)
                    .accessibilityIdentifier("comparison-terms-warning")
            }
        }
    }

    private func option(_ cue: ConceptCue, index: Int) -> some View {
        let active = cue == selected
        let conflict = catalog.cues.contains { $0 != cue && $0.proposed.text == cue.proposed.text }
        let text = conflict ? "\(cue.proposed.text) · \(cue.domain)" : "\(cue.proposed.text) · \(cue.relation)"
        return Button {
            choose(cue)
        } label: {
            HStack(spacing: 4) {
                if active { Image(systemName: "checkmark") }
                Text(verbatim: text).font(.callout.weight(.medium)).lineLimit(1)
            }
            .padding(.horizontal, 10).frame(height: 25)
            .foregroundStyle(active ? WorkspaceTheme.accent : WorkspaceTheme.text)
            .background(active ? WorkspaceTheme.accent.opacity(0.13) : WorkspaceTheme.canvas, in: Capsule())
            .overlay(Capsule().stroke(active ? WorkspaceTheme.accent : WorkspaceTheme.line))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDirty(cue.source.path))
        .help(cue.detail)
        .accessibilityLabel(cue.detail)
        .accessibilityIdentifier("comparison-term-\(index)")
    }

    private var warning: String? {
        var messages: [String] = []
        if catalog.conflictingKeys > 0 { messages.append("Conflicting term definitions were skipped.") }
        if catalog.truncated { messages.append("Only the beginning was checked for terms.") }
        if catalog.omitted > 0 { messages.append("\(catalog.omitted) terms omitted. You can also type a phrase.") }
        if catalog.cues.contains(where: { isDirty($0.source.path) }) { messages.append("Save changes to use edited terms.") }
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }
}

private extension ConceptCue {
    var relation: String {
        switch proposed.role {
        case .alias: "alias"
        case .narrower: "narrower term"
        case .related: "related term"
        case .historical: "earlier wording"
        case .preferred:
            switch matched.role {
            case .narrower: "broader term"
            case .related: "related term"
            default: "preferred label"
            }
        }
    }

    var route: String {
        let timing = through.map { " through \(String($0)) · no date filter" } ?? ""
        return "\(matched.text) → \(proposed.text) · \(relation)\(timing)"
    }

    var domain: String { "\(key.scheme) / \(key.id) · v\(key.version) · \(key.language.uppercased())" }

    var detail: String {
        [route, domain, scope, source.path.value].compactMap { $0 }.joined(separator: "  ·  ")
    }
}

struct ConceptGuide: View {
    @State private var copied = false

    private let example = """
        ---
        folioweft_concept:
          scheme: fieldwork
          id: salinity
          version: "1"
          language: en
          label: brackish
          scope: Water sampling
          aliases: ["slightly salty"]
          related: conductivity
        ---
        """

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Search with your own terms").font(.headline)
            Text("You can always type a phrase. To reuse a term, add a definition at the top of a separate Markdown note in Source mode. Save the note first.")
            Text(verbatim: example).font(.system(.callout, design: .monospaced))
                .textSelection(.enabled).padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 6))
            Text("A matching label offers a choice. Only the words you select are searched. Using a term creates no link or classification.")
            Button(copied ? "Copied" : "Copy example") {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(example + "\n", forType: .string)
            }
            .accessibilityIdentifier("copy-concept-example")
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 340, alignment: .leading)
        .padding(18)
    }
}

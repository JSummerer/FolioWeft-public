import FolioWeftCore
import SwiftUI

extension JudgmentStatus {
    func applies(to claim: NSRange?) -> Bool {
        (standing == .ownerSet || standing == .confirmed) && claimRange == claim
    }

    var reviewLabel: String {
        switch standing {
        case .unknown: "In file · Author unknown"
        case .ownerSet: "Set by you"
        case .confirmed: "Confirmed by you"
        case .stale: "Changed · Review again"
        }
    }

    var label: String { claimRange == nil ? reviewLabel : reviewLabel + " · Passage" }
}

/// The menu always names both ends, including when opened on a backlink.
/// The portable relation is directed from evidence to the note with the claim.
struct JudgmentMenu: View {
    let session: VaultSession
    let from: VaultPath
    let to: VaultPath
    var claim: NSRange?
    var versions: (evidence: String, target: String)?
    var compact = true

    var body: some View {
        let written = session.graph.judgments(from: from).filter { $0.to == to }
        let edge = written.first
        let status = edge.map(session.judgmentStatus)
        let direction = session.title(for: from) + " → " + session.title(for: to)
        let applies = written.count == 1 && status?.applies(to: claim) == true
        let selected = applies ? edge?.kind : nil
        let needsCheck = status?.standing == .unknown || status?.standing == .stale
        let replaces = edge != nil && !applies && !needsCheck
        let scope = claim == nil ? "whole note" : "this passage"
        let label = selected?.graphLabel ?? (needsCheck || replaces ? "Review" : "Judge")
        let tint: Color = switch selected {
        case .supports: WorkspaceTheme.mint
        case .contradicts: WorkspaceTheme.gold
        default: (needsCheck || replaces) ? WorkspaceTheme.gold : WorkspaceTheme.accent
        }
        let compactIcon: String = switch selected {
        case .supports: "plus.circle.fill"
        case .contradicts: "minus.circle.fill"
        default: (needsCheck || replaces) ? "exclamationmark.circle" : "plus.forwardslash.minus"
        }
        Menu {
            Text(verbatim: direction)
            if let edge, let status {
                Text(edge.kind.graphLabel + " · " + status.label)
                if status.standing == .confirmed { Text("Original author unknown") }
            }
            Divider()
            if session.judgments == nil {
                Text("Judgment history unavailable")
            } else if written.count > 1 {
                Text("Check duplicate assertions in Source mode")
            } else if session.isDirty(from) || session.isDirty(to) {
                Text("Save both notes to change a judgment")
            } else if let source = session.graph.node(at: from), let target = session.graph.node(at: to) {
                if let versions, versions.evidence != source.revision || versions.target != target.revision {
                    Text("Notes changed. Reopen Uses to review.")
                } else {
                    if replaces {
                        Text(status?.claimRange == nil ? "Currently applies to the whole note" : "Currently applies to another passage")
                        Text("Replace it with a judgment for \(scope)")
                    } else {
                        Text("Review \(scope) in the target note")
                    }
                    Button(action: { change(.supports, source, target) }) {
                        Label(replaces ? "Replace with Supports" : (edge?.kind == .supports && needsCheck ? "Confirm Supports" : "Supports"),
                              systemImage: selected == .supports ? "checkmark" : "plus.circle")
                    }
                    .disabled(selected == .supports)
                    .accessibilityIdentifier("set-supports")
                    Button(action: { change(.contradicts, source, target) }) {
                        Label(replaces ? "Replace with Contradicts" : (edge?.kind == .contradicts && needsCheck ? "Confirm Contradicts" : "Contradicts"),
                              systemImage: selected == .contradicts ? "checkmark" : "minus.circle")
                    }
                    .disabled(selected == .contradicts)
                    .accessibilityIdentifier("set-contradicts")
                    if edge != nil && !replaces {
                        Divider()
                        Button("Remove Judgment from Note", role: .destructive) { change(nil, source, target) }
                            .accessibilityIdentifier("withdraw-judgment")
                    }
                }
            }
        } label: {
            if compact {
                Image(systemName: compactIcon)
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            } else {
                HStack(spacing: 3) {
                    Text(label)
                    Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold))
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 6)
                .frame(height: 26)
                .contentShape(Rectangle())
            }
        }
        .menuStyle(.button)
        .buttonStyle(WorkspaceToolStyle(color: compact && selected == nil && !needsCheck && !replaces ? WorkspaceTheme.muted : tint))
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Review \(scope)\n" + from.value + " → " + to.value)
        .accessibilityLabel("\(label), \(scope), \(direction)")
        .accessibilityValue(status.map { $0.label + (replaces ? " · Different scope" : "") } ?? "No judgment")
        .accessibilityIdentifier("judge-\(from.value)-\(to.value)")
    }

    private func change(_ kind: NoteMetadata.ReasoningKind?, _ source: IndexedNode, _ target: IndexedNode) {
        do { try session.changeJudgment(from: source, to: target, kind: kind, claim: kind == nil ? nil : claim) }
        catch { session.error = "Couldn’t change this judgment. \(error.localizedDescription)" }
    }
}

struct JudgmentUndoBar: View {
    let session: VaultSession

    var body: some View {
        if let change = session.judgmentUndo {
            HStack(spacing: 6) {
                Image(systemName: "checkmark").foregroundStyle(WorkspaceTheme.mint)
                Text("Judgment saved in \(change.from.name)").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button("Undo") {
                    do { try session.undoJudgment() }
                    catch { session.error = "Couldn’t undo the judgment. \(error.localizedDescription)" }
                }
                .accessibilityIdentifier("undo-judgment")
                .buttonStyle(.borderless)
            }
            .help(change.from.value + " → " + change.to.value)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .font(.callout)
            .background(WorkspaceTheme.mint.opacity(0.06))
        }
    }
}

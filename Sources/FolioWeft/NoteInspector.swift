import FolioWeftCore
import SwiftUI

extension View {
    /// A large save can update the file before its new edges are available.
    /// Prevent both mouse and accessibility actions on the previous evidence.
    func currentConnections(in session: VaultSession) -> some View {
        let updating = !session.indexingEdits.isEmpty
        return disabled(updating)
            .accessibilityHidden(updating)
            .overlay {
                if updating {
                    ZStack {
                        WorkspaceTheme.panel
                        if session.isRefreshing { ProgressView("Updating connections…") }
                        else { Button("Refresh Connections", action: session.requestRefresh) }
                    }
                }
            }
    }
}

struct NoteInspector: View {
    let session: VaultSession
    var openLocalGraph: (() -> Void)?
    var insertLink: ((RelatedNote) -> Void)?
    var reviewSearch: ((UUID?) -> Void)?
    var compareSearches: ((String?) -> Void)?
    var showsFiling = true
    var didOpenItem: () -> Void = {}
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connections")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WorkspaceTheme.text)
                        .accessibilityAddTraits(.isHeader)
                    if !showsFiling, let path = session.activeTabPath {
                        Text(session.title(for: path))
                            .font(.system(size: 11))
                            .foregroundStyle(WorkspaceTheme.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(path.value)
                    }
                }
                Spacer(minLength: 4)
                if !showsFiling {
                    Text(session.connections.count, format: .number)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(WorkspaceTheme.periwinkle)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(WorkspaceTheme.periwinkle.opacity(0.12), in: Capsule())
                        .accessibilityLabel("\(session.connections.count) connections")
                }
                if let reviewSearch {
                    Button { reviewSearch(nil) } label: {
                        Label("Suggestions", systemImage: "clock.arrow.circlepath")
                            .font(.system(size: 11.5, weight: .medium))
                            .padding(.horizontal, 6)
                            .frame(height: 26)
                    }
                    .buttonStyle(WorkspaceToolStyle())
                    .help("Review suggestions and manage local history for this vault")
                    .accessibilityIdentifier("suggestion-history")
                }
                if let openLocalGraph {
                    Button(action: openLocalGraph) {
                        Label("Local graph", systemImage: "point.3.connected.trianglepath.dotted")
                            .font(.system(size: 11.5, weight: .medium))
                            .padding(.horizontal, 6)
                            .frame(height: 26)
                    }
                    .buttonStyle(WorkspaceToolStyle())
                    .help("Follow links around this note")
                    .accessibilityIdentifier("open-local-graph")
                }
            }
            .padding(.horizontal, 14)
            .workspaceHeader()
            JudgmentUndoBar(session: session)
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    if !showsFiling, let reason = session.activeNote?.reason, !reason.isEmpty {
                        Text(reason)
                            .font(.callout)
                            .foregroundStyle(WorkspaceTheme.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 6)
                        WorkspaceTheme.line.frame(height: 1)
                    }
                    if let note = session.activeNote, let capturedWith = session.noteOpenAtCapture(of: note) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Open at capture")
                                .font(.system(size: 11))
                                .foregroundStyle(WorkspaceTheme.muted)
                            Button(session.title(for: capturedWith)) {
                                if session.openCapturedWith(capturedWith) { didOpenItem() }
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(WorkspaceTheme.accent)
                            .accessibilityIdentifier("open-capture-context")
                        }
                        .padding(.horizontal, 6)
                        WorkspaceTheme.line.frame(height: 1)
                    }

                    if let insertLink, let reviewSearch, let note = session.activeNote {
                        NoteDiscovery(session: session, path: note.path, insertLink: insertLink,
                                      review: reviewSearch, compare: compareSearches)
                            .id(session.resultsVersion)
                        WorkspaceTheme.line.frame(height: 1)
                    }
                    if showsFiling {
                        HStack(spacing: 6) {
                            Text("Saved connections")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(WorkspaceTheme.muted)
                                .accessibilityAddTraits(.isHeader)
                            if !session.connections.isEmpty {
                                Text(session.connections.count, format: .number)
                                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                                    .foregroundStyle(WorkspaceTheme.periwinkle)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(WorkspaceTheme.periwinkle.opacity(0.12), in: Capsule())
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 6)
                    }
                    connectionList
                    if !session.linkIssues.isEmpty {
                        WorkspaceTheme.line.frame(height: 1)
                        Text("Unresolved references")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(WorkspaceTheme.gold)
                            .padding(.horizontal, 6)
                        ForEach(Array(session.linkIssues.enumerated()), id: \.offset) { _, issue in
                            let status = switch issue.reason {
                            case .ambiguous: "Multiple matches"
                            case .unreadableTarget, .invalidUTF8: "Unreadable"
                            case .missing: "Missing"
                            case .unsupported: "Unsupported path"
                            case .malformedReasoning: "Invalid reasoning list"
                            case .malformedConcept: "Invalid concept definition"
                            }
                            Text("\(status) · \(issue.destination ?? "")")
                                .font(.caption)
                                .foregroundStyle(WorkspaceTheme.muted)
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }

            if showsFiling, let note = session.activeNote {
                Rectangle().fill(WorkspaceTheme.line).frame(height: 1)
                FilingControls(session: session)
                    .id(note.path)
            }
        }
        .background(WorkspaceTheme.panel)
        .currentConnections(in: session)
    }

    private var connectionList: some View {
        let rows = session.connections
        let qualifiers = GraphScene.qualifiers(for: rows.map(\.node))
        return LazyVStack(alignment: .leading, spacing: 4) {
            if rows.isEmpty {
                Text(session.activeNote == nil ? "Open a note to see its connections." : "No saved connections")
                    .font(.callout)
                    .foregroundStyle(WorkspaceTheme.muted)
                    .padding(.horizontal, 6)
            } else {
                ForEach(rows.indices, id: \.self) { index in
                    let connection = rows[index]
                    connectionRow(connection, index: index, qualifier: qualifiers[connection.node.path])
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("note-connections")
    }

    private func connectionRow(_ connection: IndexedConnection, index: Int, qualifier: String?) -> some View {
        let detail: String
        let icon: String
        let tone: Color
        switch connection.kind {
        case .incoming:
            switch connection.edge?.kind {
            case .supports:
                detail = "Supports this note"
                icon = "plus.circle"
                tone = WorkspaceTheme.mint
            case .contradicts:
                detail = "Contradicts this note"
                icon = "minus.circle"
                tone = WorkspaceTheme.gold
            default:
                detail = "Links to this note"
                icon = "arrow.down.left"
                tone = WorkspaceTheme.mint
            }
        case .outgoing:
            if let page = connection.edge?.page {
                detail = "Cites page \(page)"
                icon = "doc.richtext"
                tone = WorkspaceTheme.gold
            } else {
                switch connection.edge?.kind {
                case .supports:
                    detail = "This note supports it"
                    icon = "plus.circle"
                    tone = WorkspaceTheme.mint
                case .contradicts:
                    detail = "This note contradicts it"
                    icon = "minus.circle"
                    tone = WorkspaceTheme.gold
                default:
                    detail = "Linked from this note"
                    icon = "arrow.up.right"
                    tone = WorkspaceTheme.accent
                }
            }
        case .sharedSource:
            if let source = connection.sharedSource {
                detail = "Also cites \(session.title(for: source))"
            } else {
                detail = "Shared PDF"
            }
            icon = "doc.on.doc"
            tone = WorkspaceTheme.periwinkle
        }
        let attributed = connection.edge.map { $0.attributing(detail, status: session.judgmentStatus($0)) } ?? detail
        let label = connection.node.graphLabel
        let identity = qualifier != nil ? "\(label), \(connection.node.path.value)" : label
        return HStack(spacing: 4) {
            Button {
                if session.open(connection.node, page: connection.edge?.page) { didOpenItem() }
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(tone)
                        .frame(width: 16)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(qualifier.map { "\(label) · \($0)" } ?? label)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(WorkspaceTheme.text)
                            .lineLimit(3)
                        Text(attributed)
                            .font(.system(size: 11))
                            .foregroundStyle(WorkspaceTheme.muted)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 6)
                .padding(.leading, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(WorkspaceToolStyle())
            .help("\(label)\n\(connection.node.path.value)")
            .accessibilityLabel(identity)
            .accessibilityIdentifier("connection-row-\(connection.node.path.value)-\(index)")
            .accessibilityValue(attributed)

            if let first = session.activeNote?.path, connection.node.kind == .note {
                if first != connection.node.path, connection.kind != .sharedSource {
                    let edge = connection.edge
                    let isAuthored = edge?.kind == .supports || edge?.kind == .contradicts
                    let incoming = isAuthored ? edge?.from == connection.node.path : connection.node.isPassage
                    JudgmentMenu(session: session, from: incoming ? connection.node.path : first,
                                 to: incoming ? first : connection.node.path, compact: !showsFiling)
                }
                Button {
                    if session.selectExplanation(first: first, second: connection.node.path) {
                        openWindow(id: "explain-connection")
                    }
                } label: {
                    if showsFiling {
                        Text("Explain").font(.system(size: 11, weight: .medium))
                            .frame(height: 26).padding(.horizontal, 4)
                    } else {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 13))
                            .frame(width: 26, height: 26)
                    }
                }
                .buttonStyle(WorkspaceToolStyle(color: showsFiling ? WorkspaceTheme.accent : WorkspaceTheme.muted))
                .help("Explain connection with \(identity)")
                .accessibilityLabel("Explain connection with \(identity)")
                .accessibilityIdentifier("explain-connection-\(connection.node.path.value)-\(index)")
            }
        }
    }
}

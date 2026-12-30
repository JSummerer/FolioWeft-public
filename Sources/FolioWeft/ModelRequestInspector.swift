import AppKit
import FolioWeftCore
import SwiftUI
import UniformTypeIdentifiers

/// A displayed receipt is not a permanent export permission. Re-read the
/// original attempt after the save panel closes, before touching any output.
@MainActor
struct ModelRequestInspection {
    let request: PreparedModelRequest
    let reread: () async -> PreparedModelRequest?
    let isCurrent: () -> Bool

    func authorized() async -> Bool {
        guard !Task.isCancelled, isCurrent(), await reread() == request else { return false }
        return !Task.isCancelled && isCurrent()
    }
}

struct ModelRequestInspector: View {
    let inspection: ModelRequestInspection
    let title: String
    var explanation: ExplanationSession?

    struct Submission {
        let model: ReviewedModel
        let send: () -> Void
        var missingKey: Bool { model.provider.requiresKey && model.credentialID == nil }
    }
    var submission: Submission?

    private enum Part {
        case summary, context, request

        var filename: String {
            self == .context ? "folioweft-context.json" : "folioweft-request.json"
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var chosenPart: Part?
    @State private var notice: String?
    @State private var revoked = false
    @State private var export: Task<Void, Never>?

    private var part: Part { chosenPart ?? (submission == nil ? .context : .summary) }
    private var bytes: Data { part == .context ? inspection.request.contextJSON : inspection.request.requestJSON }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Picker("Request contents", selection: Binding(get: { part }, set: { chosenPart = $0 })) {
                    if submission != nil { Text("Summary").tag(Part.summary) }
                    Text("Context").tag(Part.context)
                    Text("Request").tag(Part.request)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: submission == nil ? 174 : 254)
                .disabled(revoked || export != nil)
                .accessibilityIdentifier("model-request-part")
            }

            if let submission {
                destination(submission.model)
            }

            ScrollView {
                Group {
                    if revoked {
                        Text("This request is no longer available. Review the current notes and source files.")
                    } else if part == .summary, let summary = try? JSONDecoder().decode(
                        ComparisonSummary.self, from: inspection.request.contextJSON) {
                        summary.contents
                    } else if part == .summary, let summary = try? JSONDecoder().decode(
                        FilingSummary.self, from: inspection.request.contextJSON) {
                        summary.contents
                    } else {
                        Text(verbatim: String(decoding: bytes, as: UTF8.self))
                            .font(.system(.caption, design: .monospaced))
                            .accessibilityIdentifier("model-request-json")
                    }
                }
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .background(WorkspaceTheme.canvas, in: RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7).strokeBorder(WorkspaceTheme.line, lineWidth: 1)
            }

            if let submission, !revoked {
                if submission.missingKey {
                    Label("Add an API key in Settings → Models before sending.", systemImage: "key")
                        .font(.callout).foregroundStyle(WorkspaceTheme.gold)
                } else if submission.model.credentialID != nil {
                    Label("Uses the saved Keychain key for this server.", systemImage: "key.fill")
                        .font(.callout).foregroundStyle(WorkspaceTheme.muted)
                        .accessibilityIdentifier("model-saved-key")
                }
            }

            HStack {
                if let notice {
                    Text(notice)
                        .font(.callout)
                        .foregroundStyle(WorkspaceTheme.muted)
                        .accessibilityIdentifier("model-request-notice")
                }
                Spacer()
                if part != .summary {
                    Button("Copy JSON", action: copy)
                        .disabled(revoked || export != nil)
                        .accessibilityIdentifier("copy-model-request")
                    Button("Save JSON…", action: save)
                        .disabled(revoked || export != nil)
                        .accessibilityIdentifier("save-model-request")
                }
                Button(submission == nil ? "Done" : "Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("close-model-request")
                if let submission {
                    Button("Send Once", action: submission.send)
                    .buttonStyle(.borderedProminent)
                    .disabled(revoked || export != nil || submission.missingKey)
                    .accessibilityIdentifier("send-comparison")
                }
            }
        }
        .padding(19)
        .frame(minWidth: 650, idealWidth: 720, minHeight: submission == nil ? 420 : 550)
        .background(WorkspaceTheme.panel)
        .onChange(of: part) { notice = nil }
        .onChange(of: explanation?.inspectionVersion, initial: true) {
            if !revoked && export == nil { validate {} }
        }
        .onDisappear {
            export?.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if !revoked && export == nil { validate {} }
        }
    }

    private func destination(_ model: ReviewedModel) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(model.name + " · " + model.modelID, systemImage: "network")
                .font(.headline)
            Text(verbatim: model.endpoint.absoluteString)
                .font(WorkspaceTheme.metadata).textSelection(.enabled)
                .accessibilityIdentifier("comparison-endpoint")
            Text(model.provider == .ollama
                 ? "Check that the model runs locally. Ollama can forward your notes to its cloud service."
                 : "The server may retain or forward this request. Charges may apply.")
                .font(.callout).foregroundStyle(WorkspaceTheme.muted)
            if !inspection.request.complete {
                Label("Some evidence was omitted to fit the model budget.", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(WorkspaceTheme.gold)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func copy() {
        validate {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            notice = pasteboard.setData(bytes, forType: .string) ? "JSON copied." : "Couldn’t copy the JSON."
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = part.filename
        guard panel.runModal() == .OK, let url = panel.url else { return }
        validate {
            do {
                try bytes.write(to: url, options: .atomic)
                notice = "JSON saved."
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    private func validate(_ deliver: @escaping @MainActor () -> Void) {
        export?.cancel()
        export = Task {
            let valid = await inspection.authorized()
            guard !Task.isCancelled else { return }
            export = nil
            guard valid else {
                revoked = true
                notice = "The notes, source or permissions changed."
                return
            }
            deliver()
        }
    }
}

private struct FilingSummary: Decodable {
    let noteBody: String
    let offeredFolders: [String]

    var contents: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Suggest a folder for this passage").font(.headline)
            Text(verbatim: noteBody)
            Divider()
            Text("Folder names included").font(.headline)
            Text(verbatim: offeredFolders.joined(separator: "\n")).font(WorkspaceTheme.metadata)
            Text("The model can suggest a folder or leave the passage in Inbox. You decide whether to move it.")
                .font(.callout).foregroundStyle(WorkspaceTheme.muted)
        }
        .accessibilityIdentifier("filing-summary")
    }
}

/// Read the bounded context itself. Never open notes again to fill in omitted text.
private struct ComparisonSummary: Decodable {
    struct Note: Decodable {
        let path: String
        let body: String
        let quote: String?
    }

    struct Relationships: Decodable {
        struct Endpoint: Decodable { let path: String }
        let endpoints: [Endpoint]
    }

    let question: String
    let notes: [Note]
    let relationships: Relationships?

    var contents: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: question).font(.headline)
            ForEach(notes, id: \.path) { note in
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: note.path).font(WorkspaceTheme.metadata).foregroundStyle(WorkspaceTheme.periwinkle)
                    if !note.body.isEmpty { Text(verbatim: note.body) }
                    if let quote = note.quote, !quote.isEmpty {
                        Text(verbatim: "“" + quote + "”").foregroundStyle(WorkspaceTheme.muted)
                    }
                }
            }
            Divider()
            if let relationships {
                let selected = Set(notes.map(\.path))
                let others = relationships.endpoints.map(\.path).filter { !selected.contains($0) }
                if !others.isEmpty {
                    Text("Other linked paths").font(.headline)
                    Text(verbatim: others.joined(separator: "\n")).font(WorkspaceTheme.metadata)
                }
                Text("Includes links, citation details and revision information. Request shows the exact JSON.")
                    .font(.callout).foregroundStyle(WorkspaceTheme.muted)
            } else {
                Text("Includes revisions without relationship data. Request shows the exact JSON.")
                    .font(.callout).foregroundStyle(WorkspaceTheme.muted)
            }
        }
        .accessibilityIdentifier("comparison-summary")
    }
}

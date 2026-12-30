import FolioWeftCore
import SwiftUI

struct ExplanationView: View {
    let vault: VaultSession
    let selectModels: () -> Void
    @Environment(\.openSettings) private var openSettings
    private var session: ExplanationSession { vault.explanation }
    @State private var arm = ExplanationArm.withRelationships
    @State private var inspected: ModelRequestInspection?
    @State private var inspectionUnavailable = false

    var body: some View {
        Group {
            if let selection = session.selection {
                explanation(selection)
            } else if let error = session.selectionError {
                ContentUnavailableView {
                    Label("Couldn’t open this connection", systemImage: "exclamationmark.circle")
                } description: {
                    Text(error).accessibilityIdentifier("explanation-error")
                }
            } else {
                ContentUnavailableView("Choose two notes", systemImage: "doc.on.doc")
            }
        }
        .frame(minWidth: 620, minHeight: 460)
        .background(WorkspaceTheme.canvas)
        .onChange(of: session.selectionID) {
            arm = .withRelationships
            inspected = nil
            inspectionUnavailable = false
        }
        .sheet(item: Binding(get: { session.review }, set: { if $0 == nil { session.cancelReview() } })) { review in
            ModelRequestInspector(
                inspection: ModelRequestInspection(
                    request: review.request,
                    reread: { await review.invocation.currentPreview },
                    isCurrent: { session.review?.id == review.id }),
                title: "Review comparison", explanation: session,
                submission: .init(model: review.destination) { session.confirm(review.id) })
                .id(review.id)
        }
        .sheet(isPresented: Binding(get: { inspected != nil }, set: { if !$0 { inspected = nil } })) {
            if let inspected {
                ModelRequestInspector(inspection: inspected, title: "Submitted Explanation", explanation: session)
            }
        }
    }

    private func explanation(_ selection: ExplanationSelection) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 16) {
                note(selection.first, position: "First note", identifier: "explanation-first-note")
                WorkspaceTheme.line.frame(width: 1)
                note(selection.second, position: "Second note", identifier: "explanation-second-note")
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(18)
            .background(WorkspaceTheme.panel)
            WorkspaceTheme.line.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    if let warning = session.selectionError {
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(WorkspaceTheme.gold)
                    } else {
                        sharedPDFs(selection)
                    }
                    assertions(between: selection.first, and: selection.second)
                    WorkspaceTheme.line.frame(height: 1)
                    VStack(alignment: .leading, spacing: 9) {
                        Text(ExplanationService.compareUseQuestion)
                            .font(.headline)
                            .accessibilityIdentifier("explanation-question")
                        HStack {
                            Group {
                                if let model = session.comparison {
                                    Label(model.name + " · " + model.modelID, systemImage: "network")
                                } else if let id = session.localID {
                                    Label("LM Studio · " + id, systemImage: "desktopcomputer")
                                } else {
                                    Text("Comparisons are off. Choose a model to run one.")
                                }
                            }
                            .font(.callout).foregroundStyle(WorkspaceTheme.muted)
                            .accessibilityIdentifier("explanation-provider")
                            Spacer()
                            Button("Models…") {
                                selectModels()
                                openSettings()
                            }
                            .controlSize(.small)
                            .accessibilityIdentifier("explanation-models")
                        }
                        HStack {
                            Picker("Relationship data", selection: $arm) {
                                ForEach(ExplanationArm.allCases, id: \.self) { arm in
                                    Text(arm.rawValue).tag(arm)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(width: 290)
                            .accessibilityIdentifier("explanation-relationship-mode")
                            Spacer(minLength: 10)
                            Button(session.comparison == nil ? "Run Comparison" : "Review Request…") {
                                inspectionUnavailable = false
                                session.run(arm)
                            }
                                .buttonStyle(.borderedProminent)
                                .disabled(session.running != nil || session.selectionError != nil ||
                                          (session.comparison == nil && session.localID == nil))
                                .accessibilityIdentifier("run-explanation")
                        }
                        result
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
            }
        }
    }

    @ViewBuilder private func assertions(between first: IndexedNode, and second: IndexedNode) -> some View {
        let edges = vault.graph.judgments(from: first.path).filter { $0.to == second.path }
            + vault.graph.judgments(from: second.path).filter { $0.to == first.path }
        if vault.graph.node(at: first.path)?.revision != first.revision ||
            vault.graph.node(at: second.path)?.revision != second.revision {
            Text("The saved notes changed. Reopen this comparison for current judgments.").foregroundStyle(WorkspaceTheme.gold)
        } else if !edges.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text("Recorded judgments").font(.headline)
                ForEach(edges.indices, id: \.self) { i in
                    let edge = edges[i]
                    let status = vault.judgmentStatus(edge)
                    let from = edge.from == first.path ? first : second
                    let to = edge.to == first.path ? first : second
                    let verb = edge.kind == .supports ? " supports " : " contradicts "
                    let scope = status.claimRange == nil ? "" : "a passage in "
                    let origin = first.title == second.title ? from.path.value : from.title
                    let target = first.title == second.title ? to.path.value : to.title
                    Text(verbatim: origin + verb + scope + target + " · " + status.reviewLabel)
                        .accessibilityIdentifier("explanation-judgment-\(i)")
                }
                Text("Confirmation records your assessment. Check the source before relying on a model’s interpretation.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .currentConnections(in: vault)
        }
    }

    private func sharedPDFs(_ selection: ExplanationSelection) -> some View {
        let links = selection.sharedPDFLinks
        let routes = selection.passageRoutes
        return VStack(alignment: .leading, spacing: 9) {
            Text(routes.isEmpty ? "Shared PDF links" : "PDF links").font(.headline)
            ForEach(routes, id: \.writing) { route in
                let writing = selection.first.path == route.writing ? selection.first : selection.second
                let passage = selection.first.path == route.passage ? selection.first : selection.second
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: writing.title + " → " + passage.title)
                        Text("Via saved passage · \(route.source.value) · page \(route.page)")
                            .font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("explanation-via-\(route.passage.value)")
                    }
                } icon: { Image(systemName: "text.quote") }
            }
            if links.isEmpty && routes.isEmpty {
                Text("No shared PDF path in the index.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("explanation-shared-sources")
            }
            ForEach(links, id: \.path) { link in
                let multiple = link.first.paths != link.second.paths || link.first.paths.count > 1
                Label {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(multiple ? "One indexed PDF at multiple paths" : link.path.value)
                            .textSelection(.enabled)
                            .accessibilityIdentifier("explanation-shared-source-\(link.path.value)")
                        let layout = multiple ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 18))
                        layout {
                            Text("First note · " + references(link.first, includePaths: multiple))
                                .accessibilityIdentifier("explanation-first-pages-\(link.path.value)")
                            Text("Second note · " + references(link.second, includePaths: multiple))
                                .accessibilityIdentifier("explanation-second-pages-\(link.path.value)")
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "doc.richtext")
                }
            }
            if links.count > 1 {
                Text("Different paths can point to copies of the same PDF.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func references(_ links: ExplanationSelection.SharedPDF.References, includePaths: Bool) -> String {
        pageLabels(links) + (includePaths ? " · " + links.paths.map(\.value).joined(separator: ", ") : "")
    }

    private func pageLabels(_ links: ExplanationSelection.SharedPDF.References) -> String {
        guard !links.pages.isEmpty else { return "file link only" }
        let prefix = links.pages.count == 1 ? "page " : "pages "
        return prefix + links.pages.map(String.init).joined(separator: ", ") + (links.hasFileLink ? " and a file link" : "")
    }

    @ViewBuilder private var result: some View {
        if let attempt = session.attempts[arm] {
            if !attempt.omissions.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Label("Omitted to fit the model budget", systemImage: "exclamationmark.triangle")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(WorkspaceTheme.gold)
                    ForEach(Array(attempt.omissions.enumerated()), id: \.offset) { _, omission in
                        Text(omission.description)
                            .font(.callout)
                            .foregroundStyle(WorkspaceTheme.text)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkspaceTheme.gold.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("explanation-omissions")
            }
            if let answer = attempt.response {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("Model interpretation").font(.headline)
                        Text(attempt.invocation?.destination?.name ?? "LM Studio")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(WorkspaceTheme.periwinkle)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(WorkspaceTheme.periwinkle.opacity(0.14), in: Capsule())
                    }
                    Text(answer)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("explanation-response")
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkspaceTheme.panel, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(WorkspaceTheme.line, lineWidth: 1)
                }
            }
            if let error = attempt.error {
                VStack(alignment: .leading, spacing: 4) {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(WorkspaceTheme.gold)
                        .accessibilityIdentifier("explanation-error")
                    if !attempt.attempted {
                        Text("No notes or relationship data were sent.")
                            .font(.callout)
                            .foregroundStyle(WorkspaceTheme.muted)
                            .accessibilityIdentifier("explanation-not-sent")
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkspaceTheme.gold.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            if attempt.attempted, let invocation = attempt.invocation {
                Button {
                    let selection = session.selectionID
                    Task {
                        let request = await invocation.lastAttemptedRequest
                        guard selection == session.selectionID else { return }
                        inspected = request.map { payload in
                            ModelRequestInspection(request: payload, reread: { await invocation.lastAttemptedRequest },
                                                   isCurrent: { selection == session.selectionID })
                        }
                        inspectionUnavailable = request == nil
                    }
                } label: {
                    Label("Inspect Submitted Request", systemImage: "doc.text.magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                }
                .buttonStyle(WorkspaceToolStyle())
                .accessibilityIdentifier("inspect-explanation-request")
                if inspectionUnavailable {
                    Text("The model request was attempted. Its contents are no longer available for inspection.")
                        .font(.callout)
                        .foregroundStyle(WorkspaceTheme.muted)
                }
            }
        }
        if session.running == arm {
            ProgressView("Comparing notes…")
                .controlSize(.small)
                .accessibilityIdentifier("explanation-running")
        } else if let running = session.running {
            Text("Running “\(running.rawValue)” in the other tab…")
                .font(.callout)
                .foregroundStyle(WorkspaceTheme.muted)
        }
    }

    private func note(_ node: IndexedNode, position: String, identifier: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(position).font(.caption).foregroundStyle(WorkspaceTheme.muted)
            Text(node.title)
                .font(.headline)
                .accessibilityIdentifier(identifier)
            Text(node.path.value).font(.caption).foregroundStyle(WorkspaceTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

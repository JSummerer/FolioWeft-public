import FolioWeftCore
import Foundation
import SwiftUI

struct GraphFilter: Equatable, Sendable {
    var query = ""
    var showPDFs = true
    var showOrphans = true

    func matchingNodes() -> (IndexedNode) -> Bool {
        let query = GraphNodeText.normalizedQuery(self.query)
        return { node in
            if !showPDFs && node.kind == .source { return false }
            return query.isEmpty || GraphNodeText(node).contains(query)
        }
    }

    func apply(to graph: IndexedGraph, anchor: VaultPath?) -> IndexedGraph {
        if query.isEmpty && showPDFs && showOrphans { return graph }
        let matches = matchingNodes()
        var included = Set(graph.nodes.lazy.filter { $0.path == anchor || matches($0) }.map(\.path))

        if !showOrphans {
            var linked = Set<VaultPath>()
            for edge in graph.edges where edge.from != edge.to && included.contains(edge.from) && included.contains(edge.to) {
                linked.insert(edge.from)
                linked.insert(edge.to)
            }
            if let anchor { linked.insert(anchor) }
            included.formIntersection(linked)
        }

        if included.count == graph.nodes.count { return graph }
        return graph.inducedSubgraph { included.contains($0) }
    }
}

struct GraphColorGroup: Equatable, Identifiable {
    let id = UUID()
    var query = ""
    var color: Color
}

/// One match per node in scene order. Keep path matching off the animation loop
/// and resolve each swatch once in the current light or dark appearance.
struct GraphPalette: Equatable, Sendable {
    static let empty = GraphPalette(swatches: [], matches: [])
    let swatches: [Color]
    let matches: [Int?]
    var isEmpty: Bool { matches.isEmpty }

    func group(at index: Int) -> Int? { matches.isEmpty ? nil : matches[index] }
    subscript(index: Int) -> Color? { group(at: index).map { swatches[$0] } }
}

struct GraphAppearance: Equatable {
    var colorByHub = true
    var showHubLabels = true
    var showArrows = true
    var lineWidth: CGFloat = 1
    var nodeSize: CGFloat = 1
    var labelThreshold: CGFloat = 1
    var motionEnabled = true
    var animateCamera = true
    var cloud = GraphCloudControls()
    var forces = GraphForces()
    var groups: [GraphColorGroup] = []

    func allowsMotion(reduceMotion: Bool) -> Bool {
        motionEnabled && !reduceMotion
    }

    func colors(for nodes: [IndexedNode]) -> GraphPalette {
        let rules = groups.compactMap { group -> (query: String, color: Color)? in
            let query = GraphNodeText.normalizedQuery(group.query)
            return query.isEmpty ? nil : (query, group.color)
        }
        guard !rules.isEmpty else { return .empty }
        let matches = nodes.map { node in
            let text = GraphNodeText(node)
            return rules.firstIndex { text.contains($0.query) }
        }
        guard matches.contains(where: { $0 != nil }) else { return .empty }
        return GraphPalette(swatches: rules.map(\.color), matches: matches)
    }
}

struct GraphNodeText {
    let path: String
    let label: String
    // Keep literal searches and existing color rules for a self-link heading.
    private let heading: String?

    init(_ node: IndexedNode) {
        path = node.path.value.folding(options: .caseInsensitive, locale: nil)
        let display = node.graphLabel
        label = display.folding(options: .caseInsensitive, locale: nil)
        heading = !node.isPassage && node.title != display
            ? node.title.folding(options: .caseInsensitive, locale: nil) : nil
    }

    static func normalizedQuery(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: .caseInsensitive, locale: nil)
    }

    func contains(_ query: String) -> Bool {
        path.contains(query) || label.contains(query) || heading?.contains(query) == true
    }

    func isTitle(_ query: String) -> Bool { label == query || heading == query }
}

struct GraphOptions: View {
    static let width: CGFloat = 260
    @Binding var filter: GraphFilter
    @Binding var appearance: GraphAppearance
    var isLocalScope = false
    var spatial = false
    let close: () -> Void
    let memory: GraphMemory?
    let whole: Bool
    let motion: GraphMotion?
    let fit: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var contentHeight: CGFloat = .infinity
    @FocusState private var filterFocused: Bool
    @FocusState private var focusedGroup: GraphColorGroup.ID?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    if spatial {
                        GraphSettingsSection("Cloud controls", icon: "computermouse", tint: WorkspaceTheme.accent) {
                            GraphCloudSettings()
                        }
                        Divider()
                    }
                    GraphSettingsSection("Filters", icon: "line.3.horizontal.decrease.circle", tint: WorkspaceTheme.accent) { filters }
                    Divider()
                    GraphSettingsSection("Color groups", icon: "paintpalette", tint: WorkspaceTheme.mint) { groups }
                    Divider()
                    GraphSettingsSection("Appearance", icon: "circle.lefthalf.filled", tint: WorkspaceTheme.periwinkle) { display }
                    if !spatial {
                        Divider()
                        GraphSettingsSection("Forces", icon: "move.3d", tint: WorkspaceTheme.gold) { forces }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: contentHeight)
        }
        .frame(maxWidth: Self.width)
        .font(.system(size: 12))
        .foregroundStyle(WorkspaceTheme.text)
        .controlSize(.small)
        .toggleStyle(.switch)
        .background(WorkspaceTheme.panel, in: shape)
        .overlay { shape.strokeBorder(WorkspaceTheme.line).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
        .onExitCommand(perform: close)
    }

    private var resetAppearance: GraphAppearance {
        var defaults = GraphAppearance()
        if spatial {
            defaults.forces = appearance.forces
            defaults.motionEnabled = appearance.motionEnabled
        } else {
            defaults.animateCamera = appearance.animateCamera
        }
        return defaults
    }

    private var header: some View {
        HStack(spacing: 2) {
            Text("Graph settings")
                .font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 0)
            Button {
                filter = GraphFilter()
                appearance = resetAppearance
            } label: {
                Image(systemName: "arrow.counterclockwise").frame(width: 24, height: 24)
            }
            .disabled(filter == GraphFilter() && appearance == resetAppearance)
            .help(spatial ? "Reset filters, color groups and appearance" : "Reset filters, color groups, appearance and forces")
            .accessibilityLabel("Reset Graph Settings")
            .accessibilityIdentifier("graph-reset")
            Button(action: close) {
                Image(systemName: "xmark").frame(width: 24, height: 24)
            }
            .help("Close graph settings")
            .accessibilityLabel("Close Graph Settings")
            .accessibilityIdentifier("graph-close-settings")
        }
        .buttonStyle(WorkspaceToolStyle())
        .padding(.leading, 12)
        .padding(.trailing, 7)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var filters: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(WorkspaceTheme.muted).accessibilityHidden(true)
            WorkspaceTextInput(title: "Filter Graph", text: $filter.query, prompt: "Filter by label or path")
                .focused($filterFocused)
                .accessibilityIdentifier("graph-filter-query")
            if !filter.query.isEmpty {
                Button { filter.query = ""; filterFocused = true } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 18, height: 20)
                }
                .buttonStyle(WorkspaceToolStyle())
                .accessibilityLabel("Clear Graph Search")
            }
        }
        .controlSize(.regular)
        .padding(.horizontal, 8)
        .frame(height: 30)
        .workspaceField(focused: filterFocused)
        toggle("Show PDFs", isOn: $filter.showPDFs, identifier: "graph-show-pdfs")
        toggle("Show isolated nodes", isOn: $filter.showOrphans, identifier: "graph-show-orphans")
            .disabled(isLocalScope)
            .help(isLocalScope
                  ? "Applies in Global view; Local view shows only notes connected to the active note."
                  : "Show notes and PDFs without a link to another visible item, including self-links only.")
    }

    @ViewBuilder private var display: some View {
        if !isLocalScope {
            toggle("Color notes by hub", isOn: $appearance.colorByHub, identifier: "graph-hub-colors")
                .help("In larger global graphs, give notes around well-connected files a shared color. Color groups take priority.")
            toggle("Label hubs at a distance", isOn: $appearance.showHubLabels, identifier: "graph-hub-labels")
                .help("Keep a few well-connected file names visible as you zoom out.")
        }
        toggle("Show arrows", isOn: $appearance.showArrows, identifier: "graph-show-arrows")
        slider("Label fade threshold", value: $appearance.labelThreshold, identifier: "graph-label-threshold")
            .help("Lower values reveal labels sooner as you zoom in.")
        slider("Node size", value: $appearance.nodeSize, minimum: 0.5, identifier: "graph-node-size")
        slider("Line thickness", value: $appearance.lineWidth, minimum: 0.5, identifier: "graph-line-width")
        let enabled = spatial ? $appearance.animateCamera : $appearance.motionEnabled
        toggle(spatial ? "Animate camera" : "Animate movement", isOn: reduceMotion ? .constant(false) : enabled,
               identifier: spatial ? "graph-camera-motion" : "graph-motion")
            .help(spatial ? "Move through Cloud when you choose a file or return." : "Let connected nodes follow when you drag or change forces.")
            .disabled(reduceMotion)
        if reduceMotion {
            Text("Reduce Motion is on in System Settings.")
                .font(.caption)
                .foregroundStyle(WorkspaceTheme.muted)
        }
        if !spatial { layoutControls }
    }

    @ViewBuilder private var layoutControls: some View {
        if whole {
            Text(memory?.warning ?? (memory?.enabled == true
                 ? "This Mac remembers file positions in the Global graph."
                 : "Positions last for this tab. Workspace restore is off or unavailable."))
                .font(.caption)
                .foregroundStyle(WorkspaceTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("graph-memory")
        }
        Button {
            fit()
            motion?.startLayout(reversible: whole)
        } label: {
            Label(whole ? "Rearrange graph" : "Replay layout", systemImage: whole ? "arrow.triangle.2.circlepath" : "play.fill")
                .frame(maxWidth: .infinity)
        }
        .controlSize(.regular)
        .buttonStyle(.borderedProminent)
        .disabled(motion == nil || (!whole && !appearance.allowsMotion(reduceMotion: reduceMotion)))
        .help(whole ? "Lay out all files again. Undo before dragging or changing forces." : "Replay the graph layout")
        .accessibilityIdentifier("graph-animate")
        if let motion, let edit = motion.undoableEdit, whole || edit == .drag {
            Button {
                if edit == .rearrangement { fit() }
                motion.undoLayout()
            } label: {
                Label(edit == .drag ? "Undo last drag" : "Undo rearrangement", systemImage: "arrow.uturn.backward")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.regular)
            .accessibilityIdentifier(edit == .drag ? "graph-undo-drag" : "graph-undo-layout")
        }
    }

    @ViewBuilder private var forces: some View {
        slider("Center force", value: $appearance.forces.center, identifier: "graph-force-center")
            .help("Pull nodes toward the center.")
        slider("Repel force", value: $appearance.forces.repel, identifier: "graph-force-repel")
            .help("Push nodes away from each other.")
        slider("Link force", value: $appearance.forces.link, identifier: "graph-force-link")
            .help("Adjust how strongly links pull their endpoints together.")
        slider("Link distance", value: $appearance.forces.distance, identifier: "graph-force-distance")
            .help("Adjust the preferred distance between linked nodes.")
    }

    private func toggle(_ title: String, isOn: Binding<Bool>, identifier: String) -> some View {
        Toggle(isOn: isOn) {
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier(identifier)
    }

    private func slider<Value: BinaryFloatingPoint>(
        _ title: String, value: Binding<Value>, minimum: Value = 0.25, identifier: String
    ) -> some View where Value.Stride: BinaryFloatingPoint {
        GraphPercentageSlider(title: title, value: value, range: minimum...2, identifier: identifier)
    }

    @ViewBuilder private var groups: some View {
        if appearance.groups.count > 1 {
            Text("First match wins.")
                .font(.caption)
                .foregroundStyle(WorkspaceTheme.muted)
        }
        ForEach($appearance.groups) { $group in
            HStack(spacing: 5) {
                let index = appearance.groups.firstIndex { $0.id == group.id } ?? 0
                let suffix = index == 0 ? "" : "-\(index + 1)"
                ColorPicker("Group color", selection: $group.color, supportsOpacity: false)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityIdentifier("graph-group-color" + suffix)
                WorkspaceTextInput(title: "Group match", text: $group.query, prompt: "Label or path")
                    .accessibilityIdentifier("graph-group-query" + suffix)
                    .focused($focusedGroup, equals: group.id)
                    .padding(.horizontal, 6)
                    .frame(height: 25)
                    .workspaceField(focused: focusedGroup == group.id, radius: 5)
                groupActions(for: group.id, index: index, suffix: suffix)
                    .buttonStyle(.borderless)
            }
        }
        Button(action: addGroup) {
            Label("Add Group", systemImage: "plus").frame(maxWidth: .infinity)
        }
        .controlSize(.regular)
        .buttonStyle(.bordered)
        .accessibilityIdentifier("graph-add-group")
        .help("Color nodes with matching labels or paths")
    }

    @ViewBuilder
    private func groupActions(for id: GraphColorGroup.ID, index: Int, suffix: String) -> some View {
        if appearance.groups.count > 1 {
            Button { moveGroup(id, by: -1) } label: { Image(systemName: "chevron.up") }
                .disabled(index == 0)
                .help("Move up")
                .accessibilityLabel("Move Group Up")
                .accessibilityIdentifier("graph-group-up" + suffix)
            Button { moveGroup(id, by: 1) } label: { Image(systemName: "chevron.down") }
                .disabled(index == appearance.groups.indices.last)
                .help("Move down")
                .accessibilityLabel("Move Group Down")
                .accessibilityIdentifier("graph-group-down" + suffix)
        }
        Button {
            appearance.groups.removeAll { $0.id == id }
        } label: { Image(systemName: "xmark") }
        .help("Remove group")
        .accessibilityLabel("Remove Group")
        .accessibilityIdentifier("graph-group-remove" + suffix)
    }

    private func moveGroup(_ id: GraphColorGroup.ID, by offset: Int) {
        guard let index = appearance.groups.firstIndex(where: { $0.id == id }),
              appearance.groups.indices.contains(index + offset)
        else { return }
        appearance.groups.swapAt(index, index + offset)
    }

    private func addGroup() {
        let palette: [Color] = [.blue, .purple, .orange, .teal, .pink, .indigo]
        let color = palette.first { color in
            !appearance.groups.contains { $0.color == color }
        } ?? palette[appearance.groups.count % palette.count]
        let group = GraphColorGroup(color: color)
        appearance.groups.append(group)
        focusedGroup = group.id
    }
}

struct GraphPercentageSlider<Value: BinaryFloatingPoint>: View where Value.Stride: BinaryFloatingPoint {
    let title: String
    @Binding var value: Value
    let range: ClosedRange<Value>
    var step: Value.Stride? = nil
    let identifier: String

    var body: some View {
        let percent = Double(value).formatted(.percent.precision(.fractionLength(0)))
        VStack(spacing: 2) {
            HStack {
                Text(title)
                Spacer(minLength: 4)
                Text(percent).monospacedDigit().foregroundStyle(WorkspaceTheme.muted)
            }
            .accessibilityHidden(true)
            Group {
                if let step {
                    Slider(value: $value, in: range, step: step)
                } else {
                    Slider(value: $value, in: range)
                }
            }
            .accessibilityLabel(title)
            .accessibilityValue(percent)
            .accessibilityIdentifier(identifier)
        }
    }
}

private struct GraphSettingsSection<Content: View>: View {
    let title: String
    let icon: String
    let tint: Color
    let content: Content
    @State private var expanded = true

    init(_ title: String, icon: String, tint: Color, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.tint = tint
        self.content = content()
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 9) { content }
                .padding(.top, 6)
                .padding(.bottom, 3)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(tint).frame(width: 15).accessibilityHidden(true)
                Text(title)
            }
            .font(.system(size: 13, weight: .semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

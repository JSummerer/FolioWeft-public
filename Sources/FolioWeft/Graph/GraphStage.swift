import FolioWeftCore
import SwiftUI

/// The picture in one graph tab. It stays up until its replacement is ready,
/// and the replacement moves on from what was on screen.
@MainActor @Observable
final class GraphStage {
    struct Picture {
        let id = UUID()
        let preview = GraphMenuPreview()
        let depth = GraphDepthLoader()
        let mesh: GraphMeshCache
        let layout: GraphLayout
        let motion: GraphMotion
        fileprivate(set) var reading: GraphReading
        fileprivate(set) var colors: GraphPalette
        fileprivate var groups: [GraphColorGroup]
        /// Shows a complete arrangement, perhaps with some files hidden. A narrow filter has a layout of its own.
        fileprivate let basedOnArrangement: Bool
        @MainActor fileprivate var followsArrangement: Bool {
            layout.isComplete || (basedOnArrangement && !motion.recalculated)
        }
        var scene: GraphScene { layout.scene }
        @MainActor fileprivate var arrangement: GraphArrangement {
            GraphArrangement(scene: scene, vault: layout.request.graph, centers: motion.arrangement, bounds: motion.framing)
        }
    }

    private(set) var picture: Picture?
    let steering: GraphSteering
    let highlight: GraphHighlight
    /// One display clock for everything that moves in this tab.
    let clock: GraphClock
    /// Carried from one frame to the next. Changing it draws nothing by itself.
    @ObservationIgnored var placement = GraphPlacement()
    @ObservationIgnored var paneSize = CGSize.zero
    /// The whole vault and the last local graph as arranged. A filter or the other scope is a detour.
    @ObservationIgnored private var kept: [GraphScope: GraphArrangement] = [:]
    @ObservationIgnored private weak var memory: GraphMemory?
    // A verified rename can occur while the tab is in the background.
    @ObservationIgnored var needsMapReload = false
    // The last request wins, in whatever order the worker answers.
    @ObservationIgnored private var active: VaultPath?
    @ObservationIgnored private var appearance = GraphAppearance()

    init(clock: GraphClock = GraphClock()) {
        self.clock = clock
        steering = GraphSteering(clock: clock)
        highlight = GraphHighlight(clock: clock)
    }

    func show(_ request: GraphLayout.Request?, active: VaultPath?, appearance: GraphAppearance, animate: Bool,
              memory: GraphMemory? = nil) async {
        self.memory = memory
        self.active = active
        self.appearance = appearance
        steering.animates = animate
        if let request, picture?.layout.matches(request) != true {
            await replace(with: request, animate: animate)
        } else if request == nil {
            keepArrangement()
            picture = nil
        }
        await catchUp()
    }

    /// Opening another note changes which pages the PDFs lead to, not the global layout.
    func read(for active: VaultPath?) async {
        self.active = active
        await catchUp()
    }

    /// Stop the view for a drag and return it as it is on screen.
    func hold(size: CGSize) -> GraphViewport? {
        guard let picture else { return nil }
        let motion = picture.motion
        steering.move(to: steering.camera)
        motion.hold()
        return picture.scene.viewport(size: size, bounds: motion.bounds, camera: steering.camera)
    }

    /// Go straight to where everything was heading. A hidden or closed tab does not move.
    func arrive() {
        steering.arrive()
        highlight.arrive()
    }

    /// Camera only. Fitting a set never discards the rest of the map.
    func fit(_ indices: some Collection<Int>, in shown: Picture) {
        guard picture?.id == shown.id, paneSize != .zero, !indices.isEmpty else { return }
        let viewport = shown.scene.viewport(size: paneSize, bounds: shown.motion.bounds, camera: steering.camera)
        var target = steering.camera
        target.frame(indices.map { shown.motion.centers[$0] }, in: viewport, maximum: shown.scene.maximumZoom)
        steering.travel(to: target, over: 0.4)
    }

    func color(_ appearance: GraphAppearance) async {
        self.appearance = appearance
        await catchUp()
    }

    private func replace(with request: GraphLayout.Request, animate: Bool) async {
        let before = picture
        // Coming back from a filter, the other scope or an empty tab, by whatever route.
        let carriesOn = before?.layout.isComplete == true && before?.layout.request.anchor == request.anchor
        let overview = carriesOn ? nil : kept[request.anchor == nil ? .global : .local]
        let groups = appearance.groups
        let resume = request.anchor == nil && (needsMapReload || (!carriesOn && overview == nil))
        let saved = resume ? await memory?.open(for: self) : nil
        guard let next = await GraphLayoutWorker.shared.picture(request, continuing: before?.arrangement,
                                                                returningTo: saved == nil ? overview : nil,
                                                                partial: before?.followsArrangement == true, active: active,
                                                                appearance: appearance, saved: saved),
              !Task.isCancelled else { return }
        // Another caller got here first. Its files have other indices.
        guard picture?.id == before?.id else { return await replace(with: request, animate: animate) }
        keepArrangement()
        let scene = next.layout.scene
        let sameView = before?.layout.request.hasSameView(as: request) == true
        let motion: GraphMotion
        if let before, before.scene.id == scene.id {
            // Only text changed. The canvas, a drag and any motion carry on.
            motion = before.motion
        } else {
            motion = GraphMotion(clock: clock)
            let start = next.carried.map { carried in
                start(at: carried, in: scene, origins: next.origins.kept, after: next.returns ? nil : before?.motion,
                      sameView: sameView)
            }
            // Every file moves on from where it was drawn.
            let entrance = animate ? before.map { before in
                GraphMotion.Entrance(centers: next.origins.sources.map { $0.map { before.motion.centers[$0] } },
                                     bounds: before.motion.bounds, growth: next.origins.growth(after: before.motion.growth))
            } : nil
            before?.motion.stop()
            motion.configure(scene: scene, settings: .init(visible: true, animate: animate, forces: appearance.forces),
                             start: start, entrance: entrance)
        }
        picture = Picture(mesh: GraphMeshCache(), layout: next.layout, motion: motion,
                          reading: next.reading, colors: next.colors, groups: groups,
                          basedOnArrangement: next.returns
                              || next.carried != nil && before?.followsArrangement == true)
        if request.anchor == nil && next.layout.isComplete {
            needsMapReload = false
            motion.didSettle = { [weak self] in
                guard let self else { return }
                self.memory?.capture(from: self)
            }
            if !motion.isRunning { memory?.capture(from: self) }
        }
        if before == nil {
            steering.move(to: GraphCamera())
        } else if !sameView || before?.scene.usesOverviewLayout != scene.usesOverviewLayout {
            steering.travel(to: GraphCamera(), over: GraphMotion.Entrance.duration)
        } else if steering.destination.zoom > scene.maximumZoom {
            steering.travel(over: GraphMotion.Entrance.duration) { $0.zoom(by: 1, maximum: scene.maximumZoom) }
        }
    }

    private func start(at carried: [CGPoint], in scene: GraphScene, origins: [Int?], after current: GraphMotion?,
                       sameView: Bool) -> GraphMotion.Start {
        var centers = carried
        guard let current else { return .init(centers: centers, bounds: scene.fittedBounds(centers)) }
        // Files can move while the next picture is prepared.
        let rest = current.arrangement
        for (index, old) in origins.enumerated() {
            if let old { centers[index] = rest[old] }
        }
        var bounds = sameView ? current.framing : scene.fittedBounds(centers)
        // Make room for a new file, but never shift a closer view.
        if sameView, steering.isAtFit {
            for (index, old) in origins.enumerated() where old == nil {
                bounds = bounds.union(GraphScene.margin(around: centers[index]))
            }
        }
        return .init(centers: centers, bounds: bounds, rounds: current.remaining, fits: current.autoFit)
    }

    /// A new picture can arrive with an older note's pages or older colors. An
    /// answer only counts for the picture and the question it was prepared for.
    private func catchUp() async {
        while !Task.isCancelled, let shown = picture {
            if shown.reading.activePath != active {
                let reading = await GraphLayoutWorker.shared.reading(shown.layout, active: active)
                if let reading, picture?.id == shown.id, reading.activePath == active { picture?.reading = reading }
            } else if shown.groups != appearance.groups {
                let groups = appearance.groups
                let colors = await GraphLayoutWorker.shared.colors(appearance, in: shown.layout.graph)
                guard !Task.isCancelled, picture?.id == shown.id, groups == appearance.groups else { continue }
                picture?.colors = colors
                picture?.groups = groups
            } else {
                return
            }
        }
    }

    private func keepArrangement() {
        guard let picture, picture.layout.isComplete else { return }
        memory?.capture(from: self)
        kept[picture.layout.request.anchor == nil ? .global : .local] = picture.arrangement
    }
}

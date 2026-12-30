import Foundation
import Observation

/// Owns the mutable solver off the main thread.
private actor GraphSimulationWorker {
    // Keep allocation of simulation buffers on the worker, even on first use.
    private let scene: GraphScene
    private let start: [CGPoint]
    private lazy var solver = GraphSimulation(centers: start, springs: scene.springs,
                                               anchor: scene.anchorIndex, spacing: GraphScene.overviewSpacing)

    init(scene: GraphScene, centers: [CGPoint]) {
        self.scene = scene
        start = centers
    }

    func step(forces: GraphForces, drag: (index: Int, point: CGPoint)?, heat: Double) -> [CGPoint] {
        solver.step(forces: forces, drag: drag, heat: heat)
        return solver.centers
    }

    /// Nothing is shown until the end, for Reduce Motion.
    func settle(forces: GraphForces, rounds: Int, of total: Int) -> [CGPoint]? {
        for remaining in stride(from: rounds, to: 0, by: -1) {
            if Task.isCancelled { return nil }
            solver.step(forces: forces, drag: nil, heat: Double(remaining) / Double(total))
        }
        return solver.centers
    }
}

/// Files grow to their size in the new picture. A new one also fades in.
struct GraphGrowth: Equatable {
    /// Size and opacity in the previous picture as a share of the final ones.
    /// Zero for a new file. Empty if all of them stay as they are.
    var start: [SIMD2<Double>] = []
    var progress: CGFloat = 1

    /// Size and opacity in this frame.
    func share(_ index: Int) -> SIMD2<Double> {
        start.isEmpty ? .one : start[index] + (.one - start[index]) * Double(progress)
    }

    func size(_ index: Int) -> CGFloat { share(index).x }
    func opacity(_ index: Int) -> CGFloat { share(index).y }
    var now: [SIMD2<Double>] { start.indices.map(share) }
}

/// Only settled coordinates can become part of the local workspace.
@MainActor @Observable
final class GraphMotion {
    struct Settings: Equatable {
        var visible: Bool
        var animate: Bool
        var forces: GraphForces
    }

    /// An arrangement carried over from the previous picture, with any
    /// movement it had left.
    struct Start {
        let centers: [CGPoint]
        let bounds: CGRect
        var rounds = 0
        var fits = false
    }

    /// What was on screen a moment ago. The new picture moves on from there.
    struct Entrance {
        static let duration: TimeInterval = 0.42
        /// Nil for a file without a place in the previous picture. Empty if nothing moves.
        fileprivate(set) var centers: [CGPoint?]
        let bounds: CGRect
        /// See `GraphGrowth.start`.
        let growth: [SIMD2<Double>]
        fileprivate var began: TimeInterval?

        init(centers: [CGPoint?] = [], bounds: CGRect, growth: [SIMD2<Double>] = []) {
            self.centers = centers
            self.bounds = bounds
            self.growth = growth
        }
    }

    /// Where to draw each file in this frame, and how large.
    private(set) var centers: [CGPoint] = []
    private(set) var bounds = CGRect.zero
    private(set) var growth = GraphGrowth()

    enum LayoutEdit { case drag, rearrangement }
    private typealias Placement = (centers: [CGPoint], bounds: CGRect)
    private var previousLayout: (edit: LayoutEdit, placement: Placement)?
    var undoableEdit: LayoutEdit? { previousLayout?.edit }
    @ObservationIgnored private let clock: GraphClock
    @ObservationIgnored var didSettle: (() -> Void)?
    @ObservationIgnored private(set) var recalculated = false
    @ObservationIgnored private var scene: GraphScene?
    @ObservationIgnored private var settings = Settings(visible: false, animate: false, forces: GraphForces())
    @ObservationIgnored private var pin: (index: Int, point: CGPoint)?
    @ObservationIgnored private var drop: (index: Int, point: CGPoint)?
    @ObservationIgnored private var pull: GraphPull?
    @ObservationIgnored private var entrance: Entrance?
    @ObservationIgnored private(set) var autoFit = false
    @ObservationIgnored private(set) var remaining = 0
    private static let rounds = 60

    // The solver takes sixty steps a second on every display. Frames fall between the last two.
    private static let interval: TimeInterval = 1 / 60
    @ObservationIgnored private var older: Placement = ([], .zero)
    @ObservationIgnored private var newer: Placement = ([], .zero)
    @ObservationIgnored private var stepped: TimeInterval?
    @ObservationIgnored private var worker: GraphSimulationWorker?
    @ObservationIgnored private var step: Task<Void, Never>?
    @ObservationIgnored private var solved: [CGPoint]?
    @ObservationIgnored private var sent: (index: Int, point: CGPoint)?

    init(clock: GraphClock = GraphClock()) { self.clock = clock }

    var isRunning: Bool { clock.isRunning(self) || (step != nil && !settings.animate) }
    var movingNode: Bool { pull != nil || pin != nil }
    /// Where the files rest, without the way there from the previous picture.
    var arrangement: [CGPoint] { newer.centers }
    var framing: CGRect { newer.bounds }

    func configure(scene: GraphScene, settings new: Settings, start: Start? = nil, entrance: Entrance? = nil) {
        let fresh = self.scene?.id != scene.id
        let changed = settings.forces != new.forces
        if fresh { recalculated = false } else if changed { recalculated = true }
        if fresh || changed { previousLayout = nil }
        if fresh {
            stop()
        } else if let pull, changed || settings.animate != new.animate {
            if !pull.released {
                newer.centers[pull.index] = pull.point
                self.pull = nil
            }
            stop()
        } else if settings.animate != new.animate, pin != nil {
            // Nothing but the pointer moves a file in the owner's hand.
            stop()
        } else if settings.animate != new.animate || !new.visible {
            // The remaining rounds still count, shown or not.
            pause()
        }
        settings = new
        if fresh {
            self.scene = scene
            newer = (start?.centers ?? scene.centers, start?.bounds ?? scene.bounds)
            older = newer
            (centers, bounds) = newer
            if new.animate, let entrance { enter(from: entrance) }
        }
        if fresh, let start {
            autoFit = start.fits
            remaining = start.rounds
            runIfNeeded()
        } else if fresh && new.animate {
            seedLayout(scene)
        } else if changed || (fresh && new.forces != GraphForces()) {
            relax(fitting: true)
        } else {
            runIfNeeded()
        }
    }

    /// Replay from a slightly contracted seed, letting the actual forces move
    /// the clusters into place. A local anchor stays at the origin.
    func startLayout(reversible: Bool = false) {
        guard settings.visible, settings.animate || reversible, let scene, scene.nodes.count > 1 else { return }
        recalculated = true
        if reversible && undoableEdit != .rearrangement { previousLayout = (.rearrangement, newer) }
        if !settings.animate {
            stop()
            newer = (scene.centers, scene.bounds)
            older = newer
            (centers, bounds) = newer
            if settings.forces == GraphForces() { didSettle?() } else { relax(fitting: true) }
            return
        }
        let seen = Entrance(centers: centers, bounds: bounds, growth: growth.now)
        stop()
        enter(from: seen)
        seedLayout(scene)
    }

    /// Return to the last settled map, including a whole branch still in motion.
    func undoLayout() {
        guard settings.visible, let previousLayout else { return }
        let seen = Entrance(centers: centers, bounds: bounds, growth: growth.now)
        self.previousLayout = nil
        stop()
        newer = previousLayout.placement
        older = newer
        if settings.animate {
            enter(from: seen)
            runIfNeeded()
        } else {
            (centers, bounds) = newer
        }
        didSettle?()
    }

    private func seedLayout(_ scene: GraphScene) {
        guard scene.nodes.count > 1 else { return runIfNeeded() }
        newer = (scene.centers.map { CGPoint(x: $0.x * 0.79, y: $0.y * 0.79) }, scene.bounds)
        older = newer
        draw(progress: 0, phase: 1)
        relax(fitting: true)
    }

    func drag(_ index: Int, to point: CGPoint, precise: Bool = false) {
        guard settings.visible, centers.indices.contains(index), point.x.isFinite, point.y.isFinite else { return }
        if previousLayout != nil { previousLayout = nil }
        // A Global gesture behaves the same either side of the overview
        // layout cutoff. Local keeps its solver and the active-note anchor.
        if let scene, precise || scene.anchorIndex == nil {
            // Stop the solver, never the incoming files. The first frames
            // of an import can still have a hundred files on one point.
            if pull?.index != index || pull?.released == true {
                let follows = settings.animate && !precise && (entrance?.centers.isEmpty != false || pull != nil)
                let arriving = entrance != nil || pull != nil
                    ? Entrance(centers: centers, bounds: bounds, growth: growth.now) : nil
                if arriving == nil, pull == nil, isRunning { newer = (centers, bounds) }
                stop()
                if let arriving {
                    enter(from: arriving)
                    entrance?.centers[index] = nil
                }
                pull = GraphPull(index: index, centers: centers, scene: scene,
                                 link: settings.forces.link, follows: follows)
            }
            pull?.drag(to: point)
            centers[index] = point
            if settings.animate { runIfNeeded() }
            return
        }
        if !settings.animate { stop() }
        drop = nil
        pin = (index, point)
        // Follow the pointer now. The next frame may be a few milliseconds away.
        // Wherever this file came from, it is here now.
        if entrance?.centers.isEmpty == false { entrance?.centers[index] = nil }
        centers[index] = point
        older.centers[index] = point
        newer.centers[index] = point
        if settings.animate { relax(fitting: false) }
    }

    func release() {
        if pull?.released == false {
            // Until release, newer still contains the resting positions from
            // before this drag. Retain one snapshot, even on a quick re-grab.
            if scene?.anchorIndex == nil { previousLayout = (.drag, newer) }
            pull?.release(into: &newer.centers)
            older = newer
            if settings.animate { runIfNeeded() } else { stop() }
            didSettle?()
            return
        }
        guard pin != nil else { return }
        // Give the worker the final pointer position exactly once. Neighbors
        // retain their velocity even for a fast down-drag-up between two steps.
        drop = settings.animate ? pin : nil
        pin = nil
        if settings.animate { relax(fitting: false) } else { didSettle?() }
    }

    /// Keep the framing on screen, even on the way from another picture. A file
    /// in the owner's hand must not slide away from the pointer.
    func hold() {
        autoFit = false
        older.bounds = bounds
        newer.bounds = bounds
        // The pace depends on both frames. Let the other files go on from here.
        if let entrance, pull == nil {
            enter(from: Entrance(centers: entrance.centers.isEmpty ? [] : centers, bounds: bounds, growth: growth.now))
        }
    }

    func fit() {
        guard let scene else { return }
        if pull != nil { stop() }
        autoFit = true
        let target = scene.fittedBounds(newer.centers)
        older.bounds = target
        newer.bounds = target
        guard settings.visible, settings.animate else {
            bounds = target
            return
        }
        // Files still on their way from the previous picture finish it from here.
        enter(from: Entrance(centers: entrance == nil ? [] : centers, bounds: bounds, growth: growth.now))
        runIfNeeded()
    }

    func stop() {
        pause()
        remaining = 0
    }

    /// Keep the camera and remaining heat across a tab switch. A settled
    /// layout, including one with custom forces, doesn't need another pass.
    private func pause() {
        pull?.release(into: &newer.centers)
        pull = nil
        clock.stop(self)
        step?.cancel()
        step = nil
        worker = nil
        solved = nil
        stepped = nil
        pin = nil
        drop = nil
        sent = nil
        entrance = nil
        older = newer
        if centers != newer.centers { centers = newer.centers }
        if bounds != newer.bounds { bounds = newer.bounds }
        if growth != GraphGrowth() { growth = GraphGrowth() }
    }

    private func enter(from seen: Entrance) {
        entrance = seen
        draw(progress: 0, phase: 1)
    }

    private func relax(fitting: Bool) {
        autoFit = fitting
        remaining = Self.rounds
        runIfNeeded()
    }

    private func runIfNeeded() {
        guard let scene, settings.visible, !centers.isEmpty, remaining > 0 || entrance != nil || pull != nil else { return }
        if settings.animate {
            guard !clock.isRunning(self) else { return }
            clock.run(self) { [weak self] time in self?.tick(time) ?? false }
        } else if step == nil {
            let worker = GraphSimulationWorker(scene: scene, centers: newer.centers)
            step = Task { [weak self, forces = settings.forces, remaining] in
                let result = await worker.settle(forces: forces, rounds: remaining, of: Self.rounds)
                guard let self, !Task.isCancelled, let result else { return }
                step = nil
                newer = (result, autoFit ? scene.fittedBounds(result) : bounds)
                older = newer
                (centers, bounds) = newer
                // A slider can move on while this pass runs. Its last value counts.
                self.remaining = settings.forces == forces ? 0 : Self.rounds
                runIfNeeded()
                if self.remaining == 0 { didSettle?() }
            }
        }
    }

    /// Advance to the moment the next frame appears. Returns whether anything still moves.
    private func tick(_ time: TimeInterval) -> Bool {
        guard let scene else { return false }
        let pulling = pull?.advance(at: time) == true
        if !pulling, pull?.released == true { pull = nil }
        if remaining > 0 { solve(scene, at: time) }
        let phase = stepped.map { min(1, max(0, (time - $0) / Self.interval)) } ?? 1
        var progress: CGFloat = 1
        if entrance != nil {
            let began = entrance?.began ?? time
            entrance?.began = began
            progress = GraphEase.out(CGFloat((time - began) / Entrance.duration))
        }
        draw(progress: progress, phase: CGFloat(phase))
        if progress >= 1 { entrance = nil }
        let moves = remaining > 0 || phase < 1 || entrance != nil || pulling
        if !moves {
            worker = nil
            stepped = nil
            if pull == nil { didSettle?() }
        }
        return moves
    }

    /// One step at a time. Dragging never queues a backlog of old points.
    private func solve(_ scene: GraphScene, at time: TimeInterval) {
        let due = stepped.map { $0 + Self.interval } ?? time
        if let next = solved, time >= due {
            solved = nil
            step = nil
            older = newer
            newer.centers = next
            if let held = pin ?? drop ?? sent {
                older.centers[held.index] = held.point
                newer.centers[held.index] = held.point
            }
            sent = nil
            remaining -= 1
            if autoFit { newer.bounds = fitStep(from: older.bounds, towards: scene.fittedBounds(next)) }
            // Hold the pace through a slightly late frame. Never catch up with a jump.
            stepped = time - due < Self.interval ? due : time
        }
        guard remaining > 0, step == nil else { return }
        let worker = worker ?? GraphSimulationWorker(scene: scene, centers: newer.centers)
        self.worker = worker
        sent = pin ?? drop
        drop = nil
        let heat = Double(remaining) / Double(Self.rounds)
        step = Task { [weak self, forces = settings.forces, sent] in
            let result = await worker.step(forces: forces, drag: sent, heat: heat)
            if !Task.isCancelled { self?.solved = result }
        }
    }

    /// Every frame comes from here: between two solver steps, and between the
    /// previous picture and this one.
    private func draw(progress: CGFloat, phase: CGFloat) {
        var next = newer.centers
        var frame = newer.bounds
        if phase < 1 {
            for index in next.indices { next[index] = older.centers[index].moved(phase, to: next[index]) }
            frame = older.bounds.moved(phase, to: frame)
        }
        var arrived: CGFloat = 1
        if let entrance, progress < 1 {
            let extent = max(1, entrance.bounds.width, entrance.bounds.height)
            let paced = GraphEase.paced(progress, ratio: max(frame.width, frame.height) / extent)
            if entrance.centers.count == next.count {
                arrived = paced
                for index in next.indices {
                    if let seen = entrance.centers[index] { next[index] = seen.moved(paced, to: next[index]) }
                }
            }
            frame = entrance.bounds.moved(paced, to: frame)
        }
        if let held = pin ?? drop ?? sent { next[held.index] = held.point }
        pull?.draw(into: &next, arrived: arrived)
        centers = next
        if bounds != frame { bounds = frame }
        let start = progress < 1 ? entrance?.growth ?? [] : []
        let grown = start.isEmpty ? GraphGrowth() : GraphGrowth(start: start, progress: progress)
        if growth != grown { growth = grown }
    }

    private func fitStep(from start: CGRect, towards target: CGRect) -> CGRect {
        // Let the seed expand without a jump to full scale on the first frame.
        // The last update fits exactly.
        remaining > 0 ? start.moved(max(0.13, 1 / CGFloat(remaining + 1)), to: target) : target
    }
}

private extension CGPoint {
    func moved(_ fraction: CGFloat, to end: CGPoint) -> CGPoint {
        CGPoint(x: x + fraction * (end.x - x), y: y + fraction * (end.y - y))
    }
}

private extension CGRect {
    func moved(_ fraction: CGFloat, to end: CGRect) -> CGRect {
        CGRect(x: minX + fraction * (end.minX - minX), y: minY + fraction * (end.minY - minY),
               width: width + fraction * (end.width - width), height: height + fraction * (end.height - height))
    }
}

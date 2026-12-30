import Foundation
import Observation
import simd

/// A path between two camera poses in the same cloud. The file coordinates
/// never move. A long crossing pulls back enough to see the two neighborhoods
/// together before approaching the destination. A local step stays close.
struct GraphCloudFlight {
    let from: GraphDepthCamera
    let to: GraphDepthCamera
    let duration: TimeInterval
    let visiting: Bool
    private let start: GraphCloud.Point
    private let end: GraphCloud.Point
    private let startDistance: CGFloat
    private let endDistance: CGFloat
    private let arc: CGFloat
    private let turnInPlace: Bool

    init(from: GraphDepthCamera, to: GraphDepthCamera, in cloud: GraphCloud, returning: Bool = false) {
        self.from = from
        self.to = to
        let home = CGFloat(GraphCloudLens.distanceAtFit)
        startDistance = home / from.pan.zoom
        endDistance = home / to.pan.zoom
        let a = cloud.target(for: from), b = cloud.target(for: to)
        let turn = abs(atan2(sin(to.yaw - from.yaw), cos(to.yaw - from.yaw))) + abs(to.pitch - from.pitch)
        // When the user turns in place the pivot can describe a huge arc.
        // Follow the eye on the return so Escape doesn't fly backwards.
        let startEye = a + Float(startDistance) * GraphCloudLens.Axes(from).toward
        let endEye = b + Float(endDistance) * GraphCloudLens.Axes(to).toward
        turnInPlace = turn > 0.0001 && startDistance == endDistance
            && simd_distance(startEye, endEye) < 0.0001 * Float(startDistance)
        start = turnInPlace ? startEye : a
        end = turnInPlace ? endEye : b
        let travel = CGFloat(simd_distance(start, end))
        visiting = returning || turnInPlace || from.focus != to.focus || to == GraphDepthCamera(.cloud)
        // Measure a visit in units of the current view. At equal zoom the
        // halfway distance is hypot(distance, travel), enough to see both
        // ends. A short neighbor step barely changes magnification.
        let span = hypot(2 * travel, endDistance - startDistance)
        arc = visiting && !turnInPlace ? 2 * asinh(span / (2 * sqrt(startDistance * endDistance))) : 0
        duration = visiting ? min(1.32, 0.34 + 0.235 * arc + 0.10 * turn) : 0.17
    }

    func position(_ t: CGFloat) -> GraphDepthCamera {
        guard t > 0 else { return from }
        guard t < 1 else { return to }
        let u = visiting ? t * t * (3 - 2 * t) : GraphEase.out(t)
        let v: CGFloat, distance: CGFloat
        if arc > 0.0001 {
            // Hyperbolic interpolation moves sideways most when the field
            // of view is wide. At close zoom a straight pan would race past
            // the first few files before they were in view together.
            let a = sinh((1 - u) * arc) / startDistance
            let b = sinh(u * arc) / endDistance
            v = b / (a + b)
            distance = sinh(arc) / (a + b)
        } else {
            // A scroll notch must stay on the original cursor ray.
            v = GraphEase.paced(u, ratio: endDistance / startDistance)
            distance = startDistance + v * (endDistance - startDistance)
        }
        let target = start + Float(v) * (end - start)
        var pose = from.interpolating(to: to, progress: u, target: target,
                                      zoom: CGFloat(GraphCloudLens.distanceAtFit) / distance)
        if turnInPlace { pose.lookAt = target - Float(distance) * GraphCloudLens.Axes(pose).toward }
        return pose
    }
}

/// The history owns destinations. Only the canvas observes intermediate
/// poses. Gestures and new visits start at the last displayed position.
@MainActor @Observable
final class GraphCloudMotion {
    struct Step {
        let from: Int?
        let to: Int?
        let fraction: CGFloat

        var focus: Int? { fraction < 0.5 ? from : to }
        var emphasis: CGFloat {
            let time = max(0, 1 - min(fraction, 1 - fraction) * 3.2)
            return time * time * (3 - 2 * time)
        }
        var endpoints: [Int] { [to, from].compactMap { $0 } }
    }

    let clock: GraphClock
    let titles: GraphCloudTitles
    private(set) var camera: GraphDepthCamera?
    private(set) var step: Step?
    @ObservationIgnored private var flight: GraphCloudFlight?
    // Until release, only the canvas and the return control need to know
    // we're leaving a note. Keep the inspector and navigation history still.
    private enum Drag { case adjustment, departure }
    private var drag: Drag?
    var departing: Bool { drag == .departure }
    @ObservationIgnored private var began: TimeInterval?
    @ObservationIgnored private var last: TimeInterval?

    init(clock: GraphClock = GraphClock()) {
        self.clock = clock
        titles = GraphCloudTitles(clock: clock)
    }

    func move(to next: GraphDepthCamera) {
        stop(at: next)
        titles.reset()
    }

    func startRoaming(at next: GraphDepthCamera, exploring: Bool) {
        steer(to: next, dragging: true)
        if !exploring { drag = .departure }
    }

    func steer(to next: GraphDepthCamera, dragging: Bool = false, aimedAt file: Int? = nil) {
        guard next != camera || flight != nil || (dragging && drag == nil) else { return }
        if dragging && drag != nil {
            camera = next
            return
        }
        stop(at: next)
        if dragging { drag = .adjustment }
        titles.moving(held: dragging, aimedAt: file)
    }

    /// During an orbit only the canvas needs the intermediate poses. A
    /// released drag commits one complete destination to navigation.
    func releaseDrag() -> GraphDepthCamera? {
        guard drag != nil else { return nil }
        drag = nil
        titles.settle()
        return camera
    }

    private func stop(at next: GraphDepthCamera) {
        drag = nil
        if flight != nil { clock.stop(self) }
        flight = nil
        began = nil
        last = nil
        step = nil
        camera = next
    }

    func show(_ next: GraphDepthCamera, in cloud: GraphCloud?, animate: Bool, aimedAt file: Int? = nil,
              returning: Bool = false) {
        // Direct manipulation already presented this pose and started its
        // quiet interval before publishing the new history location.
        guard camera != next || flight != nil else { return }
        guard animate, let cloud, let current = camera, current.viewpoint == .cloud,
              next.viewpoint == .cloud, current != next else { return move(to: next) }
        guard next != flight?.to else { return }
        drag = nil
        let path = GraphCloudFlight(from: current, to: next, in: cloud, returning: returning)
        titles.moving(held: true, aimedAt: file)
        began = last
        flight = path
        step = path.visiting ? Step(from: current.focus, to: next.focus, fraction: 0) : nil
        clock.run(self) { [weak self] time in self?.tick(time) ?? false }
    }

    private func tick(_ time: TimeInterval) -> Bool {
        guard let flight else { return false }
        let start = began ?? time
        began = start
        last = time
        let t = max(0, (time - start) / flight.duration)
        guard t < 1 else {
            stop(at: flight.to)
            titles.settle()
            return false
        }
        camera = flight.position(t)
        if flight.visiting {
            step = Step(from: flight.from.focus, to: flight.to.focus, fraction: t)
        }
        return true
    }
}

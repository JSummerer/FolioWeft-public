import Foundation
import simd

/// The browser and Map are orthographic. Cloud uses a perspective camera.
struct GraphDepthCamera: Equatable {
    static let restingYaw: CGFloat = -0.085
    enum Viewpoint: String, CaseIterable {
        case orbit = "Orbit", side = "Side", cloud = "Cloud", map = "Map"
        var isOverview: Bool { self == .cloud || self == .map }
    }

    private(set) var viewpoint: Viewpoint
    private(set) var yaw: CGFloat
    private(set) var pitch: CGFloat
    var pan = GraphCamera()
    private(set) var focus: Int?
    /// A free orbit pivot after a pan, off-center dolly or interrupted flight.
    /// A completed visit stores just the file ID and resolves it in the volume.
    var lookAt: GraphCloud.Point?

    private var automaticZoom: CGFloat?

    // At an oblique angle the group can be taller than the opening view.
    // Allow returning to its fitted size after zooming in.
    var minimumZoom: CGFloat { min(GraphCamera.minimumZoom, automaticZoom ?? 1) }

    /// The automatic close-up of a leaf is local to that visit. Keep a
    /// user's own closer zoom when following the next connection.
    mutating func focus(on file: Int, files: Int, detailZoom: CGFloat? = nil) {
        focus = file
        lookAt = nil
        pan.offset = .zero
        if files > 120 {
            let zoom = min(8, max(3, sqrt(sqrt(CGFloat(files) / 80))))
            let desired = min(zoom * 2.2, max(zoom, detailZoom ?? zoom))
            let manual = automaticZoom == pan.zoom ? 1 : pan.zoom
            pan.zoom = max(manual, desired)
            automaticZoom = desired
        }
    }

    init(_ viewpoint: Viewpoint = .orbit) {
        self.viewpoint = viewpoint
        yaw = viewpoint == .orbit ? Self.restingYaw : 0
        switch viewpoint {
        case .map: pitch = .pi / 2
        case .side, .cloud: pitch = 0
        case .orbit: pitch = 0.44
        }
    }

    func interpolating(to end: Self, progress: CGFloat, target: GraphCloud.Point, zoom: CGFloat) -> Self {
        var camera = end
        let turn = end.yaw - yaw
        camera.yaw = yaw + atan2(sin(turn), cos(turn)) * progress
        camera.pitch = pitch + (end.pitch - pitch) * progress
        camera.lookAt = target
        camera.pan.zoom = zoom
        return camera
    }

    mutating func reset() {
        self = GraphDepthCamera(viewpoint.isOverview ? viewpoint : .orbit)
    }

    /// Preserve the displayed pose while releasing the file as orbit center.
    mutating func roam(at target: GraphCloud.Point) {
        lookAt = target
        focus = nil
    }

    /// An isolated pair may fill the pane at 32×. Treat that magnification
    /// like an automatic file visit when following a distant link.
    mutating func frame(at center: GraphCloud.Point, zoom: CGFloat) {
        roam(at: center)
        pan = GraphCamera(zoom: min(32, zoom))
        automaticZoom = pan.zoom
    }

    /// Turn around the eye. Left-drag still rotates around the pivot.
    mutating func look(dx: CGFloat, dy: CGFloat, in lens: GraphCloudLens, inverted: Bool = false,
                       sensitivity: CGFloat = 1) {
        let radians = 0.0045 * sensitivity
        yaw = (yaw + dx * radians).truncatingRemainder(dividingBy: 2 * .pi)
        pitch = min(1.48, max(-1.48, pitch + (inverted ? -dy : dy) * radians))
        roam(at: lens.target + lens.distance * (lens.axes.toward - GraphCloudLens.Axes(self).toward))
    }

    /// Reorient without teleporting when the user has turned away from
    /// the entire group. Keep the horizon upright even above a file.
    mutating func face(_ point: GraphCloud.Point, in lens: GraphCloudLens) {
        let back = lens.eye - point
        guard simd_length_squared(back) > 0.0000001 else { return }
        let across = hypot(back.x, back.z)
        if across > 0.00001 { yaw = CGFloat(atan2(-back.x, back.z)) }
        pitch = min(1.48, max(-1.48, CGFloat(atan2(-back.y, across))))
        roam(at: lens.eye - lens.distance * GraphCloudLens.Axes(self).toward)
    }

    mutating func drag(dx: CGFloat, dy: CGFloat, shift: Bool, inverted: Bool = false, sensitivity: CGFloat = 1) {
        if shift || viewpoint == .map {
            pan.offset.width += dx
            pan.offset.height += dy
        } else {
            if viewpoint == .side { viewpoint = .orbit }
            let scale = viewpoint == .cloud ? sensitivity : 1
            yaw = (yaw + dx * 0.008 * scale).truncatingRemainder(dividingBy: 2 * .pi)
            // Screen Y increases down. With a fixed Cloud pivot, positive
            // pitch moves the near side down, just as positive yaw moves it right.
            let vertical = viewpoint == .cloud && !inverted ? dy : -dy
            pitch = min(1.48, max(viewpoint == .cloud ? -1.48 : 0, pitch + vertical * 0.006 * scale))
        }
    }

    mutating func zoom(by factor: CGFloat, around pivot: CGSize = .zero) {
        pan.zoom(by: factor, maximum: 128, about: pivot, minimum: minimumZoom)
    }
}

struct GraphDepthProjection {
    let size: CGSize
    let center: CGPoint
    let scale: CGFloat
    let maximum: Int
    let first: Int
    let band: CGFloat
    private let cosine: CGFloat
    private let sine: CGFloat
    private let vertical: CGFloat
    private let receding: CGFloat
    private let extent: CGFloat
    private let step: CGFloat

    init(camera: GraphDepthCamera, size: CGSize, maximum: Int, first: Int = 0, origin: CGPoint = .zero) {
        self.size = size
        self.maximum = maximum
        self.first = first
        let topDown = camera.viewpoint == .map
        cosine = cos(camera.yaw)
        sine = sin(camera.yaw)
        vertical = topDown ? 0 : cos(camera.pitch)
        receding = sin(camera.pitch)
        let w = max(1, size.width - (topDown ? 64 : 90))
        let h = max(1, size.height - (topDown ? 86 : 32))
        let depth = maximum - first
        band = h / CGFloat(depth + 1)
        if topDown {
            extent = 1
            step = 0
        } else {
            // Reserve enough height for two staggered rows on each floor.
            extent = min(0.68, band * 1.44 / w)
            step = band * 2.1 / w
        }
        let span = 2 * (abs(cosine) + abs(sine) * extent)
        let back = 2 * (abs(sine) + abs(cosine) * extent)
        let height = CGFloat(depth) * step * vertical + back * receding
        scale = camera.pan.zoom * min(w / span, h / max(0.01, height))
        center = CGPoint(x: size.width / 2 + camera.pan.offset.width - origin.x * scale,
                         y: size.height / 2 + camera.pan.offset.height - origin.y * scale)
    }

    func point(_ plane: CGPoint, level: Int) -> CGPoint {
        let x = plane.x * cosine - plane.y * extent * sine
        let z = plane.x * sine + plane.y * extent * cosine
        let y = (CGFloat(level) - CGFloat(first + maximum) / 2) * step
        return CGPoint(x: center.x + x * scale, y: center.y + (z * receding + y * vertical) * scale)
    }

    /// Alternate names in depth while keeping open vertical channels between
    /// them at the resting angle. Once placed, the seats rotate as a unit.
    func staggered(x: CGFloat, z: CGFloat) -> CGPoint {
        CGPoint(x: x + z * extent * tan(GraphDepthCamera.restingYaw), y: z)
    }
}

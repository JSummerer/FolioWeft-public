import Foundation
import simd

/// Fixed focal length. Moving the eye changes the apparent separation of
/// near and distant files, including files on the same folder level.
struct GraphCloudLens {
    typealias Point = GraphCloud.Point
    static let distanceAtFit: Float = 2.1
    // Clip only the last 1% of the eye-to-pivot distance. Keep projection
    // finite for links that cross the eye, even with fading switched off.
    static let near: Float = 0.99

    /// Larger, brighter nearby markers and progressively quieter distant context.
    static func relief(_ z: Float) -> Float { min(5, max(0.3, 1 / max(0.1, 1 - z))) }
    static func nearFade(_ z: Float, enabled: Bool) -> Float {
        guard z < near else { return 0 }
        return enabled ? min(1, (near - z) / (near - 0.76)) : 1
    }

    // Crowding and focus can dim the background. Ease out both effects
    // before the file is halfway between the pivot and the viewer.
    static func foreground(_ z: Float) -> Float { min(1, max(0, (z - 0.2) / 0.3)) }

    static func exposure(_ z: Float, fadeNearby: Bool) -> Float {
        nearFade(z, enabled: fadeNearby) * min(1, max(0.14, 0.78 * relief(z)))
    }

    let viewport: GraphViewport
    let target: Point
    let distance: Float
    private let radius: Float
    let axes: Axes
    var eye: Point { target + distance * axes.toward }
    var fieldWidth: Float { Float(viewport.size.width / viewport.scale) / radius }

    /// World Y runs down the graph. The view always stays upright.
    struct Axes {
        let right: Point
        let down: Point
        let toward: Point

        init(_ camera: GraphDepthCamera) {
            let yaw = Float(camera.yaw), pitch = Float(camera.pitch)
            let vertical = Point(0, 1, 0), z = Point(-sin(yaw), 0, cos(yaw))
            right = Point(cos(yaw), 0, sin(yaw))
            down = cos(pitch) * vertical + sin(pitch) * z
            toward = cos(pitch) * z - sin(pitch) * vertical
        }
    }

    init(_ cloud: GraphCloud, camera: GraphDepthCamera, size: CGSize, radius: CGFloat) {
        axes = Axes(camera)
        target = cloud.target(for: camera)
        self.radius = Float(radius)
        distance = Self.distanceAtFit / Float(camera.pan.zoom)
        // A perspective camera needs one focal length in both directions.
        // Spare space in a wide pane reveals more of the world at the sides.
        viewport = GraphViewport(size: size, bounds: cloud.fit, zoom: camera.pan.zoom, offset: camera.pan.offset)
    }

    /// Depth is relative to the distance from the eye to the orbit pivot.
    /// Keep a finite bearing behind the near plane for offscreen links.
    /// Never mirror a file back into view after passing it.
    func project(_ point: Point) -> (center: CGPoint, depth: Float) {
        let local = point - target
        let z = simd_dot(axes.toward, local) / distance
        let lens = radius / (1 - min(Self.near, z))
        return (CGPoint(x: CGFloat(simd_dot(axes.right, local) * lens),
                        y: CGFloat(simd_dot(axes.down, local) * lens)), z)
    }

    private func translation(_ delta: CGSize) -> Point {
        let horizontal = Float(delta.width / viewport.horizontalScale) / radius
        let vertical = Float(delta.height / viewport.scale) / radius
        return axes.right * horizontal + axes.down * vertical
    }

    func pan(_ camera: inout GraphDepthCamera, by delta: CGSize) {
        camera.lookAt = target - translation(delta)
    }

    /// Aiming at a name or marker holds its file still, even if the name
    /// is offset from the dot. Empty space uses the cursor ray at the pivot.
    func dolly(_ camera: inout GraphDepthCamera, by factor: CGFloat, around pivot: CGSize, aim: Point?) {
        let next = camera.pan.zoom(with: factor, maximum: 128, minimum: camera.minimumZoom)
        guard next != camera.pan.zoom else { return }
        let fraction = 1 - Float(camera.pan.zoom / next)
        let travel = aim.map { $0 - target } ?? translation(pivot)
        camera.lookAt = target + fraction * travel
        camera.pan.zoom = next
    }
}

extension GraphCloud {
    struct Projection {
        let lens: GraphCloudLens
        let centers: [CGPoint]
        let depth: [Float]
        let folder: CGPoint?
    }

    func project(_ camera: GraphDepthCamera, size: CGSize, map: GraphDepthMap, selected: Int?,
                 subset: GraphCloudSubset? = nil) -> Projection {
        let lens = GraphCloudLens(self, camera: camera, size: size, radius: map.radius)
        var centers = [CGPoint](), depth = [Float]()
        let count = subset?.files.count ?? map.root
        centers.reserveCapacity(count)
        depth.reserveCapacity(count)
        func append(_ point: Point) {
            let p = lens.project(point)
            centers.append(p.center)
            depth.append(p.depth)
        }
        if let subset {
            for id in subset.files { append(points[id]) }
        } else {
            for point in points.prefix(map.root) { append(point) }
        }
        let folder = selected.flatMap { id -> CGPoint? in
            guard id > map.root else { return nil }
            let p = lens.project(points[id])
            return p.depth < GraphCloudLens.near ? lens.viewport.point(p.center) : nil
        }
        return Projection(lens: lens, centers: centers, depth: depth, folder: folder)
    }
}

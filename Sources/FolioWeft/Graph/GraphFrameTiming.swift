import Metal
import QuartzCore
import simd

/// Opt-in numbers for the native Cloud check. No note IDs, paths, or pixels.
/// The Metal callbacks may arrive out of order. Join them by submit time.
struct GraphFrameTiming: Sendable {
    private static let enabled = CommandLine.arguments.contains("--graph-frame-times")
    static var now: CFTimeInterval { enabled ? CACurrentMediaTime() : 0 }

    // Only the boundaries of camera input. Record no keys or pointer data.
    enum Input: String, Sendable { case begin, interrupt }

    static func input(_ event: Input) {
        guard enabled else { return }
        let time = CACurrentMediaTime()
        DispatchQueue.global(qos: .utility).async { log("cloud-\(event.rawValue) \(time)") }
    }

    private let start, ready: CFTimeInterval
    private let files, visible: Int
    private let moving: Bool
    private let eye: SIMD3<Float>
    private let yaw, pitch: CGFloat
    private let depth: Float
    private let group: (size: Int, center: SIMD3<Float>, radius: Float)?

    init?(_ frame: GraphDepthFrame, selected: Int) {
        guard Self.enabled, let lens = frame.lens, let cloud = frame.slice.cloud,
              let overview = frame.overview else { return nil }
        start = frame.projectionStart
        ready = CACurrentMediaTime()
        files = overview.points.count
        visible = overview.visible.count
        moving = frame.moving
        eye = lens.eye
        yaw = frame.camera.yaw
        pitch = frame.camera.pitch
        let center = cloud.points[selected]
        depth = lens.project(center).depth
        // At rest, report the radius containing half the selected hub's
        // files. The replay can check the eye was actually inside it.
        if !moving, let members = cloud.clusters[selected], members.count > 1 {
            let distances = members.map { simd_distance(cloud.points[$0], center) }.sorted()
            group = (members.count, center, distances[distances.count / 2])
        } else {
            group = nil
        }
    }

    /// Keep formatting and file IO off the UI thread. A submitted buffer
    /// that never made it to the display has no positive presentation time.
    func observe(_ command: MTLCommandBuffer, drawable: MTLDrawable,
                 drawing: CFTimeInterval, acquired: CFTimeInterval) {
        let submitted = CACurrentMediaTime()
        command.addCompletedHandler { buffer in
            let times = "\(start) \(ready) \(drawing) \(acquired) \(submitted) \(buffer.gpuStartTime) \(buffer.gpuEndTime)"
            let pose = "\(eye.x) \(eye.y) \(eye.z) \(yaw) \(pitch) \(depth)"
            Self.log("cloud-frame \(times) \(files) \(visible) \(moving ? 1 : 0) \(pose)")
            if let (count, c, radius) = group {
                Self.log("cloud-group \(submitted) \(count) \(c.x) \(c.y) \(c.z) \(radius)")
            }
        }
        drawable.addPresentedHandler { surface in
            Self.log("cloud-present \(submitted) \(surface.presentedTime)")
        }
    }

    private static func log(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}

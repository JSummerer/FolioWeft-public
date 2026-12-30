import Foundation
import simd
import SwiftUI
import Testing
@testable import FolioWeft

extension GraphDepthNavigationTests {
    private func twoClusters(_ count: Int = 600) -> GraphDepthMap {
        let edges = (2..<count).map { ($0, $0 % 2) } + [(0, 1), (2, 4), (5, 6)]
        return library((0..<count).map { "Log/Reading \($0).md" }, edges)
    }

    @Test func cloudDragFollowsThePointerAndFreeLookInvertsIndependently() throws {
        let map = twoClusters()
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let cloud = try #require(display(map, nav).slice.cloud)
        func lens(_ camera: GraphDepthCamera) -> GraphCloudLens {
            GraphCloudLens(cloud, camera: camera, size: CGSize(width: 940, height: 610), radius: map.radius)
        }
        for dx in [0.0, 200, 400] {
            var start = nav.current.camera
            start.drag(dx: dx, dy: 35, shift: false)
            let view = lens(start)
            let front = view.target + view.axes.toward * 0.5
            for inverted in [false, true] {
                var orbit = start
                orbit.drag(dx: 10, dy: -10, shift: false, inverted: inverted)
                let point = lens(orbit).project(front).center
                #expect(point.x > 0)
                #expect(inverted ? point.y > 0 : point.y < 0)
                var look = start
                look.look(dx: 0, dy: -10, in: view, inverted: inverted)
                #expect(inverted ? look.pitch > start.pitch : look.pitch < start.pitch)
                #expect(simd_distance(lens(look).eye, view.eye) < 0.000002)
                var pan = start
                pan.drag(dx: 0, dy: -10, shift: true, inverted: inverted)
                #expect(pan.pan.offset.height == -10 && pan.pitch == start.pitch)
            }
        }
    }

    @Test func cloudSensitivityScalesBothMouseAxesAndLeavesPanAlone() throws {
        let map = twoClusters()
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let cloud = try #require(display(map, nav).slice.cloud)
        let start = GraphDepthCamera(.cloud)
        let lens = GraphCloudLens(cloud, camera: start, size: CGSize(width: 940, height: 610), radius: map.radius)
        for scale: CGFloat in [0.25, 1, 2] {
            var orbit = start
            orbit.drag(dx: 50, dy: -50, shift: false, sensitivity: scale)
            #expect(abs(orbit.yaw - 0.4 * scale) < 0.000001)
            #expect(abs(orbit.pitch + 0.3 * scale) < 0.000001)
            var look = start
            look.look(dx: 50, dy: -50, in: lens, inverted: true, sensitivity: scale)
            #expect(abs(look.yaw - 0.225 * scale) < 0.000001)
            #expect(abs(look.pitch - 0.225 * scale) < 0.000001)
            var pan = start
            pan.drag(dx: 50, dy: -50, shift: true, sensitivity: scale)
            #expect(pan.pan.offset == CGSize(width: 50, height: -50))
        }
        #expect(GraphCloudSpeedPreferences.bounded(.nan) == 1)
        #expect(GraphCloudSpeedPreferences.bounded(0) == 0.25)
        #expect(GraphCloudSpeedPreferences.bounded(10) == 2)
    }

    @MainActor @Test func cloudForegroundWinsOverAnAlignedHubUntilTheEyePassesIt() throws {
        let map = twoClusters()
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let slice = display(map, nav).slice
        let cloud = try #require(slice.cloud)
        let pair = GraphCloudSubset(.direct(3), cloud: cloud, scene: map.scene)
        let size = CGSize(width: 940, height: 610)
        let near = cloud.points[3], hub = cloud.points[1]
        var camera = nav.current.camera
        let eye = near + simd_normalize(near - hub) * 0.08
        camera.lookAt = eye - GraphCloudLens.Axes(camera).toward * GraphCloudLens.distanceAtFit
        let lens = GraphCloudLens(cloud, camera: camera, size: size, radius: map.radius)
        camera.face(hub, in: lens)
        func frame(fading: Bool) -> GraphDepthFrame {
            var appearance = GraphAppearance()
            appearance.cloud.fadeNearby = fading
            return GraphDepthFrame(map: map, slice: slice, camera: camera, size: size, appearance: appearance,
                                   selected: 1, subset: pair)
        }
        let view = frame(fading: false)
        let graph = try #require(view.overview)
        #expect(graph.markerOrder == [1, 3])
        #expect(graph.light(3) == 1 && view.nearFade(3) == 1)
        #expect(view.hit(view.points[1], labels: [], overlays: [1])?.id == 3)
        let faded = frame(fading: true)
        #expect(faded.nearFade(3) > 0 && faded.nearFade(3) < 1)
        camera.lookAt = near - GraphCloudLens.Axes(camera).toward * (GraphCloudLens.distanceAtFit + 0.01)
        let passed = frame(fading: false)
        #expect(!passed.inFront(3))
        #expect(passed.hit(passed.points[1], labels: [])?.id == 1)
    }

    @Test func cloudDrawOrderMatchesStableDepthOrderAcrossBothSidesOfThePivot() {
        let depths = (0..<1024).map { Float(($0 * 79) % 137 - 100) / 40 }
        let ids = depths.indices.filter { !$0.isMultiple(of: 7) }
        let order = GraphCloudLens.backToFront(ids, depths: .init(depths, hidden: GraphCloudLens.near))
        #expect(order == ids.sorted { depths[$0] < depths[$1] })
    }

    @Test func aTurnKeepsTheEyeStillAndTheLensSquareFromEverySide() throws {
        let map = twoClusters()
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let cloud = try #require(display(map, nav).slice.cloud)
        for size in [CGSize(width: 1490, height: 450), CGSize(width: 415, height: 870)] {
            func view(_ camera: GraphDepthCamera) -> GraphCloudLens {
                GraphCloudLens(cloud, camera: camera, size: size, radius: map.radius)
            }
            var camera = nav.current.camera
            camera.focus(on: 1, files: map.root)
            let eye = view(camera).eye
            for turn in [(60.0, 24.0), (290, 0), (350, 0), (350, -124), (350, 103), (200, 400), (-90, -1100)] {
                let prior = view(camera)
                camera.look(dx: turn.0, dy: turn.1, in: prior)
                let lens = view(camera)
                #expect(simd_distance(lens.eye, eye) < 0.000002)
                #expect(camera.focus == nil)
                #expect(abs(camera.pitch) < .pi / 2)
                #expect(abs(lens.axes.right.y) < 0.000001)
                #expect(lens.viewport.horizontalRatio == 1)
                let center = lens.eye - lens.axes.toward * 0.4
                func screen(_ point: GraphCloud.Point) -> CGPoint {
                    lens.viewport.point(lens.project(point).center)
                }
                let c = screen(center)
                let x = screen(center + 0.04 * lens.axes.right)
                let y = screen(center + 0.04 * lens.axes.down)
                #expect(abs(c.x - size.width / 2) < 0.001 && abs(c.y - size.height / 2) < 0.001)
                #expect(abs((x.x - c.x) - (y.y - c.y)) < 0.001)
                #expect(abs(y.x - c.x) < 0.001 && abs(x.y - c.y) < 0.001)
                #expect(x.x > c.x && y.y > c.y)
                if turn.0 == 60 {
                    #expect(screen(prior.target).x < c.x && screen(prior.target).y < c.y)
                }
            }
        }
    }

    @Test func aClusterHasComparableThicknessAlongEachWorldAxis() throws {
        let map = twoClusters(1600)
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let cloud = try #require(display(map, nav).slice.cloud)
        for hub in 0...1 {
            let ids = try #require(cloud.clusters[hub])
            try #require(ids.count > 600)
            var squares = GraphCloud.Point.zero
            for id in ids {
                let delta = cloud.points[id] - cloud.points[hub]
                squares += delta * delta
            }
            let rms = (squares / Float(ids.count)).squareRoot()
            #expect(rms.max() / rms.min() < 1.25, "Axis radii \(rms)")
        }
    }

    @Test func lookingSamplesAContinuousPathEvenWhenPointerEventsArriveInBursts() {
        var turn = GraphCloudLook()
        turn.record(.zero, at: 5)
        var x = 0.0, y = 0.0
        for frame in 1...120 {
            if frame % 2 == 1 {
                // Both events arrive before the first of two refreshes.
                for step in frame...(frame + 1) {
                    let p = Double(step)
                    turn.record(CGSize(width: 2 * p, height: -p), at: 5 + p / 120)
                }
            }
            let delta = turn.delta(at: 5 + (Double(frame) - 0.5) / 120)
            x += delta.width
            y += delta.height
            #expect(abs(x - (Double(frame) - 0.5) * 2) < 0.00001)
            #expect(abs(y + Double(frame) - 0.5) < 0.00001)
        }
        #expect(turn.pending)
        let last = turn.delta()
        #expect(x + last.width == 240)
        #expect(y + last.height == -120)
        #expect(!turn.pending)
        #expect(turn.delta() == .zero)
    }

    @MainActor @Test func aHeldDepartureCanBeCancelledOrCommittedOnce() {
        let map = twoClusters()
        var nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        nav.select(0, in: display(map, nav), reveal: true)
        let page = display(map, nav)
        let initial = nav.current
        var writes = 0
        let motion = GraphCloudMotion(clock: GraphClock(runs: false))
        motion.move(to: initial.camera)
        let surface = GraphDepthInput.Surface(frame: .zero)
        let frame = GraphDepthFrame(map: map, slice: page.slice, camera: initial.camera,
                                    size: CGSize(width: 940, height: 610), appearance: .init(), selected: 0)
        surface.input = GraphDepthInput(
            reading: UUID(), request: page.request,
            navigation: Binding(get: { nav }, set: { value in
                writes += 1
                nav = value
            }),
            motion: motion, animateCloud: true, frame: frame, hit: { _ in nil },
            hover: { _ in }, select: { _ in }, open: { _ in }, selected: 0,
            back: {}, forward: {}, up: {}
        )
        var away = initial.camera
        away.roam(at: .init(0.7, 0.1, 0))
        motion.startRoaming(at: away, exploring: nav.exploring)
        #expect(motion.departing && !nav.exploring && nav.current == initial)
        surface.cancelOperation(nil)
        #expect(!motion.departing && !nav.exploring && motion.camera == initial.camera)
        #expect(writes == 0)

        motion.startRoaming(at: away, exploring: nav.exploring)
        away.roam(at: .init(0.9, 0.2, 0))
        motion.steer(to: away, dragging: true)
        surface.stopInput(commit: true)
        #expect(!motion.departing && nav.current.camera == away && nav.departure == initial.camera)
        #expect(writes == 1)
        motion.startRoaming(at: initial.camera, exploring: nav.exploring)
        #expect(!motion.departing)
        surface.cancelOperation(nil)
        #expect(!nav.exploring && nav.current == initial)
    }

    @MainActor @Test func finishingOrInterruptingATurnRestoresPointerDelivery() {
        let surface = GraphDepthInput.Surface(frame: .zero)
        let original = NSEvent.isMouseCoalescingEnabled
        defer { NSEvent.isMouseCoalescingEnabled = original }
        for previous in [true, false] {
            NSEvent.isMouseCoalescingEnabled = previous
            surface.sampleMouseEvents()
            #expect(!NSEvent.isMouseCoalescingEnabled)
            surface.finishLook()
            #expect(NSEvent.isMouseCoalescingEnabled == previous)
            surface.sampleMouseEvents()
            surface.stopInput(commit: false)
            #expect(NSEvent.isMouseCoalescingEnabled == previous)
            surface.sampleMouseEvents()
            surface.stopInput(commit: true)
            #expect(NSEvent.isMouseCoalescingEnabled == previous)
        }
    }

    @Test func aHighRateMouseNeverOutrunsTheLookHistory() {
        var turn = GraphCloudLook()
        // 8,000 reports per second, many more than the history's 24 slots.
        for point in 0...400 {
            turn.record(CGSize(width: point, height: 0), at: 1 + Double(point) / 8000)
        }
        let step = turn.delta(at: 1.05 - turn.delay)
        #expect(abs(step.width - 368) < 0.00001)
        #expect(step.width + turn.delta().width == 400)
        #expect(!turn.pending)
    }

    @Test func theLookDelayAdaptsToTheMouseWithoutRepeatingSteps() {
        for rate in [60.0, 125.0, 240.0] {
            var turn = GraphCloudLook()
            // Constant horizontal motion, sampled at the device rate and
            // displayed at 120 Hz. Offset the two clocks from one another.
            var report = 0.001
            for tick in 1...240 {
                let now = Double(tick) / 120
                while report <= now {
                    turn.record(CGSize(width: report * 120, height: 0), at: report)
                    report += 1 / rate
                }
                let step = turn.delta(at: now - turn.delay)
                if tick > 120 { #expect(abs(step.width - 1) < 0.001) }
            }
            #expect(abs(turn.delay - (1 / rate + 0.002)) < 0.00001)
            let delay = turn.delay
            turn.record(CGSize(width: 350, height: 0), at: 4)
            #expect(turn.delay == delay)
        }
    }

    @Test func turningKeepsTheEndpointAcrossAPauseAndReversal() {
        var turn = GraphCloudLook()
        for i in 0...200 { turn.record(CGSize(width: i, height: 0), at: Double(i)) }
        #expect(turn.delta(at: 199.5).width == 199.5)
        #expect(turn.delta(at: 199.4) == .zero)
        turn.record(CGSize(width: 140, height: 32), at: 201)
        turn.record(CGSize(width: 110, height: 30), at: 201)
        #expect(turn.delta(at: 200.5) == CGSize(width: -44.5, height: 15))
        #expect(turn.delta() == CGSize(width: -45, height: 15))
        #expect(turn.delta() == .zero)
        #expect(!turn.pending)
        turn.record(CGSize(width: 8, height: 30), at: 220)
        #expect(turn.delta(at: 222) == CGSize(width: -102, height: 0))
        #expect(!turn.pending)
    }

    @Test func walkingUsesTimeAndViewDirectionWithBoundedDiagonalSpeedAndNoIdleDrift() throws {
        let map = twoClusters()
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let cloud = try #require(display(map, nav).slice.cloud)
        var camera = nav.current.camera
        camera.drag(dx: 120, dy: -162, shift: false)
        let size = CGSize(width: 1070, height: 643)
        let lens = GraphCloudLens(cloud, camera: camera, size: size, radius: map.radius)
        func trip(_ keys: [GraphCloudRoam.Key], hz: Int = 60, fast: Bool = false,
                  smooth: Bool = true, scale: Float = 1, speed: Float = 1) -> GraphCloud.Point {
            var walk = GraphCloudRoam()
            walk.fast = fast
            var point = GraphCloud.Point.zero
            for (i, key) in keys.enumerated() { walk.press(key, code: UInt16(i), at: 0) }
            for frame in 1...hz {
                point += walk.advance(to: Double(frame) / Double(hz), lens: lens, neighborhood: scale,
                                      smooth: smooth, speedMultiplier: speed)
            }
            for i in keys.indices { _ = walk.release(UInt16(i)) }
            let positionAtRelease = point
            for frame in 1...hz {
                point += walk.advance(to: 1 + Double(frame) / Double(hz), lens: lens, neighborhood: scale,
                                      smooth: smooth, speedMultiplier: speed)
            }
            #expect(!walk.active)
            if !smooth { #expect(point == positionAtRelease) }
            #expect(walk.advance(to: 20, lens: lens, neighborhood: scale, smooth: smooth) == .zero)
            return point
        }
        let forward = trip([.forward])
        let length = simd_length(forward)
        #expect(simd_dot(simd_normalize(forward), -lens.axes.toward) > 0.99999)
        #expect(simd_distance(forward, trip([.forward], hz: 120)) < 0.00015)
        #expect(simd_distance(forward, trip([.forward], hz: 30)) < 0.00015)
        #expect(simd_length(forward + trip([.back])) < 0.00001)
        #expect(abs(length - simd_length(trip([.forward, .left]))) < 0.0001)
        #expect(simd_length(trip([.forward, .down])) <= length + 0.0001)
        #expect(simd_dot(trip([.right]), lens.axes.right) > 0)
        #expect(simd_dot(trip([.left]), lens.axes.right) < 0)
        #expect(trip([.left, .right]) == .zero)
        #expect(trip([.up]).y < 0 && trip([.down]).y > 0)
        #expect(simd_length(trip([.up, .down])) == 0)
        #expect(abs(simd_length(trip([.forward], fast: true)) / length - 3) < 0.001)
        #expect(simd_distance(trip([.forward], speed: 0.25), forward * 0.25) < 0.0001)
        #expect(simd_distance(trip([.up], speed: 2), trip([.up]) * 2) < 0.0001)
        #expect(abs(simd_length(trip([.forward, .left], fast: true, speed: 2)) / length - 6) < 0.001)
        #expect(abs(simd_length(trip([.forward], smooth: false)) - lens.fieldWidth / 3) < 0.0001)
        #expect(simd_length(trip([.forward], scale: 0.25)) < length * 0.26)
        var walk = GraphCloudRoam()
        walk.press(.forward, code: 13, at: 0)
        #expect(simd_length(walk.advance(to: 50, lens: lens, neighborhood: 1, smooth: false)) <= lens.fieldWidth / 59)
    }
}

extension GraphDepthNavigationTests {
    @MainActor @Test func movingKeepsTheWrittenLinksAndHoverWithoutShowingTitles() throws {
        let map = twoClusters()
        let nav = GraphDepthNavigation(start: 2, files: map.root, cloud: true)
        let slice = display(map, nav).slice
        let cloud = try #require(slice.cloud)
        let size = CGSize(width: 940, height: 610)
        var camera = nav.current.camera
        camera.focus(on: 4, files: map.root)
        func frame(moving: Bool, exploring: Bool = false, subset: GraphCloudSubset? = nil) -> GraphDepthFrame {
            GraphDepthFrame(map: map, slice: slice, camera: camera, size: size, appearance: .init(),
                            selected: 4, arrivedFrom: 2, subset: subset, moving: moving, exploring: exploring)
        }
        let rest = frame(moving: false)
        let incoming = try #require(rest.arrival)
        #expect(incoming.from == 2 && incoming.to == 4)
        #expect(rest.outgoing.map(\.to) == [0])
        let reading = GraphDepthHighlight(frame: rest, selected: 4, hovered: 2, edge: incoming.id, settled: nil)
        let pending = GraphDepthHighlight(frame: rest, selected: 4, hovered: nil, edge: nil,
                                          pendingFlight: true, settled: reading)
        #expect(pending == reading)
        for exploring in [false, true] {
            let lens = GraphCloudLens(cloud, camera: camera, size: size, radius: map.radius)
            if exploring {
                camera.look(dx: 4, dy: -6, in: lens)
                camera.roam(at: camera.lookAt! - lens.axes.toward * 0.01)
            } else {
                camera.drag(dx: 8, dy: -7, shift: false)
                camera.zoom(by: 1.1)
            }
            let moving = frame(moving: true, exploring: exploring)
            let held = GraphDepthHighlight(frame: moving, selected: 4, hovered: nil, edge: nil, settled: reading)
            #expect(held.focus == 2 && held.edge == incoming.id)
            #expect(moving.arrival?.id == incoming.id && moving.outgoing.map(\.to) == [0])
            #expect(moving.labels(selected: 4, hovered: 2, anchor: 2).isEmpty)
            let changed = GraphDepthHighlight(frame: moving, selected: 0, hovered: nil, edge: nil, settled: reading)
            #expect(changed.focus == 0 && changed.edge == nil)
        }
        let group = GraphCloudSubset(.direct(4), cloud: cloud, scene: map.scene)
        let restricted = frame(moving: true, exploring: true, subset: group)
        let reset = GraphDepthHighlight(frame: restricted, selected: 4, hovered: nil, edge: nil, settled: reading)
        #expect(reset.focus == 4 && reset.edge == nil)
        let stopped = frame(moving: false, exploring: true)
        let resumed = GraphDepthHighlight(frame: stopped, selected: 4, hovered: nil, edge: nil, settled: reading)
        #expect(resumed.focus == 4 && resumed.edge == nil)
        #expect(stopped.arrival?.id == incoming.id && stopped.outgoing.map(\.to) == [0])
    }

    @MainActor @Test func aMovingFallbackDrawsTheSameInkWithoutRetainingAHoverIndex() throws {
        let map = twoClusters()
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let slice = display(map, nav).slice
        let cloud = try #require(slice.cloud)
        let size = CGSize(width: 940, height: 610)
        for scope: GraphCloudScope? in [nil, .cluster(0), .direct(7)] {
            let subset = scope.map { GraphCloudSubset($0, cloud: cloud, scene: map.scene) }
            func frame(moving: Bool) throws -> GraphFrame {
                let view = GraphDepthFrame(map: map, slice: slice, camera: nav.current.camera, size: size,
                                           appearance: .init(), subset: subset, moving: moving, exploring: true)
                return try #require(view.overview)
            }
            let moving = try frame(moving: true), resting = try frame(moving: false)
            let ink = moving.ink(hovered: nil, colors: .empty, environment: .init())
            let cached = resting.ink(hovered: nil, colors: .empty, environment: .init())
            #expect(!ink.isEmpty && moving.background == nil && resting.background != nil)
            #expect(ink.elementsEqual(cached) {
                $0.ends == $1.ends && $0.rgba == $1.rgba && $0.style == $1.style
            })
        }
    }

    /// Warm a mesh and simulate a held turn and forward motion. Measures
    /// preparation of the real drawing, not GPU time or display frame rate.
    @MainActor @Test func movingCloudPreparesOnlyTheActiveMesh() throws {
        let large = ProcessInfo.processInfo.environment["FOLIOWEFT_DEPTH_BENCHMARK"] == "1"
        let count = large ? 50_000 : 960, hubs = large ? 24 : 4
        var pairs = (hubs..<count).map { ($0, $0 % hubs) }
        pairs += (hubs..<(count - hubs)).map { ($0, $0 + hubs) }
        pairs += (1..<hubs).map { ($0, $0 - 1) }
        let map = library((0..<count).map { "Log/Reading \($0).md" }, pairs)
        let nav = GraphDepthNavigation(start: 0, files: count, cloud: true)
        let slice = display(map, nav).slice
        let cloud = try #require(slice.cloud)
        let environment = EnvironmentValues(), cache = GraphMeshCache()
        let size = CGSize(width: 1070, height: 643)
        for scope: GraphCloudScope? in [nil, .cluster(0), .direct(hubs)] {
            let group = scope.map { GraphCloudSubset($0, cloud: cloud, scene: map.scene) }
            let total = group?.files.count ?? count
            try #require(total > 2)
            var camera = nav.current.camera
            if let group {
                camera = cloud.framing(group.files, from: camera, size: size, radius: map.radius)
            }
            func prepare() -> GraphDrawing.Map? {
                let lens = GraphCloudLens(cloud, camera: camera, size: size, radius: map.radius)
                camera.look(dx: 0.6, dy: -0.3, in: lens)
                camera.roam(at: camera.lookAt! - lens.axes.toward * lens.distance * 0.003)
                let frame = GraphDepthFrame(map: map, slice: slice, camera: camera, size: size,
                                            appearance: .init(), selected: 0, subset: group, moving: true, exploring: true)
                let highlight = GraphDepthHighlight(frame: frame, selected: 0, hovered: nil, edge: nil, settled: nil)
                return frame.overview?.drawing(hovered: highlight.focus, strength: 1, previous: nil, residual: 0,
                                               colors: .empty, environment: environment, cache: cache).map
            }
            let warm = try #require(prepare())
            let moving = GraphDepthFrame(map: map, slice: slice, camera: camera, size: size, appearance: .init(),
                                         selected: 0, subset: group, moving: true, exploring: true)
            #expect(moving.landmarks.isEmpty && moving.outgoing.isEmpty && moving.arrival == nil)
            #expect(warm.mesh.items.count == warm.mesh.lineCount + total)
            #expect(warm.mesh.lineCount == (group?.routes.count ?? pairs.count))
            #expect(warm.emphasis.boost.count == total && !warm.emphasis.lifted.isEmpty && warm.rings.isEmpty)
            let frames = large ? 180 : 6
            var reused = 0, samples = 0
            let time = ContinuousClock().measure {
                for _ in 0..<frames {
                    guard let next = prepare() else { continue }
                    if next.mesh === warm.mesh && next.emphasis === warm.emphasis { reused += 1 }
                    samples += next.projection.points.count
                }
            }
            #expect(reused == frames)
            #expect(samples == frames * total)
            if large {
                print("Roaming · \(total) of \(count) files · \(warm.mesh.lineCount) links · \(frames) drawings in \(time)")
            }
        }
    }
}

extension GraphDepthNavigationTests {
    @MainActor @Test func isolatingAClusterUsesOnlyItsFilesAndPreservesTheWayBack() throws {
        let map = twoClusters()
        let size = CGSize(width: 940, height: 610)
        var nav = GraphDepthNavigation(start: 1, files: map.root, cloud: true)
        let all = display(map, nav)
        nav.select(0, in: all, reveal: true)
        let original = nav.current
        let scope = try #require(GraphCloudScope.cluster(of: 0, in: map.scene))
        nav.isolate(scope, in: all, size: size)
        let group = display(map, nav)
        let subset = try #require(group.subset)
        #expect(subset.contains(0) && !subset.contains(1))
        #expect(!subset.contains(-1) && !subset.contains(map.root))
        #expect(subset.files.count == Set(subset.files).count)
        #expect(subset.routes.map(\.id) == map.scene.routes.filter {
            subset.contains($0.from) && subset.contains($0.to)
        }.map(\.id))
        let isolated = nav.current
        let frame = GraphDepthFrame(map: map, slice: group.slice, camera: isolated.camera, size: size,
                                    appearance: .init(), selected: 0, subset: subset)
        let pane = CGRect(origin: .zero, size: size).insetBy(dx: 20, dy: 20)
        #expect(frame.indices == subset.files)
        #expect(frame.points.files.count == subset.files.count)
        #expect(frame.indices.allSatisfy { pane.contains(frame.points[$0]) })
        #expect(!frame.inFront(1))
        let bridge = try #require(map.scene.routes.first { $0.from == 0 && $0.to == 1 })
        #expect(GraphDepthLink(frame: frame, edge: bridge).segment == nil)
        let overlays = frame.overlayTargets(selected: 0, hovered: 1, anchor: 1)
        let labels = frame.labels(selected: 0, hovered: 1, anchor: 1)
        #expect(labels.contains { $0.id == 0 })
        #expect(labels.allSatisfy { subset.contains($0.id) })
        #expect(overlays.allSatisfy(subset.contains))
        #expect(Set(frame.landmarks).count == frame.landmarks.count)
        try checkCloudHub(0, in: frame, labels: labels, overlays: overlays)
        let overview = try #require(frame.overview)
        #expect(overview.light(1) == 0)
        #expect(overview.markerPoints.count == subset.files.count)
        let flat = GraphDepthFrame(map: map, slice: group.slice, camera: .init(.map), size: size,
                                   appearance: .init(), selected: 0, subset: subset)
        #expect(flat.subset == nil && flat.points.files.count == map.root)
        #expect(overview.ink(hovered: 0, colors: .empty, environment: .init()).allSatisfy { $0.ends.x.isFinite })
        let cloud = try #require(group.slice.cloud)
        for _ in 0..<90 {
            nav.beginExploring()
            let lens = GraphCloudLens(cloud, camera: nav.current.camera, size: size, radius: map.radius)
            nav.current.camera.look(dx: 3, dy: -1, in: lens)
        }
        #expect(nav.previous == original && nav.departure == isolated.camera)
        nav.returnFromExploring()
        #expect(nav.current == isolated && !nav.exploring)
        nav.beginExploring()
        nav.current.camera.roam(at: .init(0.8, 0.1, 0))
        nav.select(1, in: group, reveal: true)
        #expect(nav.current.scope == nil && nav.current.selected == 1 && !nav.exploring)
        nav.back()
        #expect(nav.current == isolated)
        nav.back()
        #expect(nav.current == original)
        nav.forward()
        #expect(nav.current == isolated)
        nav.isolate(nil, in: group, size: size)
        #expect(nav.current.camera == isolated.camera && nav.current.scope == nil && !nav.canGoForward)
        nav.back()
        nav.resetCamera()
        #expect(nav.current.scope == nil && nav.current.camera == GraphDepthCamera(.cloud))
    }

    @Test func oneHopViewDeduplicatesFilesAndRetainsDirectionAndParallelEdges() throws {
        let map = library(["A.md", "B.md", "C.md", "D.md", "E.md"], [(0, 0), (0, 2), (2, 0), (4, 0), (2, 4), (1, 2)])
        var nav = GraphDepthNavigation(start: 0, files: map.root)
        nav.view(.cloud, in: display(map, nav))
        let full = display(map, nav)
        nav.isolate(.direct(0), in: full, size: CGSize(width: 600, height: 420))
        let group = display(map, nav)
        let subset = try #require(group.subset)
        #expect(subset.files == [0, 2, 4])
        #expect(subset.routes.map(\.id) == [0, 1, 2, 3, 4])
        let frame = GraphDepthFrame(map: map, slice: group.slice, camera: nav.current.camera,
                                    size: CGSize(width: 600, height: 420), appearance: .init(), selected: 0, subset: subset)
        #expect(frame.indices == [0, 2, 4])
        #expect(frame.overview == nil && !frame.inFront(1) && !frame.inFront(3))
        nav.select(2, in: group, reveal: true)
        #expect(nav.current.scope == .direct(0))
        nav.select(1, in: group, reveal: true)
        #expect(nav.current.scope == nil)
    }

    @Test func isolationReusesTheCurrentCloudAndExpiresAfterLayoutChanges() async throws {
        let map = twoClusters()
        let layout = GraphLayout(.init(graph: map.graph, scope: .global, activeNotePath: nil, depth: 2)!)
        let loader = GraphDepthLoader()
        var points = layout.scene.centers
        let request = GraphDepthDisplay.Request(query: .init(content: .overview), anchor: 0, capacity: 10)
        let full = try #require(await loader.display(request, layout: layout, centers: points))
        let narrow = GraphDepthDisplay.Request(query: request.query, anchor: 0, capacity: 4, scope: .direct(7))
        let first = try #require(await loader.display(narrow, layout: layout, centers: points))
        let subset = try #require(first.subset)
        #expect(first.slice.cloud === full.slice.cloud)
        #expect(subset.files == [1, 7])
        let again = try #require(await loader.display(narrow, layout: layout, centers: points))
        #expect(again.subset === subset)
        let restored = try #require(await loader.display(request, layout: layout, centers: points))
        #expect(restored.slice.cloud === first.slice.cloud && restored.subset == nil)
        let back = try #require(await loader.display(narrow, layout: layout, centers: points))
        #expect(back.subset === subset)
        points[1].x += 70
        let changed = try #require(await loader.display(narrow, layout: layout, centers: points))
        #expect(changed.slice.cloud !== first.slice.cloud && changed.subset !== subset)
    }
}

extension GraphDepthNavigationTests {
    @Test func aHalfTurnHasAVisibleWayBackAndReturningDoesNotMoveTheEye() throws {
        let map = twoClusters()
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let slice = display(map, nav).slice
        let cloud = try #require(slice.cloud)
        let size = CGSize(width: 922, height: 645)
        func lens(_ camera: GraphDepthCamera) -> GraphCloudLens {
            GraphCloudLens(cloud, camera: camera, size: size, radius: map.radius)
        }
        let home = nav.current.camera
        var turned = home
        turned.look(dx: .pi / 0.0045, dy: 17, in: lens(home))
        let away = GraphDepthFrame(map: map, slice: slice, camera: turned, size: size, appearance: .init(),
                                   selected: map.root, exploring: true)
        #expect(!away.hasVisibleFile)
        let eye = lens(turned).eye
        var faced = turned
        faced.face(cloud.points[0], in: lens(turned))
        let view = lens(faced)
        let center = view.viewport.point(view.project(cloud.points[0]).center)
        #expect(hypot(center.x - size.width / 2, center.y - size.height / 2) < 0.001)
        for end in [faced, home] {
            let flight = GraphCloudFlight(from: turned, to: end, in: cloud, returning: end == home)
            for i in 0...40 {
                let pose = lens(flight.position(CGFloat(i) / 40))
                #expect(simd_distance(pose.eye, eye) < 0.00001)
                #expect(abs(pose.distance - view.distance) < 0.00001)
            }
        }
        let restored = GraphDepthFrame(map: map, slice: slice, camera: faced, size: size, appearance: .init(),
                                       selected: 0, exploring: true)
        #expect(restored.hasVisibleFile)
    }
}

extension GraphDepthNavigationTests {
    @Test func framingFromObliqueAnglesKeepsEveryMemberInsideTheLens() throws {
        let map = twoClusters()
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let cloud = try #require(display(map, nav).slice.cloud)
        var camera = nav.current.camera
        let scopes = [GraphCloudScope.direct(0), .direct(9), .cluster(1)]
        for size in [CGSize(width: 1260, height: 525), CGSize(width: 470, height: 740)] {
            let safe = CGRect(origin: .zero, size: size).insetBy(dx: 35.9, dy: 35.9)
            for _ in 0..<12 {
                camera.drag(dx: 66, dy: -19, shift: false)
                for scope in scopes {
                    let files = scope.files(in: cloud, scene: map.scene)
                    let framed = cloud.framing(files, from: camera, size: size, radius: map.radius)
                    #expect(framed.yaw == camera.yaw && framed.pitch == camera.pitch)
                    let view = GraphCloudLens(cloud, camera: framed, size: size, radius: map.radius)
                    if let id = files.first(where: { id in
                        let p = view.project(cloud.points[id])
                        return p.depth > 0.721 || !safe.contains(view.viewport.point(p.center))
                    }) {
                        let p = view.project(cloud.points[id])
                        Issue.record("File \(id) at \(view.viewport.point(p.center)), z \(p.depth), for \(scope) in \(size), zoom \(framed.pan.zoom), yaw \(framed.yaw)")
                    }
                }
            }
        }
        camera.frame(at: .zero, zoom: 0.4)
        camera.zoom(by: 1.1)
        #expect(abs(camera.pan.zoom - 0.44) < 0.00001)
        let lens = GraphCloudLens(cloud, camera: camera, size: CGSize(width: 1260, height: 525), radius: map.radius)
        lens.dolly(&camera, by: 0.5, around: .zero, aim: nil)
        #expect(camera.pan.zoom == 0.4)
        camera.frame(at: .zero, zoom: 32)
        camera.focus(on: 1, files: map.root)
        #expect(camera.pan.zoom == 3)
        camera.frame(at: .zero, zoom: 32)
        camera.zoom(by: 1.2)
        camera.focus(on: 1, files: map.root)
        #expect(camera.pan.zoom > 32)
    }
}

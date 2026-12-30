import AppKit
@testable import FolioWeft
@testable import FolioWeftCore
import Testing

/// What the eye would notice: jumps, detours, sizes that snap, and motion that should not be there.
@MainActor
struct GraphMotionTests {
    private let size = CGSize(width: 900, height: 640)
    private let bounds = CGRect(x: -4_000, y: -3_000, width: 8_000, height: 6_000)

    private func node(_ name: String) -> IndexedNode {
        IndexedNode(path: VaultPath(name)!, kind: .note, title: name, body: "", documentID: nil, revision: "",
                    reason: nil, quote: nil, capturedAt: nil, isTextCapture: false, capturedWith: nil, source: nil, page: nil)
    }

    private func link(_ from: String, _ to: String) -> IndexedEdge {
        IndexedEdge(from: VaultPath(from)!, to: VaultPath(to)!, kind: .ordinary, origin: .markdown, page: nil, fragment: nil)
    }

    private func star(_ leaves: Int) -> IndexedGraph {
        let names = (0..<leaves).map { "Leaf \($0).md" }
        return IndexedGraph(nodes: [node("Hub.md")] + names.map(node), edges: names.map { link("Hub.md", $0) })
    }

    private func request(_ graph: IndexedGraph, filter: String = "", local: String? = nil) -> GraphLayout.Request {
        var rule = GraphFilter()
        rule.query = filter
        return GraphLayout.Request(graph: graph, scope: local == nil ? .global : .local,
                                   activeNotePath: local.map { VaultPath($0)! }, depth: 1, filter: rule)!
    }

    /// Plays at 120 frames a second, however busy the machine is.
    @MainActor
    private final class Film {
        let clock = GraphClock(runs: false)
        private(set) var frames = 0

        func advance(_ count: Int = 1) async throws {
            for _ in 0..<count {
                frames += 1
                clock.tick(at: Double(frames) / 120)
                // Time for the solver, which answers from another thread.
                try await Task.sleep(for: .microseconds(500))
            }
        }

        /// Runs until nothing moves and returns every distinct value seen on the way.
        @discardableResult
        func play<Value: Equatable>(while running: () -> Bool, _ value: () -> Value) async throws -> [Value] {
            var seen = [value()]
            let last = frames + 5_000
            while running(), frames < last {
                try await advance()
                let next = value()
                if next != seen.last { seen.append(next) }
            }
            #expect(!running(), "Still moving after 5,000 frames")
            return seen
        }

        func finish(_ stage: GraphStage) async throws {
            try await play(while: { stage.picture?.motion.isRunning == true || !stage.steering.hasArrived }) { 0 }
        }
    }

    // MARK: Camera

    @Test(arguments: [true, false])
    func undoRestoresTheWholeManualLayoutEvenDuringRearrangement(animate: Bool) async throws {
        let film = Film()
        let motion = GraphMotion(clock: film.clock)
        let scene = GraphScene(graph: star(300), anchor: nil)
        motion.configure(scene: scene, settings: .init(visible: true, animate: animate, forces: .init()),
                         start: .init(centers: scene.centers, bounds: scene.bounds))
        motion.drag(0, to: CGPoint(x: -111, y: 440))
        motion.release()
        let kept = motion.arrangement
        motion.startLayout(reversible: true)
        #expect(motion.undoableEdit == .rearrangement)
        #expect(motion.isRunning == animate)
        try await film.advance(15)
        #expect(motion.centers != kept)
        let midway = motion.centers
        motion.undoLayout()
        if animate { #expect(motion.centers == midway) }
        #expect(motion.undoableEdit == nil)
        #expect(motion.arrangement == kept)
        try await film.play(while: { motion.isRunning }) { 0 }
        #expect(motion.centers == kept)
        motion.startLayout(reversible: true)
        motion.drag(1, to: .zero)
        motion.release()
        #expect(motion.undoableEdit == .drag)
        motion.stop()
    }

    @Test(arguments: [true, false])
    func undoLastDragRecoversEveryPositionEvenDuringASecondDrop(animate: Bool) async throws {
        let film = Film(), motion = GraphMotion(clock: film.clock)
        let scene = GraphScene(graph: star(420), anchor: nil)
        let settings = GraphMotion.Settings(visible: true, animate: animate, forces: .init())
        motion.configure(scene: scene, settings: settings,
                         start: .init(centers: scene.centers, bounds: scene.bounds))
        let hub = try #require(scene.index(of: VaultPath("Hub.md")!))
        motion.drag(hub, to: CGPoint(x: 360, y: 120))
        motion.release()
        let first = motion.arrangement
        #expect(motion.undoableEdit == .drag)
        try await film.advance(5)
        motion.hold()
        motion.drag(hub, to: CGPoint(x: -160, y: 250))
        motion.release()
        try await film.advance(5)
        let visible = motion.centers
        #expect(motion.arrangement != first)
        motion.undoLayout()
        #expect(motion.undoableEdit == nil)
        #expect(motion.arrangement == first)
        if animate { #expect(motion.centers == visible) }
        try await film.play(while: { motion.isRunning }) { 0 }
        #expect(motion.centers == first)
        motion.drag(hub, to: .zero, precise: true)
        motion.release()
        #expect(motion.undoableEdit == .drag)
        motion.undoLayout()
        #expect(motion.arrangement == first)
        motion.drag(hub, to: .zero)
        motion.release()
        var changed = settings
        changed.forces.link *= 1.5
        motion.configure(scene: scene, settings: changed)
        #expect(motion.undoableEdit == nil)
        motion.stop()
    }

    @Test func findTravelsStraightToTheResult() {
        let target = CGPoint(x: 3_100, y: -2_200)
        let start = GraphCamera()
        var end = start
        end.center(on: target, in: GraphViewport(size: size, bounds: bounds, zoom: 1, offset: .zero), maximum: 128)
        #expect(end.zoom > 5)
        var last = CGFloat.infinity
        var zoom = start.zoom
        for step in 0...40 {
            let camera = start.moved(CGFloat(step) / 40, to: end)
            let point = GraphViewport(size: size, bounds: bounds, zoom: camera.zoom, offset: camera.offset).point(target)
            let distance = hypot(point.x - size.width / 2, point.y - size.height / 2)
            #expect(distance <= last + 0.001, "The result drifted away from the center on its way there")
            // Every step magnifies by the same factor, so a long zoom does not rush at one end.
            if step > 0 { #expect(abs(camera.zoom / zoom - pow(end.zoom, 1 / 40)) < 0.001) }
            (last, zoom) = (distance, camera.zoom)
        }
        #expect(last < 0.001)
        #expect(start.moved(1, to: end).zoom == end.zoom)
    }

    @Test func aZoomKeepsThePointUnderThePointer() {
        let start = GraphCamera(offset: CGSize(width: 80, height: -35), zoom: 1.4)
        let pivot = CGSize(width: -140, height: 60)
        var end = start
        end.zoom(by: 3, maximum: 16, about: pivot)
        let held = (x: (pivot.width - start.offset.width) / start.zoom, y: (pivot.height - start.offset.height) / start.zoom)
        for step in 1...20 {
            let camera = start.moved(CGFloat(step) / 20, to: end)
            #expect(abs(held.x * camera.zoom + camera.offset.width - pivot.width) < 0.001)
            #expect(abs(held.y * camera.zoom + camera.offset.height - pivot.height) < 0.001)
        }
    }

    @Test func pressesAddUpAndTheHandInterruptsWithoutAJump() async throws {
        let film = Film(), steering = GraphSteering(clock: film.clock)
        steering.animates = true
        for _ in 0..<3 { steering.travel(over: 0.3) { $0.zoom(by: 1.2, maximum: 16) } }
        #expect(abs(steering.destination.zoom - 1.728) < 0.0001)
        #expect(steering.camera.zoom == 1, "The camera jumped")
        try await film.advance(11)
        let seen = steering.camera
        #expect(seen.zoom > 1 && seen.zoom < 1.728)
        var panned = steering.camera
        panned.offset.width += 5
        steering.move(to: panned)
        try await film.advance(8)
        #expect(steering.camera == panned && steering.destination == panned)
    }

    @Test func reduceMotionGoesStraightThere() {
        let steering = GraphSteering()
        steering.travel(over: 0.3) { $0.zoom(by: 1.2, maximum: 16) }
        #expect(steering.camera.zoom == 1.2)
        let highlight = GraphHighlight()
        highlight.show(VaultPath("A.md"), animate: false)
        #expect(highlight.strength == 1)
        highlight.show(nil, animate: false)
        #expect(highlight.strength == 0 && highlight.path == nil)
    }

    @Test func aFindResultStaysTheTargetWhileItsNodeMoves() async throws {
        let film = Film(), steering = GraphSteering(clock: film.clock)
        steering.animates = true
        steering.travel(to: GraphCamera(offset: CGSize(width: 300, height: 100), zoom: 2), over: 0.2)
        try await film.advance(5)
        steering.followMatch(from: CGSize(width: 300, height: 100), to: CGSize(width: 320, height: 90))
        try await film.play(while: { !steering.hasArrived }) { steering.camera }
        #expect(steering.camera.offset == CGSize(width: 320, height: 90))
        steering.move(to: GraphCamera(offset: .zero, zoom: 2))
        steering.followMatch(from: CGSize(width: 320, height: 90), to: CGSize(width: 1, height: 1))
        #expect(steering.camera.offset == .zero, "A deliberate pan was undone")
    }

    @Test func theHighlightFadesAndRemembersItsNoteUntilItIsGone() async throws {
        let film = Film(), highlight = GraphHighlight(clock: film.clock), path = VaultPath("A.md")!
        highlight.show(path, animate: true)
        #expect(highlight.path == path && highlight.strength == 0)
        let rise = try await film.play(while: { highlight.strength < 1 }) { highlight.strength }
        #expect(rise == rise.sorted() && rise.count > 3)
        highlight.show(nil, animate: true)
        #expect(highlight.path == path)
        let fall = try await film.play(while: { highlight.strength > 0 }) { highlight.strength }
        #expect(fall == fall.sorted(by: >) && fall.count > 3)
        #expect(highlight.path == nil)
    }

    @Test func aSweepLightsLinksBeforeShowingExtraText() async throws {
        let film = Film(), highlight = GraphHighlight(clock: film.clock)
        let a = VaultPath("A.md")!, b = VaultPath("B.md")!
        highlight.show(a, animate: true)
        try await film.advance(6)
        #expect(highlight.strength > 0 && highlight.inspected == nil)
        highlight.show(b, animate: true)
        try await film.advance(6)
        #expect(highlight.path == b && highlight.inspected == nil)
        try await film.advance(18)
        #expect(highlight.inspected == b)
        highlight.show(nil, animate: true)
        try await film.advance(30)
        #expect(highlight.inspected == nil)
        highlight.show(a, animate: false)
        #expect(highlight.inspected == a && !film.clock.isRunning(highlight))
    }

    @Test(arguments: [false, true])
    func aBriefGapKeepsTheCardAndAContinuousSweepCannotPinIt(animate: Bool) async throws {
        let film = Film(), light = GraphHighlight(clock: film.clock)
        let first = VaultPath("First.md")!, second = VaultPath("Second.md")!
        light.show(first, animate: animate, text: .hover)
        try await film.advance(13)
        #expect(light.inspected == nil && light.strength > 0)
        try await film.advance(25)
        #expect(light.inspected == first && light.textOpacity == 1)
        light.show(nil, animate: animate, text: .hover)
        try await film.advance(6)
        #expect(light.inspected == first && light.textOpacity == 1)
        light.show(first, animate: animate, text: .hover)
        try await film.advance(2)
        #expect(light.inspected == first)
        for i in 0..<12 {
            light.show(VaultPath("Crossing \(i).md")!, animate: animate, text: .hover)
            try await film.advance(4)
        }
        #expect(light.inspected == nil && light.textOpacity == 0)
        light.show(second, animate: animate, text: .selection)
        #expect(light.inspected == second && light.textOpacity == 1)
        light.show(second, animate: animate, text: .hidden)
        try await film.advance(22)
        #expect(light.inspected == nil && light.path == second)
        light.show(nil, animate: animate, text: .hidden)
        try await film.advance(35)
        #expect(light.path == nil && !film.clock.isRunning(light))
    }

    @Test(arguments: [false, true])
    func crossingSeveralFilesKeepsAnExplicitChoiceUntilOneIsRead(animate: Bool) async throws {
        let film = Film(), light = GraphHighlight(clock: film.clock)
        let choice = VaultPath("Selected.md")!, other = VaultPath("Other.md")!
        light.show(choice, animate: animate, text: .selection)
        func sweep() async throws {
            for i in 0..<12 {
                light.show(VaultPath("Passing \(i).md")!, animate: animate, text: .hover, keeping: choice)
                try await film.advance(4)
            }
        }
        try await sweep()
        #expect(light.inspected == choice && light.textOpacity == 1)
        light.show(other, animate: animate, text: .hover, keeping: choice)
        try await film.advance(32)
        #expect(light.inspected == other && light.textOpacity == 1)
        try await sweep()
        #expect(light.inspected == choice && light.textOpacity == 1)
        light.show(nil, animate: animate, text: .hover, keeping: choice)
        try await film.advance(32)
        #expect(light.path == choice && !film.clock.isRunning(light))
        light.arrive()
        #expect(light.inspected == choice && light.path == choice && !film.clock.isRunning(light))
        light.show(nil, animate: animate, text: .hidden)
        try await film.advance(32)
        #expect(light.inspected == nil && !film.clock.isRunning(light))
    }

    @Test func leavingTheCanvasDoesNotTurnANearMissIntoASelection() async throws {
        let film = Film(), light = GraphHighlight(clock: film.clock)
        let file = VaultPath("Passing.md")!
        light.show(file, animate: true, text: .hover)
        try await film.advance(4)
        light.arrive()
        #expect(light.inspected == nil && !film.clock.isRunning(light))
        light.show(file, animate: true, text: .selection)
        light.arrive()
        #expect(light.inspected == file && light.textOpacity == 1)
    }

    @Test func aCardChangesCornersOnlyToLeaveTheTargetClear() {
        let pane = CGRect(x: 0, y: 0, width: 900, height: 600)
        let card = CGSize(width: 346, height: 160)
        func dock(_ x: CGFloat, _ y: CGFloat, fromScan: Bool = false) -> CGRect {
            let target = CGRect(x: x, y: y, width: 85, height: 42)
            let dock = GraphCardDock(target: target, source: fromScan ? .scan : .canvas)
            let area = CGRect(origin: dock.origin(in: pane, card: card), size: card)
            #expect(pane.contains(area) && !area.intersects(target))
            return area
        }
        #expect(dock(384, 280) == dock(384, 320))
        #expect(dock(384, 55) == dock(384, 520))
        #expect(dock(64, 60).minX > 0)
        #expect(dock(384, 280, fromScan: true).maxX == pane.maxX)
        #expect(dock(800, 60, fromScan: true).minY > 0)
        let badge = CGRect(x: 50, y: 120, width: 40, height: 22)
        let docked = GraphCardDock(target: .null, source: .canvas, pages: [badge])
        let short = docked.origin(in: pane, card: CGSize(width: card.width, height: 102))
        #expect(short == docked.origin(in: pane, card: card))
        #expect(short.y == 0 && short.x > 0)
        #expect(!CGRect(origin: short, size: card).intersects(badge))
        let find = GraphCardDock(target: .null, source: .find, labels: [badge, badge])
        #expect(find.origin(in: pane, card: card) == .zero, "Find covers the upper-right corner")
    }

    @Test func aHoverCanReverseBeforeItsCrossfadeHasFinished() async throws {
        let film = Film(), highlight = GraphHighlight(clock: film.clock)
        let a = VaultPath("A.md")!, b = VaultPath("B.md")!
        highlight.show(a, animate: true)
        try await film.advance(20)
        highlight.show(b, animate: true)
        #expect(highlight.previous == a && highlight.residual == 1 && highlight.strength == 0)
        try await film.advance(7)
        let rising = highlight.strength, falling = highlight.residual
        #expect(0 < rising && rising < 1 && 0 < falling && falling < 1)
        highlight.show(a, animate: true)
        #expect(highlight.previous == b && highlight.strength == falling && highlight.residual == rising)
        highlight.arrive()
        #expect(highlight.path == a && highlight.strength == 1 && highlight.previous == nil)
        #expect(!film.clock.isRunning(highlight))
    }

    // MARK: Pictures

    /// The screen position of every file that both pictures show.
    private func screen(_ stage: GraphStage) throws -> [VaultPath: CGPoint] {
        let picture = try #require(stage.picture)
        let camera = stage.steering.camera
        let view = GraphViewport(size: size, bounds: picture.motion.bounds, zoom: camera.zoom, offset: camera.offset)
        return Dictionary(uniqueKeysWithValues: zip(picture.scene.nodes.map(\.id), picture.motion.centers.map(view.point)))
    }

    private func jump(_ before: [VaultPath: CGPoint], _ after: [VaultPath: CGPoint]) -> CGFloat {
        before.compactMap { path, old in after[path].map { hypot($0.x - old.x, $0.y - old.y) } }.max() ?? 0
    }

    @Test(arguments: [("Leaf 1", nil), ("", "Leaf 3.md")] as [(String, String?)])
    func anotherPictureStartsWhereTheLastOneStopped(filter: String, local: String?) async throws {
        let film = Film(), stage = GraphStage(clock: film.clock)
        let graph = star(60)
        await stage.show(request(graph), active: nil, appearance: .init(), animate: true)
        try await film.finish(stage)
        stage.steering.move(to: GraphCamera(offset: CGSize(width: 40, height: 25), zoom: 1.3))
        let before = try screen(stage)
        await stage.show(request(graph, filter: filter, local: local), active: nil, appearance: .init(), animate: true)
        let motion = try #require(stage.picture).motion
        #expect(jump(before, try screen(stage)) < 0.01, "The files on screen jumped")

        let steps = try await film.play(while: { motion.isRunning || !stage.steering.hasArrived }) { try! screen(stage) }
        #expect(steps.count > 40)
        let longest = zip(steps.dropFirst(), steps).map { jump($0.1, $0.0) }.max() ?? 0
        #expect(longest < 40, "A single frame moved a file by \(longest) points")
        #expect(stage.steering.camera == GraphCamera())
        #expect(motion.bounds == stage.picture?.scene.fittedBounds(motion.centers))
    }

    @Test func aNewNoteGrowsOutOfTheNoteItLinksTo() async throws {
        let film = Film(), stage = GraphStage(clock: film.clock)
        await stage.show(request(star(6)), active: nil, appearance: .init(), animate: true)
        try await film.finish(stage)
        let before = try screen(stage)
        let grown = IndexedGraph(nodes: star(6).nodes + [node("New.md")], edges: star(6).edges + [link("New.md", "Leaf 2.md")])
        await stage.show(request(grown), active: nil, appearance: .init(), animate: true)
        let picture = try #require(stage.picture)
        let new = try #require(picture.scene.index(of: VaultPath("New.md")!))
        let origin = try #require(picture.scene.index(of: VaultPath("Leaf 2.md")!))
        #expect(picture.scene.nodes.indices.filter { picture.motion.growth.size($0) == 0 } == [new])
        #expect(picture.motion.growth.opacity(new) == 0 && picture.motion.growth.opacity(origin) == 1)
        #expect(picture.motion.centers[new] == picture.motion.centers[origin])
        #expect(jump(before, try screen(stage)) < 0.01)
        try await film.finish(stage)
        #expect(picture.motion.growth == GraphGrowth())
        #expect(picture.motion.centers == picture.motion.arrangement)
        #expect(picture.motion.centers[new] != picture.motion.centers[origin])
    }

    /// Back from a local graph to the vault. Files several links away must not
    /// fly in from outside, and a note that gains links must not swell at once.
    @Test func theRestOfTheVaultUnfoldsFromWhatWasOnScreen() async throws {
        let film = Film(), stage = GraphStage(clock: film.clock)
        let hub = VaultPath("Hub.md")!
        let far = (0..<5).map { "Far \($0).md" }
        let graph = IndexedGraph(nodes: star(6).nodes + [node("Next.md")] + far.map(node),
                                 edges: star(6).edges + [link("Leaf 0.md", "Next.md")] + far.map { link("Next.md", $0) })
        await stage.show(request(graph, local: "Hub.md"), active: hub, appearance: .init(), animate: true)
        try await film.finish(stage)
        let local = try #require(stage.picture).scene
        #expect(local.nodes.count == 7)
        await stage.show(request(graph), active: hub, appearance: .init(), animate: true)
        let picture = try #require(stage.picture)
        func index(_ name: String) throws -> Int { try #require(picture.scene.index(of: VaultPath(name)!)) }
        let door = try index("Leaf 0.md")
        for name in ["Next.md"] + far {
            #expect(picture.motion.centers[try index(name)] == picture.motion.centers[door], "\(name) starts elsewhere")
        }
        let old = local.nodes[try #require(local.index(of: VaultPath("Leaf 0.md")!))].diameter
        #expect(picture.scene.nodes[door].diameter > old)
        #expect(abs(picture.scene.nodes[door].diameter * picture.motion.growth.size(door) - old) < 0.001)
    }

    @Test func reduceMotionShowsTheNextPictureAtOnce() async throws {
        let stage = GraphStage()
        let graph = star(60)
        await stage.show(request(graph), active: nil, appearance: .init(), animate: false)
        stage.steering.move(to: GraphCamera(offset: .zero, zoom: 2))
        await stage.show(request(graph, filter: "Leaf 1"), active: nil, appearance: .init(), animate: false)
        let motion = try #require(stage.picture).motion
        #expect(!motion.isRunning)
        #expect(motion.centers == stage.picture?.scene.centers)
        #expect(motion.growth == GraphGrowth())
        #expect(stage.steering.camera == GraphCamera())
    }

    /// A small graph names every file. The names must not hop around their files while these move.
    @Test func labelsKeepTheirSideWhileTheGraphOpens() async throws {
        let film = Film(), motion = GraphMotion(clock: film.clock)
        let second = (0..<4).map { "Second \($0).md" }
        let graph = IndexedGraph(nodes: star(24).nodes + second.map(node),
                                 edges: star(24).edges + second.indices.map { link("Leaf \($0).md", second[$0]) })
        let scene = GraphScene(graph: graph, anchor: nil)
        motion.configure(scene: scene, settings: .init(visible: true, animate: true, forces: .init()))
        var hops = (before: 0, now: 0), free = GraphPlacement(), kept = GraphPlacement()
        func label(after last: GraphPlacement) -> GraphPlacement {
            let view = GraphViewport(size: CGSize(width: 1_200, height: 720), bounds: motion.bounds, zoom: 1, offset: .zero)
            let frame = GraphFrame(scene: scene, centers: motion.centers, viewport: view, appearance: .init(), active: nil)
            return GraphAnnotations(frame: frame, active: nil, found: nil, hovered: nil, after: last).placement
        }
        func count(_ old: GraphPlacement, _ new: GraphPlacement) -> Int {
            new.labels.filter { path, side in old.labels[path].map { $0 != side } ?? false }.count
        }
        try await film.play(while: { motion.isRunning }) {
            guard film.frames.isMultiple(of: 2) || !motion.isRunning else { return film.frames }
            let next = (free: label(after: .init()), kept: label(after: kept))
            hops.before += count(free, next.free)
            hops.now += count(kept, next.kept)
            (free, kept) = next
            return film.frames
        }
        #expect(hops.before > 20, "This graph no longer shows the problem")
        #expect(hops.now * 3 < hops.before, "\(hops.now) hops, \(hops.before) without the memory")
        #expect(kept.labels.count >= free.labels.count - 1, "Names are missing at rest")
        #expect(label(after: kept).labels == kept.labels, "A graph at rest changes its names")
    }

    // MARK: Interruptions

    @Test(arguments: [false, true])
    func grabbingADotWhileGlobalArrivesDoesNotSaveIntermediatePositions(importing: Bool) async throws {
        let film = Film(), graph = star(300)
        let stage = GraphStage(clock: film.clock)
        await stage.show(request(graph), active: nil, appearance: .init(), animate: false)
        if !importing {
            await stage.show(request(graph, local: "Leaf 0.md"), active: nil, appearance: .init(), animate: false)
        }
        await stage.show(request(importing ? star(420) : graph), active: nil, appearance: .init(), animate: true)
        let motion = try #require(stage.picture).motion
        try await film.advance(3)
        let seen = motion.centers
        var target = motion.arrangement
        try #require(seen != target)
        _ = stage.hold(size: size)
        let point = CGPoint(x: -554, y: 912)
        motion.drag(1, to: point)
        #expect(motion.centers[1] == point)
        #expect(motion.centers.last == seen.last)
        try await film.advance(2)
        motion.release()
        target[1] = point
        #expect(motion.arrangement == target)
        try await film.finish(stage)
        #expect(motion.centers == target)
    }

    /// A local graph that has just been left, some frames into the way back to the vault.
    private func onTheWayToGlobal(_ film: Film, frames: Int) async throws -> GraphStage {
        let stage = GraphStage(clock: film.clock)
        await stage.show(request(star(12), local: "Leaf 3.md"), active: nil, appearance: .init(), animate: true)
        try await film.finish(stage)
        await stage.show(request(star(12)), active: nil, appearance: .init(), animate: true)
        try await film.advance(frames)
        return stage
    }

    /// The real input view with the frame that is on screen, as SwiftUI would hand it over.
    @MainActor
    private final class Hand {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 640), styleMask: [], backing: .buffered, defer: true)
        let view = GraphInputSurface.InputView()
        let stage: GraphStage
        var active: VaultPath?
        private(set) var hovered = GraphHit.background

        init(_ stage: GraphStage, active: VaultPath? = nil) {
            self.stage = stage
            self.active = active
            window.isReleasedWhenClosed = false
            window.contentView = view
            look()
        }

        func look() {
            guard let picture = stage.picture else { return }
            let camera = stage.steering.camera
            let port = picture.scene.viewport(size: view.bounds.size, bounds: picture.motion.bounds, camera: camera)
            let frame = GraphFrame(scene: picture.scene, centers: picture.motion.centers, viewport: port,
                                   appearance: .init(), active: nil, growth: picture.motion.growth)
            // Hovering changes the labels, as in the renderer.
            var focus: VaultPath?
            if case .node(let index) = hovered { focus = picture.scene.nodes[index].id }
            let annotations = GraphAnnotations(frame: frame, active: active, found: nil, hovered: focus, after: stage.placement)
            stage.placement = annotations.placement
            view.input = GraphInputSurface(frame: frame, stage: stage, maximumZoom: 16, motion: picture.motion,
                                           annotations: annotations, reading: picture.reading.id, pressing: .constant(false),
                                           hover: { [weak self] in self?.hovered = $0 },
                                           canClick: { _ in true }, actions: { _ in [] }, click: { _ in }, focus: {},
                                           keyDown: { _, _, _ in .ignored })
        }

        func place(_ index: Int) -> CGPoint {
            look()
            return view.input!.frame.points[index]
        }

        func mouse(_ type: NSEvent.EventType, _ point: CGPoint, modifiers: NSEvent.ModifierFlags = []) {
            look()
            let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: modifiers, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            switch type {
            case .leftMouseDown: view.mouseDown(with: event)
            case .leftMouseDragged: view.mouseDragged(with: event)
            case .mouseMoved: view.mouseMoved(with: event)
            default: view.mouseUp(with: event)
            }
        }
    }

    @Test(arguments: ["small", "overview", "local", "motion off"])
    func optionAtPressPlacesOnlyOneFileEvenIfTheKeyIsReleased(_ map: String) async throws {
        let film = Film(), stage = GraphStage(clock: film.clock)
        let graph = star(map == "overview" ? 350 : 8)
        await stage.show(request(graph, local: map == "local" ? "Hub.md" : nil),
                         active: nil, appearance: .init(), animate: map != "motion off")
        try await film.finish(stage)
        let picture = try #require(stage.picture)
        let index = try #require(picture.scene.index(of: VaultPath("Hub.md")!))
        let hand = Hand(stage)
        let start = hand.place(index)
        var saved = picture.motion.arrangement
        let target = CGPoint(x: start.x + 82, y: start.y - 44)
        hand.mouse(.leftMouseDown, start, modifiers: map == "motion off" ? [] : .option)
        hand.mouse(.leftMouseDragged, target)
        try await film.advance(10)
        saved[index] = picture.motion.centers[index]
        hand.mouse(.leftMouseUp, target)
        try await film.finish(stage)
        #expect(picture.motion.arrangement == saved && picture.motion.centers == saved)
        let end = hand.place(index)
        #expect(hypot(end.x - target.x, end.y - target.y) < 0.01)
    }

    /// Grab a file while the view still travels. It has to stay in the hand.
    @Test(arguments: ["a new picture", "Find", "Fit"])
    func aGrabbedNodeStaysUnderThePointer(during travel: String) async throws {
        let film = Film(), stage = try await onTheWayToGlobal(film, frames: travel == "a new picture" ? 5 : 400)
        let picture = try #require(stage.picture), index = try #require(picture.scene.index(of: VaultPath("Leaf 3.md")!))
        if travel == "Find" {
            stage.steering.travel(to: GraphCamera(offset: CGSize(width: 260, height: -140), zoom: 2.4), over: 0.42)
        } else if travel == "Fit" {
            stage.steering.move(to: GraphCamera(offset: CGSize(width: 60, height: 40), zoom: 1.5))
            picture.motion.fit()
            stage.steering.travel(to: GraphCamera(), over: 0.42)
        }
        try await film.advance(4)
        let hand = Hand(stage)
        let pressed = hand.place(index)
        var pointer = CGPoint(x: pressed.x + 2, y: pressed.y - 1)
        hand.mouse(.leftMouseDown, pointer)
        // The view goes on until the pointer has moved a little.
        try await film.advance(3)
        for step in 0..<20 {
            pointer.x += 7
            pointer.y -= 3
            hand.mouse(.leftMouseDragged, pointer)
            for _ in 0..<2 {
                let place = hand.place(index)
                #expect(hypot(place.x - pointer.x + 2, place.y - pointer.y - 1) < 0.01, "Lost in step \(step)")
                try await film.advance()
            }
        }
        hand.mouse(.leftMouseUp, pointer)
        try await film.advance(2)
        let place = hand.place(index)
        #expect(hypot(place.x - pointer.x, place.y - pointer.y) < 12, "Snapped away on release")
    }

    /// Its card and highlight used to travel along with the file, away from the pointer.
    @Test func aFileThatMovesAwayFromARestingPointerLetsGo() async throws {
        let film = Film(), stage = try await onTheWayToGlobal(film, frames: 5)
        let index = try #require(stage.picture?.scene.index(of: VaultPath("Leaf 3.md")!)), hand = Hand(stage)
        let pointer = hand.place(index)
        hand.mouse(.mouseMoved, pointer)
        #expect(hand.hovered == .node(index))
        var seen = [hand.hovered], away = false
        for _ in 0..<240 {
            try await film.advance()
            let place = hand.place(index)
            await Task.yield()
            away = away || hypot(place.x - pointer.x, place.y - pointer.y) > 60
            if seen.last != hand.hovered { seen.append(hand.hovered) }
        }
        #expect(away, "The file has to move for this test")
        #expect(seen == [.node(index), .background], "Files that pass by are not picked up: \(seen)")
        hand.mouse(.mouseMoved, hand.place(index))
        #expect(hand.hovered == .node(index))
        try await film.advance(10)
        hand.look()
        await Task.yield()
        #expect(hand.hovered == .node(index), "A file at rest keeps its card")
    }

    /// A name that jumps to the other side of its file when hovered leaves the pointer, and its card closes.
    @Test func aNameUnderThePointerStaysThere() async throws {
        let film = Film(), stage = GraphStage(clock: film.clock), hub = VaultPath("Hub.md")!
        await stage.show(request(star(8), local: hub.value), active: hub, appearance: .init(), animate: false)
        let hand = Hand(stage, active: hub)
        hand.look()
        var sides = Set<GraphAnnotations.NodeAnnotation.Side>()
        for annotation in hand.view.input!.annotations.nodes where annotation.showsLabel {
            let index = try #require(stage.picture?.scene.index(of: annotation.id)), name = annotation.labelFrame
            let pointer = CGPoint(x: name.midX, y: name.midY)
            hand.mouse(.mouseMoved, pointer)
            guard hand.hovered == .node(index) else { continue }
            sides.insert(annotation.side)
            for _ in 0..<3 {
                hand.look()
                await Task.yield()
            }
            #expect(hand.view.input!.annotations.hit(at: pointer, in: hand.view.input!.frame) == .node(index), "\(annotation.id.value)")
            #expect(hand.hovered == .node(index), "\(annotation.id.value)")
            hand.mouse(.mouseMoved, CGPoint(x: 1, y: 1))
            hand.look()
        }
        #expect(sides.isSuperset(of: [.above, .below]))
    }

    /// Names make room for each other. Only a file that moves takes its card away.
    @Test func aNameThatMakesRoomKeepsItsCard() async throws {
        let film = Film(), stage = GraphStage(clock: film.clock), hub = VaultPath("Hub.md")!
        await stage.show(request(star(8), local: hub.value), active: hub, appearance: .init(), animate: false)
        let hand = Hand(stage, active: hub)
        hand.look()
        let name = try #require(hand.view.input!.annotations.nodes.first { $0.showsLabel && $0.side == .above })
        let index = try #require(stage.picture?.scene.index(of: name.id))
        let pointer = CGPoint(x: name.labelFrame.midX, y: name.labelFrame.midY)
        hand.mouse(.mouseMoved, pointer)
        try #require(hand.hovered == .node(index))
        hand.active = nil
        stage.placement = .init()
        for _ in 0..<3 {
            hand.look()
            await Task.yield()
        }
        #expect(hand.view.input!.annotations.hit(at: pointer, in: hand.view.input!.frame) != .node(index), "The name has to move")
        #expect(hand.hovered == .node(index))
    }

    @Test func aGrabLeavesTheOtherFilesWhereTheyAre() async throws {
        let film = Film(), stage = GraphStage(clock: film.clock), graph = star(60)
        await stage.show(request(graph, local: "Leaf 3.md"), active: nil, appearance: .init(), animate: true)
        try await film.finish(stage)
        await stage.show(request(graph), active: nil, appearance: .init(), animate: true)
        try await film.advance(9)
        let before = try screen(stage)
        _ = stage.hold(size: size)
        #expect(jump(before, try screen(stage)) < 0.01)
        // The first frame moves on slowly from here, and they still arrive.
        try await film.advance(2)
        let step = jump(before, try screen(stage))
        try await film.finish(stage)
        let way = jump(before, try screen(stage))
        #expect(way > 100 && step > 0.5 && step < way * 0.12, "\(step) of \(way) points in one frame")
        #expect(stage.picture?.motion.centers == stage.picture?.motion.arrangement)
    }

    @Test func turningMotionOffDoesNotTakeAFileOutOfTheHand() async throws {
        let scene = GraphScene(graph: star(20), anchor: nil)
        let film = Film(), motion = GraphMotion(clock: film.clock)
        motion.configure(scene: scene, settings: .init(visible: true, animate: true, forces: .init()))
        try await film.advance(20)
        motion.drag(3, to: CGPoint(x: 1_500, y: 700))
        try await film.advance(3)
        motion.configure(scene: scene, settings: .init(visible: true, animate: false, forces: .init()))
        for _ in 0..<200 where motion.isRunning { try await Task.sleep(for: .milliseconds(2)) }
        #expect(motion.centers[3] == CGPoint(x: 1_500, y: 700))
    }

    @Test(arguments: [60, 120])
    func wheelNotchesBetweenRefreshesKeepMovingAroundThePointer(hz: Int) {
        let clock = GraphClock(runs: false), pivot = CGSize(width: 128, height: -50)
        let steering = GraphSteering(clock: clock)
        steering.animates = true
        let factor: CGFloat = 1.12
        var zoom: CGFloat = 1
        var expected: CGFloat = 1
        var steps = 0
        for i in 0..<10 {
            steering.turn { $0.zoom(by: factor, maximum: 16, about: pivot) }
            expected *= factor
            clock.tick(at: Double(i) / Double(hz))
            let frame = steering.camera
            if frame.zoom > zoom { steps += 1 }
            #expect(frame.zoom >= zoom && frame.zoom < expected)
            #expect(abs(frame.offset.width + pivot.width * (frame.zoom - 1)) < 0.0001)
            #expect(abs(frame.offset.height + pivot.height * (frame.zoom - 1)) < 0.0001)
            zoom = frame.zoom
        }
        #expect(steps >= 9, "The camera stalled while the wheel was moving")
        #expect(abs(steering.destination.zoom - expected) < 0.0001)
        clock.tick(at: 1)
        #expect(steering.hasArrived && abs(steering.camera.zoom - expected) < 0.0001)
    }

    @Test(arguments: [60, 120])
    func heldZoomKeysKeepMovingAndFinishAtTheLimit(hz: Int) throws {
        let clock = GraphClock(runs: false), steering = GraphSteering(clock: clock)
        steering.animates = true
        var zoom: CGFloat = 1
        for i in 0...hz {
            steering.travel(over: 0.2) { $0.zoom(by: 1.2, maximum: 3) }
            clock.tick(at: Double(i) / Double(hz))
            if i > 0 && zoom < 3 { try #require(steering.camera.zoom > zoom) }
            zoom = steering.camera.zoom
        }
        #expect(steering.hasArrived && zoom == 3)
    }

    @Test func reversingTheWheelRespondsImmediatelyAndAPinchCancelsTheGlide() {
        let clock = GraphClock(runs: false)
        let steering = GraphSteering(clock: clock)
        steering.animates = true
        for i in 0..<5 {
            steering.turn { $0.zoom(by: 1.25, maximum: 16) }
            clock.tick(at: Double(i) / 120)
        }
        let before = steering.camera.zoom
        steering.turn { $0.zoom(by: 0.9, maximum: 16) }
        clock.tick(at: 5.0 / 120)
        #expect(steering.camera.zoom < before)
        var pinch = steering.camera
        pinch.zoom(by: 1.1, maximum: 16)
        steering.move(to: pinch)
        clock.tick(at: 1)
        #expect(steering.hasArrived && steering.camera == pinch)
    }

    @Test func aWheelAddsUpButTakesOverFromAnyOtherFlight() async throws {
        let film = Film(), steering = GraphSteering(clock: film.clock)
        steering.animates = true
        for _ in 0..<3 { steering.turn { $0.zoom(by: 1.2, maximum: 16) } }
        #expect(abs(steering.destination.zoom - 1.728) < 0.0001)
        try await film.play(while: { !steering.hasArrived }) { 0 }
        steering.travel(to: GraphCamera(offset: .zero, zoom: 8), over: 0.42)
        try await film.advance(6)
        let seen = steering.camera.zoom
        #expect(seen > 1.8 && seen < 7)
        steering.turn { $0.zoom(by: 1 / 1.2, maximum: 16) }
        #expect(steering.destination.zoom < seen, "Turned back and still zoomed in")
    }

    @Test func aTabThatLeavesFinishesItsFadeAndItsFlight() async throws {
        let film = Film(), stage = GraphStage(clock: film.clock)
        stage.steering.animates = true
        stage.steering.travel(to: GraphCamera(offset: .zero, zoom: 3), over: 0.4)
        stage.highlight.show(VaultPath("A.md"), animate: true)
        try await film.advance(3)
        stage.highlight.show(nil, animate: true)
        stage.arrive()
        #expect(stage.steering.camera.zoom == 3 && stage.steering.hasArrived)
        #expect(stage.highlight.path == nil && stage.highlight.strength == 0)
        #expect(!film.clock.isRunning(stage.steering) && !film.clock.isRunning(stage.highlight))
    }

    @Test func aNodeDroppedOnTheWayStaysWhereItWasDropped() async throws {
        let film = Film(), stage = try await onTheWayToGlobal(film, frames: 6)
        let picture = try #require(stage.picture), index = try #require(picture.scene.index(of: VaultPath("Leaf 3.md")!))
        let start = picture.motion.centers[index]
        let end = CGPoint(x: start.x + 160, y: start.y + 90)
        picture.motion.drag(index, to: end)
        try await film.advance()
        picture.motion.release()
        for frame in 0..<6 {
            try await film.advance()
            let place = picture.motion.centers[index]
            #expect(hypot(place.x - end.x, place.y - end.y) < 12, "Snapped back \(frame) frames after the release")
        }
    }

    @Test func aFileThatIsStillInvisibleCannotTakeAClick() async throws {
        let film = Film(), stage = GraphStage(clock: film.clock)
        let old = [node("Hub.md"), node("Z.md")]
        await stage.show(request(IndexedGraph(nodes: old, edges: [link("Hub.md", "Z.md")])), active: nil,
                         appearance: .init(), animate: true)
        try await film.finish(stage)
        let grown = IndexedGraph(nodes: [node("A.md")] + old, edges: [link("Hub.md", "Z.md"), link("A.md", "Z.md")])
        await stage.show(request(grown), active: nil, appearance: .init(), animate: true)
        func hit() throws -> VaultPath? {
            let picture = try #require(stage.picture)
            let view = GraphViewport(size: size, bounds: picture.motion.bounds, zoom: 1, offset: .zero)
            let frame = GraphFrame(scene: picture.scene, centers: picture.motion.centers, viewport: view,
                                   appearance: .init(), active: nil, growth: picture.motion.growth)
            let place = frame.points[try #require(picture.scene.index(of: VaultPath("Z.md")!))]
            let notes = GraphAnnotations(frame: frame, active: nil, found: nil, hovered: nil)
            guard case .node(let index) = notes.hit(at: place, in: frame) else { return nil }
            return picture.scene.nodes[index].id
        }
        #expect(try hit() == VaultPath("Z.md"))
        try await film.advance(3)
        #expect(try hit() == VaultPath("Z.md"))
    }

    @Test func theLastForceWinsWithoutAnimation() async throws {
        let scene = GraphScene(graph: star(40), anchor: nil)
        func length(_ motion: GraphMotion) -> CGFloat {
            scene.springs.map { hypot(motion.centers[$0.0].x - motion.centers[$0.1].x, motion.centers[$0.0].y - motion.centers[$0.1].y) }
                .reduce(0, +) / CGFloat(scene.springs.count)
        }
        func settled(_ distances: [Double]) async throws -> CGFloat {
            let motion = GraphMotion()
            motion.configure(scene: scene, settings: .init(visible: true, animate: false, forces: .init()))
            for distance in distances {
                var forces = GraphForces()
                forces.distance = distance
                motion.configure(scene: scene, settings: .init(visible: true, animate: false, forces: forces))
            }
            for _ in 0..<2_000 where motion.isRunning { try await Task.sleep(for: .milliseconds(2)) }
            #expect(!motion.isRunning)
            return length(motion)
        }
        let short = try await settled([0.6]), long = try await settled([1.8])
        #expect(long > short * 1.05)
        let changed = try await settled([0.6, 0.9, 1.3, 1.8])
        #expect(abs(changed - long) < (long - short) * 0.25, "\(changed) is not the last setting: \(short) … \(long)")
    }

    @Test func turningMotionOffMidwayStillReachesTheEnd() async throws {
        let scene = GraphScene(graph: star(20), anchor: nil)
        let film = Film(), motion = GraphMotion(clock: film.clock)
        motion.configure(scene: scene, settings: .init(visible: true, animate: true, forces: .init()))
        try await film.advance(30)
        let midway = motion.centers
        #expect(motion.remaining > 20)
        motion.configure(scene: scene, settings: .init(visible: true, animate: false, forces: .init()))
        for _ in 0..<2_000 where motion.isRunning { try await Task.sleep(for: .milliseconds(2)) }
        #expect(motion.remaining == 0 && motion.centers != midway)
        #expect(motion.bounds == scene.fittedBounds(motion.centers))
    }

    /// Change the filter again before the files from the first change are fully there.
    @Test(arguments: ["filter", "fit"]) func anInterruptedArrivalGoesOnFromTheSameSize(by action: String) async throws {
        let film = Film(), stage = GraphStage(clock: film.clock), graph = star(12)
        await stage.show(request(graph, filter: "Leaf 1"), active: nil, appearance: .init(), animate: true)
        try await film.finish(stage)
        await stage.show(request(graph), active: nil, appearance: .init(), animate: true)
        try await film.advance(8)
        func seen() throws -> [VaultPath: SIMD2<Double>] {
            let picture = try #require(stage.picture), growth = picture.motion.growth
            return Dictionary(uniqueKeysWithValues: picture.scene.nodes.enumerated().map { index, node in
                (node.id, SIMD2(node.diameter * growth.size(index), growth.opacity(index)))
            })
        }
        let before = try seen()
        #expect(before[VaultPath("Leaf 5.md")!]!.y < 0.7)
        if action == "fit" { stage.picture?.motion.fit() }
        else { await stage.show(request(graph, filter: "Leaf"), active: nil, appearance: .init(), animate: true) }
        for (path, now) in try seen() {
            guard let old = before[path] else { continue }
            #expect(abs(now.x - old.x) < 0.01 && abs(now.y - old.y) < 0.01, "\(path.value): \(old) became \(now)")
        }
    }

    // MARK: Solver

    /// Sixty solver steps a second, whatever the display does. A fast display must
    /// not shorten the movement, and frames between two steps must differ.
    @Test func theOpeningTakesOneSecondAndFillsTheFramesBetweenSteps() async throws {
        let film = Film(), motion = GraphMotion(clock: film.clock)
        let scene = GraphScene(graph: star(20), anchor: nil)
        motion.configure(scene: scene, settings: .init(visible: true, animate: true, forces: .init()))
        let seen = try await film.play(while: { motion.isRunning }) { motion.centers }
        // A late answer from the solver can only make it longer.
        #expect(film.frames >= 118, "Over after \(film.frames) frames of 120")
        #expect(seen.count > 90, "Only \(seen.count) distinct frames for 60 steps")
        #expect(motion.bounds == scene.fittedBounds(motion.centers))
    }

    @Test func draggingAHugeMapMovesEverySpokeButLeavesAnIslandAtRest() async throws {
        let film = Film()
        let graph = IndexedGraph(nodes: star(420).nodes + [node("Outside.md")], edges: star(420).edges)
        let scene = GraphScene(graph: graph, anchor: nil)
        let motion = GraphMotion(clock: film.clock)
        motion.configure(scene: scene, settings: .init(visible: true, animate: true, forces: .init()),
                         start: .init(centers: scene.centers, bounds: scene.bounds))
        let outside = try #require(scene.index(of: VaultPath("Outside.md")!))
        let hub = try #require(scene.index(of: VaultPath("Hub.md")!))
        let neighbor = try #require(scene.neighbors[hub].first)
        // A drag at Fit on a big map can span dozens of spring lengths.
        let start = scene.centers[hub]
        let end = CGPoint(x: start.x + 5_000, y: start.y)
        motion.drag(hub, to: end)
        try await film.advance(34)
        #expect(motion.centers[hub] == end)
        let shifts = scene.neighbors[hub].map { motion.centers[$0].x - scene.centers[$0].x }
        #expect(shifts.min()! > 1_000)
        #expect(shifts.max()! - shifts.min()! > 100, "A star should stretch, not slide as a rigid sheet")
        #expect(motion.centers[outside] == scene.centers[outside])
        motion.release()
        let saved = motion.arrangement
        #expect(motion.centers[hub] == end, "A release must start where the hand left it")
        let movement = try await film.play(while: { motion.isRunning }) { motion.centers[neighbor] }
        #expect(movement.count > 4)
        #expect(film.frames < 180)
        #expect(motion.centers == saved && motion.arrangement == saved)
        #expect(saved[hub].x > start.x && saved[hub].x < end.x)
        #expect(saved[neighbor] != scene.centers[neighbor])
        #expect(saved[outside] == scene.centers[outside])
    }

    @Test func oneMoreFileCannotChangeHowAnUnrelatedBranchMoves() async throws {
        var paths: [[CGPoint]] = []
        for count in [6, 256, 257, 800] {
            let graph = IndexedGraph(nodes: star(count - 1).nodes, edges: star(4).edges)
            let scene = GraphScene(graph: graph, anchor: nil)
            let film = Film(), motion = GraphMotion(clock: film.clock)
            let start = scene.centers.indices.map { CGPoint(x: $0 * 100, y: 0) }
            motion.configure(scene: scene, settings: .init(visible: true, animate: true, forces: .init()),
                             start: .init(centers: start, bounds: scene.bounds))
            motion.drag(0, to: CGPoint(x: 120, y: 65))
            try await film.advance(30)
            #expect(motion.centers[1].x > start[1].x + 60)
            motion.release()
            try await film.play(while: { motion.isRunning }) { 0 }
            #expect(motion.centers[5...] == start[5...])
            paths.append(Array(motion.centers.prefix(5)))
        }
        #expect(paths.dropFirst().allSatisfy { $0 == paths[0] })
    }

    @Test func grabbingAgainDuringTheReturnCannotKickTheOtherNodesBackwards() async throws {
        let scene = GraphScene(graph: star(300), anchor: nil)
        let film = Film(), motion = GraphMotion(clock: film.clock)
        motion.configure(scene: scene, settings: .init(visible: true, animate: true, forces: .init()),
                         start: .init(centers: scene.centers, bounds: scene.bounds))
        let origin = motion.centers[0]
        motion.drag(0, to: CGPoint(x: origin.x + 240, y: origin.y))
        try await film.advance(35)
        motion.release()
        try await film.advance(4)
        let before = motion.centers[1]
        motion.hold()
        motion.drag(0, to: CGPoint(x: motion.centers[0].x, y: origin.y + 180))
        #expect(motion.centers[1] == before)
        motion.release()
        let saved = motion.arrangement
        try await film.advance()
        let shift = motion.centers[1].y - before.y
        #expect(shift >= 0 && shift < 12)
        try await film.play(while: { motion.isRunning }) { 0 }
        #expect(motion.centers == saved && saved[1].y > before.y)
    }

    @Test func aWholeBranchFollowsWithLagAndACrossLinkDoesNotDragAnotherDistrict() async throws {
        let links = [link("Index.md", "Twig.md"), link("Twig.md", "Tip.md"),
                     link("Tip.md", "Edge.md"), link("Index.md", "Hub.md")] + star(300).edges
        let graph = IndexedGraph(nodes: ["Index.md", "Twig.md", "Tip.md", "Edge.md"].map(node) + star(300).nodes,
                                 edges: links)
        let scene = GraphScene(graph: graph, anchor: nil)
        let film = Film(), motion = GraphMotion(clock: film.clock)
        let positions = scene.centers.indices.map { CGPoint(x: CGFloat($0) * 145, y: 0) }
        motion.configure(scene: scene, settings: .init(visible: true, animate: true, forces: .init()),
                         start: .init(centers: positions, bounds: scene.bounds))
        func shift(_ index: Int) -> CGFloat { motion.centers[index].y }
        motion.drag(0, to: CGPoint(x: 0, y: 600))
        try await film.advance(4)
        #expect(shift(1) > shift(2) && shift(2) >= shift(3))
        let early = shift(1)
        try await film.advance(42)
        #expect(shift(1) > early && shift(1) > shift(2) && shift(2) > shift(3))
        #expect(shift(3) > 25)
        #expect(shift(4) < shift(1) / 2)
        #expect(shift(5) == 0)
        motion.release()
        try await film.play(while: { motion.isRunning }) { 0 }
        #expect(shift(1) > shift(2) && shift(2) > 0)
        #expect(shift(5) == 0)
    }

    @Test func aReleasedNodeNeverSnapsBack() async throws {
        let scene = GraphScene(graph: star(20), anchor: nil)
        let film = Film(), motion = GraphMotion(clock: film.clock)
        motion.configure(scene: scene, settings: .init(visible: true, animate: true, forces: .init()))
        try await film.advance(8)
        let start = motion.centers[3]
        var x = start.x
        for _ in 0..<12 {
            x += 60
            motion.drag(3, to: CGPoint(x: x, y: start.y))
            #expect(motion.centers[3].x == x)
            try await film.advance()
            #expect(motion.centers[3].x == x, "The node left the pointer")
        }
        motion.release()
        let path = try await film.play(while: { motion.isRunning }) { motion.centers[3] }
        let moves = zip(path.dropFirst(), path).map { $0.x - $1.x }
        // It drifts back towards its links. It must not revisit an old pointer position first.
        #expect(moves.prefix(8).allSatisfy { $0 <= 0 }, "It went back towards the pointer: \(moves.prefix(8))")
        #expect(moves.allSatisfy { $0 > -60 && $0 < 10 }, "A frame jumped: \(moves)")
    }

    /// The canvas is replaced with every picture. The old one leaves the window
    /// after the new one arrives and must not take the clock with it.
    @Test func theClockStaysWithTheCanvasInTheWindow() async throws {
        let clock = GraphClock(), window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 40, height: 40),
                                                    styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let root = try #require(window.contentView)
        func canvas() -> GraphInputSurface.InputView {
            let view = GraphInputSurface.InputView()
            view.clock = clock
            return view
        }
        let old = canvas(), new = canvas()
        root.addSubview(old)
        #expect(clock.view === old)
        root.addSubview(new)
        #expect(clock.view === new)
        old.removeFromSuperview()
        #expect(clock.view === new)

        // Without any canvas the remaining movement still finishes.
        new.removeFromSuperview()
        #expect(clock.view == nil)
        var ticks = 0
        clock.run(clock) { _ in ticks += 1; return ticks < 3 }
        for _ in 0..<500 where clock.isRunning(clock) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(ticks == 3)
    }

    @Test func aGraphAtRestHasNoTimer() async throws {
        let film = Film(), clock = film.clock
        let motion = GraphMotion(clock: clock)
        motion.configure(scene: GraphScene(graph: star(4), anchor: nil),
                         settings: .init(visible: true, animate: true, forces: .init()))
        #expect(clock.isRunning(motion))
        try await film.play(while: { motion.isRunning }) { 0 }
        #expect(!clock.isRunning(motion))
        motion.fit()
        #expect(motion.isRunning)
        motion.configure(scene: GraphScene(graph: star(4), anchor: nil),
                         settings: .init(visible: false, animate: true, forces: .init()))
        #expect(!motion.isRunning)
    }
}

@testable import FolioWeft
@testable import FolioWeftCore
import SwiftUI
import Testing

// Label metrics and ink both initialize the current AppKit appearance.
@MainActor
struct GraphScanTests {
    private func path(_ number: Int) -> VaultPath {
        VaultPath(number == 4 ? "Source.pdf" : "File \(number).md")!
    }

    private func link(_ from: Int, _ to: Int, _ page: Int? = nil, fragment: String? = nil) -> IndexedEdge {
        IndexedEdge(from: path(from), to: path(to), kind: page == nil ? .ordinary : .citation,
                    origin: .markdown, page: page, fragment: fragment)
    }

    private func layout(_ edges: [IndexedEdge], count: Int = 6, after previous: GraphScene? = nil,
                        labels: [Int: String] = [:]) -> GraphLayout {
        let nodes = (0..<count).map { i in
            IndexedNode(path: path(i), kind: i == 4 ? .source : .note, title: labels[i] ?? path(i).name, body: "",
                        documentID: nil, revision: "", reason: nil, quote: nil, capturedAt: nil,
                        isTextCapture: false, capturedWith: nil, source: nil, page: nil)
        }
        let graph = IndexedGraph(nodes: nodes, edges: edges)
        return GraphLayout(.init(graph: graph, scope: .global, activeNotePath: nil, depth: 1)!, continuing: previous)
    }

    private func frame(_ layout: GraphLayout, trail: GraphTrail? = nil, scan: GraphScan? = nil,
                       positions: [CGPoint] = [], scale: CGFloat = 0.18) -> GraphFrame {
        let bounds = CGRect(x: -400, y: -300, width: 800, height: 600)
        let viewport = GraphViewport(size: CGSize(width: 832, height: 632), bounds: bounds, zoom: scale, offset: .zero)
        var centers = layout.scene.centers
        for (index, point) in positions.enumerated() { centers[index] = point }
        return GraphFrame(scene: layout.scene, centers: centers, viewport: viewport, appearance: .init(),
                          active: nil, trail: trail, scan: scan)
    }

    @Test func reopeningTheSameMapCannotPromoteASecondRingFile() throws {
        var edges = (1...22).map { link(0, $0) }
        edges += [1, 24, 25, 26, 27].map { link(23, $0) }
        edges += [28, 29, 30].map { link(24, $0) }
        let map = layout(edges, count: 40)
        let first = map.scene
        #expect(first.hubs.landmarks == [0, 24])
        let stored = GraphMap(scene: first, centers: first.centers)
        let remembered = try #require(stored.matching(map.request.graph.nodes))
        let second = GraphLayout(map.request, landmarks: remembered.landmarks).scene
        #expect(second.hubs.landmarks == first.hubs.landmarks)
        #expect(second.hubs.neighborhoods == first.hubs.neighborhoods)
        #expect(second.hubs.swatches == first.hubs.swatches)
        #expect(GraphMap(scene: second, centers: first.centers) == stored)
    }

    @Test func aHintCannotCoverATitleOrAPageButton() throws {
        let map = layout([link(1, 4, 2)], count: 40)
        let view = frame(map, positions: [.zero, .init(x: -1_000, y: 1_100), .zero, .zero,
                                          .init(x: 50, y: 1_100)])
        let initial = GraphAnnotations(frame: view, active: path(1), found: nil, hovered: nil)
        let label = try #require(initial.nodes.first { $0.index == 1 && $0.showsLabel })
        let badge = try #require(initial.badges[0])
        for area in [label.labelFrame, badge] {
            let selected = GraphAnnotations(frame: view, active: path(1), found: path(4), hovered: nil,
                                            selectionCard: area, after: initial.placement)
            #expect(!selected.nodes.contains { $0.showsLabel && area.intersects($0.labelFrame) })
            #expect(!selected.badges.values.contains { area.intersects($0) })
            let moved = GraphAnnotations(frame: view, active: path(1), found: nil, hovered: nil,
                                         avoiding: area, after: initial.placement)
            #expect(moved.nodes.contains { $0.index == 1 && $0.showsLabel })
            #expect(!moved.nodes.contains { $0.showsLabel && area.intersects($0.labelFrame) })
            #expect(!moved.badges.values.contains { area.intersects($0) })
        }
    }

    @Test func zoomedOverviewLabelsLeaveRoomForDotsOutsideTheLabelBudget() throws {
        let map = layout([], count: 300)
        var points = Array(repeating: CGPoint(x: -290, y: -230), count: 300)
        points[0] = .zero
        points[299] = CGPoint(x: 0, y: 22)
        let view = frame(map, positions: points, scale: 1)
        let names = GraphAnnotations(frame: view, active: nil, found: nil, hovered: nil)
        try #require(!view.detail && !names.nodes.contains { $0.index == 299 })
        let label = try #require(names.nodes.first { $0.index == 0 && $0.showsLabel })
        #expect(!label.labelFrame.contains(view.points[299]))
        #expect(names.hit(at: view.points[299], in: view) == .node(299))
    }

    @Test func ordinaryNotesShareTheDrawingWhileRichControlsKeepTheirPlaces() {
        let map = layout([link(1, 4, 2), link(1, 2)], count: 300)
        var points = Array(repeating: CGPoint(x: -9_000, y: -9_000), count: 300)
        for i in 0..<6 { points[i] = CGPoint(x: -350 + i * 140, y: 0) }
        let view = frame(map, positions: points, scale: 1)
        #expect(view.detail)
        let names = GraphAnnotations(frame: view, active: path(1), found: nil, hovered: path(3))
        func layers(choosing: Bool) -> GraphMarks {
            GraphMarks(names, in: view, active: path(1), hovered: path(3), previous: path(2), choosing: choosing)
        }
        let marks = layers(choosing: false)
        #expect(marks.plain.map(\.index) == [0, 5])
        #expect(marks.controls.map(\.index) == [1, 2, 3, 4])
        #expect(layers(choosing: true).controls.count == 6)
        for name in marks.plain where name.showsLabel {
            #expect(names.hit(at: .init(x: name.textFrame.midX, y: name.textFrame.midY), in: view) == .node(name.index))
        }
    }

    @Test func aSingleOrdinaryNoteKeepsItsOwnButtonBounds() {
        let map = layout([link(1, 0)], count: 300)
        var points = Array(repeating: CGPoint(x: -9_000, y: -9_000), count: 300)
        points[0] = .zero
        points[1] = CGPoint(x: 220, y: 0)
        let view = frame(map, positions: points, scale: 1)
        let names = GraphAnnotations(frame: view, active: path(1), found: nil, hovered: nil)
        let marks = GraphMarks(names, in: view, active: path(1), hovered: nil, previous: nil, choosing: false)
        #expect(marks.plain.isEmpty)
        #expect(marks.controls.map(\.index) == [0, 1])
    }

    @Test func aBrightHubStillLetsASingleInspectedSpokeStandOutWhenZoomed() throws {
        let map = layout((1...180).map { link(0, $0) }, count: 320)
        let view = frame(map, positions: [.zero, .init(x: 1_100, y: 0)], scale: 0.18)
        let a = view.points[0], b = view.points[1]
        let ends = SIMD4<Float>(Float(a.x), Float(a.y), Float(b.x), Float(b.y))
        func connection(_ index: Int?) throws -> GraphInk {
            let ink = view.ink(hovered: index, colors: .empty, environment: .init())
            return try #require(ink.first { $0.style.x == 0 && $0.ends == ends })
        }
        let ordinary = try connection(nil), hub = try connection(0), direct = try connection(1)
        #expect(ordinary.rgba.w < hub.rgba.w && hub.rgba.w < direct.rgba.w)
        #expect(ordinary.style.y < hub.style.y && hub.style.y < direct.style.y)
        #expect(direct.rgba.w > 0.95)
    }

    @Test func aTraceKeepsOneChoiceBrightAmongHundredsOfAlternatives() throws {
        let fan = (1...960).map { link(0, $0) }
        let map = layout(fan + (961...1060).map { link(1, $0) } + [link(2, 1_061)], count: 1_062)
        var trail = GraphTrail(map)
        trail.apply(.start(2), in: map)
        trail.apply(.follow(0), in: map)
        let positions = [CGPoint.zero, .init(x: 900, y: 0), .init(x: -900, y: 0)]
        let still = frame(map, positions: positions)
        let walking = frame(map, trail: trail, positions: positions)
        let idle = still.ink(hovered: nil, colors: .empty, environment: .init())
        let offered = walking.ink(hovered: nil, colors: .empty, environment: .init())
        let inspecting = walking.ink(hovered: 1, colors: .empty, environment: .init())
        func line(_ strokes: [GraphInk], _ from: Int, _ to: Int) throws -> GraphInk {
            let a = walking.points[from], b = walking.points[to]
            let ends = SIMD4<Float>(Float(a.x), Float(a.y), Float(b.x), Float(b.y))
            return try #require(strokes.last { $0.style.x == 0 && $0.ends == ends })
        }
        let normal = try line(idle, 0, 1), option = try line(offered, 0, 1)
        let single = try line(inspecting, 0, 1)
        #expect(normal.rgba.w < option.rgba.w && option.rgba.w < 0.15)
        #expect(single.rgba.w > 0.95)
        #expect(try line(inspecting, 0, 2).style.y > single.style.y)
        #expect(try line(inspecting, 2, 1_061).rgba == line(idle, 2, 1_061).rgba)
    }

    @Test
    func onlyRealStepsCountAndRewindingReopensBranches() {
        let a = layout([link(1, 0), link(1, 2), link(2, 0), link(1, 1), link(0, 3)])
        var trail = GraphTrail(a)
        trail.apply(.start(0), in: a)
        #expect(trail.branches == [1: [0], 2: [2], 3: [4]])
        #expect(trail.hint(for: 1, in: a.scene) == "Follow backlink")
        trail.apply(.follow(5), in: a)
        #expect(trail.missed && trail.tip == 0)
        trail.apply(.follow(1, via: 1), in: a)
        #expect(trail.tip == 0)
        trail.apply(.follow(1), in: a)
        #expect(trail.branches == [2: [1]])
        trail.apply(.follow(2), in: a)
        #expect(trail.edges == [0, 1])
        #expect(trail.branches.isEmpty)
        let draw = frame(a, trail: trail, scale: 1)
        #expect(draw.links.filter(draw.traces).map(\.id) == [0, 1])
        #expect(!trail.offers(2, 0))
        trail.apply(.back, in: a)
        #expect(trail.edges == [0] && trail.tip == 1)
        trail.apply(.follow(0), in: a)
        trail.apply(.follow(3), in: a)
        #expect(trail.visited == [0: 0, 3: 1] && trail.edges == [4])
    }

    @Test
    func theChosenCitationSurvivesOnlyThePictureItBelongsTo() {
        let edges = [link(0, 4, 9), link(0, 4, 2), link(1, 4, 3)]
        let a = layout(edges)
        var trail = GraphTrail(a)
        trail.apply(.start(0), in: a)
        trail.apply(.follow(4), in: a)
        #expect(trail.choices == .links(to: 4) && trail.tip == 0)
        trail.apply(.follow(4, via: 1), in: a)
        #expect(trail.page(at: 4, in: a.scene) == 2)
        let detail = frame(a, trail: trail, scale: 1)
        #expect(detail.citations.filter(detail.traces).map(\.id) == [1])
        let same = layout(edges, after: a.scene)
        trail.apply(.follow(1), in: same)
        #expect(trail.tip == 1 && trail.edges == [1, 2])
        #expect(trail.page(at: 4, in: same.scene) == 2)
        let changed = layout(Array(edges.reversed()), after: same.scene)
        trail.apply(.back, in: changed)
        #expect(trail.tip == 1)
        #expect(trail.page(at: 4, in: changed.scene) == nil)
        #expect(frame(changed, trail: trail).trail == nil)
    }

    @Test
    func pdfSelectionStaysALinkAndTheChosenPageCanStillOpen() {
        let selection = "page=17&selection=0,120,0,290"
        let a = layout([link(0, 4, fragment: selection)])
        var trail = GraphTrail(a)
        trail.apply(.start(0), in: a)
        trail.apply(.follow(4), in: a)
        #expect(a.scene.edges[0].kind == .ordinary)
        #expect(trail.page(at: 4, in: a.scene) == 17)
        #expect(link(0, 4, fragment: "page=5&selection=x").pdfDestinationPage == nil)
    }

    @Test
    func traceLinesUseRealGeometryAndRefuseAmbiguousTargets() {
        let a = layout([link(0, 1), link(0, 2), link(3, 0), link(1, 2)], count: 60)
        var trail = GraphTrail(a)
        trail.apply(.start(0), in: a)
        let positions = [CGPoint.zero, CGPoint(x: 800, y: 0), CGPoint(x: 600, y: 0), CGPoint(x: 0, y: 800)]
        let wide = frame(a, trail: trail, positions: positions)
        #expect(!wide.detail)
        #expect(wide.connection(at: wide.viewport.point(CGPoint(x: 220, y: 0))) == nil)
        #expect(wide.connection(at: wide.viewport.point(CGPoint(x: 720, y: 0))) == .connection(1, nil))
        #expect(wide.connection(at: wide.viewport.point(CGPoint(x: 0, y: 300))) == .connection(3, nil))
        #expect(wide.connection(at: wide.viewport.point(CGPoint(x: 0, y: -100))) == nil)
        let positions2 = [CGPoint(x: -240, y: 0), .zero, .zero, .zero, CGPoint(x: 240, y: 0)]
        let b = layout([link(0, 4, 1), link(0, 4, 3)])
        var choosing = GraphTrail(b)
        choosing.apply(.start(0), in: b)
        let detail = frame(b, trail: choosing, positions: positions2, scale: 1)
        #expect(detail.detail)
        for link in detail.citations {
            #expect(detail.connection(at: link.point(at: 0.5)) == .connection(4, link.id))
        }
    }

    @Test
    func hoverAddsEmphasisAndLeavesUnrelatedInkExactlyAlone() throws {
        let a = layout([link(0, 1), link(2, 3), link(2, 4, 3)], count: 40)
        let placed = frame(a, positions: (0..<5).map { CGPoint(x: CGFloat($0) * 150, y: 0) })
        #expect(!placed.detail)
        for scheme in [ColorScheme.light, .dark] {
            var environment = EnvironmentValues()
            environment.colorScheme = scheme
            let idle = placed.ink(hovered: nil, colors: .empty, environment: environment)
            let pointing = placed.ink(hovered: 0, colors: .empty, environment: environment)
            let lines = idle.filter { $0.style.x == 0 }
            #expect(lines.count == 3)
            for (index, line) in lines.enumerated() {
                let other = try #require(pointing.first { $0.style.x == 0 && $0.ends == line.ends })
                if index == 0 {
                    #expect(other.rgba.w > line.rgba.w && other.style.y > line.style.y)
                } else {
                    #expect(other.rgba == line.rgba && other.style == line.style)
                }
            }
        }
    }

    @Test
    func hubsUseDistinctNeighborsAndLabelsStayStillWhenThePointerMoves() throws {
        let first = (2..<17).map { link(0, $0) }
        let second = (17..<38).map { link(1, $0) }
        let edges = first + second + [link(0, 1), link(0, 4, 2), link(0, 4, 5), link(38, 6), link(38, 18)]
        let a = layout(edges, count: 40)
        let hubs = a.scene.hubs
        #expect(hubs.ranked == [1, 0])
        #expect(hubs.swatches[0] != hubs.swatches[1])
        #expect(hubs.neighborhoods[7] == 0 && hubs.neighborhoods[22] == 1)
        #expect(hubs.neighborhoods[38] == nil && hubs.neighborhoods[39] == nil)
        #expect(a.scene.hubColor(4, appearance: .init()) == nil)
        #expect(a.scene.hubColor(7, appearance: .init(colorByHub: false)) == nil)
        let b = layout(Array(edges.reversed()), count: 40)
        #expect(b.scene.hubs.swatches == hubs.swatches)
        let placed = frame(a, positions: [CGPoint(x: -1200, y: 0), CGPoint(x: 1200, y: 0)])
        let idle = GraphAnnotations(frame: placed, active: nil, found: nil, hovered: nil)
        #expect(idle.placement.labels.count == 2)
        let inspecting = GraphAnnotations(frame: placed, active: nil, found: nil, hovered: path(5), after: idle.placement)
        for node in idle.nodes where node.showsLabel {
            let second = try #require(inspecting.nodes.first { $0.id == node.id })
            #expect(second.showsLabel && second.labelFrame == node.labelFrame)
            let center = CGPoint(x: second.textFrame.midX, y: second.textFrame.midY)
            #expect(inspecting.hit(at: center, in: placed) == .node(try #require(a.scene.index(of: node.id))))
        }
    }

    @Test func aShortLandmarkStaysPutWhenThereIsRoomBesideIt() throws {
        let map = layout((5...10).map { link(0, $0) }, count: 300, labels: [0: "Kelp"])
        let view = frame(map, positions: [.zero])
        let first = GraphAnnotations(frame: view, active: nil, found: nil, hovered: nil)
        let label = try #require(first.nodes.first { $0.index == 0 && $0.showsLabel })
        let beside = CGRect(x: label.center.x + 48, y: label.textFrame.midY, width: 10, height: 8)
        #expect(!label.textFrame.intersects(beside))
        let next = GraphAnnotations(frame: view, active: nil, found: nil, hovered: nil,
                                    avoiding: beside, after: first.placement)
        let same = try #require(next.nodes.first { $0.index == 0 && $0.showsLabel })
        #expect(same.textFrame == label.textFrame)
    }

    @Test func aDistantActiveNoteCannotReverseAnUnrelatedLandmarkLabel() throws {
        let map = layout((5...10).map { link(0, $0) }, count: 300, labels: [0: "Field methods"])
        var points = Array(repeating: CGPoint(x: -9_000, y: -9_000), count: 300)
        points[0] = CGPoint(x: 0, y: -300)
        points[1] = CGPoint(x: 1_000, y: -1_000)
        points[2] = CGPoint(x: -1_000, y: 1_000)
        func side(_ active: Int, pan: CGFloat = 0) throws -> GraphAnnotations.NodeAnnotation.Side {
            let view = GraphViewport(size: .init(width: 832, height: 632),
                                     bounds: .init(x: -400, y: -300, width: 800, height: 600),
                                     zoom: 0.18, offset: .init(width: 0, height: pan))
            let frame = GraphFrame(scene: map.scene, centers: points, viewport: view,
                                   appearance: .init(), active: path(active))
            let names = GraphAnnotations(frame: frame, active: path(active), found: nil, hovered: nil)
            let hub = try #require(names.nodes.first { $0.index == 0 && $0.showsLabel && $0.landmark })
            #expect(names.hit(at: .init(x: hub.textFrame.midX, y: hub.textFrame.midY), in: frame) == .node(0))
            return hub.side
        }
        let initial = try side(1)
        #expect(try side(2) == initial)
        #expect(try side(2, pan: 95) == initial)
    }

    @Test
    func movingAHubKeepsItsLandmarkUntilTheCameraChanges() throws {
        let first = (2..<17).map { link(0, $0) }
        let second = (17..<38).map { link(1, $0) }
        let map = layout(first + second, count: 40)
        func at(_ distance: CGFloat, scale: CGFloat = 0.18) -> GraphFrame {
            frame(map, positions: [CGPoint(x: -distance, y: 0), CGPoint(x: distance, y: 0)], scale: scale)
        }
        let idle = GraphAnnotations(frame: at(1_200), active: nil, found: nil, hovered: nil)
        try #require(idle.nodes.filter(\.landmark).count == 2)
        let near = at(200)
        let moving = GraphAnnotations(frame: near, active: nil, found: nil, hovered: nil,
                                      movingNode: true, after: idle.placement)
        let resting = GraphAnnotations(frame: near, active: nil, found: nil, hovered: nil, after: moving.placement)
        #expect(moving.nodes.filter(\.landmark).count == 2)
        #expect(resting.nodes.filter(\.landmark).count == 2)
        let reframed = GraphAnnotations(frame: at(200, scale: 0.16), active: nil, found: nil, hovered: nil,
                                        after: resting.placement)
        #expect(reframed.nodes.filter(\.landmark).count == 1)
    }

    @Test
    func crossingAClusterCannotMoveRestingNamesOrPageTargets() throws {
        let links = (5..<18).map { link(0, $0) } + [link(0, 4, 2), link(1, 4, 3)]
        for count in [22, 68, 300] {
            let map = layout(links, count: count)
            let positions = (0..<count).map { i -> CGPoint in
                let x = -308 + 88 * (i % 8)
                let y = -210 + 58 * (i / 8)
                return CGPoint(x: x, y: y)
            }
            let view = frame(map, positions: positions, scale: count > 100 ? 0.63 : 1)
            let base = GraphAnnotations(frame: view, active: path(1), found: nil, hovered: nil)
            var last = base.placement
            for index in 0..<18 {
                let over = GraphAnnotations(frame: view, active: path(1), found: nil, hovered: path(index), after: last)
                #expect(over.badges == base.badges)
                #expect(over.placement.labels == base.placement.labels)
                last = over.placement
            }
            let clear = GraphAnnotations(frame: view, active: path(1), found: nil, hovered: nil, after: last)
            #expect(clear.placement.labels == base.placement.labels && clear.badges == base.badges)
        }
    }

    @Test
    func aBusyHubLeavesOtherTitlesAloneAndTransientNamesOnlyTakeVisibleClicks() throws {
        let map = layout((1...24).map { link(0, $0) }, count: 40)
        let positions = (0..<40).map { i -> CGPoint in
            let x = -1_500 + 410 * (i % 8)
            let y = -1_300 + 580 * (i / 8)
            return CGPoint(x: x, y: y)
        }
        let placed = frame(map, positions: positions)
        let hub = GraphAnnotations(frame: placed, active: nil, found: nil, hovered: path(0))
        #expect(hub.nodes.filter(\.revealed).isEmpty)
        let leaf = GraphAnnotations(frame: placed, active: nil, found: nil, hovered: path(17))
        let name = try #require(leaf.nodes.first { $0.index == 17 && $0.showsLabel })
        let p = CGPoint(x: name.textFrame.midX, y: name.textFrame.midY)
        #expect(leaf.hit(at: p, in: placed) == .node(17))
        let fading = GraphAnnotations(frame: placed, active: nil, found: nil, hovered: path(17), revealedInteractive: false)
        #expect(fading.hit(at: p, in: placed) != .node(17))
        #expect(fading.hit(at: placed.points[17], in: placed) == .node(17))
    }

    @Test
    func aNewNeighborNameCannotCoverTheFileUnderThePointer() {
        let a = layout([link(0, 1)], count: 40, labels: [1: "A two line observation"])
        let positions = [CGPoint.zero, CGPoint(x: 0, y: -37 / 0.18), CGPoint(x: 0, y: -140 / 0.18)]
        let placed = frame(a, positions: positions)
        let idle = GraphAnnotations(frame: placed, active: path(2), found: nil, hovered: nil)
        let pointer = placed.points[0]
        #expect(idle.hit(at: pointer, in: placed) == .node(0))
        let hover = GraphAnnotations(frame: placed, active: path(2), found: nil, hovered: path(0), after: idle.placement)
        #expect(hover.hit(at: pointer, in: placed) == .node(0))
    }

    @Test
    func widescreenProjectionKeepsFindPivotAndDragAligned() throws {
        let a = layout([link(0, 1)], count: 340)
        let bounds = CGRect(x: -3000, y: -3000, width: 6000, height: 6000)
        let size = CGSize(width: 1373, height: 751)
        var camera = GraphCamera()
        func viewport() -> GraphViewport { a.scene.viewport(size: size, bounds: bounds, camera: camera) }
        let target = CGPoint(x: 1400, y: -800)
        let view = viewport()
        #expect(view.horizontalRatio > 1.4 && view.horizontalRatio < 1.6)
        let start = view.point(target)
        let pivot = CGSize(width: start.x - size.width / 2, height: start.y - size.height / 2)
        camera.zoom(by: 2, maximum: 100, about: pivot)
        let closer = viewport()
        #expect(abs(closer.point(target).x - start.x) < 0.001)
        #expect(abs(closer.scenePoint(start).y - target.y) < 0.001)
        var press = GraphPress(hit: .node(0), start: start, scale: 1, origin: .zero)
        press.grab(scale: closer.scale, horizontalRatio: closer.horizontalRatio, origin: closer.scenePoint(start))
        let end = CGPoint(x: start.x - 75, y: start.y + 43)
        let update = press.update(end)
        let held = try #require(update)
        #expect(abs(closer.point(held).x - end.x) < 0.001)
        #expect(abs(closer.point(held).y - end.y) < 0.001)
        camera.center(on: target, in: closer, maximum: 100)
        #expect(abs(viewport().point(target).x - size.width / 2) < 0.001)
        #expect(abs(viewport().point(target).y - size.height / 2) < 0.001)
    }

    @Test
    func pageBelongsToTheChosenCitationIncludingAfterReturningToTheRootPDF() {
        let map = layout([link(1, 4, 17), link(1, 4, 24), link(2, 4, 9), link(3, 4, fragment: "page=0"), link(5, 4)])
        var trail = GraphTrail(map)
        trail.apply(.start(4), in: map)
        #expect(trail.page(at: 4, in: map.scene, fallback: 2) == 2)
        trail.apply(.follow(1, via: 1), in: map)
        #expect(trail.page(at: 4, in: map.scene, fallback: 2) == 24)
        trail.apply(.back, in: map)
        #expect(trail.edges.isEmpty)
        #expect(trail.page(at: 4, in: map.scene, fallback: 2) == 24)
        trail.apply(.follow(2), in: map)
        trail.apply(.follow(4), in: map)
        #expect(trail.page(at: 4, in: map.scene, fallback: 2) == 9)
        trail.apply(.start(3), in: map)
        trail.apply(.follow(4), in: map)
        #expect(trail.arrival(at: 4, in: map.scene)?.incompletePage == true)
        #expect(trail.page(at: 4, in: map.scene, fallback: 2) == nil)
        trail.apply(.start(5), in: map)
        trail.apply(.follow(4), in: map)
        #expect(trail.arrival(at: 4, in: map.scene)?.incompletePage == false)
        #expect(trail.page(at: 4, in: map.scene, fallback: 2) == nil)
    }

    @Test
    func onlyForwardNoteLinksHandOffTheirFragments() {
        let map = layout([link(0, 1, fragment: "Study%20design"), link(0, 1, fragment: "Survey")])
        var trail = GraphTrail(map)
        trail.apply(.start(0), in: map)
        trail.apply(.follow(1, via: 0), in: map)
        #expect(trail.arrival(at: 1, in: map.scene)?.noteAnchor == "Study design")
        trail.apply(.start(1), in: map)
        trail.apply(.follow(0, via: 0), in: map)
        #expect(trail.arrival(at: 0, in: map.scene) == nil)
    }

    @Test
    func framingAWalkKeepsTheWholePathVisibleAndSurvivesResize() {
        let bounds = CGRect(x: -7500, y: -7500, width: 15000, height: 15000)
        let narrow = CGSize(width: 720, height: 720)
        let wide = CGSize(width: 1373, height: 745)
        func viewport(_ size: CGSize, _ camera: GraphCamera) -> GraphViewport {
            GraphViewport(size: size, bounds: bounds, zoom: camera.zoom, offset: camera.offset, spreadsAcrossPane: true)
        }
        let route = [CGPoint(x: -6000, y: -4300), CGPoint(x: -1600, y: -4100), CGPoint(x: -3000, y: -2450)]
        var destination = GraphCamera()
        destination.frame(route, in: viewport(wide, destination), maximum: 100)
        let fitted = viewport(wide, destination)
        #expect(destination.zoom > 1)
        for point in route {
            #expect(CGRect(origin: .zero, size: wide).insetBy(dx: 100, dy: 60).contains(fitted.point(point)))
        }
        let target = CGPoint(x: -3800, y: -3375)
        let steering = GraphSteering()
        steering.animates = true
        steering.travel(to: destination, over: 0.4)
        steering.resize(from: viewport(wide, steering.camera), to: viewport(narrow, steering.camera))
        steering.arrive()
        let screen = viewport(narrow, steering.camera).point(target)
        #expect(abs(screen.x - narrow.width / 2) < 0.01 && abs(screen.y - narrow.height / 2) < 0.01)
        steering.resize(from: viewport(narrow, steering.camera), to: viewport(wide, steering.camera))
        let restored = viewport(wide, steering.camera).point(target)
        #expect(abs(restored.x - wide.width / 2) < 0.01 && abs(restored.y - wide.height / 2) < 0.01)

        var empty = destination
        empty.frame([], in: fitted, maximum: 100)
        #expect(empty == destination)
        var one = GraphCamera()
        one.frame([target], in: viewport(narrow, one), maximum: 5)
        #expect(one.zoom == 5)
        #expect(viewport(narrow, one).point(target) == CGPoint(x: 360, y: 360))
    }

    @Test
    func aClickCannotFollowAnEdgeFromAnEarlierStep() {
        let a = layout([link(1, 0), link(1, 2)])
        var trail = GraphTrail(a)
        trail.apply(.start(0), in: a)
        let reading = UUID()
        let click = GraphPress(hit: .connection(1, 0), start: .zero, scale: 1, origin: .zero,
                               reading: reading, trailID: trail.id)
        #expect(click.opens(from: reading, trail: trail.id))
        #expect(!click.opens(from: UUID(), trail: trail.id))
        trail.apply(.follow(1), in: a)
        #expect(!click.opens(from: reading, trail: trail.id))
        #expect(!click.opens(from: reading))
    }

    @Test
    func scanningCountsOnlyOtherFilesInsideTheDisplayedNetwork() {
        let edges = [link(0, 0), link(1, 4, 1), link(1, 4, 2), link(2, 1), link(1, 2), link(3, 5)]
        let a = layout(edges)
        #expect(Set(a.scene.largestNetwork) == [1, 2, 4])
        #expect(GraphScan.Degree.isolated.indices(in: a.scene) == [0])
        #expect(GraphScan.Degree.single.indices(in: a.scene) == [2, 3, 4, 5])
        let refresh = layout(edges, after: a.scene, labels: [1: "A new name"])
        #expect(refresh.scene.largestNetwork == a.scene.largestNetwork)
        let changed = layout(edges + [link(4, 5)], after: a.scene)
        #expect(Set(changed.scene.largestNetwork) == [1, 2, 3, 4, 5])
        #expect(GraphScan.Degree.single.indices(in: changed.scene) == [2, 3])
        #expect(layout([], count: 0).scene.largestNetwork.isEmpty)
    }

    @Test
    func selfWikiHeadingsAreReadableAndStillFindableByPath() {
        let node = IndexedNode(path: VaultPath("Biology/Tree_of_Life.md")!, kind: .note, title: "[[Tree_of_Life]]",
                               body: "", documentID: nil, revision: "", reason: nil, quote: nil, capturedAt: nil,
                               isTextCapture: false, capturedWith: nil, source: nil, page: nil)
        #expect(node.graphLabel == "Tree of Life")
        #expect(GraphNodeText(node).contains("tree of life"))
        #expect(GraphNodeText(node).contains("tree_of_life.md"))
        let a = layout([], labels: [1: "[[Someone_else]]", 2: "An_ordinary_heading"])
        #expect(a.scene.nodes[1].index.graphLabel == "[[Someone_else]]")
        #expect(a.scene.nodes[2].index.graphLabel == "An_ordinary_heading")
    }

    @Test
    func aWalkOwnsItsNumbersAndAvailablePageTargets() throws {
        let a = layout([link(0, 4, 1), link(0, 4, 2), link(1, 4, 3), link(0, 3)], count: 40)
        var trail = GraphTrail(a)
        trail.apply(.start(0), in: a)
        #expect(trail.destination(via: 1, in: a.scene) == 4)
        #expect(trail.destination(via: 2, in: a.scene) == nil)
        trail.apply(.follow(4, via: 1), in: a)
        #expect(trail.destination(via: 1, in: a.scene) == nil)
        #expect(trail.destination(via: 2, in: a.scene) == 1)
        let positions = [CGPoint(x: 0, y: -1100), CGPoint(x: -1480, y: 1200), .zero,
                         CGPoint(x: 40, y: 1100), CGPoint(x: 0, y: 1100)]
        let view = frame(a, trail: trail, positions: positions)
        let labels = GraphAnnotations(frame: view, active: nil, found: nil, hovered: nil)
        #expect(labels.pages.map(\.id) == [2])
        #expect(labels.hit(at: view.points[3], in: view) == .node(4))
        let tip = try #require(labels.nodes.first { $0.id == path(4) })
        #expect(tip.showsLabel)
        #expect(view.walkedPath.lineIntersection(Path(tip.labelFrame)).boundingRect.isNull)
    }

    @Test
    func hiddenStepNumbersCannotTakeARealTargetFromAnotherFile() {
        let a = layout((0..<14).map { link($0, $0 + 1) }, count: 34)
        var trail = GraphTrail(a)
        for index in 0...13 { trail.apply(.follow(index), in: a) }
        var positions = Array(repeating: CGPoint(x: 900, y: 820), count: 34)
        positions[0] = .zero
        positions[14] = CGPoint(x: 40, y: 0)
        let view = frame(a, trail: trail, positions: positions)
        let labels = GraphAnnotations(frame: view, active: nil, found: nil, hovered: nil)
        #expect(!labels.nodes.contains(where: { $0.id == path(0) }))
        #expect(labels.hit(at: view.points[14], in: view) == .node(14))
    }

    @Test
    func scanningRanksBothHubsEvenWhenTheirNeighborsAreIdentical() {
        let edges = (2..<30).flatMap { [link(0, $0), link(1, $0)] } + [link(0, 1)]
        let hubs = layout(edges, count: 40).scene.hubs
        #expect(hubs.ranked == [0, 1])
        #expect(hubs.landmarks == [0])
        #expect(hubs.swatches[0] != nil && hubs.swatches[0] == hubs.swatches[1])
    }

    @Test
    func markingMatchesKeepsAnExactTitleVisibleWhenSeveralPathsContainIt() async {
        let a = layout([], labels: [0: "Guide to ocean currents", 2: "Ocean", 3: "Ocean currents"])
        let nodes = a.scene.nodes.map(\.index)
        let worker = GraphLayoutWorker.shared
        let first = await worker.matches("ocean", in: nodes, refining: .empty)
        #expect(first.indices == [0, 2, 3])
        #expect(first.exactTitle == 2)
        let second = await worker.matches("ocean currents", in: nodes, refining: first)
        #expect(second.indices == [0, 3])
        #expect(second.exactTitle == 3)
        let hubs = await worker.matches("ocean", in: nodes, refining: .empty, within: [3, 0, 4])
        #expect(hubs.indices == [3, 0] && hubs.exactTitle == nil)
    }

    @Test
    func findOffersEveryExactTitleBeforePartialMatches() async {
        let map = layout([], count: 6, labels: [0: "Wind maps · 001", 1: "Wind maps · 002",
                                               2: "Wind maps", 3: "WIND MAPS", 5: "Old wind maps"])
        let worker = GraphLayoutWorker.shared
        let result = await worker.matches("wind maps", in: map.graph.nodes, refining: .empty)
        var cursor = GraphFindCursor()
        cursor.begin(result.term)
        #expect(cursor.submit(result.term) == nil)
        #expect(cursor.finish(result) == 2)
        cursor.move(1, in: result.term)
        #expect(cursor.submit(result.term) == 3)
        cursor.move(1, in: result.term)
        #expect(cursor.submit(result.term) == 0)
        #expect(result.indices == [0, 1, 2, 3, 5])
        let refined = await worker.matches("wind maps ·", in: map.graph.nodes, refining: result)
        #expect(refined.indices == [0, 1])
    }

    @Test
    func aThreeWayForkKeepsTheNamesAndTheLinksClear() {
        let a = layout([link(0, 1), link(0, 2), link(0, 3)], count: 40)
        let positions = [CGPoint.zero, CGPoint(x: -600, y: -450), CGPoint(x: 630, y: -480), CGPoint(x: 0, y: 530)]
        let placed = frame(a, positions: positions)
        let idle = GraphAnnotations(frame: placed, active: path(0), found: nil, hovered: nil)
        let hover = GraphAnnotations(frame: placed, active: path(0), found: nil, hovered: path(0), after: idle.placement)
        var spokes = Path()
        for other in 1...3 {
            spokes.move(to: placed.points[0])
            spokes.addLine(to: placed.points[other])
        }
        let visible = hover.nodes.filter(\.showsLabel)
        #expect(Set(visible.map(\.index)) == [0, 1, 2, 3])
        for item in visible {
            #expect(spokes.lineIntersection(Path(item.textFrame)).boundingRect.isNull)
            let center = CGPoint(x: item.textFrame.midX, y: item.textFrame.midY)
            #expect(hover.hit(at: center, in: placed) == .node(item.index))
        }
    }

    @Test
    func onlyLinksBetweenSeparateNeighborhoodsGetTheExtraBridgeEmphasis() throws {
        let edges = (2..<16).map { link(0, $0) } + (16..<31).map { link(1, $0) }
            + (3..<12).map { link(2, $0) } + [link(0, 1)]
        let scene = layout(edges, count: 40).scene
        let outer = try #require(scene.routes.first { $0.from == 0 && $0.to == 1 })
        let inner = try #require(scene.routes.first { $0.from == 0 && $0.to == 2 })
        #expect(outer.joinsHubs && !inner.joinsHubs)
        #expect(inner.smallerDegree == 10)
    }

    @Test
    func leavingOneRowCannotClearANewerPreviewOrTheKeyboardChoice() {
        let preview = GraphMenuPreview()
        preview.keyboard = path(0)
        preview.hovered = .init(file: path(2), edge: 1)
        preview.leave(.init(file: path(2), edge: 0))
        #expect(preview.path == path(2))
        preview.leave(.init(file: path(2), edge: 1))
        #expect(preview.path == path(0))

        let a = layout([link(1, 4, 1), link(1, 4, 2)])
        var trail = GraphTrail(a)
        trail.apply(.start(1), in: a)
        let card = TracePreview(trail: trail, scene: a.scene, index: 4, pointer: .background, choice: 1)
        #expect(!card.onLine && card.links == [a.scene.edges[1]])
    }

    @Test
    func hundredsOfHighlightedNeighborsStaySeparateAtFit() throws {
        let map = layout((1...400).map { link(0, $0) }, count: 401)
        let view = frame(map, positions: [.zero, CGPoint(x: 700, y: 0)], scale: 0.03)
        let environment = EnvironmentValues()
        let idle = view.ink(hovered: nil, colors: .empty, environment: environment)
        let lit = view.ink(hovered: 0, colors: .empty, environment: environment)
        let target = view.points[1]
        func isNeighbor(_ item: GraphInk) -> Bool {
            item.style.x == 1 && item.ends.x == Float(target.x) && item.ends.y == Float(target.y)
        }
        let radius = try #require(idle.first(where: isNeighbor)).style.y
        let emphasized = try #require(lit.first(where: isNeighbor)).style.y
        #expect(emphasized > radius && emphasized - radius < 0.5)
        let ordinary = try #require(idle.first { $0.style.x == 0 })
        let highlight = try #require(lit.first { $0.style.x == 0 && $0.ends == ordinary.ends })
        #expect(highlight.rgba.w > ordinary.rgba.w && highlight.style.y > ordinary.style.y)
    }

    @Test
    func pageControlsAtVaultScaleNeedAVisibleReason() {
        let map = layout([link(1, 4, 8)], count: 800)
        var points = Array(repeating: CGPoint(x: -700, y: -500), count: 800)
        points[1] = CGPoint(x: -800, y: 0)
        points[4] = CGPoint(x: 800, y: 0)
        let overview = frame(map, positions: points)
        #expect(overview.visible.count == 800 && !overview.citations.isEmpty)
        #expect(GraphAnnotations(frame: overview, active: nil, found: nil, hovered: nil).pages.isEmpty)
        #expect(GraphAnnotations(frame: overview, active: path(1), found: nil, hovered: nil).pages.count == 1)
        #expect(GraphAnnotations(frame: overview, active: nil, found: path(4), hovered: nil).pages.count == 1)
        let closer = frame(map, positions: points, scale: 0.4)
        #expect(GraphAnnotations(frame: closer, active: nil, found: nil, hovered: nil).pages.count == 1)
    }

    @Test
    func compareHubsCountsFilesInBothDirectionsAndOnlyLightsTheTwoArms() {
        let edges = [link(0, 0), link(1, 0), link(0, 3), link(3, 0), link(1, 3), link(0, 4, 1),
                     link(0, 4, 2), link(1, 4, 3), link(3, 4), link(0, 6), link(2, 6), link(2, 7), link(2, 8)]
        let scene = layout(edges, count: 40).scene
        let pair = GraphOverlap(0, 1, in: scene)
        #expect(pair.shared == [3, 4])
        #expect(pair.connects(0, 3) && pair.connects(4, 1))
        #expect(!pair.connects(3, 4) && !pair.connects(0, 1) && !pair.connects(0, 6))
        let rows = GraphOverlap.matches(for: 0, in: scene)
        #expect(rows.first?.count == 2 && !rows.contains { $0.id == 0 })
        #expect(rows.first(where: { $0.id == 1 })?.count == 2)
        #expect(rows.first(where: { $0.id == 2 })?.count == 1)
        for row in rows {
            #expect(row.count == GraphOverlap(0, row.id, in: scene).shared.count)
        }
    }

    @Test
    func aLargeOverlapLeavesRoomToReadAnIndividualConnection() async throws {
        let edges = (2..<402).flatMap { [link(0, $0), link(1, $0)] }
        let map = layout(edges, count: 402)
        let stage = GraphStage()
        await stage.show(map.request, active: nil, appearance: .init(), animate: false)
        let picture = try #require(stage.picture)
        let scan = GraphScan(picture: picture, hub: 0, comparing: 1)
        let positions = [CGPoint.zero, CGPoint(x: -700, y: 0), CGPoint(x: 700, y: 0)]
        let view = frame(picture.layout, scan: scan, positions: positions, scale: 0.1)
        let plain = frame(picture.layout, positions: positions, scale: 0.1)
        let a = view.points[0], b = view.points[2]
        let ends = SIMD4<Float>(Float(a.x), Float(a.y), Float(b.x), Float(b.y))
        func opacity(_ frame: GraphFrame, inspecting node: Int?) throws -> Float {
            let ink = frame.ink(hovered: node, colors: .empty, environment: EnvironmentValues())
            return try #require(ink.last { $0.style.x == 0 && $0.ends == ends }).rgba.w
        }
        let resting = try opacity(plain, inspecting: nil)
        let shared = try opacity(view, inspecting: nil)
        let leaf = try opacity(view, inspecting: 2)
        #expect(resting < shared && shared < 0.3)
        #expect(leaf > 0.95)
        #expect(try opacity(plain, inspecting: 2) > 0.95)
        #expect(try opacity(view, inspecting: 0) < leaf)
    }

    @Test
    func reusingTheRestingMapMatchesAFullRedraw() {
        let edges = (1..<140).map { link(0, $0) }
            + [link(1, 0), link(1, 4, 8), link(1, 4, 9), link(1, 1),
               link(4, 5), link(27, 38), link(2, 5), link(55, 37), link(5, 6)]
        let layout = layout(edges, count: 160)
        var groups = [Int?](repeating: nil, count: layout.scene.nodes.count)
        groups[2] = 0
        let blue = GraphPalette(swatches: [.blue], matches: groups)
        groups[2] = nil
        groups[3] = 0
        let shifted = GraphPalette(swatches: [.blue], matches: groups)
        let poses: [(Int?, CGFloat, Int?, CGFloat)] = [
            (0, 0, nil, 0), (0, 1, nil, 0), (1, 0.6, 0, 0.7),
            (0, 0.45, 1, 0.55), (2, 0, 5, 1), (55, 0.8, 37, 0),
            (nil, 0, 1, 0.1), (159, 1, nil, 0), (nil, 0, nil, 0)
        ]
        for scale: CGFloat in [0.025, 0.18] {
            let settled = frame(layout, scale: scale)
            #expect(!settled.detail)
            for scheme in [ColorScheme.light, .dark] {
                var environment = EnvironmentValues()
                environment.colorScheme = scheme
                for palette in [GraphPalette.empty, blue, shifted, .empty] {
                    let resting = settled.ink(hovered: nil, colors: palette, environment: environment)
                    #expect(settled.background != nil)
                    for (hovered, strength, previous, residual) in poses {
                        func draw(_ frame: GraphFrame) -> [GraphInk] {
                            frame.ink(hovered: hovered, strength: strength, previous: previous,
                                      residual: residual, colors: palette, environment: environment)
                        }
                        let reused = draw(settled)
                        let full = draw(frame(layout, scale: scale))
                        #expect(reused.count == resting.count)
                        #expect(reused.elementsEqual(full) {
                            $0.ends == $1.ends && $0.rgba == $1.rgba && $0.style == $1.style
                        })
                    }
                }
            }
        }
    }

    @Test
    func clippedScanRingsStayWithTheirNodesDuringAHover() async throws {
        let map = layout((1...170).map { link(0, $0) } + [link(3, 5), link(1, 2)], count: 180)
        let stage = GraphStage()
        await stage.show(map.request, active: nil, appearance: .init(), animate: false)
        let picture = try #require(stage.picture)
        let selection = GraphScan(picture: picture, hub: 0)
        let positions = [CGPoint(x: 0, y: 0), CGPoint(x: -6000, y: 0), CGPoint(x: -5100, y: 50),
                         CGPoint(x: 10, y: 80), CGPoint(x: 0, y: -70), CGPoint(x: 30, y: 60)]
        func make() -> GraphFrame {
            frame(picture.layout, scan: selection, positions: positions, scale: 0.18)
        }
        let view = make()
        let environment = EnvironmentValues()
        let resting = view.ink(hovered: nil, colors: .empty, environment: environment)
        #expect(view.background != nil && !view.visible.contains(1))
        #expect(resting.contains { $0.style.x == 3 })
        for index in [0, 1, 2, 3, 5, 177] {
            let fromCache = view.ink(hovered: index, colors: .empty, environment: environment)
            let direct = make().ink(hovered: index, colors: .empty, environment: environment)
            #expect(fromCache.elementsEqual(direct) {
                $0.ends == $1.ends && $0.rgba == $1.rgba && $0.style == $1.style
            })
        }
    }

    @Test
    func aLeadingSelfLinkKeepsTheRestOfTheHeadingAndItsLiteralSearch() async {
        func note(_ name: String, _ title: String) -> IndexedNode {
            IndexedNode(path: VaultPath("Notes/\(name).md")!, kind: .note, title: title, body: "",
                        documentID: nil, revision: "", reason: nil, quote: nil, capturedAt: nil,
                        isTextCapture: false, capturedWith: nil, source: nil, page: nil)
        }
        let argon = note("Argon", "[[Argon]] 氬")
        let nodes = [argon, note("Bird", "[[Bird]](Aves) 🐦"), note("Neon", "[[Neon|Gas]] 氖"),
                     note("Oriole", "[[Another_note]] and [[Oriole]]"), note("Two_words", "[[Two_words]] A_B")]
        #expect(nodes.map(\.graphLabel) == ["Argon 氬", "Bird(Aves) 🐦", "[[Neon|Gas]] 氖",
                                           "[[Another_note]] and [[Oriole]]", "Two words A_B"])
        #expect(argon.title == "[[Argon]] 氬")
        for term in ["argon 氬", "[[argon]] 氬"] {
            let result = await GraphLayoutWorker.shared.matches(term, in: nodes, refining: .empty)
            #expect(result.indices == [0])
            #expect(result.exactTitle == 0)
            #expect(GraphFilter(query: term).matchingNodes()(argon))
        }
        #expect(GraphNodeText(nodes[4]).contains("two_words.md"))
    }

    @Test
    func aLongSingleWordCanUseTheSpareSpaceOnOneLine() throws {
        let map = layout([link(1, 0)], labels: [1: "Atmosphere,Earth"])
        let frame = frame(map, positions: [.zero, .init(x: 350, y: 0)])
        let names = GraphAnnotations(frame: frame, active: path(1), found: nil, hovered: nil)
        let label = try #require(names.nodes.first { $0.id == path(1) })
        #expect(label.showsLabel)
        #expect(label.textFrame.height < label.fontSize * 2)
        #expect(label.labelWidth <= 192)
        #expect(names.hit(at: .init(x: label.textFrame.midX, y: label.textFrame.midY), in: frame) == .node(1))
    }

    @Test func denseInkPreservesIndividualHitsAndTheColorOfSources() throws {
        let layout = layout((1..<500).map { link(0, $0) }, count: 500)
        var points = (0..<500).map { i in CGPoint(x: i % 25, y: i / 25) }
        points[1] = CGPoint(x: 900, y: 200)
        let view = frame(layout, positions: points, scale: 0.01)
        let crowded = 32
        #expect(view.markerOpacity(crowded) < 0.2)
        #expect(view.markerOpacity(0) == 1)
        #expect(view.markerOpacity(4) == 1)
        #expect(view.isThere(crowded))
        #expect(view.nearestNode(to: view.points[crowded]) == crowded)
        #expect(view.radius(0) > view.radius(crowded))
        #expect(view.markerPoints[crowded].opacity == view.markerOpacity(crowded))
        #expect(view.markerPoints[crowded].presence == 1)
        let ink = view.ink(hovered: nil, colors: .empty, environment: .init())
        let dot = try #require(ink.filter { $0.style.x > 0 }.dropFirst(crowded).first)
        #expect(dot.rgba.w == view.markerPoints[crowded].opacity)
        #expect(MemoryLayout<GraphDrawing.Sample>.stride == 5 * MemoryLayout<Float>.stride)
    }
}

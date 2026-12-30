import SwiftUI
import Testing
@testable import FolioWeft
@testable import FolioWeftCore

struct GraphDepthNavigationTests {
    func library(_ paths: [String], _ pairs: [(Int, Int)] = []) -> GraphDepthMap {
        let nodes = paths.map {
            IndexedNode(path: VaultPath($0)!, kind: .note, title: $0, body: "",
                        documentID: nil, revision: "", reason: nil, quote: nil, capturedAt: nil,
                        isTextCapture: false, capturedWith: nil, source: nil, page: nil)
        }
        let edges = pairs.map { a, b in
            IndexedEdge(from: nodes[a].path, to: nodes[b].path, kind: .ordinary,
                        origin: .wikilink, page: nil, fragment: nil)
        }
        let graph = IndexedGraph(nodes: nodes, edges: edges)
        let layout = GraphLayout(GraphLayout.Request(graph: graph, scope: .global, activeNotePath: nil, depth: 2)!)
        return GraphDepthMap(layout: layout, centers: layout.scene.centers)
    }

    func display(_ map: GraphDepthMap, _ navigation: GraphDepthNavigation, capacity: Int = 12) -> GraphDepthDisplay {
        let here = navigation.current
        let links = GraphDepthLinks(map: map, anchor: here.anchor)
        let request = GraphDepthDisplay.Request(query: here.query, anchor: here.anchor, capacity: capacity, scope: here.scope)
        let slice = GraphDepthSlice(map: map, links: links, query: request.query, capacity: capacity)
        let subset = here.scope.flatMap { scope in
            slice.cloud.map { GraphCloudSubset(scope, cloud: $0, scene: map.scene) }
        }
        return GraphDepthDisplay(request: request, map: map, links: links, slice: slice, subset: subset)
    }

    @Test func aBranchIsAnExactSetOfFilesAndSearchCanReachItsGrandchildren() async throws {
        let map = library(["Logs/Bay/Drift.md", "Log/Bay/Drift.md", "Log/Bay/Log.md", "Log/Log.md",
                           "Log.md", "north/Bay/Drift.md", "Logs.md"], [(0, 1), (2, 1), (3, 5), (4, 6)])
        let branch = try #require(map.items.firstIndex { $0.path == "Log" })
        let folded = map.crossings(of: branch)
        #expect(map.items[branch].files == 3)
        #expect(map.items[branch].deepest == 3)
        #expect(map.routeTitle(3) == "Log.md")
        #expect(map.routeTitle(branch) == "Log/")
        #expect(map.items[0].title != map.items[1].title)
        #expect(map.items[0].title != map.items[5].title)
        #expect(map.order.filter { !map.isFolder($0) && map.contains($0, in: branch) } == [1, 2, 3])
        #expect(folded.map(\.inside) == [1, 3])
        #expect(folded.map(\.outside) == [0, 5])
        let worker = GraphLayoutWorker()
        let hits = await worker.depthMatches(map, axis: .tree, folder: branch, query: "dRiFt")
        #expect(hits == [1])
        let direct = await worker.depthMatches(map, axis: .tree, folder: branch, query: "")
        #expect(direct == map.items[branch].children)
        let links = await worker.depthMatches(map, axis: .links, folder: nil, query: "")
        #expect(Set(links) == Set(0..<map.root))
    }

    @Test func anExactFolderNotePrecedesNumberedFilesOnEverySurface() throws {
        let paths = ["A/A · 001.md", "A/A.md", "A/A · 002.md", "A/Z/Intro.md"]
        let map = library(paths)
        let a = try #require(map.items[1].parent)
        let z = try #require(map.items[3].parent)
        #expect(map.items[a].children == [z, 1, 0, 2])
        #expect(map.order.suffix(3) == [1, 0, 2])
        #expect(map.items[1].isFolderNote)
        #expect(map.routeTitle(1) == "A.md")
    }

    @Test func repeatedFolderNotesKeepTheirIdentityInBothRouteColumns() {
        let map = library(["North/Station/Station.md", "South/Station/Station.md"], [(0, 1)])
        let links = GraphDepthLinks(map: map, anchor: 0)
        let comparison = GraphDepthSlice(map: map, links: links, query: .init(content: .compare(1)), capacity: 6)
        for path in [comparison.treePath, comparison.linkPath] {
            let names = path.map(map.routeTitle)
            #expect(names.first == "Station.md · North")
            #expect(names.last == "Station.md · South")
        }
    }

    @Test func aWideRouteInOneFolderFitsOrSwitchesToTheFullReader() {
        let paths = (0..<14).map { "Log/Station \(30 - $0).md" }
        let map = library(paths, (1..<paths.count).map { ($0 - 1, $0) })
        let links = GraphDepthLinks(map: map, anchor: 0)
        func route(to end: Int, at width: CGFloat) -> GraphDepthSlice {
            GraphDepthSlice(map: map, links: links, query: .init(content: .compare(end)),
                            capacity: GraphDepthSlice.capacity(width: width))
        }
        let wide = route(to: 7, at: 1070)
        #expect(!wide.needsRouteReader)
        let frame = GraphDepthFrame(map: map, slice: wide, camera: .init(),
                                    size: CGSize(width: 1070, height: 644), appearance: .init())
        let x = wide.linkPath.map { frame.points[$0].x }
        #expect(x == x.sorted())
        let compact = route(to: 7, at: 692.5)
        #expect(compact.needsRouteReader)
        #expect(compact.linkPath == Array(0...7))
        #expect(compact.treePath.count == 3)
        let normal = route(to: 13, at: 1070)
        #expect(normal.needsRouteReader)
        #expect(normal.linkPath == Array(0...13))
    }

    @Test func pagePreparationReusesOnlyTheMatchingSceneAndAnchor() async throws {
        let worker = GraphDepthLoader()
        let first = library(["North/Station.md", "North/Bay.md", "South/Bay.md"], [(0, 1)])
        let other = library(["North/Station.md", "North/Bay.md", "West/Root.md"], [(0, 2)])
        func layout(_ map: GraphDepthMap) -> GraphLayout {
            GraphLayout(.init(graph: map.graph, scope: .global, activeNotePath: nil, depth: 2)!)
        }
        let original = layout(first)
        let request = GraphDepthDisplay.Request(query: .init(axis: .links), anchor: 0, capacity: 6)
        let page = try #require(await worker.display(request, layout: original, centers: []))
        #expect(page.links.steps == [0, 1, nil])
        let switchStart = GraphDepthDisplay.Request(query: .init(axis: .links), anchor: 1, capacity: 6)
        let moved = try #require(await worker.display(switchStart, layout: original, centers: []))
        #expect(moved.links.steps == [1, 0, nil])
        let replacement = try #require(await worker.display(request, layout: layout(other), centers: []))
        #expect(replacement.links.steps == [0, nil, 1])
        #expect(replacement.map.items[2].path == "West/Root.md")
    }

    @Test func returningToCloudReusesOnlyTheSameGeometryAndLinkLevels() async throws {
        let map = library(["A.md", "M/B.md", "M/C.md", "D.md"], [(0, 1), (1, 2), (2, 3)])
        let layout = GraphLayout(.init(graph: map.graph, scope: .global, activeNotePath: nil, depth: 2)!)
        let loader = GraphDepthLoader()
        var request = GraphDepthDisplay.Request(query: .init(content: .overview), anchor: 0, capacity: 6)
        var points = layout.scene.centers
        let first = try #require(await loader.display(request, layout: layout, centers: points))
        let cloud = try #require(first.slice.cloud)
        let page = GraphDepthDisplay.Request(query: .init(), anchor: 0, capacity: 4)
        let browsing = try #require(await loader.display(page, layout: layout, centers: points))
        #expect(browsing.slice.cloud == nil)
        request = .init(query: request.query, anchor: 0, capacity: 12)
        let returned = try #require(await loader.display(request, layout: layout, centers: points))
        #expect(returned.slice.cloud === cloud)
        points[1].x += 100
        let dragged = try #require(await loader.display(request, layout: layout, centers: points))
        #expect(dragged.slice.cloud !== cloud)
        #expect(dragged.map.items[1].plane != first.map.items[1].plane)
        let links = GraphDepthQuery(axis: .links, content: .overview)
        request = .init(query: links, anchor: 0, capacity: 10)
        let linked = try #require(await loader.display(request, layout: layout, centers: points))
        #expect(linked.slice.cloud !== dragged.slice.cloud)
        request = .init(query: links, anchor: 3, capacity: 10)
        let reversed = try #require(await loader.display(request, layout: layout, centers: points))
        #expect(reversed.slice.cloud !== linked.slice.cloud)
        #expect(reversed.slice.levels != linked.slice.levels)
        #expect(reversed.slice.levels == reversed.links.levels)
    }

    @Test func aNarrowFirstPageStillShowsTheActiveFile() throws {
        let map = library(["Reading checklist.md"] + (1...6).map { "Section \($0)/File.md" })
        let nav = GraphDepthNavigation(start: 0, files: map.root)
        let narrow = display(map, nav, capacity: 6)
        #expect(narrow.slice.page?.start == 6)
        #expect(narrow.slice.includes(0))
        #expect(narrow.visibleSelection(nav.current.selected) == 0)
        let wide = display(map, nav)
        #expect(wide.slice.page?.start == 0)
        #expect(wide.visibleSelection(nav.current.selected) == 0)
    }

    @Test func pagingFromADeepResultToShallowFilesKeepsTheSameSet() throws {
        let paths = ["A/a.md", "A/b.md", "A/c.md", "A/d.md"] + (1...5).map { "Log \($0).md" }
        let map = library(paths)
        var nav = GraphDepthNavigation(start: 0, files: map.root)
        let one = display(map, nav, capacity: 4).slice
        #expect(one.maximum == 2 && one.page?.count == 9)
        nav.page(to: try #require(one.page?.next), in: one)
        let two = display(map, nav, capacity: 4).slice
        #expect(two.maximum == 2 && two.page?.count == 9 && two.page?.start == 4)
        nav.page(to: try #require(two.page?.previous), in: two)
        #expect(display(map, nav, capacity: 4).slice.visible == one.visible)
    }

    @Test func compareResizeAndListRetainTheChosenFileAndReturnPoint() throws {
        let map = library((0..<36).map { "Atlas/Ocean/Seabed/Stations/Observation \($0).md" })
        let folder = try #require(map.items[0].parent)
        var nav = GraphDepthNavigation(start: 0, files: map.root)
        nav.enter(folder)
        let wide = display(map, nav)
        let target = try #require(wide.slice.visible.last(where: { !map.isFolder($0) }))
        nav.select(target, in: wide, reveal: false)
        nav.compare()
        nav.back()
        let narrow = display(map, nav, capacity: 4)
        #expect(!narrow.slice.includes(target))
        nav.retainSelection(on: narrow)
        let restored = display(map, nav, capacity: 4)
        #expect(restored.slice.includes(target))
        #expect(restored.slice.page?.start == 8)
        nav.compare()
        nav.showList()
        let list = display(map, nav, capacity: 4)
        #expect(list.slice.includes(target))
        #expect(nav.current.selected == target)
        nav.current.search = "Observation"
        let position = nav.current
        nav.select(target, in: list, reveal: true)
        #expect(!nav.current.list)
        nav.back()
        #expect(nav.current == position)
        nav.back()
        #expect(nav.current.comparing)
    }

    @Test func aLongWalkKeepsItsRealEndpointsAndSeparateUnreachableFiles() throws {
        let n = 54
        let names = (0...n).map { "Archive/Section \($0)/Report.md" }
        let map = library(names, (1..<n).map { ($0, $0 - 1) })
        let links = GraphDepthLinks(map: map, anchor: 0)
        let picked = GraphDepthQuery(axis: .links, through: 50, target: 50)
        let slice = GraphDepthSlice(map: map, links: links, query: picked, capacity: 6)
        #expect(slice.visible == [50, 49, 48, 47])
        #expect(slice.first == 47 && slice.maximum == 50)
        #expect(slice.arrows.count == 3)
        #expect(slice.arrows.allSatisfy { $0.from == $0.to + 1 })
        let other = GraphDepthSlice(map: map, links: links, query: .init(axis: .links, through: n), capacity: 6)
        #expect(other.visible == [0, n])
        #expect(other.arrows.isEmpty)
        #expect(other.unreachable == n)
        let comparison = GraphDepthSlice(map: map, links: links, query: .init(content: .compare(50)), capacity: 6)
        #expect(comparison.needsRouteReader)
        #expect(comparison.linkPath == Array(0...50))
        #expect(comparison.treePath.count == 5)
        #expect(comparison.treePath.first == 0 && comparison.treePath.last == 50)
        #expect(links.path(to: n, in: map).isEmpty)
        var nav = GraphDepthNavigation(start: 0, files: map.root)
        nav.pin(0)
        nav.changeLevel(50, in: display(map, nav))
        #expect(nav.current.selected == 50)
        nav.changeLevel(n, in: display(map, nav))
        #expect(nav.current.selected == n)
        nav.select(0, in: display(map, nav), reveal: true)
        #expect(display(map, nav).slice.maximum == 1)
        nav.back()
        #expect(nav.current.selected == n)
        #expect(display(map, nav).slice.visible == [0, n])
    }

    @Test func shortestPredecessorsAreTheSameAsLocalAndOutgoingFilesStayOnTheFirstPage() throws {
        let names = ["Base.md", "Zulu.md", "Alpha.md", "Finish.md"] + (0..<80).map { "Backlink \($0).md" }
        let pairs = [(0, 1), (2, 0), (3, 1), (3, 2)] + (4..<names.count).map { ($0, 0) }
        let map = library(names, pairs)
        let links = GraphDepthLinks(map: map, anchor: 0)
        let page = GraphDepthSlice(map: map, links: links, query: .init(axis: .links), capacity: 6)
        #expect(links.predecessor(of: 3, in: map) == 2)
        #expect(links.path(to: 3, in: map) == [0, 2, 3])
        let local = map.graph.localView(of: map.scene.nodes[0].id, depth: 2)
        #expect(local.indirectRoute(from: map.scene.nodes[3].id).reversed().compactMap(map.scene.index) == [0, 2, 3])
        #expect(page.visible.first == 1)
        #expect(page.page?.count == 82)
        #expect(map.connections(at: 0).outgoing == [0])
        #expect(map.connections(at: 0).incoming.count == 81)
        #expect(page.arrows.contains(.init(from: 0, to: 1, kind: .ordinary)))
    }

    @Test func aDeepJumpCanBeUndoneIncludingThePriorPagePinAndCamera() throws {
        let folder = (1...14).map { "Folder \($0)" }.joined(separator: "/")
        let map = library(["Outpost.md"] + (1...127).map { "\(folder)/Reading \($0).md" }, [(0, 54)])
        var nav = GraphDepthNavigation(start: 0, files: map.root)
        nav.current.camera.drag(dx: 180, dy: -12, shift: false)
        nav.current.camera.drag(dx: -100, dy: -32, shift: true)
        nav.current.camera.zoom(by: 1.8)
        let start = nav.current
        let root = display(map, nav)
        #expect(root.slice.maximum == 3)
        #expect(!root.slice.includes(54))
        nav.select(54, in: root, reveal: true)
        let picked = display(map, nav)
        #expect(picked.slice.includes(54))
        #expect(picked.slice.first == 14 && picked.slice.maximum == 15)
        #expect(picked.map.items[picked.slice.folder].path == folder)
        let next = try #require(picked.slice.page?.next)
        nav.page(to: next, in: picked.slice)
        let second = display(map, nav)
        #expect(second.slice.includes(next))
        #expect(!second.slice.includes(54))
        nav.back()
        #expect(display(map, nav).slice.visible == picked.slice.visible)
        nav.back()
        #expect(nav.current == start)
        nav.forward()
        #expect(nav.current.selected == 54)
        nav.pin(54)
        nav.select(0, in: display(map, nav), reveal: true)
        nav.showList()
        nav.current.search = "Outpost"
        let list = nav.current
        nav.compare()
        let route = display(map, nav).slice
        #expect(route.needsRouteReader)
        #expect(route.treePath.count == 17 && route.linkPath == [54, 0])
        nav.back()
        #expect(nav.current == list)
        nav.enter(map.root)
        #expect(!nav.canGoForward)
        nav.changeLevel(15, in: display(map, nav))
        let deep = display(map, nav)
        #expect(deep.slice.first == 12 && deep.slice.maximum == 15)
        #expect(deep.slice.visible.allSatisfy { map.levels[$0] >= 12 })
        #expect(deep.slice.page?.count == 127)
    }

    @Test @MainActor func bookmarksNeverCarryOffsetsIntoDifferentGraphsOrFilters() {
        let map = library(["Start.md", "A/Note.md", "B/Note.md"])
        let nav = GraphDepthNavigation(start: 1, files: 3)
        let saved = GraphDepthBookmarks()
        func request(_ graph: IndexedGraph, filtered: Bool = false) -> GraphLayout.Request {
            GraphLayout.Request(graph: graph, scope: .global, activeNotePath: nil, depth: 2,
                                filter: GraphFilter(showPDFs: !filtered))!
        }
        saved.set(nav, for: request(map.graph))
        #expect(saved.get(request(map.graph))?.current == nav.current)
        #expect(saved.get(request(map.graph, filtered: true)) == nil)
        let replacement = IndexedGraph(nodes: map.graph.nodes.reversed(), edges: [])
        #expect(saved.get(request(replacement)) == nil)
        saved.set(nav, for: request(replacement))
        #expect(saved.get(request(map.graph)) == nil)
    }

    @Test @MainActor func staggeredLabelsLeaveRoomForStemsAndKeepTheirReadingOrder() throws {
        let names = (0..<48).map { String(format: "Logs/Hydrophone %04d.md", $0) }
        let map = library(names)
        let folder = try #require(map.items[0].parent)
        var nav = GraphDepthNavigation(start: 0, files: map.root)
        nav.enter(folder)
        for size in [CGSize(width: 1070, height: 644), CGSize(width: 692.5, height: 444)] {
            let capacity = GraphDepthSlice.capacity(width: size.width)
            let slice = display(map, nav, capacity: capacity).slice
            let frame = GraphDepthFrame(map: map, slice: slice, camera: GraphDepthCamera(),
                                        size: size, appearance: .init())
            let labels = frame.labels(selected: folder, hovered: nil, anchor: 0)
            #expect(labels.count == capacity + 1)
            let boxes = Dictionary(uniqueKeysWithValues: labels.map { ($0.id, $0.rect) })
            let routing = GraphDepthRouting(boxes: boxes, levels: slice.levels)
            for id in 0..<capacity {
                let box = try #require(boxes[id])
                #expect(frame.hit(CGPoint(x: box.midX, y: box.midY), labels: labels) == .init(id: id))
                #expect(frame.hit(frame.points[id], labels: labels) == .init(id: id))
                #expect(!labels.contains { $0.id != id && $0.rect.intersects(box) })
                if id > 0 && id != capacity / 2 {
                    #expect(frame.points[id].x > frame.points[id - 1].x)
                }
                let stem = routing.stem(from: frame.points[folder], to: frame.points[id], level: 2)
                for other in labels where other.id != folder && other.id != id {
                    let crossing = other.rect.insetBy(dx: -1, dy: -1)
                    let vertical = CGRect(x: stem.arrive.x - 0.5, y: stem.arrive.y, width: 1, height: stem.end.y - stem.arrive.y)
                    #expect(!vertical.intersects(crossing))
                    #expect(!(0...32).contains { crossing.contains(stem.point(CGFloat($0) / 32)) })
                }
            }
        }
    }

    @Test func resizingAndTheCloudKeepTheExactFileAvailable() throws {
        let map = library((0..<80).map { "Atlas/Ocean/Log \($0).md" })
        let folder = try #require(map.items[0].parent)
        var nav = GraphDepthNavigation(start: 0, files: map.root)
        nav.enter(folder)
        let wide = display(map, nav)
        let final = try #require(wide.slice.visible.last(where: { !map.isFolder($0) }))
        nav.select(final, in: wide, reveal: false)
        let small = display(map, nav, capacity: 4)
        #expect(!small.slice.includes(final))
        nav.retainSelection(on: small)
        let restored = display(map, nav, capacity: 4)
        #expect(restored.slice.includes(final))
        #expect(nav.current.selected == final)
        nav.view(.cloud, in: restored)
        let all = display(map, nav)
        #expect(all.slice.first == 3 && all.slice.maximum == 3)
        #expect(all.slice.population == [3: 80])
        nav.browseLayer(3, in: all)
        #expect(display(map, nav).slice.maximum == 3)
        nav.back()
        #expect(nav.current.camera.viewpoint == .cloud)
        #expect(nav.current.selected == final)
    }

    @Test @MainActor func fourWideLevelsKeepEveryRestingCardReadable() throws {
        let paths = (0..<80).map { "Branch \($0)/Section \($0)/Day \($0)/A long measurement with a duplicate title.md" }
        let map = library(paths)
        let links = GraphDepthLinks(map: map, anchor: 0)
        for size in [CGSize(width: 1070, height: 644), CGSize(width: 692.5, height: 444),
                     CGSize(width: 610, height: 595), CGSize(width: 454, height: 403),
                     CGSize(width: 340, height: 414), CGSize(width: 584, height: 392),
                     CGSize(width: 812.5, height: 444), CGSize(width: 1550, height: 600)] {
            let capacity = GraphDepthSlice.capacity(width: size.width)
            let slice = GraphDepthSlice(map: map, links: links, query: .init(through: 4), capacity: capacity)
            for view in [GraphDepthCamera.Viewpoint.orbit, .side] {
                let frame = GraphDepthFrame(map: map, slice: slice, camera: .init(view), size: size, appearance: .init())
                let labels = frame.labels(selected: 0, hovered: nil, anchor: 0)
                let shown = Set(labels.map(\.id))
                let missing = slice.visible.filter { !shown.contains($0) }.map { map.items[$0].title }
                #expect(missing.isEmpty, "Missing in \(view) at \(size): \(missing)")
                #expect(labels.allSatisfy { card in
                    !labels.contains { $0.id != card.id && card.rect.intersects($0.rect) }
                })
            }
        }
    }

    @Test func denseLinksKeepBothDirectionsAndOnlyTheCurrentPage() throws {
        let names = (0..<85).map { "Report \($0).md" }
        let pairs = (1..<85).flatMap { [(0, $0), ($0, 0), (0, $0)] }
        let map = library(names, pairs)
        let links = GraphDepthLinks(map: map, anchor: 0)
        let query = GraphDepthQuery(axis: .links, through: 1, target: 73)
        let slice = GraphDepthSlice(map: map, links: links, query: query, capacity: 6)
        #expect(slice.visible.count == 7)
        #expect(slice.includes(73))
        #expect(slice.arrows.count == 12)
        #expect(slice.arrows.allSatisfy { slice.includes($0.from) && slice.includes($0.to) })
        #expect(slice.arrows.contains(.init(from: 73, to: 0, kind: .ordinary)))
        #expect(slice.arrows.contains(.init(from: 0, to: 73, kind: .ordinary)))
        #expect(map.routes(along: [0, 73]).count == 3)
    }

    @Test func anIsolatedStartingFileDoesNotPresentStrangersAsNeighbors() {
        let map = library((0..<120).map { "Paper \($0).md" })
        var nav = GraphDepthNavigation(start: 0, files: map.root)
        nav.pin(0)
        let first = display(map, nav)
        #expect(first.slice.visible == [0])
        #expect(first.slice.unreachable == 1)
        nav.changeLevel(1, in: first)
        let other = display(map, nav)
        #expect(other.slice.page?.count == 119)
        #expect(other.slice.arrows.isEmpty)
        #expect(other.links.steps[nav.current.selected] == nil)
    }

    @Test func pagingABusyHubOnlyDrawsTheRequestedNeighbors() throws {
        let benchmark = ProcessInfo.processInfo.environment["FOLIOWEFT_DEPTH_BENCHMARK"] == "1"
        let count = benchmark ? 50_000 : 360
        let map = library((0..<count).map { "Reading \($0).md" }, (1..<count).map { ($0, 0) })
        let links = GraphDepthLinks(map: map, anchor: 0)
        let edges = map.connections(at: 0)
        #expect(edges.outgoing.isEmpty)
        #expect(edges.incoming == Array(0..<(count - 1)))
        let pages = benchmark ? 128 : 16
        var target = links.rows[1].first
        var arrows = 0
        let time = ContinuousClock().measure {
            for _ in 0..<pages {
                let query = GraphDepthQuery(axis: .links, through: 1, target: target)
                let slice = GraphDepthSlice(map: map, links: links, query: query, capacity: 12)
                arrows += slice.arrows.count
                target = slice.page?.next
            }
        }
        #expect(arrows == pages * 12)
        #expect(target == links.rows[1][pages * 12])
        if benchmark {
            print("Depth sample · \(count - 1) backlinks · \(pages) pages and \(arrows) displayed arrows in \(time)")
        }
    }

    @Test @MainActor func aWideFolderProjectsOnlyTheChosenPageAtEveryCameraAngle() throws {
        let large = ProcessInfo.processInfo.environment["FOLIOWEFT_DEPTH_BENCHMARK"] == "1"
        let count = large ? 50_000 : 1_200
        let names = (0..<count).map { "One folder/Observation \($0).md" }
        let map = library(names, (1..<count).map { ($0, $0 / 3) })
        let folder = try #require(map.items[0].parent)
        let links = GraphDepthLinks(map: map, anchor: 0)
        let query = GraphDepthQuery(folder: folder, target: count - 2)
        for size in [CGSize(width: 1070, height: 644), CGSize(width: 692.5, height: 444)] {
            let capacity = GraphDepthSlice.capacity(width: size.width)
            let slice = GraphDepthSlice(map: map, links: links, query: query, capacity: capacity)
            #expect(slice.includes(count - 2))
            #expect(slice.visible.count <= capacity + 1)
            #expect(slice.page?.count == count)
            var camera = GraphDepthCamera()
            let clock = ContinuousClock()
            let iterations = large ? 600 : 16
            var maxProjected = 0, namesShown = 0
            let time = clock.measure {
                for _ in 0..<iterations {
                    let frame = GraphDepthFrame(map: map, slice: slice, camera: camera, size: size, appearance: .init())
                    let labels = frame.labels(selected: count - 2, hovered: nil, anchor: 0)
                    maxProjected = max(maxProjected, frame.points.items.count + frame.points.files.count)
                    namesShown += labels.count
                    camera.drag(dx: 3, dy: 0, shift: false)
                }
            }
            #expect(maxProjected == slice.visible.count)
            #expect(namesShown > 0)
            if large { print("Depth sample · \(count) files · \(size) · \(iterations) projections and labels in \(time) · \(maxProjected) points per frame") }
        }
    }

    @Test @MainActor func theBusyLevelGetsRoomAndEveryFileKeepsItsIndex() throws {
        // Four levels, six sparse files and a broad last level as in
        // Expedition. Check where the files landed, not only their count.
        let benchmark = ProcessInfo.processInfo.environment["FOLIOWEFT_DEPTH_BENCHMARK"] == "1"
        let count = benchmark ? 50_000 : 1_000
        let paths = ["A.md", "M/B.md", "M/C.md", "M/D.md", "M/N/E.md", "M/N/F.md"]
            + (6..<count).map { "M/N/O/Reading \($0).md" }
        let edges = [(6, 0), (3, 5)] + (7..<count).map { ($0, 6 + ($0 - 6) / 24) }
        let map = library(paths, edges)
        let saved = map.scene.centers
        let nav = GraphDepthNavigation(start: 0, files: count, cloud: true)
        let all = display(map, nav)
        let cloud = try #require(all.slice.cloud)
        #expect(Set(cloud.sparse) == Set(0..<6))
        #expect(cloud.sparseLinks.count == 2)
        #expect(cloud.sparseLinks.contains { $0.from == 6 && $0.to == 0 })
        #expect(all.slice.population == [1: 1, 2: 3, 3: 2, 4: count - 6])
        for size in [CGSize(width: 881, height: 526), CGSize(width: 1330, height: 734)] {
            let frame = GraphDepthFrame(map: map, slice: all.slice, camera: nav.current.camera,
                                        size: size, appearance: .init())
            let pane = CGRect(origin: .zero, size: size)
            #expect(frame.indices == Array(0..<count))
            #expect(frame.points.files.allSatisfy { pane.contains($0) })
            let rows = frame.points.files.map(\.y)
            #expect(rows[1...3].allSatisfy { $0 > rows[0] })
            let second = try #require(rows[1...3].max())
            #expect(rows[4...5].allSatisfy { $0 > second })
            let third = try #require(rows[4...5].max())
            #expect(rows.dropFirst(6).allSatisfy { $0 > third })
            let ys = rows.dropFirst(6).sorted()
            let middle = ys[ys.count * 95 / 100] - ys[ys.count * 5 / 100]
            #expect(middle > size.height * 0.3)
            let labels = frame.labels(selected: map.root, hovered: nil, anchor: 0)
            for id in cloud.sparse {
                #expect(frame.hit(frame.points[id], labels: labels)?.id == id)
            }
            for label in labels {
                #expect(pane.contains(label.rect))
                #expect(!labels.contains { $0.id != label.id && label.rect.intersects($0.rect) })
                #expect(frame.hit(CGPoint(x: label.rect.midX, y: label.rect.midY), labels: labels)?.id == label.id)
                let selected = frame.labels(selected: label.id, hovered: label.id, anchor: 0)
                #expect(selected.first { $0.id == label.id }?.rect == label.rect)
            }
            if benchmark {
                var camera = nav.current.camera, hits = 0
                let time = ContinuousClock().measure {
                    for _ in 0..<120 {
                        camera.drag(dx: 4, dy: 1, shift: false)
                        let rotated = GraphDepthFrame(map: map, slice: all.slice, camera: camera,
                                                      size: size, appearance: .init())
                        let labels = rotated.labels(selected: map.root, hovered: nil, anchor: 0)
                        hits += labels.count + (rotated.overview?.markerPoints.count ?? 0)
                    }
                }
                #expect(hits >= count * 120)
                print("Cloud sample · \(size) · \(count) files · 120 projections, labels and marker buffers in \(time)")

                // Time preparation separately from GPU uploads and presentation.
                // Warm the mesh, then exercise the actual motion and pointer paths.
                let cache = GraphMeshCache(), environment = EnvironmentValues()
                let base = try #require(frame.overview)
                func prepare(_ picture: GraphFrame, over index: Int?) -> Int {
                    let drawing = picture.drawing(hovered: index, strength: 0.8, previous: nil, residual: 0,
                                                  colors: .empty, environment: environment, cache: cache)
                    return (drawing.map?.projection.points.count ?? 0) + drawing.inks.count
                }
                #expect(prepare(base, over: nil) == count)
                let hover = ContinuousClock().measure {
                    for i in 0..<240 { hits += prepare(base, over: (i * 13 + 7) % count) }
                }
                camera = nav.current.camera
                camera.focus(on: 6, files: count)
                var visible = 0
                let dolly = ContinuousClock().measure {
                    for _ in 0..<120 {
                        camera.drag(dx: 4, dy: 1, shift: false)
                        let close = GraphDepthFrame(map: map, slice: all.slice, camera: camera,
                                                   size: size, appearance: .init(), selected: 6)
                        visible += close.indices.count
                        if let picture = close.overview { hits += prepare(picture, over: nil) }
                    }
                }
                #expect(hits >= count * 480)
                print("Cloud draw · \(size) · 240 hovers in \(hover) · 120 moving close-ups in \(dolly) · \(visible / 120) visible")
            }
        }
        #expect(map.scene.centers == saved)
    }

    @Test @MainActor func zoomingToAHubOrbitsThatFileAndReturnsToTheSameOverview() throws {
        let map = library((0..<460).map { "Papers/Note \($0).md" }, (1..<460).map { ($0, $0 < 25 ? 0 : $0 / 25) })
        var nav = GraphDepthNavigation(start: 405, files: map.root, cloud: true)
        let all = display(map, nav)
        let cloud = try #require(all.slice.cloud)
        let hub = try #require(cloud.hubs.first)
        let initial = nav.current
        nav.select(hub, in: all, reveal: true)
        let centered = nav.current
        #expect(centered.camera.focus == hub)
        #expect(centered.camera.pan.zoom > 1)
        for size in [CGSize(width: 1070, height: 643), CGSize(width: 692.5, height: 443)] {
            nav.current.camera.drag(dx: 87, dy: -45, shift: false)
            let frame = GraphDepthFrame(map: map, slice: all.slice, camera: nav.current.camera,
                                        size: size, appearance: .init(), selected: hub)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            #expect(hypot(frame.points[hub].x - center.x, frame.points[hub].y - center.y) < 0.001)
            let labels = frame.labels(selected: hub, hovered: nil, anchor: initial.anchor)
            #expect(frame.hit(center, labels: labels)?.id == hub)
            #expect(labels.contains { $0.id == hub })
            let related = Set(map.scene.neighbors[hub] + map.scene.hubs.landmarks + [hub, initial.anchor])
            #expect(frame.indices.count <= 120 || labels.allSatisfy { related.contains($0.id) })
        }
        nav.back()
        #expect(nav.current == initial)
        nav.select(hub, in: all, reveal: false)
        let inspected = nav.current
        nav.select(hub, in: all, reveal: true)
        #expect(nav.current == centered)
        nav.back()
        #expect(nav.current == inspected)
        nav.back()
        #expect(nav.current == initial)

        nav.view(.map, in: all)
        let flat = nav.current
        nav.select(hub, in: all, reveal: true)
        let zoomed = nav.current
        let size = CGSize(width: 881, height: 526)
        let frame = GraphDepthFrame(map: map, slice: all.slice, camera: zoomed.camera,
                                    size: size, appearance: .init(), selected: hub)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        #expect(hypot(frame.points[hub].x - center.x, frame.points[hub].y - center.y) < 0.001)
        #expect(frame.hit(center, labels: [])?.id == hub)
        nav.showHubs(in: all)
        #expect(nav.current == flat)
        nav.back()
        #expect(nav.current == zoomed)
    }

    @Test func tracingAConnectionKeepsTheWrittenDirectionAtTheEdgeOfThePane() throws {
        typealias Line = GraphDepthLink.Segment
        let box = CGRect(x: 10, y: 10, width: 100, height: 100)
        let inside = CGPoint(x: 45, y: 45), outside = CGPoint(x: 180, y: 90)
        let line = try #require(Line(from: inside, to: outside, in: box))
        #expect(line.start == inside && !line.startOutside)
        #expect(line.endOutside && line.end.x == box.maxX)
        #expect(abs(line.end.y - inside.y - (line.end.x - inside.x) / 3) < 0.001)
        let reverse = try #require(Line(from: outside, to: inside, in: box))
        #expect(reverse.startOutside && !reverse.endOutside)
        #expect(hypot(line.end.x - reverse.start.x, line.end.y - reverse.start.y) < 0.001)
        let vertical = try #require(Line(from: CGPoint(x: 40, y: -50), to: CGPoint(x: 40, y: 150), in: box))
        #expect(vertical.start == CGPoint(x: 40, y: 10) && vertical.end == CGPoint(x: 40, y: 110))
        #expect(vertical.startOutside && vertical.endOutside)
        #expect(Line(from: inside, to: inside, in: box)?.start == inside)
        #expect(Line(from: outside, to: .init(x: 180, y: 40), in: box) == nil)
    }

    @Test func edgeCaptionsClearTheLinkAndEachOtherEvenWhenBothEndsAreClipped() throws {
        typealias Line = GraphDepthLink.Segment
        let pane = CGRect(x: 0, y: 0, width: 692.5, height: 443)
        let center = CGPoint(x: pane.midX, y: pane.midY)
        let endpoints: [(CGPoint, CGPoint)] = [
            (center, CGPoint(x: 134, y: -54)), (CGPoint(x: -98, y: 7), CGPoint(x: 730, y: 170)),
            (center, center), (CGPoint(x: 75, y: 14), CGPoint(x: 250, y: 18))
        ]
        for (start, end) in endpoints {
            let line = try #require(Line(from: start, to: end, in: pane.insetBy(dx: 14, dy: 14)))
            let captions = try #require(line.captions(in: pane))
            #expect(!captions.first.intersects(captions.last))
            for box in [captions.first, captions.last] {
                #expect(pane.contains(box))
                #expect(Line(from: line.start, to: line.end, in: box) == nil)
            }
        }
        let name = CGRect(x: center.x - 42, y: center.y + 16, width: 84, height: 22)
        let remote = CGPoint(x: -100, y: -150)
        let outbound = try #require(Line(from: center, to: remote, in: pane))
        let inbound = try #require(Line(from: remote, to: center, in: pane))
        #expect(outbound.captions(in: pane, first: name)?.first == name)
        #expect(inbound.captions(in: pane, last: name)?.last == name)
        let crossing = name.offsetBy(dx: 0, dy: -45)
        #expect(outbound.captions(in: pane, first: crossing)?.first != crossing)
        let close = try #require(Line(from: .init(x: 15, y: 15), to: .init(x: 17, y: 17), in: pane))
        #expect(close.captions(in: CGRect(x: 0, y: 0, width: 110, height: 44)) == nil)
    }

    /// An overlapping file can cover a hub. The dot selects the last
    /// painted file at that pixel, while the name still selects the hub.
    @MainActor func checkCloudHub(_ id: Int, in frame: GraphDepthFrame,
                                 labels: [GraphDepthFrame.Label], overlays: [Int]? = nil) throws {
        let overview = try #require(frame.overview)
        let center = frame.points[id]
        let top = try #require(overview.markerOrder.last { file in
            let p = frame.points[file]
            return hypot(p.x - center.x, p.y - center.y) <= frame.radius(file)
        })
        #expect(frame.hit(center, labels: labels, overlays: overlays)?.id == top)
        let title = try #require(labels.first { $0.id == id }?.rect)
        let point = CGPoint(x: title.midX, y: title.midY)
        #expect(frame.hit(point, labels: labels, overlays: overlays)?.id == id)
    }

    @Test @MainActor func theOverviewShowsLinksBeforeTheLargeMapThreshold() throws {
        for count in [81, 256, 257] {
            let map = library((0..<count).map { "Lab/Note \($0).md" }, (1..<count).map { ($0, 0) })
            let nav = GraphDepthNavigation(start: 1, files: count, cloud: true)
            let all = display(map, nav)
            let frame = GraphDepthFrame(map: map, slice: all.slice, camera: nav.current.camera,
                                        size: CGSize(width: 881, height: 526), appearance: .init())
            let overview = try #require(frame.overview)
            let drawing = overview.ink(hovered: nil, colors: .empty, environment: .init())
            #expect(drawing.contains { $0.style.x == 0 && $0.rgba.w > 0 })
            #expect(frame.landmarks.contains(0))
            let labels = frame.labels(selected: 0, hovered: nil, anchor: 1)
            try checkCloudHub(0, in: frame, labels: labels)
        }
    }

    @Test func dollySeparatesFilesOnOneRayAndKeepsThePointerOnTheAimedDepth() throws {
        let map = library((0..<20).map { "Note \($0).md" })
        let nav = GraphDepthNavigation(start: 0, files: map.root)
        let slice = GraphDepthSlice(map: map, links: display(map, nav).links,
                                    query: .init(content: .overview), capacity: 6)
        let cloud = try #require(slice.cloud)
        let size = CGSize(width: 881, height: 526)
        func lens(_ camera: GraphDepthCamera) -> GraphCloudLens {
            GraphCloudLens(cloud, camera: camera, size: size, radius: map.radius)
        }
        func pixel(_ p: GraphCloud.Point, _ view: GraphCloudLens) -> CGPoint {
            view.viewport.point(view.project(p).center)
        }
        let start = GraphDepthCamera(.cloud)
        let first = lens(start)
        let distance = first.distance
        let near = GraphCloud.Point(0.20, 0.1, 0.45)
        let far = GraphCloud.Point(near.x * (distance + near.z) / (distance - near.z),
                                   near.y * (distance + near.z) / (distance - near.z), -near.z)
        let a = pixel(near, first), b = pixel(far, first)
        #expect(hypot(a.x - b.x, a.y - b.y) < 0.001)
        var forward = start
        forward.zoom(by: 2)
        let second = lens(forward)
        let shift = pixel(near, second).x - pixel(far, second).x
        #expect(shift > size.width * 0.03)
        #expect(second.distance == distance / 2)
        // The entire dolly follows one off-axis ray, including between wheel notches.
        var aimed = start
        let pivot = CGSize(width: a.x - size.width / 2, height: a.y - size.height / 2)
        let name = CGSize(width: pivot.width + 54, height: pivot.height - 11)
        first.dolly(&aimed, by: 4, around: name, aim: near)
        let trip = GraphCloudFlight(from: start, to: aimed, in: cloud)
        for i in 0...12 {
            let at = pixel(near, lens(trip.position(CGFloat(i) / 12)))
            #expect(hypot(at.x - a.x, at.y - a.y) < 0.002)
        }
        lens(aimed).dolly(&aimed, by: 0.25, around: name, aim: near)
        let returned = pixel(far, lens(aimed))
        #expect(hypot(returned.x - b.x, returned.y - b.y) < 0.002)
        // Pan is a translation in the volume. Closer files move farther.
        var moved = start
        first.pan(&moved, by: CGSize(width: 34, height: -19))
        #expect(pixel(near, lens(moved)).x - a.x > 34)
        #expect(pixel(far, lens(moved)).x - b.x < 34)
        #expect(pixel(near, lens(moved)).y - a.y < -19)
        #expect(pixel(far, lens(moved)).y - b.y > -19)
    }

    @Test @MainActor func theFrontmostEmphasizedMarkerOwnsTheSharedHitTarget() throws {
        let source = library((0..<320).map { "Tests/File \($0).md" }, (1..<320).map { (0, $0) })
        let layout = GraphLayout(.init(graph: source.graph, scope: .global, activeNotePath: nil, depth: 2)!)
        let map = GraphDepthMap(layout: layout, centers: .init(repeating: .zero, count: source.root))
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let all = display(map, nav)
        let frame = GraphDepthFrame(map: map, slice: all.slice, camera: .init(.map),
                                    size: CGSize(width: 881, height: 526), appearance: .init())
        let point = frame.points[2]
        #expect(frame.points[0] == point && frame.points[1] == point)
        for hover in [nil, 2, 1, nil] as [Int?] {
            let targets = frame.overlayTargets(selected: 1, hovered: hover, anchor: 0)
            #expect(Set(targets).count == targets.count)
            #expect(targets.first == (hover ?? 1))
            #expect(frame.hit(point, labels: [], overlays: targets)?.id == targets.first)
        }
    }

    @Test @MainActor func onlyVisibleFilesCanBePickedAfterFlyingThroughANeighborhood() throws {
        let map = library((0..<480).map { "Papers/Note \($0).md" }, (1..<480).map { ($0, $0 / 16) })
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let all = display(map, nav)
        let cloud = try #require(all.slice.cloud)
        let id = try #require(cloud.hubs.first)
        let size = CGSize(width: 881, height: 526)
        var camera = nav.current.camera
        camera.focus(on: id, files: map.root)
        camera.zoom(by: 99)
        // Pass a hub dead center. Its projection stays finite but neither
        // its ring, label nor hit area can be confused with a nearer file.
        camera.lookAt = cloud.points[id] - GraphCloud.Point(0, 0, 0.2)
        let frame = GraphDepthFrame(map: map, slice: all.slice, camera: camera, size: size,
                                    appearance: .init(), selected: id)
        #expect(!frame.inFront(id))
        #expect(!frame.indices.contains(id))
        #expect(!frame.landmarks.contains(id))
        #expect(!frame.overlayTargets(selected: id, hovered: id, anchor: id).contains(id))
        let labels = frame.labels(selected: id, hovered: id, anchor: id)
        #expect(!labels.contains { $0.id == id })
        #expect(frame.hit(frame.points[id], labels: labels)?.id != id)
        let graph = try #require(frame.overview)
        #expect(graph.markerPoints[id].presence == 0)
        #expect(!graph.detail && graph.links.isEmpty)
        #expect(graph.points.allSatisfy { $0.x.isFinite && $0.y.isFinite })
        #expect(graph.visible.allSatisfy(frame.inFront))
        #expect(graph.markerPoints.allSatisfy { $0.radius.isFinite && $0.radius >= 0 })
    }

    @Test @MainActor func flightRetargetsFromTheRenderedPoseAndStopsWithoutChangingHistory() throws {
        let map = library((0..<560).map { "Note \($0).md" }, (1..<560).map { ($0, $0 / 12) })
        var nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let initial = nav.current
        let all = display(map, nav)
        let cloud = try #require(all.slice.cloud)
        let clock = GraphClock(runs: false)
        let motion = GraphCloudMotion(clock: clock)
        motion.move(to: initial.camera)
        nav.select(1, in: all, reveal: true)
        let firstVisit = nav.current
        motion.show(firstVisit.camera, in: cloud, animate: true)
        clock.tick(at: 100)
        clock.tick(at: 100.25)
        let halfway = try #require(motion.camera)
        #expect(halfway.pan.zoom > 1 && halfway.pan.zoom < firstVisit.camera.pan.zoom)
        #expect(motion.step?.to == 1)
        #expect(nav.current == firstVisit)
        nav.select(5, in: all, reveal: true)
        motion.show(nav.current.camera, in: cloud, animate: true)
        #expect(motion.camera == halfway)
        clock.tick(at: 100.275)
        #expect(motion.camera != halfway)
        let now = try #require(motion.camera)
        motion.move(to: now)
        clock.tick(at: 103)
        #expect(motion.camera == now && !clock.isRunning(motion))
        #expect(motion.step == nil)
        nav.back()
        #expect(nav.current == firstVisit)
        motion.show(nav.current.camera, in: cloud, animate: false)
        #expect(motion.camera == firstVisit.camera && !clock.isRunning(motion))
        nav.back()
        motion.show(nav.current.camera, in: cloud, animate: true)
        clock.tick(at: 105)
        clock.tick(at: 107)
        #expect(nav.current == initial && motion.camera == initial.camera)
        #expect(motion.step == nil && !clock.isRunning(motion))
        nav.forward()
        #expect(nav.current == firstVisit)
    }

    @Test @MainActor func theEndOfAClippedLinkIsAClickableRouteToTheRealFile() throws {
        let map = library((0..<450).map { "Log \($0).md" }, [(0, 1)] + (2..<450).map { ($0, $0 / 15) })
        var nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let all = display(map, nav)
        nav.select(0, in: all, reveal: true)
        let size = CGSize(width: 881, height: 526)
        nav.current.camera.zoom(by: 18)
        let original = nav.current
        let image = GraphDepthFrame(map: map, slice: all.slice, camera: original.camera, size: size,
                                    appearance: .init(), selected: 0)
        let labels = image.labels(selected: 0, hovered: nil, anchor: 0)
        let exit = try #require(labels.first { $0.id == 1 })
        let arrow = try #require(exit.exit)
        #expect(!arrow.incoming)
        #expect(image.hit(arrow.point, labels: labels)?.id == exit.id)
        #expect(CGRect(origin: .zero, size: size).contains(exit.rect))
        #expect(!labels.contains { $0.id != exit.id && exit.rect.intersects($0.rect) })
        let hit = try #require(image.hit(CGPoint(x: exit.rect.midX, y: exit.rect.midY), labels: labels))
        #expect(hit.id == 1)
        nav.select(hit.id, in: all, reveal: true)
        #expect(nav.current.selected == 1)
        #expect(nav.current.camera.pan.zoom == original.camera.pan.zoom)
        #expect(nav.previousCloudItem == 0)
        let arrived = GraphDepthFrame(map: map, slice: all.slice, camera: nav.current.camera, size: size,
                                      appearance: .init(), selected: 1, arrivedFrom: nav.previousCloudItem)
        let incoming = try #require(arrived.arrival)
        #expect(incoming.from == 0 && incoming.to == 1)
        let choices = arrived.labels(selected: 1, hovered: nil, anchor: 0)
        let previous = try #require(choices.first { $0.id == 0 })
        let line = try #require(GraphDepthLink(frame: arrived, edge: incoming).segment)
        if line.startOutside {
            #expect(previous.exit?.incoming == true)
        } else {
            // The reverse view can see the other file when it is farther
            // from the eye. An on-screen node gets its own normal label.
            #expect(previous.exit == nil)
            #expect(arrived.hit(arrived.points[0], labels: choices)?.id == 0)
        }
        nav.back()
        #expect(nav.current == original)
        #expect(nav.previousCloudItem == map.root)
        nav.forward()
        #expect(nav.previousCloudItem == 0)
    }

    @Test func longHopsShowContextAndBackRetracesTheSameRoute() throws {
        let map = library((0..<500).map { "Stations \($0).md" })
        let nav = GraphDepthNavigation(start: 1, files: map.root, cloud: true)
        let cloud = try #require(display(map, nav).slice.cloud)
        var a = GraphDepthCamera(.cloud)
        a.focus(on: 1, files: map.root)
        a.lookAt = GraphCloud.Point(-0.9, -0.5, 0)
        a.zoom(by: 2)
        var b = GraphDepthCamera(.cloud)
        b.focus(on: 3, files: map.root)
        b.lookAt = GraphCloud.Point(0.9, 0.3, 0.2)
        b.drag(dx: 120, dy: -45, shift: false)
        let outbound = GraphCloudFlight(from: a, to: b, in: cloud)
        let back = GraphCloudFlight(from: b, to: a, in: cloud)
        #expect(outbound.position(0.5).pan.zoom < min(a.pan.zoom, b.pan.zoom))
        #expect(outbound.position(0) == a && outbound.position(1) == b)
        for i in 0...12 {
            let time = CGFloat(i) / 12
            let outward = outbound.position(time), returning = back.position(1 - time)
            let delta = cloud.target(for: outward) - cloud.target(for: returning)
            #expect(abs(delta.x) + abs(delta.y) + abs(delta.z) < 0.00001)
            #expect(abs(outward.pan.zoom - returning.pan.zoom) < 0.00001)
            #expect(abs(outward.yaw - returning.yaw) < 0.00001)
        }
    }

    @Test func longHopsAtMaximumZoomSlowDownNearBothNotes() throws {
        let map = library((0..<450).map { "Path \($0).md" })
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let cloud = try #require(display(map, nav).slice.cloud)
        var a = GraphDepthCamera(.cloud)
        a.focus(on: 1, files: map.root)
        a.lookAt = GraphCloud.Point(-0.75, 0, 0)
        a.zoom(by: 128)
        var b = a
        b.focus(on: 2, files: map.root)
        b.lookAt = GraphCloud.Point(0.75, 0, 0)
        let flight = GraphCloudFlight(from: a, to: b, in: cloud)
        // The first and last 5% of the visit should settle locally,
        // even at 128x. Most translation belongs to the wider middle.
        let leaving = flight.position(0.05)
        let arriving = flight.position(0.95)
        #expect(leaving.pan.zoom >= a.pan.zoom * 0.90)
        #expect(arriving.pan.zoom >= b.pan.zoom * 0.90)
        #expect(abs(cloud.target(for: leaving).x + 0.75) < 0.001)
        #expect(abs(cloud.target(for: arriving).x - 0.75) < 0.001)
        #expect(flight.position(0.5).pan.zoom < 2)
        var previous = a
        for i in 1...80 {
            let pose = flight.position(CGFloat(i) / 80)
            #expect(pose.pan.zoom.isFinite && pose.pan.zoom > 0)
            #expect(cloud.target(for: previous).x <= cloud.target(for: pose).x)
            previous = pose
        }
    }

    @Test func aFlightUsesOnlyAnUnambiguousWrittenLinkAndNeverReversesIt() {
        let map = library((0..<450).map { "Log \($0).md" }, [(0, 1), (1, 0), (2, 0), (1, 3)])
        let nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let all = display(map, nav)
        func frame(from: Int, to: Int) -> GraphDepthFrame {
            let step = GraphCloudMotion.Step(from: from, to: to, fraction: 0.6)
            return GraphDepthFrame(map: map, slice: all.slice, camera: nav.current.camera,
                                   size: .init(width: 881, height: 526), appearance: .init(), selected: to,
                                   step: step, arrivedFrom: from)
        }
        let reverse = frame(from: 0, to: 2)
        #expect(reverse.outgoing.count == 1)
        #expect(reverse.outgoing.first?.from == 2 && reverse.outgoing.first?.to == 0)
        #expect(reverse.arrival == nil)
        #expect(frame(from: 0, to: 1).outgoing.isEmpty)
        #expect(frame(from: 0, to: 3).outgoing.isEmpty)
    }

    @Test func automaticCloseupsDoNotForceTheNextHubToStayAtLeafScale() {
        var camera = GraphDepthCamera(.cloud)
        camera.focus(on: 1, files: 50_000, detailZoom: 9)
        #expect(camera.pan.zoom == 9)
        camera.focus(on: 2, files: 50_000)
        #expect(camera.pan.zoom == 5)
        camera.zoom(by: 2)
        camera.focus(on: 1, files: 50_000, detailZoom: 9)
        #expect(camera.pan.zoom == 10)
        camera.focus(on: 2, files: 50_000)
        #expect(camera.pan.zoom == 10)
    }

    @Test @MainActor func movingCloudTitlesLeaveOnlyMarkersAndReturnAfterOneQuietInterval() throws {
        let map = library((0..<450).map { "Log \($0).md" }, [(0, 1)] + (2..<450).map { ($0, $0 / 15) })
        var nav = GraphDepthNavigation(start: 0, files: map.root, cloud: true)
        let display = display(map, nav)
        let cloud = try #require(display.slice.cloud)
        let clock = GraphClock(runs: false)
        let motion = GraphCloudMotion(clock: clock)
        motion.move(to: nav.current.camera)
        let titles = motion.titles
        #expect(titles.visible)
        nav.select(0, in: display, reveal: true)
        motion.show(nav.current.camera, in: cloud, animate: true)
        clock.tick(at: 0)
        clock.tick(at: 0.25)
        #expect(!titles.visible && !clock.isRunning(titles))
        let step = try #require(motion.step)
        let frame = GraphDepthFrame(map: map, slice: display.slice, camera: try #require(motion.camera),
                                    size: .init(width: 881, height: 526), appearance: .init(), selected: 0, step: step)
        #expect(frame.labels(selected: 0, hovered: 1, anchor: 0).isEmpty)
        #expect(frame.landmarks.contains(0))
        #expect(frame.hit(frame.points[0], labels: [])?.id == 0)
        clock.tick(at: 2)
        #expect(!titles.visible && !clock.isRunning(motion) && clock.isRunning(titles))
        clock.tick(at: 2.01)
        clock.tick(at: 2.15)
        #expect(!titles.visible)
        clock.tick(at: 2.25)
        #expect(titles.visible && !clock.isRunning(titles))

        // A button or wheel zoom moves without changing the focused file.
        var next = nav.current.camera
        next.zoom(by: 1.2)
        motion.show(next, in: cloud, animate: true, aimedAt: 7)
        motion.show(next, in: cloud, animate: true)
        #expect(motion.step == nil && !titles.visible && titles.aimed == 7)
        clock.tick(at: 3)
        clock.tick(at: 3.18)
        #expect(!titles.visible && titles.aimed == 7)
        clock.tick(at: 3.19)
        clock.tick(at: 3.42)
        #expect(titles.visible && titles.aimed == nil)
        motion.show(nav.current.camera, in: cloud, animate: false)
        #expect(titles.visible && !clock.isRunning(titles))
    }

    @Test @MainActor func burstsAndHeldDragsDoNotFlashTitlesOrLeakAnOldHover() {
        let clock = GraphClock(runs: false)
        let motion = GraphCloudMotion(clock: clock)
        let titles = motion.titles
        var camera = GraphDepthCamera(.cloud)
        motion.move(to: camera)
        titles.hover(7)
        clock.tick(at: 10)
        clock.tick(at: 10.1)
        titles.hover(8)
        clock.tick(at: 10.12)
        clock.tick(at: 10.25)
        #expect(titles.inspected == nil)
        clock.tick(at: 10.35)
        #expect(titles.inspected == 8)
        titles.hover(9)
        for t in [11.0, 11.1, 11.2, 11.3] {
            camera.zoom(by: 1.03)
            titles.deferredHover = .init(x: 14, y: 30)
            motion.steer(to: camera, aimedAt: 8)
            #expect(titles.aimed == 8 && titles.deferredHover == nil)
            // The binding reports the same pose back to the workspace.
            motion.show(camera, in: nil, animate: false)
            clock.tick(at: t)
            #expect(!titles.visible && titles.inspected == nil)
        }
        clock.tick(at: 11.46)
        #expect(!titles.visible)
        camera.drag(dx: 30, dy: 20, shift: false)
        motion.steer(to: camera, dragging: true)
        #expect(titles.aimed == nil)
        titles.hover(10)
        clock.tick(at: 20)
        #expect(!titles.visible && !clock.isRunning(titles))
        camera.drag(dx: 2, dy: 3, shift: true)
        motion.steer(to: camera, dragging: true)
        #expect(motion.camera == camera)
        #expect(motion.releaseDrag() == camera)
        #expect(motion.releaseDrag() == nil)
        motion.show(camera, in: nil, animate: false)
        #expect(!titles.visible)
        titles.deferredHover = .init(x: 28, y: 33)
        clock.tick(at: 20.01)
        clock.tick(at: 20.25)
        #expect(titles.visible && titles.inspected == nil && !clock.isRunning(titles))
        #expect(titles.deferredHover == .init(x: 28, y: 33))
        titles.hover(11)
        camera.drag(dx: -10, dy: 5, shift: false)
        motion.steer(to: camera, dragging: true)
        motion.move(to: .init(.map))
        #expect(motion.releaseDrag() == nil)
        clock.tick(at: 21)
        #expect(titles.deferredHover == nil)
        #expect(titles.visible && titles.inspected == nil && !clock.isRunning(titles))
    }
}

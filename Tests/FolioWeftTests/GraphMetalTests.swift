import Metal
import SwiftUI
import Testing
@testable import FolioWeft
@testable import FolioWeftCore

/// Compare the retained map with the complete stream of screen-space ink
/// through the same actual fragment shader, including transfers of hover.
@MainActor
struct GraphMetalTests {
    private let size = CGSize(width: 360, height: 240)

    private func graph() -> IndexedGraph {
        let nodes = (0..<320).map { i in
            IndexedNode(path: VaultPath(i == 2 ? "Source.pdf" : "Item \(i).md")!,
                        kind: i == 2 ? .source : .note, title: "Item \(i)", body: "",
                        documentID: nil, revision: "", reason: nil, quote: nil, capturedAt: nil,
                        isTextCapture: false, capturedWith: nil, source: nil, page: nil)
        }
        func link(_ from: Int, _ to: Int, _ kind: IndexedEdge.Kind = .ordinary) -> IndexedEdge {
            IndexedEdge(from: nodes[from].path, to: nodes[to].path, kind: kind, origin: .markdown,
                        page: kind == .citation ? 9 : nil, fragment: nil)
        }
        var edges = (3..<319).map { link($0 < 200 ? 0 : 1, $0) }
        edges += [link(0, 1), link(1, 0), link(0, 2, .citation), link(1, 2, .citation),
                  link(6, 250, .supports), link(8, 205, .contradicts)]
        for a in 20..<32 { for b in 40..<52 { edges.append(link(a, b)) } }
        return IndexedGraph(nodes: nodes, edges: edges)
    }

    enum Failure: Error { case incomplete }

    private func pixels(_ drawing: GraphDrawing, _ renderer: InkRenderer, _ pass: GraphMetalPass,
                        scale: Int) throws -> [UInt8] {
        try encode(drawing, renderer, pass, scale: scale)()
    }

    /// Keep a command pending while a second projection is encoded to catch
    /// any writes into buffers that still belong to an earlier drawing.
    private func encode(_ drawing: GraphDrawing, _ renderer: InkRenderer, _ pass: GraphMetalPass,
                        scale: Int) throws -> () throws -> [UInt8] {
        let width = Int(size.width) * scale, height = Int(size.height) * scale
        let image = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width,
                                                            height: height, mipmapped: false)
        image.usage = .renderTarget
        image.storageMode = .shared
        let texture = try #require(renderer.pipeline.device.makeTexture(descriptor: image))
        let commands = try #require(renderer.queue.makeCommandBuffer())
        let config = MTLRenderPassDescriptor()
        let color = config.colorAttachments[0]!
        color.texture = texture
        color.loadAction = .clear
        color.clearColor = MTLClearColorMake(0, 0, 0, 0)
        color.storeAction = .store
        let encoder = try #require(commands.makeRenderCommandEncoder(descriptor: config))
        let complete = pass.draw(drawing, on: SIMD4(Float(width), Float(height), Float(scale), Float(scale)),
                                 using: renderer, into: encoder)
        encoder.endEncoding()
        guard complete else { throw Failure.incomplete }
        return {
            commands.commit()
            commands.waitUntilCompleted()
            try #require(commands.status == .completed)
            var bytes = Array(repeating: UInt8(0), count: width * height * 4)
            texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            return bytes
        }
    }

    private func compare(_ direct: [GraphInk], _ retained: GraphDrawing, using renderer: InkRenderer,
                         pass: GraphMetalPass, scale: Int, step: Int) throws {
        let expected = try pixels(GraphDrawing(inks: direct), renderer, GraphMetalPass(), scale: scale)
        let actual = try pixels(retained, renderer, pass, scale: scale)
        #expect(expected.contains(where: { $0 > 128 }))
        // Float32 vs CGFloat projection can differ by one quantization step.
        var changed = 0, worst = 0
        for i in actual.indices where expected[i] != actual[i] {
            changed += 1
            worst = max(worst, abs(Int(expected[i]) - Int(actual[i])))
        }
        #expect(worst <= 2 && changed * 200 < actual.count, "Frame \(step) changed \(changed) channels, worst \(worst)")
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice()?.hasUnifiedMemory == true))
    func movingAndStaticProjectionsUseTheSameInkAndTheRightMesh() throws {
        let renderer = try #require(try InkRenderer())
        let pass = GraphMetalPass(), cache = GraphMeshCache()
        let scene = GraphScene(graph: graph(), anchor: nil)
        #expect(MemoryLayout<GraphMesh.Item>.stride == 48)
        #expect(MemoryLayout<GraphInk>.stride == 48)
        #expect(MemoryLayout<GraphDrawing.Sample>.stride == 20)
        var original: GraphMesh?
        for step in 0..<6 {
            let closeness: CGFloat = [1, 1, 1.8, 1, 1.3, 1][step]
            let camera = GraphCamera(offset: CGSize(width: step * 6, height: -step * 3), zoom: closeness)
            let viewport = scene.viewport(size: size, bounds: scene.bounds, camera: camera)
            var style = GraphAppearance()
            style.lineWidth = step.isMultiple(of: 2) ? 1 : 1.6
            if step == 5 { style.colorByHub = false }
            var environment = EnvironmentValues()
            environment.colorScheme = step < 3 ? .dark : .light
            var moved = scene.centers
            moved[1].x += CGFloat(step * 13)
            // Enter Cloud and come back on the very same mesh. Neither
            // projection nor marker shape can carry over from the last pass.
            let depths = step == 1 ? moved.indices.map { Float($0 % 12) * 0.06 } : []
            let frame = GraphFrame(scene: scene, centers: moved, viewport: viewport, appearance: style, active: nil,
                                   depth: depths)
            let colors = step == 4 ? GraphPalette(swatches: [.red], matches: scene.nodes.indices.map { $0 < 7 ? 0 : nil })
                                    : GraphPalette.empty
            let focus: Int? = [nil, 0, 1, 6, 2, nil][step]
            let old: Int? = [nil, nil, 0, 1, 6, 2][step]
            let direct = frame.ink(hovered: focus, strength: 0.6, previous: old, residual: 0.4,
                                   colors: colors, environment: environment)
            let retained = frame.drawing(hovered: focus, strength: 0.6, previous: old, residual: 0.4,
                                         colors: colors, environment: environment, cache: cache)
            let map = try #require(retained.map)
            if step == 0 { original = map.mesh }
            #expect(map.perspective == (step == 1))
            #expect((map.mesh === original) == (step < 3))
            try compare(direct, retained, using: renderer, pass: pass, scale: step.isMultiple(of: 2) ? 2 : 1, step: step)
        }
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice()?.hasUnifiedMemory == true))
    func refusingAnyBufferRejectsTheWholeFrameAndLeavesTheFullDrawingAvailable() async throws {
        let renderer = try #require(try InkRenderer())
        let stage = GraphStage(clock: GraphClock(runs: false))
        let request = GraphLayout.Request(graph: graph(), scope: .global, activeNotePath: nil, depth: 0)
        await stage.show(request, active: nil, appearance: .init(), animate: false)
        let picture = try #require(stage.picture)
        let scene = picture.scene
        let viewport = scene.viewport(size: size, bounds: scene.bounds, camera: .init())
        let frame = GraphFrame(scene: scene, centers: scene.centers, viewport: viewport, appearance: .init(),
                               active: nil, scan: GraphScan(picture: picture, hub: 0))
        let drawing = frame.drawing(hovered: 1, strength: 1, previous: nil, residual: 0,
                                    colors: .empty, environment: .init(), cache: GraphMeshCache())
        let map = try #require(drawing.map)
        try #require(!map.rings.isEmpty && !drawing.inks.isEmpty)
        // Connectivity, points, mask, radius boosts, highlighted links and rings.
        for refusal in 1...6 {
            var count = 0
            let pass = GraphMetalPass { device, bytes in
                count += 1
                guard count != refusal else { return nil }
                return device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
            }
            #expect(throws: Failure.incomplete) { try pixels(drawing, renderer, pass, scale: 1) }
        }
        let fallback = frame.ink(hovered: 1, colors: .empty, environment: .init())
        try compare(fallback, drawing, using: renderer, pass: GraphMetalPass(), scale: 1, step: 0)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice()?.hasUnifiedMemory == true))
    func scanWalkAndIncomingFilesReuseTheMapWithoutDuplicatingStrokes() async throws {
        let renderer = try #require(try InkRenderer())
        let pass = GraphMetalPass(), cache = GraphMeshCache()
        let stage = GraphStage(clock: GraphClock(runs: false))
        let request = GraphLayout.Request(graph: graph(), scope: .global, activeNotePath: nil, depth: 0)
        await stage.show(request, active: nil, appearance: .init(), animate: false)
        let picture = try #require(stage.picture)
        let scene = picture.scene
        let viewport = scene.viewport(size: size, bounds: scene.bounds, camera: .init())
        let scans = [GraphScan(picture: picture, hub: 0), GraphScan(picture: picture, hub: 0, comparing: 1),
                     GraphScan(picture: picture, hub: 20, comparing: 21), GraphScan(picture: picture, degree: .isolated)]
        #expect(scans[1].count == 1 && scans[2].count > 8)
        var walk = GraphTrail(picture.layout)
        walk.apply(.start(0), in: picture.layout)
        let alternate = try #require(scene.routes.first { !$0.isRepresentative })
        walk.apply(.follow(1, via: alternate.id), in: picture.layout)
        walk.apply(.follow(2), in: picture.layout)
        #expect(walk.edges.contains(alternate.id) && walk.tip == 2)
        let arriving = GraphGrowth(start: scene.nodes.indices.map { $0.isMultiple(of: 3) ? .zero : .one }, progress: 0.4)
        var original: GraphMesh?
        for step in 0..<7 {
            let scan = step < scans.count ? scans[step] : nil
            let frame = GraphFrame(scene: scene, centers: scene.centers, viewport: viewport, appearance: .init(),
                                   active: nil, growth: step == 5 ? arriving : .init(),
                                   trail: step == 4 ? walk : nil, scan: scan)
            let focus: Int? = [nil, 2, 40, 0, 0, nil, nil][step]
            let direct = frame.ink(hovered: focus, colors: .empty, environment: .init())
            let drawing = frame.drawing(hovered: focus, strength: 1, previous: nil, residual: 0,
                                        colors: .empty, environment: .init(), cache: cache)
            let map = try #require(drawing.map)
            if step == 0 { original = map.mesh }
            #expect(map.mesh === original)
            #expect(map.rings.count == (scan?.indices.count ?? 0))
            if step == 4 { #expect(drawing.inks.count >= 4) }
            try compare(direct, drawing, using: renderer, pass: pass, scale: step.isMultiple(of: 2) ? 2 : 1, step: step)
        }
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice()?.hasUnifiedMemory == true))
    func hoverReusesImmutablePointsAndLaterCommandsCannotOverwriteThem() throws {
        let renderer = try #require(try InkRenderer())
        let scene = GraphScene(graph: graph(), anchor: nil)
        let cache = GraphMeshCache()
        let viewport = scene.viewport(size: size, bounds: scene.bounds, camera: .init())
        var uploads = [Int]()
        let pass = GraphMetalPass { device, bytes in
            uploads.append(bytes.count)
            return device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
        }
        let length = scene.nodes.count * MemoryLayout<GraphDrawing.Sample>.stride
        func project(_ depth: Float) -> GraphFrame {
            GraphFrame(scene: scene, centers: scene.centers, viewport: viewport, appearance: .init(),
                       active: nil, depth: Array(repeating: depth, count: scene.nodes.count))
        }
        func draw(_ frame: GraphFrame, over id: Int?, fading old: Int? = nil) -> GraphDrawing {
            frame.drawing(hovered: id, strength: 0.7, previous: old, residual: 0.3,
                          colors: .empty, environment: .init(), cache: cache)
        }
        let frame = project(0)
        var old: Int?
        for (i, id) in [nil, 0, 1, nil, nil].enumerated() {
            let direct = frame.ink(hovered: id, strength: 0.7, previous: old, residual: 0.3,
                                   colors: .empty, environment: .init())
            let retained = draw(frame, over: id, fading: old)
            let layer = try #require(retained.map)
            #expect(layer.projection === frame.projection)
            try compare(direct, retained, using: renderer, pass: pass, scale: i.isMultiple(of: 2) ? 2 : 1, step: i)
            if i == 0 {
                #expect(uploads == [layer.mesh.items.count * MemoryLayout<GraphMesh.Item>.stride, length,
                                    frame.visible.count * MemoryLayout<UInt32>.stride])
            }
            old = id
        }
        #expect(uploads.filter { $0 == length }.count == 1)
        let original = draw(frame, over: 0)
        let changed = draw(project(0.55), over: 1)
        let first = try encode(original, renderer, pass, scale: 1)
        let second = try encode(changed, renderer, pass, scale: 1)
        #expect(uploads.filter { $0 == length }.count == 2)
        let a = try first(), b = try second()
        #expect(a != b)
        #expect(try a == pixels(original, renderer, GraphMetalPass(), scale: 1))
        #expect(try b == pixels(changed, renderer, GraphMetalPass(), scale: 1))
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice()?.hasUnifiedMemory == true))
    func cullingPreservesCrossingLinksAndTheEdgeOfALargeCloudMarker() throws {
        let renderer = try #require(try InkRenderer())
        let scene = GraphScene(graph: graph(), anchor: nil)
        let viewport = GraphViewport(size: size, bounds: CGRect(x: 0, y: 0, width: 1640, height: 1040),
                                     zoom: 1, offset: .zero)
        var centers = scene.nodes.indices.map { viewport.scenePoint(CGPoint(x: 100 + $0 % 19 * 10, y: 10 + $0 / 19 * 4)) }
        centers[0] = viewport.scenePoint(CGPoint(x: -29, y: 190))
        centers[6] = viewport.scenePoint(CGPoint(x: -85, y: 117))
        centers[250] = viewport.scenePoint(CGPoint(x: 450, y: 117))
        var depth = Array(repeating: Float(0), count: centers.count)
        depth[0] = 0.8
        depth[8] = GraphCloudLens.near
        var style = GraphAppearance()
        style.nodeSize = 2
        let frame = GraphFrame(scene: scene, centers: centers, viewport: viewport, appearance: style,
                               active: nil, depth: depth)
        #expect(frame.markerPoints[0].radius == 30)
        #expect(frame.markerPoints[8].presence == 0)
        for id in [6, 250] {
            #expect(frame.markerPoints[id].opacity == 0)
            #expect(frame.markerPoints[id].presence > 0)
        }
        let direct = frame.ink(hovered: nil, colors: .empty, environment: .init())
        let map = frame.drawing(hovered: nil, strength: 1, previous: nil, residual: 0,
                                colors: .empty, environment: .init(), cache: GraphMeshCache())
        try #require(map.map != nil)
        try compare(direct, map, using: renderer, pass: GraphMetalPass(), scale: 2, step: 0)
        let bytes = try pixels(map, renderer, GraphMetalPass(), scale: 1)
        #expect(bytes[(117 * Int(size.width) + 180) * 4 + 3] > 0)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice()?.hasUnifiedMemory == true))
    func cloudForegroundCoversLaterFilesEvenInADenseCluster() throws {
        let renderer = try #require(try InkRenderer())
        let scene = GraphScene(graph: graph(), anchor: nil)
        let viewport = scene.viewport(size: size, bounds: scene.bounds, camera: .init())
        let center = viewport.scenePoint(CGPoint(x: size.width / 2, y: size.height / 2))
        let colors = GraphPalette(swatches: [.red, .blue], matches: scene.nodes.indices.map { $0 == 3 ? 0 : 1 })
        let cache = GraphMeshCache(), pass = GraphMetalPass()
        for z: Float in [0.93, GraphCloudLens.near] {
            var depth = Array(repeating: Float(0.55), count: scene.nodes.count)
            depth[3] = z
            let frame = GraphFrame(scene: scene, centers: .init(repeating: center, count: depth.count),
                                   viewport: viewport, appearance: .init(), active: nil, depth: depth)
            let drawing = frame.drawing(hovered: nil, strength: 1, previous: nil, residual: 0,
                                        colors: colors, environment: .init(), cache: cache)
            try #require(drawing.map != nil)
            let image = try pixels(drawing, renderer, pass, scale: 2)
            let pixel = (Int(size.height) * 2 * Int(size.width) + Int(size.width)) * 4
            let blue = image[pixel], red = image[pixel + 2]
            #expect(z < GraphCloudLens.near ? red > blue : blue > red)
        }
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice()?.hasUnifiedMemory == true))
    func projectedCloudAndTheCanvasFallbackUseTheSameDensityAndFocus() throws {
        let renderer = try #require(try InkRenderer())
        var uploads = 0
        let pass = GraphMetalPass { device, bytes in
            uploads += 1
            return device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
        }
        let cache = GraphMeshCache()
        let scene = GraphScene(graph: graph(), anchor: nil)
        let viewport = GraphViewport(size: size, bounds: CGRect(x: -800, y: -600, width: 1600, height: 1200),
                                     zoom: 0.3, offset: .zero)
        let centers = scene.nodes.indices.map { CGPoint(x: $0 % 20 * 28, y: $0 / 20 * 25) }
        let depth = scene.nodes.indices.map { Float($0 % 21) / 10 - 1 }
        for (i, focus) in [nil, 0, 0, 1].enumerated() {
            var moved = centers
            if i == 2 { moved[0].x += 50 }
            let frame = GraphFrame(scene: scene, centers: moved, viewport: viewport, appearance: .init(),
                                   active: nil, depth: depth, focus: focus)
            #expect(frame.markerOpacity(4) < 1)
            #expect(frame.markerOpacity(18) == 1)
            #expect(frame.markerOpacity(2) == 1)
            let direct = frame.ink(hovered: focus, colors: .empty, environment: .init())
            let retained = frame.drawing(hovered: focus, strength: 1, previous: nil, residual: 0,
                                         colors: .empty, environment: .init(), cache: cache)
            try #require(retained.map != nil)
            uploads = 0
            try compare(direct, retained, using: renderer, pass: pass, scale: 2, step: i)
            // Same hub, different projection. Only points, depth order and
            // the newly clipped highlighted strokes should be uploaded.
            if i == 2 {
                #expect(!retained.inks.isEmpty)
                #expect(uploads == 3)
            }
        }
    }
}

extension GraphMetalTests {
    @Test(.enabled(if: MTLCreateSystemDefaultDevice()?.hasUnifiedMemory == true))
    func isolatedCloudUsesOriginalFileColorsAndOnlyItsOwnEndpoints() throws {
        let renderer = try #require(try InkRenderer())
        let pass = GraphMetalPass(), cache = GraphMeshCache()
        let layout = GraphLayout(.init(graph: graph(), scope: .global, activeNotePath: nil, depth: 2)!)
        let map = GraphDepthMap(layout: layout, centers: layout.scene.centers)
        let links = GraphDepthLinks(map: map, anchor: 0)
        let slice = GraphDepthSlice(map: map, links: links, query: .init(content: .overview), capacity: 6)
        let cloud = try #require(slice.cloud)
        var full: GraphMesh?
        let scopes: [GraphCloudScope?] = [nil, .cluster(0), .direct(1), .direct(6), nil]
        for (i, scope) in scopes.enumerated() {
            let group = scope.map { GraphCloudSubset($0, cloud: cloud, scene: map.scene) }
            let ids = group?.files ?? Array(map.scene.nodes.indices)
            try #require(!ids.isEmpty)
            let colors = GraphPalette(swatches: [.red], matches: map.scene.nodes.indices.map { $0 == 250 ? 0 : nil })
            var camera = GraphDepthCamera(.cloud)
            camera.drag(dx: CGFloat(i * 42), dy: -23, shift: false)
            camera = cloud.framing(ids, from: camera, size: size, radius: map.radius)
            let projection = GraphDepthFrame(map: map, slice: slice, camera: camera, size: size,
                                              appearance: .init(), selected: 0, subset: group)
            let frame = try #require(projection.overview)
            for hover: Int? in [nil, scope?.origin ?? 0, ids.last] {
                let direct = frame.ink(hovered: hover, colors: colors, environment: .init())
                let retained = frame.drawing(hovered: hover, strength: 1, previous: nil, residual: 0,
                                             colors: colors, environment: .init(), cache: cache)
                let layer = try #require(retained.map)
                if full == nil { full = layer.mesh }
                #expect((layer.mesh === full) == (scope == nil))
                #expect(layer.projection.points.count == ids.count)
                #expect(layer.mesh.items.count == layer.mesh.lineCount + ids.count)
                #expect(layer.mesh.items.allSatisfy { $0.nodes.max() < UInt32(ids.count) })
                #expect(layer.emphasis.boost.count == (hover == nil ? 0 : ids.count))
                try compare(direct, retained, using: renderer, pass: pass, scale: 2, step: i)
            }
        }
    }
}

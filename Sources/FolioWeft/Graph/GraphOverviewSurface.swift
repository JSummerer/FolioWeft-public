import MetalKit
import SwiftUI

/// One screen-space primitive. Keep these three vectors in sync with Ink in the shader.
struct GraphInk: Sendable {
    var ends: SIMD4<Float>  // x1, y1, x2, y2 in points. Markers use only x1, y1.
    var rgba: SIMD4<Float>  // Unpremultiplied sRGB.
    var style: SIMD4<Float> // Shape (line, circle, diamond, ring or sphere), width or radius, dash on / ring thickness, dash off.

    var color: Color {
        Color(.sRGB, red: Double(rgba.x), green: Double(rgba.y), blue: Double(rgba.z), opacity: Double(rgba.w))
    }
}

/// Use the same light direction for the Cloud focus, the native fallback
/// and Metal's per-pixel sphere normals. Preserve the underlying file hue.
enum GraphSphere {
    static func fill(_ shape: Path, center: CGPoint, radius: CGFloat, tint: Color, in context: GraphicsContext) {
        let start = CGPoint(x: center.x - radius * 0.32, y: center.y - radius * 0.4)
        context.fill(shape, with: .color(tint))
        let gradient = Gradient(stops: [
            .init(color: .white.opacity(0.65), location: 0),
            .init(color: .white.opacity(0.12), location: 0.32),
            .init(color: .clear, location: 0.52),
            .init(color: .black.opacity(0.42), location: 1)
        ])
        context.fill(shape, with: .radialGradient(gradient, center: start, startRadius: 0, endRadius: 1.42 * radius))
    }
}

struct GraphOverviewSurface: View {
    let frame: GraphFrame
    let colors: GraphPalette
    // 2D can cross-fade two files. Cloud supplies a single stable file
    // index directly with its projection, even while titles are hidden.
    var highlight: GraphHighlight? = nil
    var focus: Int? = nil
    let cache: GraphMeshCache
    var steering = false
    var timing: GraphFrameTiming? = nil
    @Environment(\.self) private var environment
    @State private var renderer = GraphOverviewSurface.ready
    @State private var failed = false

    // Compile while the large graph is laid out. A returning surface can draw
    // directly with Metal. A buffer failure stays local to the affected view.
    private static var ready: InkRenderer?

    static func prepare() async {
        guard ready == nil else { return }
        ready = await InkRenderer.prepared.value
    }

    var body: some View {
        // A hover fade only needs new ink. Reading its strength here keeps
        // the geometry, hit areas and placement outside this update.
        let drawing = frame.drawing(hovered: highlight?.path.flatMap(frame.scene.index) ?? focus,
                                    strength: highlight?.strength ?? 1, previous: highlight?.previous.flatMap(frame.scene.index),
                                    residual: highlight?.residual ?? 0, colors: colors, environment: environment,
                                    cache: renderer == nil ? nil : cache)
        Group {
            if let renderer {
                MetalSurface(renderer: renderer, drawing: drawing, steering: steering, timing: timing) {
                    failed = true
                    self.renderer = nil
                }
            } else {
                Canvas(rendersAsynchronously: true) { [ink = drawing.inks] context, _ in
                    Self.drawFallback(ink, in: context)
                }
                .task {
                    guard !failed else { return }
                    await Self.prepare()
                    if !Task.isCancelled { renderer = Self.ready }
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    // Keep adjacent styles together, but bound the cost of intersecting strokes.
    private nonisolated static func drawFallback(_ ink: [GraphInk], in context: GraphicsContext) {
        var index = 0
        while index < ink.count {
            let first = ink[index]
            let color = first.color
            let style = first.style
            let sphere = style.x == 4 && style.y >= 2.5
            let limit = min(ink.count, index + (sphere ? 1 : 32))
            var path = Path()
            repeat {
                let ends = ink[index].ends
                let x = CGFloat(ends.x), y = CGFloat(ends.y), radius = CGFloat(style.y)
                switch style.x {
                case 0:
                    path.move(to: CGPoint(x: x, y: y))
                    path.addLine(to: CGPoint(x: CGFloat(ends.z), y: CGFloat(ends.w)))
                case 1, 3, 4:
                    path.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
                default:
                    path.move(to: CGPoint(x: x, y: y - radius))
                    path.addLine(to: CGPoint(x: x + radius, y: y))
                    path.addLine(to: CGPoint(x: x, y: y + radius))
                    path.addLine(to: CGPoint(x: x - radius, y: y))
                    path.closeSubpath()
                }
                index += 1
            } while index < limit && ink[index].rgba == first.rgba && ink[index].style == style
            if style.x == 0 {
                let dash = style.z > 0 ? [CGFloat(style.z), CGFloat(style.w)] : []
                context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: CGFloat(style.y), lineCap: .round, dash: dash))
            } else if style.x == 3 {
                context.stroke(path, with: .color(color), lineWidth: CGFloat(style.z))
            } else if sphere {
                var shade = context
                shade.opacity = Double(first.rgba.w)
                let center = CGPoint(x: CGFloat(first.ends.x), y: CGFloat(first.ends.y))
                var solid = first
                solid.rgba.w = 1
                GraphSphere.fill(path, center: center, radius: CGFloat(style.y), tint: solid.color, in: shade)
            } else {
                context.fill(path, with: .color(color))
            }
        }
    }
}

private struct MetalSurface: NSViewRepresentable {
    let renderer: InkRenderer
    let drawing: GraphDrawing
    let steering: Bool
    let timing: GraphFrameTiming?
    let fallback: @MainActor () -> Void

    func makeNSView(context: Context) -> InkView {
        let view = InkView(frame: .zero, device: renderer.pipeline.device)
        view.renderer = renderer
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.layer?.isOpaque = false
        view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        return view
    }

    func updateNSView(_ view: InkView, context: Context) {
        view.drawing = drawing
        view.timing = timing
        view.fallback = fallback
        // Roaming already runs from this window's display link. Issue
        // that frame without waiting for a second AppKit invalidation.
        let direct = steering && !view.bounds.isEmpty && !view.inLiveResize
            && view.window?.occlusionState.contains(.visible) == true
        if view.presentsWithTransaction != direct {
            view.enableSetNeedsDisplay = !direct
            view.presentsWithTransaction = direct
        }
        if direct { view.draw() }
        else { view.needsDisplay = true }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: InkView, context: Context) -> CGSize? {
        let size = proposal.replacingUnspecifiedDimensions()
        return size.width.isFinite && size.height.isFinite ? size : nil
    }
}

private final class InkView: MTKView {
    var renderer: InkRenderer?
    var drawing = GraphDrawing(inks: [])
    var timing: GraphFrameTiming?
    var fallback: (@MainActor () -> Void)?
    private let pass = GraphMetalPass()
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let drawingStart = GraphFrameTiming.now
        guard !bounds.isEmpty, let renderer,
              let pass = currentRenderPassDescriptor, let drawable = currentDrawable else { return }
        let acquired = GraphFrameTiming.now
        guard let command = renderer.queue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return useCanvas() }
        let width = Float(drawable.texture.width), height = Float(drawable.texture.height)
        let screen = SIMD4(width, height, width / Float(bounds.width), height / Float(bounds.height))
        let complete = self.pass.draw(drawing, on: screen, using: renderer, into: encoder)
        encoder.endEncoding()
        guard complete else { return useCanvas() }
        command.addCompletedHandler { [weak self] buffer in
            if buffer.status == .error {
                Task { @MainActor in self?.useCanvas() }
            }
        }
        timing?.observe(command, drawable: drawable, drawing: drawingStart, acquired: acquired)
        if presentsWithTransaction {
            // Queue the drawable in the same transaction as the markers.
            // Wait only for scheduling. The GPU executes asynchronously.
            command.commit()
            command.waitUntilScheduled()
            drawable.present()
        } else {
            command.present(drawable)
            command.commit()
        }
    }

    // Keep the last complete frame on screen while SwiftUI prepares Canvas.
    // Do not change view state during a drawing callback or retry every frame.
    private func useCanvas() {
        guard let fallback else { return }
        self.fallback = nil
        Task { @MainActor in fallback() }
    }
}

/// Mutable resources belong to one view. The command keeps each immutable
/// upload alive through presentation, even while the next scene is prepared.
@MainActor
final class GraphMetalPass {
    private var mesh: GraphMesh?
    private var items: MTLBuffer?
    private var markers: (projection: GraphDrawing.Projection, buffer: MTLBuffer, order: MTLBuffer?)?
    private var emphasis: (source: GraphDrawing.Emphasis, lifted: MTLBuffer?, boost: MTLBuffer?)?
    typealias Allocate = (MTLDevice, UnsafeRawBufferPointer) -> MTLBuffer?
    private let allocate: Allocate

    init(allocate: @escaping Allocate = { device, bytes in
        guard bytes.count <= device.maxBufferLength, let base = bytes.baseAddress else { return nil }
        return device.makeBuffer(bytes: base, length: bytes.count, options: .storageModeShared)
    }) {
        self.allocate = allocate
    }

    func draw(_ drawing: GraphDrawing, on screen: SIMD4<Float>, using renderer: InkRenderer,
              into encoder: MTLRenderCommandEncoder) -> Bool {
        func upload<T>(_ values: [T]) -> MTLBuffer? {
            guard !values.isEmpty else { return nil }
            return values.withUnsafeBytes { allocate(renderer.pipeline.device, $0) }
        }
        func bindOverlay(_ buffer: MTLBuffer?, at slot: Int) {
            if let buffer {
                encoder.setVertexBuffer(buffer, offset: 0, index: slot)
            } else {
                // Both optional shader arguments must be bound. The uniform
                // flags keep the shader from indexing this placeholder.
                var zero: UInt32 = 0
                encoder.setVertexBytes(&zero, length: MemoryLayout.size(ofValue: zero), index: slot)
            }
        }
        func issue(_ buffer: MTLBuffer, start: Int = 0, count: Int) {
            guard count > 0 else { return }
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count,
                                   baseInstance: start)
        }
        var screen = screen
        encoder.setVertexBytes(&screen, length: MemoryLayout.size(ofValue: screen), index: 1)
        if let layer = drawing.map {
            if layer.mesh !== mesh || items == nil {
                mesh = layer.mesh
                items = upload(layer.mesh.items)
            }
            if markers?.projection !== layer.projection {
                guard let buffer = upload(layer.projection.points) else { return false }
                let order = upload(layer.projection.order)
                guard order != nil || layer.projection.order.isEmpty else { return false }
                markers = (layer.projection, buffer, order)
            }
            if emphasis?.source !== layer.emphasis {
                let lifted = upload(layer.emphasis.lifted), boost = upload(layer.emphasis.boost)
                guard lifted != nil || layer.emphasis.lifted.isEmpty,
                      boost != nil || layer.emphasis.boost.isEmpty else { return false }
                emphasis = (layer.emphasis, lifted, boost)
            }
            guard let items, let markers, let emphasis else { return false }
            bindOverlay(emphasis.lifted, at: 4)
            bindOverlay(emphasis.boost, at: 6)
            var weights = layer.weights
            var options = SIMD4<UInt32>(layer.perspective ? 1 : 0, emphasis.lifted == nil ? 0 : 1,
                                        emphasis.boost == nil ? 0 : 1, UInt32(layer.mesh.lineCount))
            encoder.setVertexBytes(&options, length: MemoryLayout.size(ofValue: options), index: 5)
            encoder.setRenderPipelineState(renderer.map)
            encoder.setVertexBuffer(markers.buffer, offset: 0, index: 2)
            // The order argument is unused for lines and flat views.
            encoder.setVertexBuffer(markers.order ?? markers.buffer, offset: 0, index: 7)
            encoder.setVertexBytes(&weights, length: MemoryLayout.size(ofValue: weights), index: 3)
            issue(items, count: layer.mesh.lineCount)
        }
        if !drawing.inks.isEmpty {
            guard let ink = upload(drawing.inks) else { return false }
            encoder.setRenderPipelineState(renderer.pipeline)
            issue(ink, count: drawing.inks.count)
        }
        if let layer = drawing.map, let items {
            encoder.setRenderPipelineState(renderer.map)
            let count = layer.perspective ? layer.projection.order.count : layer.projection.points.count
            issue(items, start: layer.mesh.lineCount, count: count)
            if !layer.rings.isEmpty {
                guard let borders = upload(layer.rings) else { return false }
                encoder.setRenderPipelineState(renderer.pipeline)
                issue(borders, count: layer.rings.count)
            }
        }
        return true
    }
}

struct InkRenderer: Sendable {
    // Compile once off the UI thread. Canvas can draw while this is pending or if Metal is unavailable.
    static let prepared = Task.detached(priority: .userInitiated) { try? InkRenderer() }
    let pipeline: MTLRenderPipelineState
    let map: MTLRenderPipelineState
    let queue: MTLCommandQueue

    init?() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "project")
        descriptor.fragmentFunction = library.makeFunction(name: "shade")
        let target = descriptor.colorAttachments[0]!
        target.pixelFormat = .bgra8Unorm
        target.isBlendingEnabled = true
        target.sourceRGBBlendFactor = .sourceAlpha
        target.destinationRGBBlendFactor = .oneMinusSourceAlpha
        target.sourceAlphaBlendFactor = .one
        target.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        descriptor.vertexFunction = library.makeFunction(name: "projectMap")
        map = try device.makeRenderPipelineState(descriptor: descriptor)
        self.pipeline = pipeline
        self.queue = queue
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Ink { float4 ends, rgba, style; };
    struct Vertex {
        float4 position [[position]];
        float2 local;
        float4 rgba [[flat]];
        float4 style [[flat]];
        float span [[flat]];
    };

    // Fit a quad to the stroke direction, including one pixel for antialiasing.
    Vertex projectInk(uint id, Ink item, float4 screen) {
        bool line = item.style.x == 0;
        float4 style = item.style * float4(1, screen.z, screen.z, screen.z);
        float2 delta = line ? (item.ends.zw - item.ends.xy) * screen.zw : float2(0);
        float span = length(delta);
        float2 axis = span > 0 ? delta / span : float2(1, 0);
        float2 halfSize = line ? float2(span + style.y, style.y) * 0.5 : float2(style.y);
        float2 corner = float2(id & 1, id >> 1) * 2 - 1;
        float2 local = (halfSize + 1 + (style.x == 3 ? style.z * 0.5 : 0)) * corner + float2(span * 0.5, 0);
        float2 pixel = item.ends.xy * screen.zw + local.x * axis + local.y * float2(-axis.y, axis.x);
        float2 clip = (pixel / screen.xy * 2 - 1) * float2(1, -1);
        return {float4(clip, 0, 1), local, item.rgba, style, span};
    }

    vertex Vertex project(uint id [[vertex_id]], uint instance [[instance_id]],
                          device const Ink *ink [[buffer(0)]], constant float4 &screen [[buffer(1)]]) {
        return projectInk(id, ink[instance], screen);
    }

    struct Item { uint2 nodes; float fan, degree; float4 rgba, style; };
    struct Sample { float x, y, radius, presence, opacity; };
    // Collapse all four vertices beyond the clip plane. Alpha zero alone
    // can still rasterize a line spanning the entire pane near the camera.
    Vertex omitted() {
        return {float4(2, 2, 0, 1), float2(0), float4(0), float4(0), 0};
    }
    vertex Vertex projectMap(uint id [[vertex_id]], uint instance [[instance_id]],
                             device const Item *items [[buffer(0)]], constant float4 &screen [[buffer(1)]],
                             device const Sample *points [[buffer(2)]], constant float4 &weights [[buffer(3)]],
                             device const uint *lifted [[buffer(4)]], constant uint4 &options [[buffer(5)]],
                             device const float *boost [[buffer(6)]], device const uint *order [[buffer(7)]]) {
        uint slot = instance;
        if (options.x && instance >= options.w) slot = options.w + order[instance - options.w];
        Item item = items[slot];
        Sample first = points[item.nodes.x];
        if (first.presence <= 0) return omitted();
        float2 a(first.x, first.y);
        if (item.style.x > 0) {
            if (first.opacity <= 0) return omitted();
            item.rgba.w *= first.presence * first.opacity;
            float shape = options.x && item.style.x == 1 ? 4.0f : item.style.x;
            float radius = first.radius;
            if (options.z) radius += clamp(4.0f - radius, 0.0f, 1.7f) * boost[item.nodes.x];
            Ink glyph = {float4(a, 0, 0), item.rgba, float4(shape, radius, 0, 0)};
            return projectInk(id, glyph, screen);
        }
        // The same attenuation as GraphPaint.stroke. Lifted lines get one
        // replacement above their peers, never a second translucent copy.
        if (options.y && (lifted[instance >> 5] & (1u << (instance & 31)))) return omitted();
        Sample other = points[item.nodes.y];
        if (other.presence <= 0) return omitted();
        float2 b(other.x, other.y);
        // Keep crossing links, even if neither endpoint is on screen.
        float margin = 2.0f + item.style.y * weights.x * 0.5f;
        if (any(max(a, b) < -margin) || any(min(a, b) > screen.xy / screen.zw + margin)) return omitted();
        float2 delta = abs(a - b);
        float distance = max(delta.x, delta.y);
        float alpha = weights.y * clamp(78 / max(distance, 1.0f), 0.36f, 1.0f);
        if (item.style.x == -1) alpha = max(alpha, 0.42f * weights.w);
        if (item.style.x == -2) alpha = 0.78f;
        if (item.fan > 0) alpha *= clamp(distance * 3 / item.fan, 0.10f, 1.0f);
        if (item.degree > 0) alpha *= clamp(weights.z / item.degree, 0.16f, 1.0f);
        if (item.style.x == -1) alpha = max(alpha, 0.28f * min(1.0f, 200 / max(1.0f, item.fan)));
        if (item.style.x == -3) alpha = max(alpha, 0.125f * min(1.0f, 140 / max(1.0f, item.fan)));
        item.rgba.w *= alpha * min(first.presence, other.presence);
        Ink line = {float4(a, b), item.rgba, float4(0, item.style.y * weights.x, item.style.zw)};
        return projectInk(id, line, screen);
    }

    fragment float4 shade(Vertex in [[stage_in]]) {
        float2 p = in.local;
        float size = in.style.y;
        float coverage;
        if (in.style.x == 0) {
            float end = max(-p.x, p.x - in.span);
            if (in.style.z > 0) {
                float period = in.style.z + in.style.w;
                float phase = fract((p.x + in.style.w * 0.5) / period);
                end = max(end, abs(phase - 0.5) * period - in.style.z * 0.5);
            }
            float distance = length(float2(max(0.0f, end), p.y));
            coverage = saturate(min(size, (size + 1) * 0.5 - distance));
        } else if (in.style.x == 3) {
            coverage = saturate((in.style.z + 1) * 0.5 - abs(length(p) - size));
        } else {
            float distance = in.style.x == 2 ? (abs(p.x) + abs(p.y) - size) * 0.707107 : length(p) - size;
            coverage = saturate(0.5 - distance);
        }
        float3 rgb = in.rgba.rgb;
        if (in.style.x == 4 && size > 1.8f) {
            float2 q = p / size;
            float3 n = float3(q, sqrt(saturate(1 - dot(q, q))));
            float light = saturate(dot(n, float3(-0.36f, -0.46f, 0.81f)));
            float3 ball = rgb * (0.53f + 0.53f * light);
            ball += (1.0f - ball) * 0.62f * pow(light, 12.0f);
            rgb = mix(rgb, ball, smoothstep(1.8f, 5.0f, size));
        }
        return float4(rgb, in.rgba.a * coverage);
    }
    """
}

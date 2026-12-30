import Foundation

struct GraphCamera: Equatable {
    static let minimumZoom: CGFloat = 0.55

    var offset = CGSize.zero
    var zoom: CGFloat = 1

    mutating func center(on point: CGPoint, in viewport: GraphViewport, maximum: CGFloat) {
        let fit = viewport.scale / zoom
        zoom = min(maximum, max(zoom, 0.85 / fit))
        offset = viewport.centering(point, at: fit * zoom)
    }

    /// A manual request. Frame the whole walk with room for its labels,
    /// without flying past reading scale when two nodes almost coincide.
    mutating func frame(_ points: [CGPoint], in viewport: GraphViewport, maximum: CGFloat) {
        guard let first = points.first else { return }
        let area = points.dropFirst().reduce(CGRect(origin: first, size: .zero)) {
            $0.union(CGRect(origin: $1, size: .zero))
        }
        let fit = viewport.scale / zoom
        let availableX = max(1, viewport.size.width - min(240, viewport.size.width * 0.4))
        let availableY = max(1, viewport.size.height - 132)
        let x = availableX / max(1, area.width * viewport.horizontalRatio)
        let y = availableY / max(1, area.height)
        let scale = min(x, y, max(0.95, viewport.scale))
        zoom = min(maximum, max(Self.minimumZoom, scale / fit))
        offset = viewport.centering(CGPoint(x: area.midX, y: area.midY), at: fit * zoom)
    }

    /// Find may finish while the layout is moving or the user is resizing a pane.
    /// Follow only a centered result. A deliberate pan takes precedence.
    mutating func followMatch(from old: CGSize?, to new: CGSize?) {
        guard let old, let new, abs(old.width - offset.width) < 0.5,
              abs(old.height - offset.height) < 0.5 else { return }
        offset = new
    }

    func zoom(with factor: CGFloat, maximum: CGFloat, minimum: CGFloat = Self.minimumZoom) -> CGFloat {
        min(max(zoom * factor, minimum), maximum)
    }

    mutating func zoom(by factor: CGFloat, maximum: CGFloat, about pivot: CGSize = .zero,
                       minimum: CGFloat = Self.minimumZoom) {
        // The pivot is relative to the pane's center. Keep the point under a pinch stationary.
        let next = zoom(with: factor, maximum: maximum, minimum: minimum)
        let ratio = next / zoom
        offset = CGSize(width: pivot.width + (offset.width - pivot.width) * ratio,
                        height: pivot.height + (offset.height - pivot.height) * ratio)
        zoom = next
    }
}

/// The fitted zoom is relative to the graph pane, so the same scene can be embedded in a split.
struct GraphViewport: Equatable {
    let zoom: CGFloat
    let scale: CGFloat
    let horizontalRatio: CGFloat
    var horizontalScale: CGFloat { scale * horizontalRatio }
    let markerScale: CGFloat
    var arrowLength: CGFloat { min(max(6 * scale, 4), 9) }
    let viewCenter: CGPoint
    let sceneCenter: CGPoint
    let size: CGSize

    init(size: CGSize, bounds: CGRect, zoom: CGFloat, offset: CGSize, spreadsAcrossPane: Bool = false) {
        self.size = size
        self.zoom = zoom
        let inset: CGFloat = 16
        let horizontalFit = max(1, size.width - 2 * inset) / max(1, bounds.width)
        let verticalFit = max(1, size.height - 2 * inset) / max(1, bounds.height)
        scale = min(1.2, horizontalFit, verticalFit) * zoom
        // Use some spare width for spacing in a large global map. This factor
        // is constant through zoom and pan. The glyphs themselves stay round.
        let spare = max(0, horizontalFit / verticalFit - 1)
        horizontalRatio = spreadsAcrossPane ? 1 + min(0.52, spare * 0.7) : 1
        // Grow gently at fit. At extreme zoom-out shrink with the spacing
        // so tightly linked groups do not merge into solid discs.
        markerScale = min(2, max(scale, 0.78 * min(sqrt(scale), 3.1 * scale)))
        viewCenter = CGPoint(x: size.width / 2 + offset.width, y: size.height / 2 + offset.height)
        sceneCenter = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    func point(_ point: CGPoint) -> CGPoint {
        CGPoint(x: viewCenter.x + (point.x - sceneCenter.x) * horizontalScale,
                y: viewCenter.y + (point.y - sceneCenter.y) * scale)
    }

    /// The scene coordinate at a point in the pane.
    func scenePoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: sceneCenter.x + (point.x - viewCenter.x) / horizontalScale,
                y: sceneCenter.y + (point.y - viewCenter.y) / scale)
    }

    func centering(_ point: CGPoint, at scale: CGFloat) -> CGSize {
        CGSize(width: (sceneCenter.x - point.x) * scale * horizontalRatio,
               height: (sceneCenter.y - point.y) * scale)
    }
}

extension GraphScene {
    func viewport(size: CGSize, bounds: CGRect, camera: GraphCamera) -> GraphViewport {
        GraphViewport(size: size, bounds: bounds, zoom: camera.zoom, offset: camera.offset,
                      spreadsAcrossPane: usesOverviewLayout && anchorIndex == nil)
    }
}

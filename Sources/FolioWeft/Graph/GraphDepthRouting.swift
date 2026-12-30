import SwiftUI

/// Join adjacent levels in the clear strip between them. The vertical
/// parts pass through the gaps between staggered names, so a stem never
/// appears to start at a different folder in the row in front.
struct GraphDepthRouting {
    let boxes: [Int: CGRect]
    private var bands = [Int: CGRect]()

    init(boxes: [Int: CGRect], levels: [Int]) {
        self.boxes = boxes
        for (id, box) in boxes {
            let level = levels[id]
            bands[level] = bands[level, default: .null].union(box)
        }
    }

    struct Stem {
        let start: CGPoint
        let depart: CGPoint
        let arrive: CGPoint
        let end: CGPoint

        func point(_ t: CGFloat) -> CGPoint {
            let u = 1 - t
            let middle = (depart.y + arrive.y) / 2
            let x = depart.x + (arrive.x - depart.x) * t * t * (3 - 2 * t)
            let y = u * u * u * depart.y + 3 * t * u * middle + t * t * t * arrive.y
            return CGPoint(x: x, y: y)
        }

        var path: Path {
            let middle = (depart.y + arrive.y) / 2
            var path = Path()
            path.move(to: start)
            path.addLine(to: depart)
            path.addCurve(to: arrive, control1: CGPoint(x: depart.x, y: middle),
                          control2: CGPoint(x: arrive.x, y: middle))
            path.addLine(to: end)
            return path
        }
    }

    func stem(from a: CGPoint, to b: CGPoint, level: Int) -> Stem {
        let high = bands[level - 1]?.maxY ?? a.y
        let low = bands[level]?.minY ?? b.y
        let middle = (high + low) / 2
        let first = max(a.y, min(high - 4, middle - 15))
        let last = min(b.y, max(low + 4, middle + 15))
        guard first < last else { return Stem(start: a, depart: a, arrive: b, end: b) }
        return Stem(start: a, depart: CGPoint(x: a.x, y: first), arrive: CGPoint(x: b.x, y: last), end: b)
    }

    struct Arc {
        let start: CGPoint
        let control: CGPoint
        let end: CGPoint

        func point(_ t: CGFloat) -> CGPoint {
            let u = 1 - t
            return CGPoint(x: u * u * start.x + 2 * t * u * control.x + t * t * end.x,
                           y: u * u * start.y + 2 * t * u * control.y + t * t * end.y)
        }
    }

    /// A shallow curve can fit the gap between staggered rows where both
    /// a straight line and a wide arc would run behind other filenames.
    /// If rotation closes every gap, minimize the length hidden by cards.
    func arc(from: Int, to: Int, a: CGPoint, b: CGPoint, bend: CGFloat, sameShelf: Bool) -> Arc {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = max(1, hypot(dx, dy))
        let base = sameShelf ? min(110, max(63, len * 0.36)) : min(74, len * 0.25)
        let bow = base + min(34, max(-34, bend))
        func curve(_ distance: CGFloat) -> Arc {
            let mid = CGPoint(x: (a.x + b.x) / 2 + dy / len * distance, y: (a.y + b.y) / 2 - dx / len * distance)
            return Arc(start: a, control: mid, end: b)
        }
        let initial = curve(bow)
        guard !boxes.isEmpty else { return initial }
        let obstacles = boxes.compactMap { id, rect in
            id == from || id == to ? nil : rect.insetBy(dx: -3, dy: -3)
        }
        guard !obstacles.isEmpty else { return initial }
        let samples = Int(min(96, max(16, ceil(len / 7))))
        var best = initial, least = samples
        for factor: CGFloat in [1, -1, 0.125, -0.125, 0, 0.4, -0.4, 1.65, -1.65, 2.4, -2.4] {
            let candidate = curve(bow * factor)
            var covered = 0
            for sample in 1..<samples {
                let p = candidate.point(CGFloat(sample) / CGFloat(samples))
                if obstacles.contains(where: { $0.contains(p) }) { covered += 1 }
                if covered >= least { break }
            }
            if covered == 0 { return candidate }
            if covered < least { best = candidate; least = covered }
        }
        return best
    }
}

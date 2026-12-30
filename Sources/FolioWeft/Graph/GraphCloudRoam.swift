import Foundation
import simd

/// One excursion is driven by display time, independent of keyboard repeat.
/// No pose, key state or velocity is stored in the vault.
struct GraphCloudRoam {
    typealias Point = GraphCloud.Point

    enum Key: String {
        case forward = "w", back = "s", left = "a", right = "d", down = "q", up = "e"
    }

    private var held = [UInt16: Key]()
    private var velocity = Point.zero
    private var pace: Float?
    private var last: TimeInterval?
    var fast = false

    var active: Bool { !held.isEmpty || velocity != .zero }

    mutating func press(_ key: Key, code: UInt16, at time: TimeInterval) {
        if last == nil { last = time }
        held[code] = key
    }

    mutating func release(_ code: UInt16) -> Bool {
        held.removeValue(forKey: code) != nil
    }

    private func direction(in axes: GraphCloudLens.Axes) -> Point {
        func amount(_ positive: Key, _ negative: Key) -> Float {
            (held.values.contains(positive) ? 1 : 0) - (held.values.contains(negative) ? 1 : 0)
        }
        let across = axes.right * amount(.right, .left)
        let forward = -axes.toward * amount(.forward, .back)
        let vector = across + forward + Point(0, amount(.down, .up), 0)
        // When looking steeply up, E and W almost point the same way.
        return vector / max(1, simd_length(vector))
    }

    /// The integral of an exponential approach keeps the trip consistent
    /// on a 60 or 120 Hz screen. Never catch up a whole pause in one frame.
    mutating func advance(to time: TimeInterval, lens: GraphCloudLens, neighborhood: Float,
                          smooth: Bool, speedMultiplier: Float = 1) -> Point {
        let elapsed = Float(min(0.05, max(0, time - (last ?? time))))
        last = time
        let scale = pace ?? neighborhood
        let next = scale + (neighborhood - scale) * (1 - exp(-elapsed / 0.18))
        pace = next
        // At 100%, crossing the pane at the pivot takes about three seconds.
        // Scale the stop threshold too, keeping the braking time consistent.
        let width = lens.fieldWidth * speedMultiplier
        let speed = width * next * (fast ? 1 : 1 / 3)
        let goal = direction(in: lens.axes) * speed
        let response: Float = goal == .zero ? 0.036 : 0.082
        let blend = smooth ? 1 - exp(-elapsed / response) : 1
        let change = (goal - velocity) * blend
        velocity += change
        let travel = goal * elapsed - (smooth ? change * response : .zero)
        if goal == .zero && simd_length(velocity) < width * 0.002 { velocity = .zero }
        return travel
    }
}

/// Pointer samples can precede or follow the key-driven refresh. Sample
/// displacement from the start of the drag on the same timeline as walking.
/// Absolute offsets let us bound the history without losing a turn.
struct GraphCloudLook {
    private struct Sample {
        let offset: CGSize
        let time: TimeInterval
    }

    // Leave roughly one report plus a small delivery margin for interpolation.
    // Adapt to slower devices without adding the same delay to fast ones.
    private var period: TimeInterval = 0.008
    var delay: TimeInterval { min(0.020, max(0.004, period + 0.002)) }
    private var samples = [Sample]()
    private var applied = CGSize.zero
    var pending: Bool { samples.count > 1 || (samples.last?.offset ?? applied) != applied }

    mutating func record(_ offset: CGSize, at time: TimeInterval) {
        if let last = samples.last {
            let gap = time - last.time
            if gap > 0 && gap < 0.030 { period += (gap - period) / 8 }
        }
        // Keep the latest endpoint per millisecond. Even a high-polling
        // mouse can't push the interpolation interval out of the history.
        if let last = samples.last, floor(time * 1000) <= floor(last.time * 1000) {
            samples[samples.count - 1] = Sample(offset: offset, time: max(time, last.time))
        } else {
            if samples.count == 24 { samples.removeFirst() }
            samples.append(Sample(offset: offset, time: time))
        }
    }

    /// Interpolate between real observations. Never extrapolate past a
    /// direction change. On release apply all remaining movement exactly.
    mutating func delta(at time: TimeInterval = .infinity) -> CGSize {
        while samples.count > 1 && samples[1].time <= time { samples.removeFirst() }
        guard let a = samples.first, a.time <= time else { return .zero }
        var offset = a.offset
        if samples.count > 1 {
            let b = samples[1]
            let t = (time - a.time) / (b.time - a.time)
            offset.width += (b.offset.width - offset.width) * t
            offset.height += (b.offset.height - offset.height) * t
            // A longer sampling delay on the next tick must never rewind a turn.
            samples[0] = Sample(offset: offset, time: time)
        }
        let change = CGSize(width: offset.width - applied.width, height: offset.height - applied.height)
        applied = offset
        return change
    }
}

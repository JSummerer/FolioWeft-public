import AppKit
import QuartzCore

/// Ticks once per screen refresh while something in the graph moves, and not at all at rest.
/// It follows the display that shows the graph. Without a window it falls back to a timer.
@MainActor
final class GraphClock: NSObject {
    /// Gets the time the next frame appears. Returns false once it has nothing left to move.
    typealias Tick = @MainActor (TimeInterval) -> Bool

    /// The canvas in the window. Each new picture brings its own.
    private(set) weak var view: NSView?
    private var link: CADisplayLink?
    private var timer: Task<Void, Never>?
    private var ticks: [ObjectIdentifier: Tick] = [:]
    private let runs: Bool

    /// - Parameter runs: False if a test calls every tick itself.
    init(runs: Bool = true) { self.runs = runs }

    func attach(_ view: NSView) { follow(view) }

    /// The previous canvas leaves after the next one arrives. Ignore it then.
    func detach(_ view: NSView) { if self.view === view { follow(nil) } }

    private func follow(_ view: NSView?) {
        self.view = view
        guard !ticks.isEmpty else { return }
        halt()
        start()
    }

    func run(_ owner: AnyObject, tick: @escaping Tick) {
        ticks[ObjectIdentifier(owner)] = tick
        start()
    }

    func stop(_ owner: AnyObject) {
        ticks[ObjectIdentifier(owner)] = nil
        if ticks.isEmpty { halt() }
    }

    func isRunning(_ owner: AnyObject) -> Bool { ticks[ObjectIdentifier(owner)] != nil }

    private func start() {
        guard runs, link == nil, timer == nil else { return }
        if let view {
            let link = view.displayLink(target: self, selector: #selector(refresh(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        } else {
            timer = Task { [weak self] in
                // Ends with its owner, even if something was still moving.
                while !Task.isCancelled, let clock = self {
                    clock.tick(at: CACurrentMediaTime())
                    do { try await Task.sleep(for: .milliseconds(8)) }
                    catch { return }
                }
            }
        }
    }

    private func halt() {
        // A display link retains its target until it is invalidated.
        link?.invalidate()
        link = nil
        timer?.cancel()
        timer = nil
    }

    @objc private func refresh(_ link: CADisplayLink) { tick(at: link.targetTimestamp) }

    func tick(at time: TimeInterval) {
        for (owner, tick) in ticks where !tick(time) { ticks[owner] = nil }
        if ticks.isEmpty { halt() }
    }
}

enum GraphEase {
    /// Quick to respond, slow to arrive.
    static func out(_ time: CGFloat) -> CGFloat {
        let left = 1 - min(1, max(0, time))
        return 1 - left * left * left
    }

    /// Positions and widths move in a straight line. Correct the pace so that the
    /// view zooms evenly, whether it closes in on one note or backs out to the vault.
    static func paced(_ progress: CGFloat, ratio: CGFloat) -> CGFloat {
        guard ratio.isFinite, ratio > 0, abs(ratio - 1) > 0.001 else { return progress }
        return (1 - pow(ratio, progress)) / (1 - ratio)
    }
}

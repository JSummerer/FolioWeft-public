import FolioWeftCore
import Foundation
import Observation

/// The camera of one graph tab. The pointer moves it directly. Buttons, keys
/// and Find name a destination and let it travel there.
@MainActor @Observable
final class GraphSteering {
    /// What this frame shows.
    private(set) var camera = GraphCamera()
    /// Where the camera is or is heading. Labels and controls read this one.
    private(set) var destination = GraphCamera()
    @ObservationIgnored var animates = false
    @ObservationIgnored private let clock: GraphClock
    private struct Flight {
        var from: GraphCamera
        let duration: TimeInterval
        var began: TimeInterval?
        var lastFrame: TimeInterval?
        /// Started by a wheel, which can add to it.
        let turns: Bool
    }

    @ObservationIgnored private var flight: Flight?

    init(clock: GraphClock = GraphClock()) { self.clock = clock }

    var isAtFit: Bool { destination == GraphCamera() }
    var hasArrived: Bool { flight == nil }

    /// The hand on the trackpad always wins. It starts from what is on screen.
    func move(to camera: GraphCamera) {
        flight = nil
        clock.stop(self)
        if destination != camera { destination = camera }
        if self.camera != camera { self.camera = camera }
    }

    func travel(to camera: GraphCamera, over duration: TimeInterval, wheel: Bool = false) {
        guard animates, camera != self.camera else { return move(to: camera) }
        // Start a repeated key or notch at the last displayed position and
        // time. Waiting for the next tick can stall input at display rate.
        // Pushing against the zoom limit must let the last glide finish.
        let continuing = flight?.turns == wheel
        if continuing && camera == destination { return }
        let last = continuing ? flight?.lastFrame : nil
        destination = camera
        flight = Flight(from: self.camera, duration: duration, began: last, lastFrame: last, turns: wheel)
        clock.run(self) { [weak self] time in self?.tick(time) ?? false }
    }

    /// Repeated presses add up, even while the camera is still under way.
    func travel(over duration: TimeInterval, _ change: (inout GraphCamera) -> Void) {
        var next = destination
        change(&next)
        travel(to: next, over: duration)
    }

    /// A wheel turns in notches. Glide from one to the next. Like the trackpad it
    /// starts from what is on screen and takes over from any other flight.
    func turn(_ change: (inout GraphCamera) -> Void) {
        let continuing = flight?.turns == true
        var next = continuing ? destination : camera
        change(&next)
        // A reversal should turn back now, even with several notches still
        // queued in the other direction.
        if continuing, (destination.zoom - camera.zoom) * (next.zoom - destination.zoom) < 0 {
            next = camera
            change(&next)
        }
        travel(to: next, over: 0.16, wheel: true)
    }

    /// Keep a centered Find result centered while its node or the window moves.
    func followMatch(from old: CGSize?, to new: CGSize?) {
        var next = destination
        next.followMatch(from: old, to: new)
        guard next != destination else { return }
        if flight == nil { move(to: next) } else { destination = next }
    }

    /// Keep the same map point at the center when the sidebars come or go.
    /// Updating both ends also keeps an in-flight zoom on its original path.
    func resize(from old: GraphViewport, to new: GraphViewport) {
        guard old.size.width > 0, old.size.height > 0, new.size.width > 0, new.size.height > 0 else { return }
        let x = new.horizontalScale / old.horizontalScale, y = new.scale / old.scale
        func scaled(_ original: GraphCamera) -> GraphCamera {
            var result = original
            result.offset.width *= x
            result.offset.height *= y
            return result
        }
        if let from = flight?.from { flight?.from = scaled(from) }
        if camera.offset != .zero { camera = scaled(camera) }
        if destination.offset != .zero { destination = scaled(destination) }
    }

    /// A hidden tab does not travel.
    func arrive() { if flight != nil { move(to: destination) } }

    private func tick(_ time: TimeInterval) -> Bool {
        guard let flight else { return false }
        let began = flight.began ?? time
        self.flight?.began = began
        self.flight?.lastFrame = time
        let progress = GraphEase.out(CGFloat((time - began) / flight.duration))
        guard progress < 1 else {
            camera = destination
            self.flight = nil
            return false
        }
        camera = flight.from.moved(progress, to: destination)
        return true
    }
}

extension GraphCamera {
    /// Zoom evenly about the one point that both cameras agree on. A target
    /// closes in on the center without first drifting out of view.
    func moved(_ progress: CGFloat, to end: GraphCamera) -> GraphCamera {
        let paced = GraphEase.paced(progress, ratio: end.zoom / zoom)
        return GraphCamera(offset: CGSize(width: offset.width + paced * (end.offset.width - offset.width),
                                          height: offset.height + paced * (end.offset.height - offset.height)),
                           zoom: zoom + paced * (end.zoom - zoom))
    }
}

/// Ink follows the pointer immediately. Reading a title takes a deliberate pause.
/// The two timings stay independent, including when motion is disabled.
@MainActor @Observable
final class GraphHighlight {
    enum TextMode { case hover, selection, hidden }

    private(set) var path: VaultPath?
    private(set) var previous: VaultPath?
    private(set) var inspected: VaultPath?
    private(set) var textOpacity: CGFloat = 0

    private var amount: CGFloat = 0
    private var leaving: CGFloat = 0
    var strength: CGFloat { amount * amount * (3 - 2 * amount) }
    var residual: CGFloat { leaving * leaving * (3 - 2 * leaving) }
    @ObservationIgnored private let clock: GraphClock
    @ObservationIgnored private var target: VaultPath?
    @ObservationIgnored private var selection: VaultPath?
    @ObservationIgnored private var last: TimeInterval?
    @ObservationIgnored private var mode = TextMode.hidden
    @ObservationIgnored private var animateText = true
    @ObservationIgnored private var dwell: TimeInterval = 0
    @ObservationIgnored private var away: TimeInterval = 0

    init(clock: GraphClock = GraphClock()) { self.clock = clock }

    func show(_ file: VaultPath?, animate: Bool, text requested: TextMode? = nil,
              keeping choice: VaultPath? = nil) {
        let text = requested ?? (animate ? .hover : .selection)
        let path = file ?? (text == .hover ? choice : nil)
        if path != target || mode != text {
            dwell = 0
            // A sweep must not keep restarting the old card's grace period.
            if inspected == nil || inspected == path { away = 0 }
        }
        target = path
        mode = text
        animateText = animate
        switch text {
        case .selection:
            selection = path
            present(path)
        case .hidden:
            selection = nil
            present(nil)
        case .hover:
            selection = choice
        }
        if !animate {
            self.path = path
            previous = nil
            leaving = 0
            amount = path == nil ? 0 : 1
        } else if let path, self.path != path {
            // Cross-fade between files, including a fast reversal. Keep at most
            // one outgoing highlight, even on a sweep over thousands of dots.
            let returning = path == previous ? leaving : 0
            if path == previous || amount >= leaving {
                previous = amount > 0 ? self.path : nil
                leaving = amount
            }
            self.path = path
            amount = returning
        }
        if path == nil && amount == 0 { self.path = nil }
        guard needsTick else { return clock.stop(self) }
        guard !clock.isRunning(self) else { return }
        last = nil
        clock.run(self) { [weak self] time in self?.tick(time) ?? false }
    }

    private var needsTick: Bool {
        amount != (target == nil ? 0 : 1) || leaving > 0 ||
            mode == .hover && (inspected != target || inspected != nil && textOpacity < 1)
    }

    private func present(_ path: VaultPath?) {
        inspected = path
        textOpacity = path == nil ? 0 : 1
        away = 0
    }

    func arrive() {
        // Leaving a tab or stopping animation must not promote a passing
        // pointer to a selection before its title was ever shown.
        if let selection { show(selection, animate: false, text: .selection) }
        else { show(target, animate: false, text: .hidden) }
    }

    private func tick(_ time: TimeInterval) -> Bool {
        let passed = min(1 / 30, max(0, time - (last ?? time - 1 / 120)))
        last = time
        if amount != (target == nil ? 0 : 1) {
            amount = target == nil ? max(0, amount - CGFloat(passed / 0.2)) : min(1, amount + CGFloat(passed / 0.14))
        }
        if leaving > 0 {
            leaving = max(0, leaving - CGFloat(passed / 0.16))
            if leaving == 0 { previous = nil }
        }
        if target == nil, amount == 0 { path = nil }
        if mode == .hover { read(after: passed) }
        return needsTick
    }

    private func read(after elapsed: TimeInterval) {
        dwell += elapsed
        if inspected != target {
            // Cross a short gap to the same file's name without blinking.
            // Switching between two settled targets is quicker than first entry.
            away += elapsed
            if let target, dwell >= (inspected == nil ? 0.17 : 0.11) {
                inspected = target
                away = 0
            } else {
                // Keep a deliberate choice legible through a sweep. Only
                // a new, readable preview gets to take its place.
                if let selection, inspected == selection { return }
                let grace = !animateText && target != nil ? 0.11 : 0.075
                if inspected != nil, away >= grace {
                    textOpacity = animateText ? max(0, textOpacity - elapsed / 0.11) : 0
                    if textOpacity == 0 { present(selection) }
                }
                return
            }
        }
        if inspected != nil { textOpacity = animateText ? min(1, textOpacity + elapsed / 0.10) : 1 }
    }
}

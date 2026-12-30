import Foundation
import Observation

/// File names need a still picture to read. Reuse the display clock for
/// one quiet interval, regardless of how many input events arrived in it.
/// Only the beginning and end of the pause invalidate the canvas.
@MainActor @Observable
final class GraphCloudTitles {
    static let pause: TimeInterval = 0.20
    static let fade: TimeInterval = 0.24
    private(set) var visible = true
    private(set) var inspected: Int?
    private(set) var aimed: Int?

    private let clock: GraphClock
    @ObservationIgnored private var began: TimeInterval?
    @ObservationIgnored private var pointer: Int?
    // A passing file can be under the cursor for just one frame. Save a
    // location instead and hit-test it once against the final picture.
    @ObservationIgnored var deferredHover: CGPoint?

    init(clock: GraphClock) { self.clock = clock }

    /// The initial view and an instant jump have no travel to wait for.
    func reset() {
        clock.stop(self)
        pointer = nil
        deferredHover = nil
        inspected = nil
        aimed = nil
        visible = true
    }

    /// A flight or held drag has a definite end. Wheel, pinch and key
    /// events may arrive in bursts, so each change restarts the pause.
    func moving(held: Bool, aimedAt file: Int? = nil) {
        visible = false
        aimed = file
        deferredHover = nil
        pointer = nil
        inspected = nil
        if held { clock.stop(self) }
        else { settle() }
    }

    func settle() {
        guard !visible else { return }
        waitForPause()
    }

    /// The marker and cursor still respond immediately during a sweep.
    func hover(_ item: Int?) {
        guard visible, pointer != item else { return }
        pointer = item
        inspected = nil
        if item == nil { clock.stop(self) }
        else { waitForPause() }
    }

    private func waitForPause() {
        began = nil
        guard !clock.isRunning(self) else { return }
        clock.run(self) { [weak self] time in
            guard let self else { return false }
            guard let began else { self.began = time; return true }
            guard time - began >= Self.pause else { return true }
            self.visible = true
            self.aimed = nil
            self.inspected = self.pointer
            return false
        }
    }
}

import SwiftUI

/// Keep gestures separate from 2D dragging. During a Cloud double click
/// the first click may already have moved the file away from the pointer.
struct GraphDepthInput: NSViewRepresentable {
    let reading: UUID
    let request: GraphDepthDisplay.Request
    @Binding var navigation: GraphDepthNavigation
    var camera: GraphDepthCamera {
        get { navigation.current.camera }
        nonmutating set { navigation.current.camera = newValue }
    }
    let motion: GraphCloudMotion
    var exploring: Bool { motion.departing || navigation.exploring }
    let animateCloud: Bool
    let frame: GraphDepthFrame
    let hit: (CGPoint) -> GraphDepthFrame.Hit?
    let hover: (Int?) -> Void
    let select: (Int) -> Void
    let open: (Int) -> Void
    let selected: Int
    let back: () -> Void
    let forward: () -> Void
    let up: () -> Void
    var speeds = GraphCloudSpeedPreferences()
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> Surface {
        let surface = Surface()
        surface.clock = motion.clock
        surface.setAccessibilityElement(false)
        return surface
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.orbitSensitivity = GraphCloudSpeedPreferences.bounded(speeds.orbit)
        view.lookSensitivity = GraphCloudSpeedPreferences.bounded(speeds.look)
        view.movementSpeed = Float(GraphCloudSpeedPreferences.bounded(speeds.movement))
        if view.input?.frame.projection.size != frame.projection.size { view.aim = nil }
        let prior = view.input
        let oldView = prior?.frame.camera.viewpoint
        // Dragging Side starts an orbit within the same gesture.
        let orbiting = oldView == .side && frame.camera.viewpoint == .orbit && view.press?.moved == true
        let changedPage = !isEnabled || prior?.reading != reading || prior?.request != request
            || (oldView != frame.camera.viewpoint && !orbiting)
        let changedDestination = prior?.selected != selected || (prior?.frame.exploring == true && !frame.exploring)
        // A double-click's first selection can arrive during the second
        // press. Keep the pair only when this page confirms the same item.
        if changedPage || (changedDestination && view.lastClick?.id != selected) {
            view.stopInput(commit: false)
        }
        view.input = isEnabled ? self : nil
    }

    static func dismantleNSView(_ view: Surface, coordinator: ()) {
        view.stopInput(commit: false)
        view.clock?.detach(view)
        view.input = nil
    }

    func lens(at camera: GraphDepthCamera) -> GraphCloudLens? {
        guard camera.viewpoint == .cloud, let cloud = frame.slice.cloud else { return nil }
        return GraphCloudLens(cloud, camera: camera, size: frame.projection.size, radius: frame.map.radius)
    }

    private func drag(dx: CGFloat, dy: CGFloat, shift: Bool, dragging: Bool = false, sensitivity: CGFloat = 1) {
        var next = frame.lens == nil ? camera : motion.camera ?? camera
        if shift, let lens = lens(at: next) {
            lens.pan(&next, by: CGSize(width: dx, height: dy))
        } else {
            next.drag(dx: dx, dy: dy, shift: shift, inverted: frame.appearance.cloud.invertOrbit,
                      sensitivity: sensitivity)
        }
        if frame.lens != nil {
            motion.steer(to: next, dragging: dragging)
            if dragging { return }
        }
        camera = next
    }

    func finishDrag() {
        let departing = motion.departing
        guard let final = motion.releaseDrag() else { return }
        // A popover can take focus during a SwiftUI update. A second
        // read of the binding there may still see the previous location.
        var next = navigation
        if departing { next.beginExploring() }
        next.current.camera = final
        navigation = next
    }

    final class Surface: NSView {
        var input: GraphDepthInput?
        struct Press {
            let origin: CGPoint
            var last: CGPoint
            let item: GraphDepthFrame.Hit?
            let look: Bool
            var moved = false
        }
        var press: Press?
        var walk = GraphCloudRoam()
        var turn = GraphCloudLook()
        var orbitSensitivity: CGFloat = 1
        var lookSensitivity: CGFloat = 1
        var movementSpeed: Float = 1
        var firstStep: TimeInterval?
        var restoresMouseCoalescing = false
        var lastClick: (id: Int, point: CGPoint)?
        struct Aim {
            let point: CGPoint
            let file: Int?
            var destination: GraphDepthCamera

            func contains(_ other: CGPoint) -> Bool { hypot(point.x - other.x, point.y - other.y) < 8 }
        }
        var aim: Aim?
        weak var clock: GraphClock?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            guard let window else {
                stopInput(commit: false)
                clock?.detach(self)
                return
            }
            clock?.attach(self)
            NotificationCenter.default.addObserver(self, selector: #selector(lostWindow(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
            // Make an initially opened cloud ready for WASD. A field,
            // inspector row or popover already in use keeps its responder.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, self.input?.frame.lens != nil,
                      window.attachedSheet == nil, window.firstResponder === window ||
                      window.firstResponder === window.contentView else { return }
                window.makeFirstResponder(self)
            }
        }

        @objc private func lostWindow(_ note: Notification) { stopInput(commit: true) }

        override func resignFirstResponder() -> Bool {
            stopInput(commit: true)
            return super.resignFirstResponder()
        }

        private var tracking: NSTrackingArea?
        override var isFlipped: Bool { true }
        override var acceptsFirstResponder: Bool { input != nil }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { input == nil ? nil : super.hitTest(point) }

        private func location(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
                                                            .mouseEnteredAndExited, .mouseMoved],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

        override func mouseMoved(with event: NSEvent) {
            guard let input, press == nil else { return }
            let overGraph = window?.contentView?.hitTest(event.locationInWindow) === self
            let point = location(event)
            if aim?.contains(point) == false { aim = nil }
            if input.frame.lens != nil && !input.motion.titles.visible {
                input.motion.titles.deferredHover = overGraph ? point : nil
                if overGraph { NSCursor.arrow.set() }
                return
            }
            let item = overGraph ? input.hit(point) : nil
            input.hover(item?.id)
            if overGraph { (item == nil ? NSCursor.arrow : .pointingHand).set() }
        }

        override func mouseExited(with event: NSEvent) {
            aim = nil
            input?.hover(nil)
        }

        override func mouseDown(with event: NSEvent) {
            beginPress(event, look: event.modifierFlags.contains(.control) && input?.frame.lens != nil)
        }

        override func rightMouseDown(with event: NSEvent) {
            guard input?.frame.lens != nil else { return super.rightMouseDown(with: event) }
            beginPress(event, look: true)
        }

        private func beginPress(_ event: NSEvent, look: Bool) {
            guard let input else { return }
            window?.makeFirstResponder(self)
            if let press, press.moved { endDrag(press) }
            aim = nil
            let point = location(event)
            if look {
                lastClick = nil
                turn = GraphCloudLook()
                turn.record(.zero, at: event.timestamp)
            }
            press = Press(origin: point, last: point, item: look ? nil : input.hit(point), look: look)
        }

        override func rightMouseDragged(with event: NSEvent) {
            if press?.look == true { mouseDragged(with: event) }
        }

        override func rightMouseUp(with event: NSEvent) {
            if press?.look == true { mouseUp(with: event) }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let input, var press else { return }
            let point = location(event)
            if !press.moved {
                guard hypot(point.x - press.origin.x, point.y - press.origin.y) >= 4 else { return }
                press.moved = true
                input.hover(nil)
            }
            let dx = point.x - press.last.x, dy = point.y - press.last.y
            if press.look {
                let offset = CGSize(width: point.x - press.origin.x, height: point.y - press.origin.y)
                look(offset, at: event.timestamp)
            } else {
                input.drag(dx: dx, dy: dy, shift: event.modifierFlags.contains(.shift),
                           dragging: true, sensitivity: orbitSensitivity)
            }
            press.last = point
            self.press = press
        }

        private func endDrag(_ press: Press) {
            if press.look { finishLook() }
            if !walk.active { input?.finishDrag() }
        }

        override func mouseUp(with event: NSEvent) {
            defer { press = nil }
            let previous = lastClick
            lastClick = nil
            guard let input, let press else { return }
            if press.moved {
                if press.look {
                    let end = location(event)
                    turn.record(CGSize(width: end.x - press.origin.x, height: end.y - press.origin.y), at: event.timestamp)
                }
                endDrag(press)
                return
            }
            guard !press.look else { return }
            let point = location(event)
            if let previous, event.clickCount == 2, input.frame.lens != nil,
               input.camera.focus == previous.id, input.navigation.current.selected == previous.id,
               hypot(press.origin.x - previous.point.x, press.origin.y - previous.point.y) < 5,
               hypot(point.x - previous.point.x, point.y - previous.point.y) < 5 {
                input.open(previous.id)
                return
            }
            guard let item = press.item, input.hit(point) == item else { return }
            if walk.active { stopInput(commit: true) }
            if item.disclosure {
                if event.clickCount == 1 { input.open(item.id) }
            } else if event.clickCount == 2 && previous?.id == item.id && input.navigation.current.selected == item.id {
                input.open(item.id)
            } else {
                lastClick = (item.id, point)
                input.select(item.id)
            }
        }

        private func zoom(_ factor: CGFloat, event: NSEvent, continuous: Bool) {
            guard let input, factor != 1 else { return }
            if walk.active || press?.moved == true { stopInput(commit: true) }
            lastClick = nil
            let point = location(event)
            input.hover(nil)
            let pivot = CGSize(width: point.x - bounds.midX, height: point.y - bounds.midY)
            var next = continuous || input.motion.step != nil ? input.motion.camera ?? input.camera : input.camera
            guard let lens = input.lens(at: next), let cloud = input.frame.slice.cloud else {
                input.camera.zoom(by: factor, around: pivot)
                return
            }
            // A pause or reversal over a cluster must not replace the target
            // with a different file that passed under the stationary pointer.
            if aim?.destination != input.camera || aim?.contains(point) != true {
                let file = input.hit(point).flatMap { item -> Int? in
                    guard input.frame.inFront(item.id), bounds.contains(input.frame.points[item.id]) else { return nil }
                    return item.id
                }
                aim = Aim(point: point, file: file, destination: next)
            }
            let file = aim?.file
            lens.dolly(&next, by: factor, around: pivot, aim: file.map { cloud.points[$0] })
            aim?.destination = next
            if continuous || !input.animateCloud {
                input.motion.steer(to: next, aimedAt: file)
            } else {
                input.motion.show(next, in: cloud, animate: true, aimedAt: file)
            }
            input.camera = next
        }

        override func scrollWheel(with event: NSEvent) {
            if event.modifierFlags.contains(.control) { return super.scrollWheel(with: event) }
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 22)
            zoom(exp(min(0.55, max(-0.55, delta * 0.006))), event: event, continuous: event.hasPreciseScrollingDeltas)
        }

        override func magnify(with event: NSEvent) { zoom(max(0.5, 1 + event.magnification), event: event, continuous: true) }

        override func keyDown(with event: NSEvent) {
            if moveKey(event) { return }
            guard let input, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                  let key = event.charactersIgnoringModifiers?.first else { return super.keyDown(with: event) }
            lastClick = nil
            aim = nil
            if KeyEquivalent(key) == .escape, input.exploring {
                cancelOperation(nil)
                return
            }
            if walk.active || press?.moved == true { stopInput(commit: true) }
            let shift = event.modifierFlags.contains(.shift)
            switch KeyEquivalent(key) {
            case .leftArrow: input.drag(dx: -18, dy: 0, shift: shift)
            case .rightArrow: input.drag(dx: 18, dy: 0, shift: shift)
            case .upArrow: input.drag(dx: 0, dy: -18, shift: shift)
            case .downArrow: input.drag(dx: 0, dy: 18, shift: shift)
            case "+", "=": input.camera.zoom(by: 1.2)
            case "-": input.camera.zoom(by: 1 / 1.2)
            case "0": input.navigation.resetCamera()
            case "[": if !event.isARepeat { input.back() }
            case "]": if !event.isARepeat { input.forward() }
            // AppKit sends DEL for the Mac's backward Delete key. SwiftUI's
            // delete equivalent also covers the backspace character.
            case .delete, "\u{7f}": if !event.isARepeat { input.up() }
            case .return: if !event.isARepeat { input.open(input.selected) }
            default: return super.keyDown(with: event)
            }
            input.hover(nil)
        }

        override func cancelOperation(_ sender: Any?) {
            guard let input, input.exploring else {
                return super.cancelOperation(sender)
            }
            // The first held gesture still has its original camera in history.
            // Cancelling it needs no round-trip through a new destination.
            if input.motion.departing {
                stopInput(commit: false)
            } else {
                stopInput(commit: true)
                input.navigation.returnFromExploring()
            }
        }

        override func keyUp(with event: NSEvent) {
            if !releaseKey(event) { super.keyUp(with: event) }
        }

        override func flagsChanged(with event: NSEvent) {
            if !event.modifierFlags.intersection([.command, .option]).isEmpty && walk.active {
                stopInput(commit: true)
            }
            walk.fast = event.modifierFlags.contains(.shift)
            super.flagsChanged(with: event)
        }
    }
}

import FolioWeftCore
import SwiftUI

enum GraphHit: Equatable {
    case node(Int)
    case citation(Int)
    /// Destination and the precise edge when it has its own curve.
    case connection(Int, Int?)
    case background
}

/// A press locks its target, starting transform and grab offset. Crossing another
/// node or returning to the origin never turns a drag back into a click.
struct GraphPress {
    let hit: GraphHit
    let start: CGPoint
    private(set) var scale: CGFloat
    private(set) var horizontalRatio: CGFloat = 1
    private(set) var origin: CGPoint
    /// The pages on offer when the button went down.
    var reading: UUID?
    var trailID: UUID?
    var precise = false
    private(set) var moved = false

    mutating func update(_ location: CGPoint) -> CGPoint? {
        let dx = location.x - start.x, dy = location.y - start.y
        guard moved || dx * dx + dy * dy >= 16 else { return nil }
        moved = true
        return CGPoint(x: origin.x + dx / (scale * horizontalRatio), y: origin.y + dy / scale)
    }

    /// The view can move between the press and the drag. Take the target from where it is now.
    mutating func grab(scale: CGFloat, horizontalRatio: CGFloat = 1, origin: CGPoint) {
        self.scale = scale
        self.horizontalRatio = horizontalRatio
        self.origin = origin
    }

    /// Never open a page that replaced the one under the pointer mid-click.
    func opens(from current: UUID, trail: UUID? = nil) -> Bool { !moved && reading == current && trailID == trail }
}

/// After using a text field in a popover, SwiftUI can stop sending onHover
/// for rows in the next popover. Track the visible part of each lazy row
/// directly. The SwiftUI buttons still own clicks and accessibility.
struct GraphRowTracking: NSViewRepresentable {
    var target: GraphMenuPreview.Row?
    let update: (Bool) -> Void

    func makeNSView(context: Context) -> Row {
        let row = Row()
        row.setAccessibilityElement(false)
        row.addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
                                                                   .mouseEnteredAndExited, .mouseMoved],
                                           owner: row, userInfo: nil))
        return row
    }

    func updateNSView(_ row: Row, context: Context) {
        if row.target != target {
            row.target = target
            row.initial = target == nil ? nil : NSEvent.mouseLocation
        }
        row.update = update
    }
    static func dismantleNSView(_ row: Row, coordinator: ()) { row.update = nil }

    final class Row: NSView {
        var update: ((Bool) -> Void)?
        var target: GraphMenuPreview.Row?
        var initial: NSPoint?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseMoved(with event: NSEvent) {
            // After a visit a new inspector row can appear directly under
            // the pointer. That is not a request to preview its connection.
            guard initial != NSEvent.mouseLocation else { return }
            initial = nil
            update?(true)
        }
        override func mouseExited(with event: NSEvent) { update?(false) }
    }
}

/// A single native event surface owns both canvas and marker drags. SwiftUI
/// buttons underneath it still expose the markers and page controls to AX.
struct GraphInputSurface: NSViewRepresentable {
    let frame: GraphFrame
    let stage: GraphStage
    let maximumZoom: CGFloat
    let motion: GraphMotion
    let annotations: GraphAnnotations
    let reading: UUID
    @Binding var pressing: Bool
    let hover: (GraphHit) -> Void
    let canClick: (GraphHit) -> Bool
    let actions: (Int) -> [Action]
    let click: (GraphHit) -> Void
    let focus: () -> Void
    let keyDown: (KeyEquivalent, Bool, Bool) -> KeyPress.Result
    @Environment(\.isEnabled) private var isEnabled

    struct Action {
        let title: String
        let symbol: String
        let perform: () -> Void

        init(_ title: String, _ symbol: String, perform: @escaping () -> Void) {
            self.title = title
            self.symbol = symbol
            self.perform = perform
        }
    }

    private func place(of hit: GraphHit) -> CGPoint? {
        switch hit {
        case .node(let index), .connection(let index, _): frame.points.hasFile(index) ? frame.points[index] : nil
        case .citation(let id): frame.citations.first { $0.id == id }?.point(at: 0.5)
        case .background: nil
        }
    }

    func makeNSView(context: Context) -> InputView {
        let view = InputView()
        view.setAccessibilityElement(false)
        view.clock = stage.clock
        return view
    }

    func updateNSView(_ view: InputView, context: Context) {
        view.input = isEnabled ? self : nil
        if !isEnabled { view.press = nil }
    }

    static func dismantleNSView(_ view: InputView, coordinator: ()) {
        view.input = nil
        view.press = nil
    }

    final class InputView: NSView {
        var input: GraphInputSurface? {
            didSet {
                if input == nil { held = nil } else { letGo() }
            }
        }
        var press: GraphPress?
        /// What a resting pointer points at, and where that was drawn.
        private var held: (hit: GraphHit, pointer: CGPoint, place: CGPoint)?
        /// Where the pressed node was drawn.
        private var grip = CGPoint.zero
        /// SwiftUI can still update a canvas that is on its way out. Only the
        /// window knows which one is on screen.
        var clock: GraphClock?
        private var tracking: NSTrackingArea?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { input == nil ? nil : super.hitTest(point) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var acceptsFirstResponder: Bool { input != nil }

        override func keyDown(with event: NSEvent) {
            if let input, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               let character = event.charactersIgnoringModifiers?.first,
               input.keyDown(KeyEquivalent(character), event.modifierFlags.contains(.shift), event.isARepeat) == .handled {
                return
            }
            super.keyDown(with: event)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
                                                            .mouseEnteredAndExited, .mouseMoved],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }

        override func viewWillMove(toWindow window: NSWindow?) {
            super.viewWillMove(toWindow: window)
            let notifications = NotificationCenter.default
            notifications.removeObserver(self, name: NSWindow.didResignKeyNotification, object: self.window)
            if let window {
                notifications.addObserver(self, selector: #selector(clearPress),
                                          name: NSWindow.didResignKeyNotification, object: window)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { clock?.detach(self) } else { clock?.attach(self) }
        }

        @objc private func clearPress() {
            if press?.moved == true { input?.motion.release() }
            press = nil
            input?.pressing = false
            leave()
        }

        private func leave() {
            held = nil
            input?.hover(.background)
        }

        /// It can move away in a later frame. Files that pass by are not picked up instead.
        /// Names and page numbers make room for each other, also because of the hover itself.
        /// So only a file or link that has moved lets go.
        private func letGo() {
            guard let input, let held, press == nil else { return }
            if let place = input.place(of: held.hit), hypot(place.x - held.place.x, place.y - held.place.y) < 4 { return }
            guard input.annotations.hit(at: held.pointer, in: input.frame) != held.hit else { return }
            self.held = nil
            // SwiftUI is still drawing the frame that brought the change.
            Task { [weak self] in
                if self?.held == nil, self?.press == nil { self?.input?.hover(.background) }
            }
        }

        private func position(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let input, case .node(let index) = input.annotations.hit(at: position(event), in: input.frame) else { return nil }
            leave()
            input.focus()
            let menu = NSMenu()
            for action in input.actions(index) {
                let item = menu.addItem(withTitle: action.title, action: #selector(choose(_:)), keyEquivalent: "")
                item.image = NSImage(systemSymbolName: action.symbol, accessibilityDescription: nil)
                item.representedObject = (input.frame.scene.id, action)
                item.target = self
            }
            return menu
        }

        @objc private func choose(_ sender: NSMenuItem) {
            guard let (scene, action) = sender.representedObject as? (UUID, Action),
                  scene == input?.frame.scene.id else { return }
            leave()
            action.perform()
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
        override func mouseExited(with event: NSEvent) {
            if press == nil { leave() }
        }

        override func mouseMoved(with event: NSEvent) {
            guard let input, press == nil else { return }
            let point = position(event)
            // A settings panel may be covering part of this tracking area.
            let overGraph = window?.contentView?.hitTest(event.locationInWindow) === self
            let hit = overGraph ? input.annotations.hit(at: point, in: input.frame) : .background
            held = input.place(of: hit).map { (hit, point, $0) }
            input.hover(hit)
            if overGraph { (input.canClick(hit) ? NSCursor.pointingHand : .arrow).set() }
        }

        override func mouseDown(with event: NSEvent) {
            guard let input else { return }
            // After a popover or a sidebar change, SwiftUI can report focus
            // while AppKit's responder is still the window itself.
            window?.makeFirstResponder(self)
            let point = position(event)
            let hit = input.annotations.hit(at: point, in: input.frame, includingCurves: true)
            held = nil
            input.pressing = true
            press = GraphPress(hit: hit, start: point, scale: 1, origin: .zero,
                               reading: input.reading, trailID: input.frame.trail?.id,
                               precise: event.modifierFlags.contains(.option))
            if case .node(let index) = hit { grip = input.frame.points[index] }
            input.focus()
        }

        /// The first movement stops the view and picks up the node, or the background, under the pointer.
        private func grab() {
            guard let input, let press else { return }
            if case .node = press.hit {
                guard let view = input.stage.hold(size: input.frame.viewport.size) else { return }
                self.press?.grab(scale: view.scale, horizontalRatio: view.horizontalRatio, origin: view.scenePoint(grip))
            } else {
                let offset = input.stage.steering.camera.offset
                self.press?.grab(scale: 1, origin: CGPoint(x: offset.width, y: offset.height))
            }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let input, let press, self.press?.update(position(event)) != nil else { return }
            if !press.moved { grab() }
            guard let target = self.press?.update(position(event)) else { return }
            NSCursor.closedHand.set()
            if case .node(let index) = press.hit {
                input.hover(.node(index))
                input.motion.drag(index, to: target, precise: press.precise)
            } else {
                input.hover(.background)
                steer { $0.offset = CGSize(width: target.x, height: target.y) }
            }
        }

        override func mouseUp(with event: NSEvent) {
            mouseDragged(with: event)
            guard let input, let press else { return }
            self.press = nil
            input.pressing = false
            if press.moved {
                NSCursor.arrow.set()
                input.motion.release()
                input.hover(.background)
            } else if press.opens(from: input.reading, trail: input.frame.trail?.id) {
                input.click(press.hit)
            }
        }

        override func magnify(with event: NSEvent) {
            zoom(by: 1 + event.magnification, at: position(event))
        }

        /// Direct input starts from the frame on screen, even while the camera travels.
        private func steer(_ change: (inout GraphCamera) -> Void) {
            guard let steering = input?.stage.steering else { return }
            var camera = steering.camera
            change(&camera)
            steering.move(to: camera)
        }

        private func zoom(by factor: CGFloat, at point: CGPoint, stepped: Bool = false) {
            guard let input, press == nil else { return }
            leave()
            let pivot = CGSize(width: point.x - bounds.midX, height: point.y - bounds.midY)
            let change: (inout GraphCamera) -> Void = {
                $0.zoom(by: factor, maximum: input.maximumZoom, about: pivot)
            }
            if stepped { input.stage.steering.turn(change) } else { steer(change) }
        }

        override func scrollWheel(with event: NSEvent) {
            guard input != nil, press == nil else { return }
            if event.hasPreciseScrollingDeltas && !event.modifierFlags.contains(.command) {
                leave()
                steer {
                    $0.offset.width += event.scrollingDeltaX
                    $0.offset.height += event.scrollingDeltaY
                }
            } else {
                let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.008 : 0.12)
                zoom(by: exp(min(0.5, max(-0.5, delta))), at: position(event), stepped: !event.hasPreciseScrollingDeltas)
            }
        }
    }
}

/// A note and the file it was when the owner pointed at it. Another one could be there on confirming.
struct ChosenNote: Identifiable {
    let id = UUID()
    let path: VaultPath
    let revision: String?
}

/// What the workspace offers for a note besides opening it.
struct NoteManagement {
    let choose: (VaultPath) -> ChosenNote
    let rename: (ChosenNote) -> Void
    let trash: (ChosenNote) -> Void
}

extension EnvironmentValues {
    @Entry var noteManagement: NoteManagement?
}

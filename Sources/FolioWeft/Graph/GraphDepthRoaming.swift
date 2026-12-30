import AppKit
import QuartzCore

extension GraphDepthInput.Surface {
    func stopInput(commit: Bool) {
        if walk.active || press?.moved == true { GraphFrameTiming.input(.interrupt) }
        clock?.stop(self)
        finishLook(commit: commit)
        walk = GraphCloudRoam()
        firstStep = nil
        press = nil
        aim = nil
        lastClick = nil
        guard let input else { return }
        if commit {
            input.finishDrag()
        } else if input.motion.releaseDrag() != nil {
            input.motion.move(to: input.camera)
        }
    }

    /// Keep a visible pointer and let an ordinary click remain a click.
    /// Both secondary drag and Control-drag arrive here after the threshold.
    func look(_ offset: CGSize, at time: TimeInterval) {
        guard let input else { return }
        if press?.moved != true {
            GraphFrameTiming.input(.begin)
            if input.animateCloud { sampleMouseEvents() }
            input.motion.startRoaming(at: input.motion.camera ?? input.camera, exploring: input.navigation.exploring)
        }
        turn.record(offset, at: time)
        startClock()
    }

    // A coalesced AppKit drag can pair the newest position with an old
    // timestamp. Request individual events just for the duration of a turn.
    func sampleMouseEvents() {
        guard NSEvent.isMouseCoalescingEnabled else { return }
        restoresMouseCoalescing = true
        NSEvent.isMouseCoalescingEnabled = false
    }

    func finishLook(commit: Bool = true) {
        if restoresMouseCoalescing {
            NSEvent.isMouseCoalescingEnabled = true
            restoresMouseCoalescing = false
        }
        if !walk.active { clock?.stop(self) }
        let delta = turn.delta()
        turn = GraphCloudLook()
        guard commit, delta != .zero, let input, var camera = input.motion.camera,
              let lens = input.lens(at: camera) else { return }
        camera.look(dx: delta.width, dy: delta.height, in: lens, inverted: input.frame.appearance.cloud.invertLook,
                    sensitivity: lookSensitivity)
        input.motion.steer(to: camera, dragging: true)
    }

    private func startClock() {
        guard let clock, !clock.isRunning(self) else { return }
        clock.run(self) { [weak self] time in self?.advance(at: time) ?? false }
    }

    func moveKey(_ event: NSEvent) -> Bool {
        guard let input, input.frame.lens != nil, window?.firstResponder === self,
              event.modifierFlags.intersection([.command, .option]).isEmpty,
              !event.modifierFlags.contains(.control) || press?.look == true,
              let name = event.charactersIgnoringModifiers?.lowercased(),
              let key = GraphCloudRoam.Key(rawValue: name) else { return false }
        // Repeats arriving after focus loss must not restart a trip.
        guard !event.isARepeat else { return true }
        if !walk.active { GraphFrameTiming.input(.begin) }
        var camera = input.motion.camera ?? input.camera
        guard let lens = input.lens(at: camera) else { return false }
        lastClick = nil
        aim = nil
        input.hover(nil)
        camera.roam(at: lens.target)
        input.motion.startRoaming(at: camera, exploring: input.navigation.exploring)
        let now = CACurrentMediaTime()
        if !walk.active { firstStep = now }
        walk.fast = event.modifierFlags.contains(.shift)
        walk.press(key, code: event.keyCode, at: now)
        startClock()
        return true
    }

    func releaseKey(_ event: NSEvent) -> Bool {
        // A very quick tap can end before the first display callback.
        if let began = firstStep { _ = advance(at: max(began + 1 / 30, CACurrentMediaTime())) }
        return walk.release(event.keyCode)
    }

    private func advance(at time: TimeInterval) -> Bool {
        guard let input, window?.isKeyWindow == true, window?.firstResponder === self,
              input.exploring, input.navigation.current.scope == input.request.scope,
              input.navigation.current.selected == input.selected,
              var camera = input.motion.camera, var lens = input.lens(at: camera) else {
            stopInput(commit: false)
            return false
        }
        firstStep = nil
        // Match event uptime, independent of the display link's future target.
        let sampleTime = CACurrentMediaTime() - turn.delay
        let delta = turn.delta(at: input.animateCloud ? sampleTime : .infinity)
        if delta != .zero {
            camera.look(dx: delta.width, dy: delta.height, in: lens, inverted: input.frame.appearance.cloud.invertLook,
                        sensitivity: lookSensitivity)
            if let turned = input.lens(at: camera) { lens = turned }
        }
        if walk.active {
            let travel = walk.advance(to: time, lens: lens, neighborhood: input.frame.neighborhoodScale,
                                      smooth: input.animateCloud, speedMultiplier: movementSpeed)
            if travel != .zero { camera.roam(at: lens.target + travel) }
        }
        input.motion.steer(to: camera, dragging: true)
        guard !walk.active else { return true }
        walk = GraphCloudRoam()
        guard !turn.pending else { return true }
        if press?.moved != true { input.finishDrag() }
        return false
    }
}

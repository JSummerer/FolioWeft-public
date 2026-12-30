import AppKit
import ApplicationServices
import Darwin
import Foundation
import ScreenCaptureKit

let usage = """
usage: acceptance-ui.swift <pid> <built executable path> <command>

  activate                         Bring the target process to the foreground.
  shortcut <menu> <item>           Read an enabled menu item’s key equivalent.
  press-menu <menu> <item> ...     Invoke a menu command in the target application.
  resize <window> <width> <height> Resize the target window in points.
  center-built-in <window> [w h]   Center current or planned frame on the built-in display.
  center-other-scale <window>      Move an owned window to a display with a different scale, if available.
  close-window <window>            Press an owned window's red close button.
  window-layer <window>            Read one owned native window's display level.
  writing-windows <png>            Capture only the owned reader and Quick Edit together.
  workspace                        Print native window and screen geometry in points and display scale.
  window-id [path]                 Print the owned window number for a scoped screenshot.
  tree [max-depth]                 Print the AX tree, with window and element frames.
  controls [max-depth]             Omit individual link children in the Markdown text area.
  get <path> <attribute>           Read role, title, description, value, identifier, enabled or focused.
  increment|decrement <path>       Move an AXSlider one step.
  press <path> [identifier]        Invoke AXPress after checking the optional identifier.
  focus <path>                     Set AXFocused.
  select <path>                    Select a row or item.
  set-text <path> <text>           Set an editable AXValue.
  caret-before <path> <text>       Place the caret before unique text in an AXValue.
  select-text <path> <text>        Select unique text in an AXValue.
  drag-text <path> <text>          Drag across single-line text by its visible glyphs.
  text-bounds <path> <text>        Check and report the bounds of visible text.
  visible-range <path>             Report visible UTF-16 offsets without changing the selection.
  click-text <path> <text>         Single-click unique visible text in an AXValue.
  right-click-text <path> <text>   Open the context menu on unique visible text.
  type <text>                      Type into the focused control of the target process.
  key <key> [modifier ...]         Post a key to the target process.
  click <x> <y>                    Click inside a target window.
  timed-click <x> <y>              Report uptime just before releasing a single click.
  right-click <x> <y>              Open a context menu in a target window.
  hover <x> <y> [<x> <y> ...]      Move over one or more points of the frontmost target window.
  drag <x1> <y1> <x2> <y2> [steps]  Drag within a single target window, normally in 12 steps.
  scroll-graph <path> <x> <y> <delta> <steps>  Scroll the foreground 3D canvas under the pointer.
  move-tool <path> <before-path>    Reorder tools in the focused formatting preferences.
  observe-drag <dx> <dy> <path> <id> ...  Drag the first control and sample AX centers.
  observe-place <dx> <dy> <path> <id> ... Option-drag the first control and sample AX centers.

Paths are zero-based child indices from the latest tree, such as 0/1/2.
Coordinates are global macOS points in the same coordinate system as AX frames.
Keys: return, tab, escape, space, up, down, left, right, delete, a, c, f, n, o, s, v, w, z.
Modifiers: command, shift, option, control.
"""

struct DriverError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

let displayAttributes: [(String, String)] = [
    ("role", kAXRoleAttribute), ("title", kAXTitleAttribute),
    ("description", kAXDescriptionAttribute), ("value", kAXValueAttribute),
    ("identifier", kAXIdentifierAttribute)
]

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return result == .success ? value : nil
}

func elements(_ element: AXUIElement, _ name: String) -> [AXUIElement] {
    attribute(element, name) as? [AXUIElement] ?? []
}

func attributeText(_ value: CFTypeRef) -> String? {
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute),
          let size = attribute(element, kAXSizeAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(),
          CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var origin = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
          AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
    return CGRect(origin: origin, size: dimensions)
}

// Only the desktop verification driver needs the native ID of an AX window.
@_silgen_name("_AXUIElementGetWindow")
private func nativeWindowID(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

@_silgen_name("CGEventSetWindowLocation")
private func setMouseWindowLocation(_ event: CGEvent, _ point: CGPoint)

func textRange(_ text: String, in element: AXUIElement) throws -> NSRange {
    guard !text.isEmpty, let value = attribute(element, kAXValueAttribute) as? NSString else {
        throw DriverError("Matching text requires a nonempty string and a readable AXValue.")
    }
    let match = value.range(of: text, options: .literal)
    guard match.location != NSNotFound else {
        throw DriverError("The AXValue does not contain \(String(reflecting: text)).")
    }
    let remainder = NSRange(location: NSMaxRange(match), length: value.length - NSMaxRange(match))
    guard value.range(of: text, options: .literal, range: remainder).location == NSNotFound else {
        throw DriverError("The AXValue contains more than one occurrence of \(String(reflecting: text)).")
    }
    return match
}

struct Target {
    let pid: pid_t
    let executable: URL
    let application: AXUIElement

    init(pid: pid_t, executablePath: String) throws {
        self.pid = pid
        executable = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath()
        application = AXUIElementCreateApplication(pid)
        guard ["FolioWeft", "FolioWeftApp"].contains(executable.lastPathComponent),
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw DriverError("Supply the path to the built FolioWeft or FolioWeftApp executable.")
        }
        try verify()
        guard AXIsProcessTrusted() else {
            throw DriverError("This runner needs macOS Accessibility access.")
        }
        AXUIElementSetMessagingTimeout(application, 2)
    }

    func verify() throws {
        // Darwin's PROC_PIDPATHINFO_MAXSIZE is 4 * MAXPATHLEN, but that macro is unavailable in Swift.
        var path = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        let length = path.withUnsafeMutableBufferPointer {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        let runningPath = length > 0 ? URL(fileURLWithPath: String(cString: path)) : nil
        guard runningPath?.resolvingSymlinksInPath().path == executable.path else {
            throw DriverError("PID \(pid) is not running \(executable.path).")
        }
    }

    func activate() throws {
        try verify()
        guard let running = NSRunningApplication(processIdentifier: pid) else {
            throw DriverError("FolioWeft PID \(pid) is not registered as a running application.")
        }
        if running.isActive { return }
        _ = running.activate(options: [])
        try check(AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString,
                                               kCFBooleanTrue), "Activate FolioWeft")
        if let window = windows().first { _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
        let deadline = Date().addingTimeInterval(3)
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
            if running.isActive { return }
        } while Date() < deadline
        throw DriverError("FolioWeft PID \(pid) did not become the foreground application.")
    }

    func shortcut(menu: String, item: String) throws -> String {
        guard let value = attribute(application, kAXMenuBarAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID(),
              let top = children(value as! AXUIElement).first(where: {
                  attribute($0, kAXTitleAttribute) as? String == menu
              }),
              let list = children(top).first,
              let entry = children(list).first(where: {
                  attribute($0, kAXTitleAttribute) as? String == item
              }),
              (attribute(entry, kAXEnabledAttribute) as? NSNumber)?.boolValue == true,
              let character = attribute(entry, kAXMenuItemCmdCharAttribute) as? String else {
            throw DriverError("No enabled shortcut for \(menu) > \(item).")
        }
        return character
    }

    func pressMenu(_ titles: [String]) throws {
        guard let bar = attribute(application, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else {
            throw DriverError("No accessible application menu.")
        }
        var parent = bar as! AXUIElement
        for (index, title) in titles.enumerated() {
            let entries = children(parent)
            guard let item = entries.first(where: { attribute($0, kAXTitleAttribute) as? String == title }) else {
                let options = entries.compactMap { attribute($0, kAXTitleAttribute) as? String }
                throw DriverError("Could not find \(title) in \(options).")
            }
            if index == titles.count - 1 {
                guard (attribute(item, kAXEnabledAttribute) as? NSNumber)?.boolValue == true else {
                    throw DriverError("Disabled menu item: \(title).")
                }
                try verify()
                try check(AXUIElementPerformAction(item, kAXPressAction as CFString), "Press \(title)")
            } else {
                guard let list = children(item).first else { throw DriverError("Missing submenu for \(title).") }
                parent = list
            }
        }
    }

    func owns(_ element: AXUIElement) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(element, &owner) == .success && owner == pid
    }

    func windows() -> [AXUIElement] {
        var result = elements(application, kAXWindowsAttribute).filter { window in
            owns(window) && !CFEqual(window, application)
        }
        // A background app can expose its main window while AXWindows is empty.
        if result.isEmpty, let main = attribute(application, kAXMainWindowAttribute),
           CFGetTypeID(main) == AXUIElementGetTypeID() {
            let window = main as! AXUIElement
            if owns(window), attribute(window, kAXRoleAttribute) as? String == kAXWindowRole {
                result.append(window)
            }
        }
        // A transient Writing Tools affordance can be inserted or dismissed
        // between a tree query and an action. Keep the reader's AX path stable.
        if let index = result.firstIndex(where: { attribute($0, kAXIdentifierAttribute) as? String == "reader" }),
           index != 0 { result.insert(result.remove(at: index), at: 0) }
        return result
    }

    func children(_ element: AXUIElement) -> [AXUIElement] {
        if CFEqual(element, application) { return windows() }
        return elements(element, kAXChildrenAttribute).filter { child in
            guard owns(child), !CFEqual(child, element) else { return false }
            return attribute(child, kAXRoleAttribute) as? String != (kAXApplicationRole as String)
        }
    }

    func element(at path: String) throws -> AXUIElement {
        var element = application
        if path == "app" { return element }
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            let children = children(element)
            guard let index = Int(component), children.indices.contains(index) else {
                throw DriverError("AX path \(path) was not found. Read the current tree.")
            }
            element = children[index]
        }
        return element
    }

    func tree(maxDepth: Int, controlsOnly: Bool) {
        let nodeLimit = 600
        var remaining = nodeLimit
        func visit(_ element: AXUIElement, path: String, ancestors: [AXUIElement]) {
            guard remaining > 0, !ancestors.contains(where: { CFEqual($0, element) }) else { return }
            remaining -= 1
            let depth = ancestors.count
            let skipDocument = controlsOnly && attribute(element, kAXIdentifierAttribute) as? String == "markdown-editor"
            var fields = displayAttributes.compactMap { label, name -> String? in
                if skipDocument, name == kAXValueAttribute { return nil }
                guard let value = attribute(element, name),
                      let content = attributeText(value), !content.isEmpty else { return nil }
                let summary = content.count > 240 ? String(content.prefix(240)) + "…" : content
                return "\(label)=\(String(reflecting: summary))"
            }
            if let rect = frame(element) {
                fields.append(String(format: "frame=(%.1f,%.1f %.1fx%.1f)",
                                     rect.minX, rect.minY, rect.width, rect.height))
            }
            print(String(repeating: "  ", count: depth) + path + " " + fields.joined(separator: " "))
            guard depth < maxDepth else { return }
            if skipDocument { return }
            for (index, child) in children(element).enumerated() {
                let childPath = path == "app" ? String(index) : "\(path)/\(index)"
                visit(child, path: childPath, ancestors: ancestors + [element])
            }
        }
        visit(application, path: "app", ancestors: [])
        if remaining == nodeLimit - 1, maxDepth > 0 { print("FolioWeft exposes no AX windows.") }
        if remaining == 0 { print("Tree reached its \(nodeLimit)-node limit.") }
    }

    func mouse(from start: CGPoint, to end: CGPoint?, hover: Bool = false, secondary: Bool = false,
               option: Bool = false, doubleClick: Bool = false, steps: Int = 12, whileHeld: (() -> Void)? = nil) throws {
        let matches = windows().compactMap { window -> (AXUIElement, CGRect)? in
            guard let rect = visibleFrame(of: window), rect.contains(start), rect.contains(end ?? start) else {
                return nil
            }
            let sheets = children(window).filter { attribute($0, kAXRoleAttribute) as? String == kAXSheetRole as String }
            if let sheet = sheets.first {
                guard let frame = visibleFrame(of: sheet), frame.contains(start), frame.contains(end ?? start)
                else { return nil }
                return (sheet, frame)
            }
            return (window, rect)
        }
        guard matches.count == 1, let (window, rect) = matches.first else {
            throw DriverError("Mouse points must lie inside one visible target window.")
        }
        if hover {
            try verifyPointer(at: start)
            guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: start,
                                     mouseButton: .left) else { throw DriverError("Could not create pointer movement.") }
            try verify()
            move.post(tap: .cghidEventTap)
        } else {
            try mouse(from: start, to: end, in: window, frame: rect, secondary: secondary,
                      option: option, steps: steps, whileHeld: whileHeld)
            if doubleClick {
                try mouse(from: start, to: nil, in: window, frame: rect, secondary: false, clickCount: 2, whileHeld: nil)
            }
        }
    }

    /// Moves and scroll events need hit testing by the window server.
    /// Button events remain process-addressed.
    private func verifyPointer(at start: CGPoint) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw DriverError("Pointer input requires the target to be active.")
        }
        var hit: AXUIElement?
        var owner: pid_t = 0
        let result = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(start.x),
                                                      Float(start.y), &hit)
        guard result == .success, let hit else {
            throw DriverError("Pointer target is obscured. Accessibility hit test failed (\(result.rawValue)).")
        }
        guard AXUIElementGetPid(hit, &owner) == .success, owner == pid else {
            throw DriverError("Pointer target is obscured. The hit belongs to another or unknown process.")
        }
    }

    /// Exercise a continuous scroll only inside the verified graph.
    func scrollGraph(_ path: String, at point: CGPoint, delta: Int32, steps: Int) throws {
        let canvas = try element(at: path)
        guard attribute(canvas, kAXIdentifierAttribute) as? String == "graph-3d-canvas",
              let area = frame(canvas), area.contains(point), (-40...40).contains(delta),
              (1...160).contains(steps), owns(canvas) else {
            throw DriverError("Expected a visible graph canvas, point and bounded scroll.")
        }
        try mouse(from: point, to: nil, hover: true)
        Thread.sleep(forTimeInterval: 0.06)
        for _ in 0..<steps {
            guard let cursor = CGEvent(source: nil)?.location, hypot(cursor.x - point.x, cursor.y - point.y) < 2,
                  let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: delta, wheel2: 0, wheel3: 0) else {
                throw DriverError("Expected the pointer on the graph and a scroll event.")
            }
            event.location = point
            try verify()
            try verifyPointer(at: point)
            event.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.016)
        }
    }

    /// Settings overlaps the reader. Address the verified list window by
    /// identity instead of relaxing the single-window rule for coordinate drags.
    func moveTool(_ path: String, before target: String) throws {
        func row(_ path: String) throws -> (list: AXUIElement, frame: CGRect) {
            let item = try element(at: path)
            guard (attribute(item, kAXIdentifierAttribute) as? String)?.hasPrefix("settings-advanced-") == true,
                  let row = attribute(item, kAXParentAttribute),
                  CFGetTypeID(row) == AXUIElementGetTypeID() else { throw DriverError("Expected an Advanced tool.") }
            var parent = row as! AXUIElement
            for _ in 0..<4 {
                guard owns(parent), let next = attribute(parent, kAXParentAttribute),
                      CFGetTypeID(next) == AXUIElementGetTypeID() else { break }
                if attribute(parent, kAXRoleAttribute) as? String == kAXRowRole as String, let rect = frame(parent) {
                    return (next as! AXUIElement, rect)
                }
                parent = next as! AXUIElement
            }
            throw DriverError("Missing formatting preference row.")
        }
        let source = try row(path), destination = try row(target)
        guard CFEqual(source.list, destination.list), owns(source.list),
              let value = attribute(source.list, kAXWindowAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID(),
              let focused = attribute(application, kAXFocusedWindowAttribute), CFEqual(value, focused),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            throw DriverError("Use two tools from one focused list.")
        }
        let window = value as! AXUIElement
        let start = CGPoint(x: source.frame.maxX - 13, y: source.frame.midY)
        let end = CGPoint(x: destination.frame.maxX - 13, y: destination.frame.minY + 2)
        guard owns(window), windows().contains(where: { CFEqual($0, window) }),
              let rect = visibleFrame(of: window), rect.contains(start), rect.contains(end),
              let bounds = frame(source.list), bounds.contains(start), bounds.contains(end) else {
            throw DriverError("Both formatting rows must be visible.")
        }
        try mouse(from: start, to: end, in: window, frame: rect, secondary: false, whileHeld: nil)
    }

    private func visibleFrame(of window: AXUIElement) -> CGRect? {
        guard (attribute(window, kAXMinimizedAttribute) as? NSNumber)?.boolValue != true else { return nil }
        return frame(window)
    }

    private func mouse(from start: CGPoint, to end: CGPoint?, in window: AXUIElement, frame: CGRect,
                       secondary: Bool, option: Bool = false, clickCount: Int = 1,
                       steps: Int = 12, whileHeld: (() -> Void)?) throws {
        var windowID: CGWindowID = 0
        try check(nativeWindowID(window, &windowID), "Read the native window number")
        guard windowID > 0 else { throw DriverError("The target has no native window number.") }

        try postMouse(secondary ? .rightMouseDown : .leftMouseDown, at: start, windowID: windowID, frame: frame, option: option, clickCount: clickCount)
        Thread.sleep(forTimeInterval: 0.1)
        if let end {
            for step in 1...steps {
                let fraction = CGFloat(step) / CGFloat(steps)
                let point = CGPoint(x: start.x + (end.x - start.x) * fraction,
                                    y: start.y + (end.y - start.y) * fraction)
                try postMouse(.leftMouseDragged, at: point, windowID: windowID, frame: frame, option: option)
                Thread.sleep(forTimeInterval: 0.015)
            }
        }
        whileHeld?()
        try postMouse(secondary ? .rightMouseUp : .leftMouseUp, at: end ?? start, windowID: windowID, frame: frame, option: option, clickCount: clickCount)
        Thread.sleep(forTimeInterval: 0.1)
    }

    private func postMouse(_ type: NSEvent.EventType, at point: CGPoint, windowID: CGWindowID, frame: CGRect,
                           option: Bool, clickCount: Int = 1) throws {
        let windowLocation = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        let appKitLocation = CGPoint(x: windowLocation.x, y: frame.height - windowLocation.y)
        guard let event = NSEvent.mouseEvent(with: type, location: appKitLocation, modifierFlags: option ? .option : [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: Int(windowID), context: nil, eventNumber: 1,
                                              clickCount: clickCount, pressure: 1)?.cgEvent else {
            throw DriverError("Could not create mouse event.")
        }
        event.location = point
        setMouseWindowLocation(event, windowLocation)
        try verify()
        event.postToPid(pid)
    }

    func bounds(of glyph: NSRange, in element: AXUIElement) throws -> CGRect {
        var character = CFRange(location: glyph.location, length: glyph.length)
        var result: CFTypeRef?
        guard let range = AXValueCreate(.cfRange, &character) else {
            throw DriverError("Could not create the AX text range.")
        }
        try check(AXUIElementCopyParameterizedAttributeValue(element,
                                                             kAXBoundsForRangeParameterizedAttribute as CFString,
                                                             range, &result), "Read AXBoundsForRange")
        var bounds = CGRect.zero
        guard let result, CFGetTypeID(result) == AXValueGetTypeID(),
              AXValueGetValue(result as! AXValue, .cgRect, &bounds), !bounds.isEmpty,
              bounds.midX.isFinite, bounds.midY.isFinite,
              let value = attribute(element, kAXWindowAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw DriverError("The matched text has no visible AX bounds in a target window.")
        }

        let window = value as! AXUIElement
        let point = CGPoint(x: bounds.midX, y: bounds.midY)
        guard owns(window), windows().contains(where: { CFEqual($0, window) }),
              let windowFrame = visibleFrame(of: window), windowFrame.contains(point),
              frame(element)?.contains(point) == true else {
            throw DriverError("The matched text must be visible inside its target window.")
        }
        return bounds
    }

    func clickText(_ text: String, in element: AXUIElement, drag: Bool, secondary: Bool) throws {
        let match = try textRange(text, in: element)
        func glyph(_ offset: Int) throws -> CGRect {
            let range = (text as NSString).rangeOfComposedCharacterSequence(at: offset)
            return try bounds(of: NSRange(location: match.location + range.location, length: range.length), in: element)
        }
        if drag {
            let first = try glyph(0), last = try glyph(match.length - 1)
            try mouse(from: CGPoint(x: first.minX + 0.5, y: first.midY), to: CGPoint(x: last.maxX - 0.5, y: last.midY))
        } else {
            let rect = try glyph(match.length / 2)
            try mouse(from: CGPoint(x: rect.midX, y: rect.midY), to: nil, secondary: secondary)
        }
    }

    func postKey(_ code: CGKeyCode, flags: CGEventFlags = [], text: String? = nil) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
            throw DriverError("Could not create keyboard events.")
        }
        if let text {
            let units = Array(text.utf16)
            units.withUnsafeBufferPointer {
                down.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
            }
        }
        down.flags = flags
        up.flags = flags
        try verify()
        down.postToPid(pid)
        up.postToPid(pid)
    }

    func postShortcut(_ code: CGKeyCode, letter: String, modifiers: NSEvent.ModifierFlags) throws {
        // A command-line AppKit sender must leave keyboard focus with the app under test.
        NSApplication.shared.setActivationPolicy(.prohibited)
        try activate()
        let windowNumber = try shortcutWindowNumber()
        let characters = modifiers.contains(.shift) ? letter.uppercased() : letter
        // AppKit matches the menu equivalent when the event carries its target window.
        for type: NSEvent.EventType in [.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: windowNumber, context: nil,
                                                characters: characters, charactersIgnoringModifiers: characters,
                                                isARepeat: false, keyCode: code)?.cgEvent else {
                throw DriverError("Could not create a shortcut event for FolioWeft.")
            }
            try verify()
            event.postToPid(pid)
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func shortcutWindowNumber() throws -> Int {
        for name in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            guard let value = attribute(application, name), CFGetTypeID(value) == AXUIElementGetTypeID() else {
                continue
            }
            let window = value as! AXUIElement
            guard owns(window), attribute(window, kAXRoleAttribute) as? String == (kAXWindowRole as String),
                  (attribute(window, kAXMinimizedAttribute) as? NSNumber)?.boolValue != true else {
                continue
            }
            var windowID: CGWindowID = 0
            if nativeWindowID(window, &windowID) == .success, windowID > 0 { return Int(windowID) }
        }
        throw DriverError("FolioWeft has no owned focused or main window for the shortcut.")
    }
}

func check(_ result: AXError, _ operation: String) throws {
    guard result == .success else {
        throw DriverError("\(operation) returned AX error \(result.rawValue).")
    }
}

func point(_ x: String, _ y: String) throws -> CGPoint {
    guard let x = Double(x), let y = Double(y), x.isFinite, y.isFinite else {
        throw DriverError("Mouse coordinates must be finite numbers.")
    }
    return CGPoint(x: x, y: y)
}

// Two separate screen grabs cannot show whether a floating editor actually
// covers a passage. Allow only these two exact window IDs, never the desktop.
@available(macOS 14, *)
func writingWindows(_ target: Target, output: URL) async throws {
    let ids = try ["reader", "quick-edit"].map { identifier -> CGWindowID in
        var id: CGWindowID = 0
        guard let window = target.windows().first(where: {
            attribute($0, kAXIdentifierAttribute) as? String == identifier
        }), target.owns(window), nativeWindowID(window, &id) == .success, id > 0 else {
            throw DriverError("Missing FolioWeft window \(identifier).")
        }
        return id
    }
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    let windows = content.windows.filter { ids.contains($0.windowID) && $0.owningApplication?.processID == target.pid }
    let bounds = windows.reduce(CGRect.null) { $0.union($1.frame) }
    guard windows.count == 2, let display = content.displays.first(where: { $0.frame.contains(bounds) })
    else { throw DriverError("Both writing windows must fit on one display.") }
    let filter = SCContentFilter(display: display, including: windows)
    let config = SCStreamConfiguration()
    config.showsCursor = false
    config.sourceRect = bounds.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
    config.width = Int(bounds.width * CGFloat(filter.pointPixelScale))
    config.height = Int(bounds.height * CGFloat(filter.pointPixelScale))
    try target.verify()
    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw DriverError("Could not encode the writing windows.")
    }
    try target.verify()
    try png.write(to: output, options: .withoutOverwriting)
}

func run(_ args: [String]) throws {
    if args == ["--help"] { print(usage); return }
    guard args.count >= 3, let pid = pid_t(args[0]), pid > 0 else { throw DriverError(usage) }
    let target = try Target(pid: pid, executablePath: args[1])
    let operands = Array(args.dropFirst(3))
    switch args[2] {
    case "activate" where operands.isEmpty:
        try target.activate()
    case "shortcut" where operands.count == 2:
        print(try target.shortcut(menu: operands[0], item: operands[1]))
    case "press-menu" where operands.count >= 2:
        try target.pressMenu(operands)
    case "resize" where operands.count == 3:
        let window = try target.element(at: operands[0])
        let dimensions = try point(operands[1], operands[2])
        var size = CGSize(width: dimensions.x, height: dimensions.y)
        guard target.windows().contains(where: { CFEqual($0, window) }), size.width > 0, size.height > 0,
              let value = AXValueCreate(.cgSize, &size) else { throw DriverError("Expected an owned window and size.") }
        try check(AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value), "Resize window")
    case "center-built-in" where operands.count == 1 || operands.count == 3,
         "center-other-scale" where operands.count == 1, "close-window" where operands.count == 1,
         "window-layer" where operands.count == 1:
        let window = try target.element(at: operands[0])
        guard target.windows().contains(where: { CFEqual($0, window) }), target.owns(window),
              let rect = frame(window) else { throw DriverError("Expected an owned window.") }
        if args[2] == "close-window" {
            guard let button = attribute(window, kAXCloseButtonAttribute),
                  CFGetTypeID(button) == AXUIElementGetTypeID(), target.owns(button as! AXUIElement) else {
                throw DriverError("The target has no close button.")
            }
            try target.verify()
            try check(AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString), "Close window")
        } else if args[2] == "window-layer" {
            var id: CGWindowID = 0
            guard nativeWindowID(window, &id) == .success, id > 0,
                  let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
                  let row = rows.first, row[kCGWindowOwnerPID as String] as? Int32 == pid,
                  let level = row[kCGWindowLayer as String] as? Int else { throw DriverError("No matching window.") }
            print(level)
        } else {
            let size = operands.count == 3 ? try point(operands[1], operands[2]) : CGPoint(x: rect.width, y: rect.height)
            guard size.x > 0, size.y > 0, let main = NSScreen.screens.first else { throw DriverError("Invalid frame.") }
            let builtIn = NSScreen.screens.first { screen in
                guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
                return CGDisplayIsBuiltin(id.uint32Value) != 0
            }
            let alternate = args[2] == "center-other-scale"
            let destination = alternate ? NSScreen.screens.first(where: {
                $0.backingScaleFactor != builtIn?.backingScaleFactor &&
                $0.visibleFrame.width >= size.x && $0.visibleFrame.height >= size.y
            }) : builtIn
            guard builtIn != nil, let screen = destination,
                  screen.visibleFrame.width >= size.x, screen.visibleFrame.height >= size.y else {
                print("Display unavailable at this size. Keeping the current position.")
                return
            }
            var point = CGPoint(x: (screen.visibleFrame.midX - size.x / 2).rounded(),
                                y: (main.frame.maxY - screen.visibleFrame.midY - size.y / 2).rounded())
            guard let value = AXValueCreate(.cgPoint, &point) else { throw DriverError("Invalid window position.") }
            try target.verify()
            try check(AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value), "Center window")
            print(point.x, point.y, screen.backingScaleFactor)
        }
    case "workspace" where operands.isEmpty:
        print("Reduce Motion", NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? "on" : "off")
        for screen in NSScreen.screens {
            print("Screen \(screen.localizedName), frame \(screen.frame), scale \(screen.backingScaleFactor)")
        }
        for window in target.windows() {
            if let frame = frame(window) { print("Window \(frame)") }
        }
    case "window-id" where operands.count <= 1:
        let windows = try operands.first.map { [try target.element(at: $0)] } ?? target.windows()
        var id: CGWindowID = 0
        guard windows.count == 1, target.owns(windows[0]), nativeWindowID(windows[0], &id) == .success, id > 0 else {
            throw DriverError("Expected one FolioWeft window.")
        }
        print(id)
    case "tree" where operands.count <= 1, "controls" where operands.count <= 1:
        let depth = operands.first.flatMap(Int.init) ?? (operands.isEmpty ? 12 : -1)
        guard (0...20).contains(depth) else { throw DriverError("Depth must be between 0 and 20.") }
        target.tree(maxDepth: depth, controlsOnly: args[2] == "controls")
    case "get" where operands.count == 2:
        let element = try target.element(at: operands[0])
        let name = operands[1] == "focused" ? kAXFocusedAttribute as String
            : operands[1] == "enabled" ? kAXEnabledAttribute as String
            : operands[1] == "selected-text" ? kAXSelectedTextAttribute as String
            : operands[1] == "help" ? kAXHelpAttribute as String
            : displayAttributes.first(where: { $0.0 == operands[1] })?.1
        guard let name,
              let value = attribute(element, name), let text = attributeText(value) else {
            throw DriverError("Attribute \(operands[1]) has no readable text value.")
        }
        print(text)
    case "increment" where operands.count == 1, "decrement" where operands.count == 1:
        let action = args[2] == "increment" ? kAXIncrementAction : kAXDecrementAction
        try check(AXUIElementPerformAction(try target.element(at: operands[0]), action as CFString), action)
    case "press" where operands.count == 1 || operands.count == 2:
        let element = try target.element(at: operands[0])
        if operands.count == 2, attribute(element, kAXIdentifierAttribute) as? String != operands[1] {
            throw DriverError("AX path \(operands[0]) changed identity. Read the current tree.")
        }
        try check(AXUIElementPerformAction(element, kAXPressAction as CFString), "AXPress")
    case "focus" where operands.count == 1:
        let element = try target.element(at: operands[0])
        try check(AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString,
                                               kCFBooleanTrue), "Set AXFocused")
    case "select" where operands.count == 1:
        let element = try target.element(at: operands[0])
        let result = AXUIElementSetAttributeValue(element, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        if result != .success {
            guard let value = attribute(element, kAXParentAttribute),
                  CFGetTypeID(value) == AXUIElementGetTypeID(),
                  target.owns(value as! AXUIElement) else {
                throw DriverError("Set AXSelected returned AX error \(result.rawValue).")
            }
            try check(AXUIElementSetAttributeValue(value as! AXUIElement,
                                                   kAXSelectedChildrenAttribute as CFString,
                                                   [element] as CFArray), "Set AXSelectedChildren")
        }
    case "set-text" where operands.count == 2:
        let element = try target.element(at: operands[0])
        try check(AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString,
                                               operands[1] as CFString), "Set AXValue")
    case "caret-before" where operands.count == 2, "select-text" where operands.count == 2:
        let element = try target.element(at: operands[0])
        let match = try textRange(operands[1], in: element)
        var selection = CFRange(location: match.location, length: args[2] == "select-text" ? match.length : 0)
        guard let range = AXValueCreate(.cfRange, &selection) else {
            throw DriverError("Could not create the AX caret range.")
        }
        try check(AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString,
                                               range), "Set AXSelectedTextRange")
    case "text-bounds" where operands.count == 2:
        let element = try target.element(at: operands[0])
        let match = try textRange(operands[1], in: element)
        let bounds = try target.bounds(of: match, in: element)
        print(bounds.minX, bounds.minY, bounds.width, bounds.height)
    case "visible-range" where operands.count == 1:
        let element = try target.element(at: operands[0])
        var range = CFRange()
        guard let value = attribute(element, kAXVisibleCharacterRangeAttribute),
              CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length > 0 else {
            throw DriverError("No visible character range in this control.")
        }
        print(range.location, range.location + range.length)
    case "click-text" where operands.count == 2, "drag-text" where operands.count == 2,
         "right-click-text" where operands.count == 2:
        try target.clickText(operands[1], in: target.element(at: operands[0]),
                             drag: args[2] == "drag-text", secondary: args[2] == "right-click-text")
    case "type" where operands.count == 1:
        guard operands[0].utf16.count <= 1000 else {
            throw DriverError("Type accepts at most 1,000 UTF-16 code units. Use set-text for longer input.")
        }
        for character in operands[0] {
            try target.postKey(0, text: String(character))
            Thread.sleep(forTimeInterval: 0.04)
        }
    case "key" where !operands.isEmpty:
        let keyCodes: [String: CGKeyCode] = [
            "return": 36, "tab": 48, "escape": 53, "space": 49, "up": 126, "page-down": 121,
            "equal": 24, "minus": 27, "down": 125, "left": 123, "right": 124, "delete": 51,
            "a": 0, "b": 11, "c": 8, "e": 14, "f": 3, "g": 5, "i": 34, "l": 37, "n": 45, "k": 40,
            "o": 31, "m": 46, "s": 1, "t": 17, "v": 9, "w": 13, "x": 7, "z": 6, "0": 29, "1": 18,
            "2": 19, "7": 26, "8": 28, "9": 25, ",": 43, "[": 33, "]": 30
        ]
        let modifiers: [String: (coreGraphics: CGEventFlags, appKit: NSEvent.ModifierFlags)] = [
            "command": (.maskCommand, .command), "shift": (.maskShift, .shift),
            "option": (.maskAlternate, .option), "control": (.maskControl, .control)
        ]
        let name = operands[0]
        guard let key = keyCodes[name] else { throw DriverError("Unknown key \(name).") }
        var coreGraphicsFlags: CGEventFlags = []
        var appKitFlags: NSEvent.ModifierFlags = []
        for name in operands.dropFirst() {
            guard let modifier = modifiers[name] else { throw DriverError("Unknown modifier \(name).") }
            coreGraphicsFlags.insert(modifier.coreGraphics)
            appKitFlags.insert(modifier.appKit)
        }
        // A bare virtual key posted to a PID can arrive without a KeyEquivalent.
        // Include the characters a native key event would carry, including function keys.
        let characters = ["up": "\u{f700}", "down": "\u{f701}", "left": "\u{f702}", "right": "\u{f703}",
                          "page-down": "\u{f72d}", "[": "[", "]": "]",
                          "escape": "\u{1b}", "return": "\r", "delete": "\u{7f}",
                          "tab": appKitFlags.contains(.shift) ? "\u{19}" : "\t", "equal": "=", "minus": "-", "0": "0"]
        if let letter = characters[name] {
            try target.postShortcut(key, letter: letter, modifiers: appKitFlags)
        } else if appKitFlags.contains(.command), name.count == 1 || name == "return" {
            try target.postShortcut(key, letter: name == "return" ? "\r" : name, modifiers: appKitFlags)
        } else {
            try target.postKey(key, flags: coreGraphicsFlags)
        }
    case "click" where operands.count == 2, "right-click" where operands.count == 2, "double-click" where operands.count == 2:
        try target.mouse(from: point(operands[0], operands[1]), to: nil, secondary: args[2] == "right-click",
                         doubleClick: args[2] == "double-click")
    case "timed-click" where operands.count == 2:
        try target.mouse(from: point(operands[0], operands[1]), to: nil,
                         whileHeld: { print(ProcessInfo.processInfo.systemUptime) })
    case "scroll-graph" where operands.count == 5:
        guard let delta = Int32(operands[3]), let steps = Int(operands[4]) else { throw DriverError("Invalid scroll.") }
        try target.scrollGraph(operands[0], at: point(operands[1], operands[2]), delta: delta, steps: steps)
    case "hover" where !operands.isEmpty && operands.count.isMultiple(of: 2):
        for i in stride(from: 0, to: operands.count, by: 2) {
            if i > 0 { Thread.sleep(forTimeInterval: 0.03) }
            // Validate ownership, visibility and focus again for every move.
            try target.mouse(from: point(operands[i], operands[i + 1]), to: nil, hover: true)
            if operands.count > 2 { print(ProcessInfo.processInfo.systemUptime) }
        }
    case "move-tool" where operands.count == 2:
        try target.moveTool(operands[0], before: operands[1])
    case "drag" where operands.count == 4 || operands.count == 5:
        guard let steps = Int(operands.count == 5 ? operands[4] : "12"), (1...240).contains(steps)
        else { throw DriverError("A drag needs 1 to 240 steps.") }
        try target.mouse(from: point(operands[0], operands[1]), to: point(operands[2], operands[3]), steps: steps)
    case "observe-drag", "observe-place":
        guard operands.count >= 4, operands.count.isMultiple(of: 2) else { throw DriverError(usage) }
        let delta = try point(operands[0], operands[1])
        let controls = try stride(from: 2, to: operands.count, by: 2).map { index in
            (try target.element(at: operands[index]), operands[index + 1])
        }
        func sample(_ phase: String) throws -> CGPoint {
            let points = try controls.map { element, identifier in
                guard attribute(element, kAXIdentifierAttribute) as? String == identifier,
                      let rect = frame(element), !rect.isEmpty else {
                    throw DriverError("Lost \(identifier) during \(phase).")
                }
                return CGPoint(x: rect.midX, y: rect.midY)
            }
            print(phase, points.map { "\($0.x) \($0.y)" }.joined(separator: " "))
            return points[0]
        }
        let start = try sample("before")
        let end = CGPoint(x: start.x + delta.x, y: start.y + delta.y)
        // Even if AX loses a control, finish the pointer gesture before reporting the failure.
        var heldError: Error?
        try target.mouse(from: start, to: end, option: args[2] == "observe-place") {
            Thread.sleep(forTimeInterval: 0.16)
            do { _ = try sample("held") } catch { heldError = error }
        }
        if let heldError { throw heldError }
        _ = try sample("released")
        Thread.sleep(forTimeInterval: 0.18)
        _ = try sample("later")
    default:
        throw DriverError(usage)
    }
}

do {
    let args = Array(CommandLine.arguments.dropFirst())
    if #available(macOS 14, *), args.count == 4, args[2] == "writing-windows",
       let pid = pid_t(args[0]), pid > 0 {
        let target = try Target(pid: pid, executablePath: args[1])
        try await writingWindows(target, output: URL(fileURLWithPath: args[3]))
    } else {
        try run(args)
    }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(EXIT_FAILURE)
}

import SwiftUI

/// Claim focus when the field actually attaches. Let AppKit handle text
/// editing and composition before intercepting navigation keys.
struct WorkspaceSearchField: NSViewRepresentable {
    @Binding var text: String
    var focusRequest = 0
    var focusOnAppear = true
    var fontSize: CGFloat = NSFont.systemFontSize
    let prompt: String
    let identifier: String
    var editing: (Bool) -> Void = { _ in }
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void

    final class Field: NSTextField, NSTextFieldDelegate {
        var controls: WorkspaceSearchField?
        var needsFocus = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if needsFocus { takeFocus() }
        }

        func takeFocus() {
            // A split pane can get several updates before it has a window.
            guard let window else { needsFocus = true; return }
            needsFocus = false
            if window.makeFirstResponder(self) { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }

        override func becomeFirstResponder() -> Bool {
            let accepted = super.becomeFirstResponder()
            if accepted {
                // AppKit selects the field editor before the first keystroke.
                DispatchQueue.main.async { [weak self] in
                    guard let self, currentEditor() != nil else { return }
                    controls?.editing(true)
                }
            }
            return accepted
        }

        func controlTextDidBeginEditing(_ notification: Notification) { controls?.editing(true) }
        func controlTextDidEndEditing(_ notification: Notification) { controls?.editing(false) }

        func controlTextDidChange(_ notification: Notification) {
            controls?.text = stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText(), let controls else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): controls.move(-1)
            case #selector(NSResponder.moveDown(_:)): controls.move(1)
            case #selector(NSResponder.insertNewline(_:)): controls.submit()
            case #selector(NSResponder.cancelOperation(_:)): controls.cancel()
            default: return false
            }
            return true
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.delegate = field
        field.controls = self
        field.needsFocus = focusOnAppear
        let font = NSFont.systemFont(ofSize: fontSize)
        field.placeholderAttributedString = NSAttributedString(
            string: prompt, attributes: [.foregroundColor: WorkspaceTheme.mutedNS, .font: font])
        field.textColor = WorkspaceTheme.textNS
        field.font = font
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.maximumNumberOfLines = 1
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.lineBreakMode = .byTruncatingMiddle
        field.focusRingType = .none
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityLabel(prompt)
        field.setAccessibilityIdentifier(identifier)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        if field.stringValue != text { field.stringValue = text }
        if let previous = field.controls, previous.focusRequest != focusRequest { field.takeFocus() }
        field.controls = self
    }

    static func dismantleNSView(_ field: Field, coordinator: ()) {
        field.delegate = nil
        field.controls = nil
    }
}

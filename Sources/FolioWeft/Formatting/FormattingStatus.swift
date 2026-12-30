import Foundation
import FolioWeftCore

struct FormattingStatus: Equatable {
    let tab: UUID?
    let restriction: String?
    enum Activity { case inspecting, typingLink, linking }
    let activity: Activity?
    private(set) var brush: MarkdownBrush?
    private(set) var tableCell: PreviewTable.Cell?
    private(set) var callout: CalloutKind?
    private(set) var canRemoveCallout = false
    private(set) var table: MarkdownState = .unavailable("Click in the note to insert a table.")
    private(set) var wikiLink: MarkdownState = .unavailable("Click in the note to insert a wikilink.")
    var wikiTitle: String { wikiLink == .on ? "Edit Wikilink…" : "Insert Wikilink…" }
    private let states: [MarkdownCommand: MarkdownState]

    init(tab: UUID, activity: Activity) {
        self.tab = tab
        self.activity = activity
        restriction = switch activity {
        case .inspecting: "Checking this selection…"
        case .typingLink: "Keep typing a note name or finish the link with ]]."
        case .linking: "Select a link with the arrow keys. Tab inserts it. Escape dismisses the suggestions."
        }
        states = [:]
    }

    init(tab: UUID? = nil, selection: MarkdownSelection? = nil) {
        self.tab = tab
        activity = nil
        states = selection.map { item in Dictionary(uniqueKeysWithValues:
            MarkdownCommand.all.map { ($0, item.plan($0).state) })
        } ?? [:]
        if let selection {
            brush = MarkdownBrush(sampling: selection)
            callout = selection.calloutKind
            if let callout { canRemoveCallout = selection.plan(.callout, kind: callout).state == .on }
            table = selection.tableState
            tableCell = selection.tableCell
            if let link = states[.link] { wikiLink = selection.wikiLinkState(for: link) }
        }
        if tab != nil && selection == nil {
            restriction = "Select one continuous range or a whole link."
        } else if states.values.allSatisfy({ !$0.enabled }) {
            restriction = selection?.restriction ?? states[.bold]?.reason
        } else {
            restriction = nil
        }
    }

    subscript(command: MarkdownCommand) -> MarkdownState {
        states[command] ?? .unavailable(tab == nil ? "Click in the note to format text." :
                                         restriction ?? "Select one complete text range.")
    }

    func title(_ command: MarkdownCommand) -> String {
        if command == .link && self[.link] == .on { return "Edit Link…" }
        return command.title
    }
}

/// A floating chooser may outlive its original selection. Commit only against
/// that selection, the original revision, mode and tab.
struct MarkdownSelectionRequest: Identifiable {
    let id = UUID()
    let tab: UUID
    let selection: MarkdownSelection
    let sourceMode: Bool
    var preferWiki = false

    func matches(_ current: MarkdownSelection) -> Bool {
        current.range == selection.range && current.syntax.document.path == selection.syntax.document.path
            && current.syntax.document.markdown.utf8.elementsEqual(selection.syntax.document.markdown.utf8)
    }
}

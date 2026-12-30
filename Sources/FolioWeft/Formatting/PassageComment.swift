import SwiftUI

/// A passage is followed by ordinary Markdown. Leave the existing note
/// untouched if it already ends with an empty paragraph.
extension MarkdownProjection {
    var commentStart: MarkdownChange? {
        guard let syntax, syntax.passageEnd != nil, syntax.blocks.last?.closed != false else { return nil }
        let count = source.utf16.count
        let newline = source.last(where: \.isNewline).map(String.init) ?? "\n"
        let needs = source.last?.isNewline == true ? (source.dropLast().last?.isNewline == true ? 0 : 1) : 2
        let space = String(repeating: newline, count: needs)
        return MarkdownChange(range: NSRange(location: count, length: 0), replacement: space,
                              selection: NSRange(location: count + space.utf16.count, length: 0))
    }
}

struct PassageCommentButton: View {
    let editor: MarkdownEditorConnection
    let tab: UUID

    var body: some View {
        Button {
            editor.host?.beginComment(in: tab)
        } label: {
            Label("Add Comment", systemImage: "square.and.pencil")
        }
        .buttonStyle(.borderless)
        .help("Start a paragraph below the saved passage")
        .accessibilityIdentifier("add-passage-comment")
    }
}

import Foundation

/// A snapshot of the owner's explicit choice in New Note. Source bytes are
/// preconditions for the link, never content to copy into the new file.
public enum NoteTemplate: Sendable {
    case blank
    case question
    case custom(MarkdownTemplate)
    case linkedIdea(path: VaultPath, saved: String)
    case readingNote(source: VaultPath, page: Int, bytes: Data)

    /// Keep the first writing position with the text that defines it.
    /// The editor uses UTF-16 offsets into the underlying Markdown.
    package func render(at destination: VaultPath) -> (markdown: String, offset: Int) {
        let opening: String
        var remainder = ""
        switch self {
        case .blank:
            opening = ""
        case .question:
            opening = "## Question\n\n"
            remainder = "\n\n## Evidence\n\n\n## Still unclear\n\n"
        case .custom(let template):
            return template.render(at: destination)
        case .linkedIdea(let path, _):
            opening = "\(path.markdownLink(from: destination))\n\n## Idea\n\n"
        case .readingNote(let source, let page, _):
            opening = "\(source.markdownLink(from: destination, page: page))\n\n## Notes\n\n"
        }
        return (opening + remainder, opening.utf16.count)
    }
}

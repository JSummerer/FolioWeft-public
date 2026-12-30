/// Read-only scopes for the owner's library. Only these fixed predicates enter
/// SQL. Search terms still go through the ordinary FTS tokenizer and bindings.
package enum LibraryFilter: CaseIterable, Sendable {
    case all, quickCaptures, savedPassages, pdfCitations, unresolved, noBacklinks

    func predicate(browsing: Bool) -> String {
        switch self {
        case .all:
            // With no query the original library opens on recent captures.
            browsing ? "(node.captured_at IS NOT NULL OR node.is_text_capture)" : "1"
        case .quickCaptures:
            "node.is_text_capture"
        case .savedPassages:
            "node.captured_at IS NOT NULL AND NOT node.is_text_capture"
        case .pdfCitations:
            "EXISTS (SELECT 1 FROM edge WHERE origin_path = node.path AND kind = 'citation')"
        case .unresolved:
            "EXISTS (SELECT 1 FROM issue WHERE issue.path = node.path AND destination IS NOT NULL)"
        case .noBacklinks:
            """
            node.kind = 'note' AND NOT EXISTS (
                SELECT 1 FROM edge WHERE target_path = node.path AND origin_path != node.path
            )
            """
        }
    }
}

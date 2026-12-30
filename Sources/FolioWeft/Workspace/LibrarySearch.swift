import FolioWeftCore
import Foundation
import Observation

/// Keep the query and its last page with the vault. Only the visible
/// search panel owns the cancellable task that reads from the index.
@MainActor @Observable
final class LibrarySearch {
    private static let pageSize = 100

    struct Target: Hashable {
        let path: VaultPath
        var hit = 0
    }

    struct Item: Identifiable {
        let id: Target
        let match: VaultIndex.LibraryMatch
    }

    /// Keep a rendered list together with the request that produced its click targets.
    struct Results {
        var id = UUID()
        var rows: [VaultIndex.LibraryMatch] = []
        var terms: Set<String> = []
        var hasMore = false
        var cursor: Target?
        var expanded: [VaultPath: Int] = [:]

        func extraHits(for match: VaultIndex.LibraryMatch) -> Int {
            min(expanded[match.path] ?? 0, max(0, match.hits.count - 1))
        }

        // Give every keyboard destination its own top-level ID. A lazy stack
        // cannot scroll to a child of a file it has never rendered.
        var items: [Item] {
            rows.flatMap { match in
                (0...extraHits(for: match)).map { Item(id: Target(path: match.path, hit: $0), match: match) }
            }
        }
    }

    // A single reader bounds the work even if a query is already inside SQLite
    // when the next keystroke arrives. Cancelled requests skip the read.
    private actor Reader {
        let index: VaultIndex
        init(index: VaultIndex) { self.index = index }

        func matches(
            _ query: String, limit: Int, filter: LibraryFilter, properties: [LibraryProperty]
        ) throws -> VaultIndex.LibraryPage {
            try Task.checkCancellation()
            return try index.searchLibrary(query, limit: limit, filter: filter, properties: properties)
        }

        func choices(named name: String?, matching query: String, limit: Int) throws -> [String] {
            try Task.checkCancellation()
            return try index.propertyChoices(named: name, matching: query, limit: limit)
        }
    }

    private let reader: Reader
    private var limit = pageSize
    private(set) var results = Results()
    private(set) var previous: Results?
    var request: UUID { results.id }
    private(set) var pending = true
    var rows: [VaultIndex.LibraryMatch] { results.rows }
    var terms: Set<String> { results.terms }
    var hasMore: Bool { results.hasMore }
    private(set) var failed = false
    var selection: VaultPath? { results.cursor?.path }
    @ObservationIgnored private var submitOnArrival = false
    @ObservationIgnored private var offset = 0
    @ObservationIgnored private var lastPageUpdate: ContinuousClock.Instant?
    @ObservationIgnored private var pagesChangedDuringRead = false

    init(index: VaultIndex) { reader = Reader(index: index) }

    var query = "" {
        didSet { if query != oldValue { restart(keepVisible: !browsing) } }
    }

    var filter = LibraryFilter.all {
        didSet { if filter != oldValue { restart() } }
    }

    private(set) var properties: [LibraryProperty] = [] {
        didSet { if properties != oldValue { restart() } }
    }

    var browsing: Bool { query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var filtered: Bool { filter != .all || !properties.isEmpty }
    var showingRecents: Bool { browsing && !filtered }
    var selectedMatch: VaultIndex.LibraryMatch? { rows.first { $0.path == selection } ?? rows.first }
    var selectedLocation: PassageLocation? {
        guard let match = selectedMatch, let hit = results.cursor?.hit, match.hits.indices.contains(hit) else { return nil }
        return match.hits[hit].location
    }

    func choices(named name: String?, matching query: String, limit: Int) async throws -> [String] {
        try await reader.choices(named: name, matching: query, limit: limit)
    }

    func addProperty(_ field: LibraryProperty) {
        // More than one tag means the note must have them all. A presence
        // check supersedes specific values for the same field and vice versa.
        var next = properties
        next.removeAll { $0.nameKey == field.nameKey && ($0.value == nil || field.value == nil) }
        guard !next.contains(where: { $0.nameKey == field.nameKey && $0.valueKey == field.valueKey }) else { return }
        properties = next + [field]
    }

    func removeProperty(_ field: LibraryProperty) {
        properties.removeAll { $0 == field }
    }

    func clearFilters() {
        filter = .all
        properties = []
    }

    private func restart(keepVisible: Bool = false) {
        // Only ordinary typing may retain a visual copy. A changed filter or
        // index can remove an item's eligibility and must clear it immediately.
        let prior = keepVisible ? (previous ?? (rows.isEmpty ? nil : results)) : nil
        limit = Self.pageSize
        invalidate()
        results.cursor = nil
        previous = prior
    }

    /// Keep the cursor across an index refresh if the same result survives.
    /// A change to the query or filters starts from the first row instead.
    func invalidate() {
        endNavigation()
        previous = nil
        results = Results(cursor: selection.map { Target(path: $0) })
        failed = false
        pending = true
    }

    func showMore() {
        guard hasMore, !pending else { return }
        limit += Self.pageSize
        pending = true
        results.id = UUID()
    }

    /// Adding PDF matches does not invalidate displayed note revisions.
    /// Keep a pending Return and the cursor for the same query. Throttle
    /// intermediate updates so a large import cannot starve the search field.
    func pagesAvailable(finishing: Bool) {
        guard !browsing, filter == .all, properties.isEmpty else { return }
        let now = ContinuousClock.now
        if !finishing, let lastPageUpdate, now - lastPageUpdate < .seconds(1) { return }
        lastPageUpdate = now
        if pending {
            pagesChangedDuringRead = true
            return
        }
        pending = true
        results.id = UUID()
    }

    func endNavigation() {
        submitOnArrival = false
        offset = 0
    }

    func dismiss() {
        endNavigation()
        previous = nil
        results.expanded.removeAll()
        results.cursor?.hit = 0
    }

    func toggleMatches(for path: VaultPath) {
        guard let match = rows.first(where: { $0.path == path }), match.hits.count > 1 else { return }
        results.cursor = Target(path: path)
        if results.expanded.removeValue(forKey: path) == nil { results.expanded[path] = 5 }
    }

    func showMoreMatches(for path: VaultPath) {
        guard let count = results.expanded[path] else { return }
        results.expanded[path] = count + 10
    }

    func move(_ step: Int) {
        guard !rows.isEmpty else {
            if pending { offset += step }
            return
        }
        let items = results.items
        let current = items.firstIndex { $0.id == results.cursor } ?? 0
        results.cursor = items[(current + step % items.count + items.count) % items.count].id
    }

    func submit() -> IndexedNode? {
        guard let match = selectedMatch else {
            submitOnArrival = pending
            return nil
        }
        return match.node
    }

    /// A click may come from a row still on screen after the query changed.
    /// Only a successful open should move the next Return to that row.
    func open(_ node: IndexedNode, from id: UUID, using activate: (IndexedNode) -> Bool) -> Bool {
        guard id == request, !rows.isEmpty, activate(node) else { return false }
        if id == request { results.cursor = Target(path: node.path) }
        return true
    }

    /// The request changes even for A → B → A or a refreshed index. An early
    /// Return belongs only to the same query while its field still has focus.
    @discardableResult
    func load(_ id: UUID) async -> IndexedNode? {
        guard pending, id == request, !Task.isCancelled else { return nil }
        do {
            var page: VaultIndex.LibraryPage
            repeat {
                pagesChangedDuringRead = false
                page = try await reader.matches(query, limit: limit + 1, filter: filter, properties: properties)
                guard !Task.isCancelled, id == request else { return nil }
            } while pagesChangedDuringRead
            failed = false
            previous = nil
            results.hasMore = page.rows.count > limit
            results.rows = Array(page.rows.prefix(limit))
            results.terms = page.terms
            if let selected = selectedMatch {
                let hit = selection == selected.path ? results.cursor?.hit ?? 0 : 0
                results.cursor = Target(path: selected.path, hit: min(hit, results.extraHits(for: selected)))
            } else {
                results.cursor = nil
            }
            pending = false
            if offset != 0 { move(offset) }
            defer { endNavigation() }
            return submitOnArrival ? submit() : nil
        } catch {
            guard !Task.isCancelled, id == request else { return nil }
            dismiss()
            results = Results(id: id)
            failed = true
            pending = false
            return nil
        }
    }
}

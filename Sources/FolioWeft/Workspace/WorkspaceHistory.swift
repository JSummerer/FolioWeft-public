import Foundation

/// One trail per open vault. The editors own drafts, selections and undo.
/// A visit only needs the tab's lifetime and what was beside it on departure.
struct WorkspaceHistory {
    enum Direction { case back, forward }

    struct Place {
        let tab: UUID?
        let reader: ReaderPlacement?
        let graph: GraphScope?

        var isEmpty: Bool { tab == nil && reader == nil && graph == nil }

        func matches(_ other: Place) -> Bool {
            tab == other.tab && graph == other.graph && reader?.location == other.reader?.location
        }
    }

    private var past: [Place] = []
    private var future: [Place] = []
    private(set) var revision = 0

    // Page turns can bring the reader back to a recorded location without
    // adding a visit. Both the button and its action skip that location.
    func destination(_ direction: Direction, from current: Place) -> Place? {
        (direction == .back ? past : future).last { !$0.matches(current) }
    }

    mutating func visit(from origin: Place, to destination: Place) {
        guard !origin.matches(destination) else { return }
        revision += 1
        future.removeAll()
        if !origin.isEmpty {
            // The later visit knows what was selected last.
            if past.last?.matches(origin) == true { past.removeLast() }
            past.append(origin)
        }
        if past.count > 100 { past.removeFirst() }
    }

    mutating func didNavigate(_ direction: Direction, from origin: Place) {
        revision += 1
        if direction == .back {
            while past.last?.matches(origin) == true { past.removeLast() }
            past.removeLast()
            future.append(origin)
        } else {
            while future.last?.matches(origin) == true { future.removeLast() }
            future.removeLast()
            past.append(origin)
        }
    }

    mutating func relocateReaders(_ relocated: (ReaderPlacement) -> ReaderPlacement) {
        func moved(_ place: Place) -> Place {
            Place(tab: place.tab, reader: place.reader.map(relocated), graph: place.graph)
        }
        past = past.map(moved)
        future = future.map(moved)
    }

    /// Closing a tab deliberately ends that draft's lifetime. Opening the
    /// same filename later must never resurrect its old visits.
    mutating func removeVisits(where closed: (Place) -> Bool) {
        past.removeAll(where: closed)
        future.removeAll(where: closed)
    }
}

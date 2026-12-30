import Foundation
import FolioWeftCore

/// Filter the routes in a paragraph without throwing away the original
/// observation. Navigation rechecks the entire observation before a jump.
struct SourceUseList {
    struct Place: Identifiable {
        struct ID: Hashable {
            let path: VaultPath
            let start: Int
        }
        let use: SourceUse
        let paths: [Path]
        let linkedPassages: Set<VaultPath>
        var id: ID { ID(path: use.note, start: use.range.location) }
    }

    struct Path: Identifiable {
        let route: SourceUse.Route
        let id: String
        let number: Int
    }

    let writing: [Place]
    let saved: [Place]
    let unmatched: [Place]
    let savedByPage: [Int: [VaultPath]]

    init(_ uses: SourceUses, page: Int?) {
        var ids = Set<String>()
        func places(_ input: [SourceUse], captures: Bool) -> [Place] {
            input.compactMap { use in
                var number = 0
                let paths = use.routes.compactMap { route -> Path? in
                    guard page == nil || page == route.page,
                          (route.issue == nil && route.isCapture) == captures else { return nil }
                    var id: String
                    if route.issue != nil {
                        id = "unmatched-\(use.note.value)"
                    } else if route.isCapture {
                        id = "open-\(use.note.value)"
                    } else if let via = route.via {
                        id = "via-\(via.value)-\(use.note.value)"
                    } else {
                        id = "pdf-reference-\(route.page.map(String.init) ?? "file")-\(use.note.value)"
                    }
                    if !ids.insert(id).inserted { id += "-at-\(route.range.location)" }
                    number += 1
                    return Path(route: route, id: id, number: number)
                }
                guard !paths.isEmpty else { return nil }
                return Place(use: use, paths: paths, linkedPassages: Set(paths.compactMap(\.route.via)))
            }
        }
        writing = places(uses.places, captures: false)
        saved = places(uses.places, captures: true)
        unmatched = places(uses.unmatched, captures: false)
        var choices = [Int: [VaultPath]]()
        for place in saved {
            if let capture = uses.captures[place.use.note] {
                choices[capture.page, default: []].append(place.use.note)
            }
        }
        savedByPage = choices
    }
}

extension SourceUse.Route {
    var pageLabel: String { page.map { "Page \($0)" } ?? "Whole PDF" }

    func label(in uses: SourceUses) -> String {
        switch issue {
        case .ambiguous: return "Ambiguous link"
        case .invalidPage: return "Invalid page"
        case nil:
            if let via {
                return "\(pageLabel) via \(uses.captures[via]?.title ?? via.name)"
            }
            return pageLabel
        }
    }
}

extension SourceUses.Capture {
    var versionLabel: String {
        var parts = [String]()
        switch edition {
        case .changed: parts.append("PDF changed")
        case .unchanged: parts.append("Same PDF as saved")
        case .unknown: parts.append("Version not recorded")
        case .unavailable: parts.append("Version unavailable")
        }
        switch match {
        case .edited: parts.append("Quote edited")
        case .citationChanged: parts.append("Citation changed")
        case .pageOnly: parts.append("Page only")
        default: break
        }
        return parts.joined(separator: " · ")
    }
}

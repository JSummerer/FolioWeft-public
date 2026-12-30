import FolioWeftCore
import Foundation
import Observation

struct ReaderLocation: Codable, Equatable, Sendable {
    let path: VaultPath
    let page: Int
    let sourceID: UUID?

    /// A PDF outside the catalog is known by its path only.
    func following(_ isFormer: (VaultPath) -> Bool, to destination: VaultPath, sourceID id: UUID?) -> Self {
        sourceID == nil && isFormer(path) ? .init(path: destination, page: page, sourceID: id) : self
    }
}

struct ReaderPlacement: Codable, Sendable {
    let location: ReaderLocation
    let citation: ReaderLocation?
    var edition: String? = nil
    var selection: PDFReader.SavedSelection? = nil

    func following(_ isFormer: (VaultPath) -> Bool, to destination: VaultPath, sourceID: UUID?) -> Self {
        .init(location: location.following(isFormer, to: destination, sourceID: sourceID),
              citation: citation?.following(isFormer, to: destination, sourceID: sourceID), edition: edition, selection: selection)
    }
}

/// Relate a PDFKit page to a particular vault file and catalog identity.
/// Prepare a destination before changing either the active note or its page.
@MainActor
@Observable
final class WorkspaceReader {
    struct Prepared {
        let page: PDFReader.Prepared
        let sourceID: UUID?
        fileprivate let stamp: VaultTransaction.FileStamp?
        fileprivate var selection: PDFReader.SavedSelection?
    }

    let pdf = PDFReader()
    private let files: VaultTransaction
    private(set) var sourceID: UUID?
    private var missing: ReaderPlacement?
    @ObservationIgnored private var mountedStamp: VaultTransaction.FileStamp?
    var citation: ReaderLocation?

    init(files: VaultTransaction) { self.files = files }

    var location: ReaderLocation? {
        pdf.source.map { ReaderLocation(path: $0, page: pdf.page, sourceID: sourceID) } ?? missing?.location
    }

    var placement: ReaderPlacement? {
        missing ?? location.map {
            ReaderPlacement(location: $0, citation: citation, edition: pdf.digest, selection: pdf.savedSelection)
        }
    }

    nonisolated static func catalog(in files: VaultTransaction) throws -> SourceCatalog {
        try SourceCatalog.read(from: files)
    }

    func citationPlacement(for link: NoteLink?) -> ReaderPlacement? {
        guard let link else { return nil }
        let sourceID = try? Self.catalog(in: files).sources.first { $0.path == link.target }?.id
        let location = ReaderLocation(path: link.target, page: link.pdfPage ?? 1, sourceID: sourceID)
        return ReaderPlacement(location: location, citation: location)
    }

    private func resolvedPath(for location: ReaderLocation, catalog: SourceCatalog?) -> VaultPath {
        guard let id = location.sourceID,
              let registered = catalog?.sources.first(where: { $0.id == id })
        else { return location.path }
        return registered.path
    }

    func prepare(_ requested: VaultPath, page: Int, fallbackToFirstPage: Bool = false,
                 imported: VaultWriter.PDFImport? = nil, catalog: SourceCatalog? = nil) throws -> Prepared {
        let before = try? files.fileStamp(at: requested)
        let (path, currentBytes) = try files.readEntry(at: requested)
        guard let bytes = currentBytes else { throw ReaderError.missingFile(requested) }
        var stamp: VaultTransaction.FileStamp?
        if let before, before.supportsReuse, path.value.utf8.elementsEqual(requested.value.utf8) {
            guard try files.fileStamp(at: path) == before else { throw VaultTransactionError.conflict(path) }
            stamp = before
        }
        // Only reuse the background digest after checking the actual saved copy.
        if let imported, bytes != imported.bytes { throw VaultTransactionError.conflict(path) }
        let loadedCatalog = try catalog ?? Self.catalog(in: files)
        let sourceID = loadedCatalog.sources.first { $0.path == path }?.id
        let prepared = try pdf.prepare(path, bytes: bytes, page: page, fallbackToFirstPage: fallbackToFirstPage,
                                       verifiedDigest: imported?.digest)
        // A new edition cannot silently turn a selected phrase into a
        // whole-page capture. PDFReader will reject the old digest and ask.
        let samePage = pdf.source == path && pdf.page == page
        return Prepared(page: prepared, sourceID: sourceID, stamp: stamp, selection: samePage ? pdf.savedSelection : nil)
    }

    /// A tab that comes back brings its own selection, never the one of the tab before it.
    func returning(_ prepared: Prepared, to tab: ReaderPlacement?) -> Prepared {
        var next = prepared
        next.selection = nil
        if let tab, tab.location.page == prepared.page.number,
           tab.location.path == prepared.page.source || (tab.location.sourceID != nil && tab.location.sourceID == prepared.sourceID) {
            next.selection = tab.selection
        }
        return next
    }

    func prepareVisit(_ placement: ReaderPlacement) throws -> Prepared {
        let catalog = try? Self.catalog(in: files)
        let target = resolvedPath(for: placement.location, catalog: catalog)
        var prepared = try prepare(target, page: placement.location.page, catalog: catalog)
        if let edition = placement.edition, prepared.page.digest != edition {
            throw VaultTransactionError.conflict(target)
        }
        prepared.selection = placement.selection
        return prepared
    }

    func show(_ source: Prepared, citation: ReaderLocation? = nil) {
        pdf.show(source.page, restoring: source.selection)
        mountedStamp = source.stamp
        sourceID = source.sourceID
        self.citation = citation
        missing = nil
    }

    func open(_ requested: VaultPath, page: Int) throws {
        show(try prepare(requested, page: page))
    }

    /// Only a tab resume can reuse a mounted edition without reading bytes.
    /// A refresh, explicit jump, import or uncertain stamp always checks the file.
    private func prepareResume(
        _ target: VaultPath, placement: ReaderPlacement, fallbackToFirstPage: Bool, switchingTabs: Bool,
        catalog: SourceCatalog?
    ) throws -> Prepared {
        let number = placement.location.page
        if switchingTabs, let stamp = mountedStamp, let digest = placement.edition,
           let resolved = try? files.resolvedPath(at: target),
           resolved.value.utf8.elementsEqual(target.value.utf8),
           (try? files.fileStamp(at: target)) == stamp,
           let page = try pdf.reuse(target, digest: digest, page: number, fallbackToFirstPage: fallbackToFirstPage) {
            let loadedCatalog = try catalog ?? Self.catalog(in: files)
            let id = loadedCatalog.sources.first { $0.path == target }?.id
            return Prepared(page: page, sourceID: id, stamp: stamp)
        }
        return try prepare(target, page: number, fallbackToFirstPage: fallbackToFirstPage, catalog: catalog)
    }

    func restore(_ placement: ReaderPlacement?, fallbackToFirstPage: Bool, switchingTabs: Bool,
                 recheckingCapture: Bool = false) throws {
        guard let placement else {
            if switchingTabs {
                pdf.hide()
            } else {
                pdf.clear()
                mountedStamp = nil
            }
            sourceID = nil
            missing = nil
            citation = nil
            return
        }
        let location = placement.location
        let catalog = try? Self.catalog(in: files)
        let target = resolvedPath(for: location, catalog: catalog)
        do {
            var prepared = try prepareResume(target, placement: placement, fallbackToFirstPage: fallbackToFirstPage,
                                             switchingTabs: switchingTabs, catalog: catalog)
            // Check dormant pages lazily. Opening one tab must not load all
            // the books in the saved workspace.
            // A detached reading position cannot vouch for a different file.
            // A saved capture has its own citation and version warning.
            if switchingTabs, !recheckingCapture, let edition = placement.edition, prepared.page.digest != edition {
                try restore(nil, fallbackToFirstPage: false, switchingTabs: true)
                return
            }
            prepared.selection = placement.selection
            show(prepared, citation: placement.citation)
        } catch {
            pdf.clear()
            mountedStamp = nil
            sourceID = nil
            citation = placement.citation
            let missingLocation = ReaderLocation(path: target, page: location.page, sourceID: location.sourceID)
            missing = ReaderPlacement(location: missingLocation, citation: placement.citation,
                                      edition: placement.edition, selection: placement.selection)
            if case ReaderError.missingFile = error, fallbackToFirstPage { return }
            throw error
        }
    }
}

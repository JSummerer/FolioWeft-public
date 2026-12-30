import Foundation
import GRDB
import PDFKit

/// Bind an active request to a capture and its source. Do not retain an
/// entire log, extracted page or PDF in a request.
struct QuoteInput: Equatable, Sendable {
    let receipt: VaultActivity?
    let source: VaultPath?
    let sourceID: UUID?
    let stamp: VaultTransaction.FileStamp?
    /// On coarse volumes a stamp alone cannot detect an in-place replacement.
    let fallbackDigest: String?

    init(receipt: VaultActivity?, source: VaultPath?, files: VaultTransaction, catalog: SourceCatalog) throws {
        self.receipt = receipt
        let path = try source.flatMap { try files.resolvedPath(at: $0) } ?? source
        self.source = path
        sourceID = catalog.sources.first { $0.path == path }?.id
        stamp = try path.flatMap(files.fileStamp)
        fallbackDigest = try stamp?.supportsReuse == false
            ? path.flatMap(files.read).map(SourceObservation.digest) : nil
    }
}

/// Used on a worker, never retained across suspension or shared between
/// requests. Two passages in the same paper share one read and PDFDocument.
struct QuoteVerifier {
    let files: VaultTransaction
    private var sources: [VaultPath: (digest: String, document: PDFDocument?)] = [:]

    init(files: VaultTransaction) { self.files = files }

    mutating func check(
        _ input: QuoteInput, noteID: UUID?, capturedAt: Date?, quote: String?, page: Int?
    ) throws -> QuoteEvidence {
        try Task.checkCancellation()
        if let source = input.source, input.stamp != nil, sources[source] == nil {
            guard let bytes = try files.read(source), try files.fileStamp(at: source) == input.stamp else {
                throw EvidenceError.stale
            }
            let digest = SourceObservation.digest(of: bytes)
            if let expected = input.fallbackDigest, digest != expected { throw EvidenceError.stale }
            sources[source] = (digest, PDFDocument(data: bytes))
        }
        let file = input.source.flatMap { sources[$0] }
        func text() -> String? {
            guard let pdf = file?.document, !pdf.isLocked, pdf.allowsCopying,
                  let page, page > 0, page <= pdf.pageCount else { return nil }
            return pdf.page(at: page - 1)?.string
        }
        return QuoteEvidence.check(
            receipt: input.receipt, noteID: noteID, capturedAt: capturedAt,
            quote: quote, source: input.source, sourceID: input.sourceID, page: page,
            digest: file?.digest, pageText: text())
    }
}

extension VaultIndex {
    func quoteInputs(for selection: IndexedExplanation, db: Database, history: Data? = nil) throws
        -> [VaultPath: QuoteInput] {
        let passages = [selection.first, selection.second].filter(\.isPassage)
        guard !passages.isEmpty else { return [:] }
        let files = try VaultTransaction(root: root)
        let log = try captureHistory(for: history ?? files.read(VaultActivityFile.path) ?? Data())
        let catalog = try SourceCatalog.read(from: files)
        var inputs = [VaultPath: QuoteInput]()
        for passage in passages {
            let receipt = try passage.documentID.flatMap { id -> VaultActivity? in
                guard try Int.fetchOne(db, sql: "SELECT count(*) FROM node WHERE document_id = ?",
                                       arguments: [id.uuidString]) == 1 else { return nil }
                return log.captureReceipt(id)
            }
            inputs[passage.path] = try QuoteInput(receipt: receipt, source: passage.source, files: files, catalog: catalog)
        }
        return inputs
    }

    /// Run only after access validation. Read a shared PDF once for both notes,
    /// without holding the vault lock during PDFKit work. Revalidate afterwards.
    func verifyingQuotes(in selection: IndexedExplanation, expecting evidence: ExplanationEvidence) throws -> IndexedExplanation {
        guard !selection.quoteInputs.isEmpty else { return selection }
        let files = try VaultTransaction(root: root)
        var material = selection
        var verifier = QuoteVerifier(files: files)
        for note in [selection.first, selection.second] {
            guard let input = selection.quoteInputs[note.path] else { continue }
            do {
                material.quotes[note.path] = try verifier.check(
                    input, noteID: note.documentID, capturedAt: note.capturedAt, quote: note.quote, page: note.page)
            } catch EvidenceError.stale {
                throw ExplanationError.unavailableForSelection
            }
        }
        try checkExplanationAccess(to: material, expecting: evidence)
        return material
    }
}

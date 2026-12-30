import FolioWeftCore
import Foundation

struct ReviewedPlace {
    let note: VaultPath
    let revision: String
    let place: SavedPlace?
    let pdf: VaultPath
    let page: Int?
    let digest: String
    var resumeCapture = false
}

extension VaultSession {
    func configureReopenPassages(_ enabled: Bool) {
        do {
            try workspace?.changePassages { $0.enabled = enabled }
            if enabled { returnReading.begin(in: self) } else { returnReading.stop() }
        } catch {
            self.error = "Couldn’t save passage settings for this vault on this Mac."
        }
    }

    func returnPassage(for path: VaultPath, revision: String, verifying: Bool = false) async throws -> ReopenPassage? {
        guard activeTabPath == path, !isDirty(path), workspace?.passages?.enabled == true else { return nil }
        let hit = try await readPublished { index in
            if verifying { try index.verifyPublishedReferences() }
            return try index.reopenPassage(for: path, revision: revision)
        }
        guard let hit, activeTabPath == path, workspace?.passages?.enabled == true,
              !isDirty(path), !isDirty(hit.note), !hit.witnesses.contains(where: isDirty)
        else { return nil }
        return hit
    }

    func followReturnPassage(_ passage: ReopenPassage) async {
        do {
            guard let checked = try await returnPassage(for: passage.anchor, revision: passage.anchorRevision, verifying: true),
                  checked == passage, returnReading.visible == checked, !returnReading.dismissed else {
                throw EvidenceError.stale
            }
            try showReviewedPlace(.init(note: checked.note, revision: checked.revision,
                                        place: SavedPlace(block: checked.range), pdf: checked.source,
                                        page: checked.page, digest: checked.pdfDigest))
        } catch {
            guard returnReading.visible == passage, !Task.isCancelled else { return }
            returnReading.stop()
            self.error = "Couldn’t open this passage. \(error.localizedDescription)"
        }
    }

    func sourceUses(of pdf: VaultPath) async throws -> SourceUses {
        guard reader.source == pdf, let digest = reader.digest else { throw EvidenceError.stale }
        let result = try await readPublished { try $0.sourceUses(of: pdf) }
        guard reader.source == pdf, reader.digest == digest, result.digest == nil || result.digest == digest
        else { throw EvidenceError.stale }
        return result
    }

    func followUse(_ use: SourceUse, route: SourceUse.Route, in uses: SourceUses, pdf: VaultPath) async throws {
        guard let digest = reader.digest, reader.source == pdf, use.routes.contains(route),
              uses.digest == nil || uses.digest == digest, route.via.map({ !isDirty($0) }) ?? true
        else { throw EvidenceError.stale }
        let current = try await readPublished { index in
            try index.verifyPublishedReferences()
            return try index.sourceUses(of: pdf)
        }
        let candidates = route.issue == nil ? current.places : current.unmatched
        guard reader.source == pdf, reader.digest == digest, current.digest == nil || current.digest == digest,
              candidates.contains(use), route.via.map({ !isDirty($0) && current.captures[$0] == uses.captures[$0] }) ?? true
        else { throw EvidenceError.stale }
        // An ambiguous mention is a place to repair, never an assertion
        // about the PDF that happens to be open.
        let page = route.issue == nil ? route.page : nil
        try showReviewedPlace(.init(note: use.note, revision: use.revision,
                                    place: SavedPlace(block: use.range, link: route.range),
                                    pdf: pdf, page: page, digest: digest,
                                    resumeCapture: route.isCapture && route.issue == nil))
    }

    func judgmentStatus(_ edge: IndexedEdge) -> JudgmentStatus {
        guard let from = graph.node(at: edge.from), let to = graph.node(at: edge.to),
              let judgments else { return .unknown }
        return judgments.status(for: edge, fromRevision: from.revision, toRevision: to.revision)
    }

    func followJudgment(_ edge: IndexedEdge, in uses: SourceUses, pdf: VaultPath) async throws {
        guard let capture = uses.captures[edge.from], let target = graph.node(at: edge.to),
              let digest = reader.digest, reader.source == pdf, !isDirty(edge.from),
              graph.judgments(from: edge.from).contains(edge) else { throw EvidenceError.stale }
        let expected = judgmentStatus(edge)
        let root = self.root
        let status = try await readPublished { index in
            try index.verifyPublishedReferences()
            let current = try index.sourceUses(of: pdf)
            guard current.captures[edge.from] == capture, current.digest == nil || current.digest == digest
            else { throw EvidenceError.stale }
            return try OwnerJudgments(root: root).status(for: edge, fromRevision: capture.revision,
                                                        toRevision: target.revision)
        }
        guard expected == status, reader.source == pdf, reader.digest == digest, !isDirty(edge.from)
        else { throw EvidenceError.stale }
        try showReviewedPlace(.init(note: target.path, revision: target.revision,
                                    place: status.claimRange.map { SavedPlace(block: $0) },
                                    pdf: pdf, page: capture.page, digest: digest))
    }
}

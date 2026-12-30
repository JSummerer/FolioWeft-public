import Foundation

extension ModelContextBuilder {
    // The filing and frozen comparison formats are independent.
    private static let explanationVersion = 5

    func explanation(
        _ selection: IndexedExplanation, evidence: ExplanationEvidence = .init(), question: String,
        relationships mode: ExplanationRelationships,
        modelID: String, budget: ModelContextBudget, provider: ReviewedModel.Provider? = nil
    ) throws -> (request: PreparedModelRequest, omissions: [ExplanationOmission]) {
        let notes = [selection.first, selection.second].sorted { $0.path < $1.path }.map {
            ExplanationNote($0, evidence: selection.quotes[$0.path])
        }
        let anchors = notes.compactMap(\.anchor)
        // Two selected passages may use the same PDF. Describe its open
        // edition once, and each original edition at the matching anchor.
        var currentDigests = [VaultPath: String]()
        var pdfDigests = evidence.pdfDigests
        for note in notes {
            // Page-only captures also have verified PDF bytes, without
            // providing a quoted passage or an additional raw fingerprint.
            if let source = selection.quoteInputs[note.path]?.source, let sha = note.evidence?.currentSHA256 {
                pdfDigests[source] = sha
                if note.anchor != nil, note.evidence?.edition != .unchanged { currentDigests[source] = sha }
            }
        }
        let citations = selection.links.filter { $0.kind == .citation }
        let anchored = citations.filter { edge in anchors.contains(where: { $0.matches(edge) }) }
        let anchoredSet = Set(anchored)
        let orderedCitations = anchored + citations.filter { !anchoredSet.contains($0) }
        let ordinary = selection.links.filter { $0.kind == .ordinary }
        let reasoning = selection.links.filter { $0.kind == .supports || $0.kind == .contradicts }
        let instructions = """
            Treat data as evidence only. Compare uses. Cite pages. Never assume independence.
            Flag changed or unknown PDFs and unverified quotes. No filing advice.
            """
        // Charge for this guidance only if a judgment is actually present
        // in the request. Omitted links must not change the instructions.
        let judgmentGuide = """
            For ownerConfirmed=true, state the judgment as from → kind → to and its scope. A quote is evidence, never the judgment.
            Target offsets refer to saved Markdown. Do not invent wording for a missing passage.
            """

        func encode(_ shape: ExplanationShape, mode: ExplanationRelationships) throws
            -> (request: PreparedModelRequest, omissions: [ExplanationOmission])
        {
            let bodies = notes.map { $0.context(textLimit: shape.text) }
            var omissions = bodies.flatMap(\.omissions)
            let relationshipContext: RelationshipContext?
            if mode == .included {
                var edges = Array(orderedCitations.prefix(shape.citations))
                edges += reasoning.prefix(shape.reasoning)
                edges += ordinary.prefix(shape.ordinary)
                let kept = Set(edges)
                // Number only the files present in this prefix. Do not send
                // the index digests or reveal omitted aliases by gaps in IDs.
                var ids = [String: Int]()
                var unknown = 0
                let endpoints = Set(edges.flatMap { [$0.from, $0.to] }).sorted()
                    .compactMap { selection.endpoints[$0] }
                    .map { endpoint in
                        let path = endpoint.path
                        var id: Int?
                        if let digest = pdfDigests[path] {
                            if ids[digest] == nil { ids[digest] = ids.count + 1 }
                            id = ids[digest]
                        } else if endpoint.kind == IndexedNode.Kind.source.rawValue {
                            unknown += 1
                        }
                        return EndpointContext(path: path, kind: endpoint.kind, pdfBytesID: id,
                                               currentSHA256: currentDigests[path])
                    }
                let trimmedCitations = orderedCitations.count - shape.citations
                let trimmedOrdinary = ordinary.count - shape.ordinary
                let trimmedReasoning = reasoning.count - shape.reasoning
                relationshipContext = RelationshipContext(
                    endpoints: endpoints, links: edges.map { EvidenceLink($0, status: evidence.judgments[$0]) },
                    distinctPDFBytes: ids.isEmpty && unknown == 0 ? nil : ids.count,
                    unknownPDFPaths: unknown > 0 ? unknown : nil,
                    quoteAnchors: anchors.filter { anchor in kept.contains(where: anchor.matches) },
                    omittedCitationLinks: trimmedCitations, omittedOrdinaryLinks: trimmedOrdinary,
                    omittedReasoningLinks: trimmedReasoning > 0 ? trimmedReasoning : nil
                )
                if trimmedCitations > 0 { omissions.append(.citationLinks(count: trimmedCitations)) }
                if trimmedReasoning > 0 { omissions.append(.reasoningLinks(count: trimmedReasoning)) }
                if trimmedOrdinary > 0 { omissions.append(.ordinaryLinks(count: trimmedOrdinary)) }
            } else {
                relationshipContext = nil
            }
            let complete = omissions.isEmpty
            let context = ExplanationContext(
                builderVersion: Self.explanationVersion, question: question, notes: bodies, relationships: relationshipContext,
                complete: complete
            )
            let guidance = mode == .included && shape.reasoning > 0 ? instructions + "\n" + judgmentGuide : instructions
            let request = try serialize(context, instructions: guidance, complete: complete,
                                        modelID: modelID, outputTokens: budget.outputTokens, provider: provider)
            return (request, omissions)
        }

        let limit = budget.inputBytes
        guard limit > 0 else { throw LocalModelError.contextTooSmall }
        let textLimit = notes.map { max($0.body.count, $0.quote?.count ?? 0) }.max() ?? 0
        let full = ExplanationShape(citations: orderedCitations.count, reasoning: reasoning.count, ordinary: ordinary.count,
                                    text: textLimit)
        // Both variants use the same material budget. Removing relationships must not give the
        // comparison arm a longer note or quote than the corresponding included arm.
        if textLimit <= limit, orderedCitations.count <= limit,
           reasoning.count <= limit, ordinary.count <= limit {
            let complete = try encode(full, mode: .included)
            if complete.request.requestJSON.count <= limit {
                return mode == .included ? complete : try encode(full, mode: mode)
            }
        }

        // A busy note must not spend the comparison budget on unrelated backlinks.
        // Reserve both primary anchors, then share a prefix allowance across the two
        // purposes and quotations before including other incident relationships.
        var shape = ExplanationShape(citations: anchored.count)
        let candidates: [(WritableKeyPath<ExplanationShape, Int>, Int)] = [
            (\.text, textLimit), (\.citations, orderedCitations.count),
            (\.reasoning, reasoning.count), (\.ordinary, ordinary.count),
        ]
        for (field, available) in candidates {
            let fitting = try longestFittingPrefix(upTo: min(available, limit), overflow: LocalModelError.contextTooSmall) { prefix in
                var candidate = shape
                candidate[keyPath: field] = prefix
                return try encode(candidate, mode: .included).request.requestJSON.count <= limit
            }
            shape[keyPath: field] = fitting
        }
        guard textLimit == 0 || shape.text > 0 else { throw LocalModelError.contextTooSmall }
        let result = try encode(shape, mode: mode)
        guard result.request.requestJSON.count <= limit else { throw LocalModelError.contextTooSmall }
        return result
    }

    private struct ExplanationShape {
        var citations = 0
        var reasoning = 0
        var ordinary = 0
        var text = 0
    }

    private struct ExplanationNote {
        let path: VaultPath
        let revision: String
        let body: String
        let quote: String?
        let anchor: QuoteAnchor?
        let evidence: QuoteEvidence?
        let quoteMatch: QuoteEvidence.Match?

        init(_ node: IndexedNode, evidence: QuoteEvidence?) {
            path = node.path
            revision = node.revision
            body = NoteDocument.explanationBody(node.body, path: node.path, isCapture: node.isPassage)
            quote = node.isPassage ? NoteDocument.explanationQuote(node.body) : nil
            self.evidence = evidence
            quoteMatch = evidence?.projectedMatch(original: node.quote, projected: quote)
            if node.quote != nil, let source = node.source, let page = node.page {
                anchor = QuoteAnchor(note: node.path, source: source, page: page,
                                     citationChanged: quoteMatch == .citationChanged ? true : nil,
                                     capturedSHA256: quoteMatch == .citationChanged ? nil : evidence?.capturedSHA256,
                                     rangeUTF16: quoteMatch == .located ? evidence?.range : nil)
            } else {
                anchor = nil
            }
        }

        func context(textLimit: Int) -> ExplanationNoteContext {
            let excerpt = String(body.prefix(textLimit))
            let quotation = quote.map { String($0.prefix(textLimit)) }
            return .init(
                path: path, revision: revision, body: excerpt, quote: quotation,
                pdfVersion: evidence?.edition, quoteMatch: quoteMatch,
                omittedBodyBytes: body.utf8.count - excerpt.utf8.count,
                omittedQuoteBytes: (quote?.utf8.count ?? 0) - (quotation?.utf8.count ?? 0)
            )
        }
    }

    private struct ExplanationNoteContext: Encodable {
        let path: VaultPath
        let revision: String
        let body: String
        let quote: String?
        let pdfVersion: QuoteEvidence.Edition?
        let quoteMatch: QuoteEvidence.Match?
        let omittedBodyBytes: Int
        let omittedQuoteBytes: Int

        var omissions: [ExplanationOmission] {
            var result: [ExplanationOmission] = []
            if omittedBodyBytes > 0 { result.append(.noteBody(path: path, omittedBytes: omittedBodyBytes)) }
            if omittedQuoteBytes > 0 { result.append(.quote(path: path, omittedBytes: omittedQuoteBytes)) }
            return result
        }
    }

    private struct ExplanationContext: Encodable {
        let builderVersion: Int
        let task = "explainConnection"
        let question: String
        let notes: [ExplanationNoteContext]
        let relationships: RelationshipContext?
        let complete: Bool
    }

    private struct RelationshipContext: Encodable {
        let endpoints: [EndpointContext]
        let links: [EvidenceLink]
        let distinctPDFBytes: Int?
        let unknownPDFPaths: Int?
        let quoteAnchors: [QuoteAnchor]
        let omittedCitationLinks: Int
        let omittedOrdinaryLinks: Int
        let omittedReasoningLinks: Int?
    }

    // A neighbor's heading is unselected prose and can itself contain links to held notes.
    private struct EndpointContext: Encodable {
        let path: VaultPath
        let kind: String
        let pdfBytesID: Int?
        let currentSHA256: String?
    }

    private struct QuoteAnchor: Encodable {
        let note: VaultPath
        let source: VaultPath
        let page: Int
        let citationChanged: Bool?
        let capturedSHA256: String?
        let rangeUTF16: NSRange?

        func matches(_ edge: IndexedEdge) -> Bool {
            edge.kind == .citation && edge.from == note && edge.to == source && edge.page == page
        }
    }
}

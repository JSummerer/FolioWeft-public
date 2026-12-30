import Foundation

public enum ExplanationRelationships: Sendable {
    case included
    case excluded
}

public enum ExplanationOmission: Equatable, Sendable, CustomStringConvertible {
    case noteBody(path: VaultPath, omittedBytes: Int)
    case quote(path: VaultPath, omittedBytes: Int)
    case citationLinks(count: Int)
    case ordinaryLinks(count: Int)
    case reasoningLinks(count: Int)

    public var description: String {
        switch self {
        case .noteBody(let path, let count): "\(count) UTF-8 bytes from the note body of \(path.name)"
        case .quote(let path, let count): "\(count) UTF-8 bytes from the saved quote in \(path.name)"
        case .citationLinks(let count): "\(count) citation links and any unused endpoints"
        case .ordinaryLinks(let count): "\(count) ordinary links and any unused endpoints"
        case .reasoningLinks(let count): "\(count) reasoning links and any unused endpoints"
        }
    }
}

public struct ExplanationSelection: Sendable {
    public var first: IndexedNode { material.first }
    public var second: IndexedNode { material.second }
    /// Sources with a page citation from both notes.
    public var sharedSources: [IndexedNode] { material.sharedSources }

    /// Only the two selected notes can participate. An ordinary link to a
    /// capture does not turn the writing into another direct citation.
    package struct PassageRoute {
        package let writing: VaultPath
        package let passage: VaultPath
        package let source: VaultPath
        package let page: Int
    }

    package var passageRoutes: [PassageRoute] {
        [(first, second), (second, first)].compactMap { writing, passage in
            guard passage.isPassage, let source = passage.source, let page = passage.page,
                  material.links.contains(where: {
                      $0.from == writing.path && $0.to == passage.path && $0.kind == .ordinary
                  }), material.links.contains(where: {
                      $0.from == passage.path && $0.to == source && $0.kind == .citation && $0.page == page
                  }) else { return nil }
            return PassageRoute(writing: writing.path, passage: passage.path, source: source, page: page)
        }
    }

    public struct SharedPDF: Equatable, Sendable {
        public struct References: Equatable, Sendable {
            public let pages: [Int]
            public let hasFileLink: Bool
            public let paths: [VaultPath]

            fileprivate init(_ edges: [IndexedEdge]) {
                pages = Set(edges.compactMap(\.page)).sorted()
                hasFileLink = edges.contains { $0.page == nil }
                paths = Set(edges.map(\.to)).sorted()
            }
        }

        public let path: VaultPath
        public let first: References
        public let second: References
    }

    /// Once the index can compare bytes, keep all paths to the same PDF
    /// together. A missing fingerprint never groups two different files.
    public var sharedPDFLinks: [SharedPDF] {
        let links = material.links.filter {
            ($0.kind == .citation || $0.kind == .ordinary) &&
            material.endpoints[$0.to]?.kind == IndexedNode.Kind.source.rawValue
        }
        var representative = [String: VaultPath]()
        for path in material.indexedPDFs.keys.sorted() {
            if let digest = material.indexedPDFs[path], representative[digest] == nil { representative[digest] = path }
        }
        func key(_ edge: IndexedEdge) -> VaultPath {
            material.indexedPDFs[edge.to].flatMap { representative[$0] } ?? edge.to
        }
        let left = Dictionary(grouping: links.filter { $0.from == first.path }, by: key)
        let right = Dictionary(grouping: links.filter { $0.from == second.path }, by: key)
        return left.keys.sorted().compactMap { path in
            guard let a = left[path], let b = right[path] else { return nil }
            return SharedPDF(path: path, first: .init(a), second: .init(b))
        }
    }

    fileprivate let serviceID: UUID
    fileprivate let material: IndexedExplanation
}

/// The selected statements and published PDF identities used to build a
/// request. Keep the judgment log and unrelated PDF fingerprints out of it.
struct ExplanationEvidence: Sendable {
    var judgments: [IndexedEdge: JudgmentStatus] = [:]
    var pdfStamps: [VaultPath: VaultTransaction.FileStamp] = [:]
    var pdfDigests: [VaultPath: String] = [:]
}

public struct ExplanationRequest: Sendable {
    public let relationships: ExplanationRelationships
    public let omissions: [ExplanationOmission]
    public let destination: ReviewedModel?

    fileprivate let serviceID: UUID
    fileprivate let material: IndexedExplanation
    fileprivate let evidence: ExplanationEvidence
    fileprivate let index: VaultIndex
    fileprivate let prepared: PreparedModelRequest
    fileprivate let receipt = ModelRequestReceipt()

    public var attempted: Bool {
        get async { await receipt.request != nil }
    }

    /// Apply the same evidence checks before showing a preview and again at dispatch.
    public func preview() throws -> PreparedModelRequest {
        try index.checkExplanationAccess(to: material, expecting: evidence)
        return prepared
    }

    package var currentPreview: PreparedModelRequest? {
        get async { try? preview() }
    }

    /// The exact provider payload for this attempt, including attempts that fail.
    public var lastAttemptedRequest: PreparedModelRequest? {
        get async {
            guard await attempted else { return nil }
            return try? preview()
        }
    }
}

public enum ExplanationError: LocalizedError, Equatable {
    case sameNote
    case missingNote(VaultPath)
    case differentVault
    case missingQuestion
    case noModel
    case unavailableForSelection

    public var errorDescription: String? {
        switch self {
        case .sameNote: "Choose two distinct notes to explain a connection."
        case .missingNote(let path): "The selected note is missing: \(path.value)"
        case .differentVault: "These notes belong to a different vault session."
        case .missingQuestion: "Enter a question about the selected notes."
        case .noModel: "Choose a model in Settings → Models."
        case .unavailableForSelection: "An explanation is unavailable for these notes right now."
        }
    }
}

public struct ExplanationService: Sendable {
    // Both arms get the same task. The question must not supply a shared
    // source or a difference in purpose that the evidence has yet to show.
    public static let compareUseQuestion = "What connects these notes, if anything? Compare how they use any shared evidence."

    private let id = UUID()
    private let root: URL
    private let index: VaultIndex
    private let rebuildsIndex: Bool
    private let model: (any LocalModelProvider)?
    private let context = ModelContextBuilder()
    private let contextTokenLimit: Int?

    public init(root: URL, model: (any LocalModelProvider)? = LMStudioModel(),
                contextTokenLimit: Int? = nil) throws {
        try self.init(index: VaultIndex(root: root), model: model, contextTokenLimit: contextTokenLimit,
                      rebuildsIndex: true)
    }

    public init(index: VaultIndex, model: (any LocalModelProvider)? = LMStudioModel(),
                contextTokenLimit: Int? = nil) throws {
        try self.init(index: index, model: model, contextTokenLimit: contextTokenLimit, rebuildsIndex: false)
    }

    private init(index: VaultIndex, model: (any LocalModelProvider)?, contextTokenLimit: Int?,
                 rebuildsIndex: Bool) throws {
        root = index.root
        self.index = index
        self.model = model
        self.rebuildsIndex = rebuildsIndex
        let configured = ProcessInfo.processInfo.environment["FOLIOWEFT_EXPLAIN_CONTEXT_TOKENS"].flatMap(Int.init)
        self.contextTokenLimit = (contextTokenLimit ?? configured).flatMap { $0 > 0 ? $0 : nil }
    }

    /// Shared PDFs are a deterministic index result. Opening the selection needs no model.
    public func selection(first: VaultPath, second: VaultPath) throws -> ExplanationSelection {
        if rebuildsIndex { _ = try index.rebuild(reporting: nil) }
        return ExplanationSelection(serviceID: id, material: try index.explanation(first: first, second: second))
    }

    /// True if a linked PDF is gone or has other contents, nil as long as one is still to be read.
    /// Compares contents, because Preview and Finder touch a file without changing it.
    package func sourcesChanged(in selection: ExplanationSelection) -> Bool? {
        let pdfs = selection.material.indexedPDFs
        guard pdfs.keys.allSatisfy({ index.publishedSourceStamp(for: $0) != nil }) else { return true }
        let current = try? index.readSnapshot { db in
            try pdfs.keys.reduce(into: [VaultPath: String]()) { found, path in
                found[path] = try String.fetchOne(db, sql: "SELECT digest FROM pdf_file WHERE path = ?", arguments: [path.value])
            }
        }
        guard let current else { return nil }
        if pdfs.contains(where: { path, digest in current[path].map { $0 != digest } ?? false }) { return true }
        return current.count == pdfs.count ? false : nil
    }

    /// Keep a selection for both comparison arms so their note revisions are identical.
    public func prepare(
        question: String, for selection: ExplanationSelection, relationships: ExplanationRelationships = .included,
        reviewing destination: ReviewedModel? = nil
    ) throws -> ExplanationRequest {
        guard selection.serviceID == id else { throw ExplanationError.differentVault }
        guard question.contains(where: { !$0.isWhitespace }) else { throw ExplanationError.missingQuestion }
        guard let modelID = destination?.modelID ?? model?.modelID,
              let modelBudget = destination == nil ? model?.explanationBudget : ReviewedModel.comparisonBudget
        else { throw ExplanationError.noModel }
        let evidence = try index.checkExplanationAccess(to: selection.material)
        let material = try index.verifyingQuotes(in: selection.material, expecting: evidence)
        let budget = ModelContextBudget(
            contextTokens: min(modelBudget.contextTokens, contextTokenLimit ?? modelBudget.contextTokens),
            outputTokens: modelBudget.outputTokens, framingTokens: modelBudget.framingTokens
        )
        let result = try context.explanation(
            material, evidence: evidence, question: question, relationships: relationships,
            modelID: modelID, budget: budget, provider: destination?.provider)
        return ExplanationRequest(relationships: relationships, omissions: result.omissions, destination: destination,
                                  serviceID: id, material: material, evidence: evidence, index: index, prepared: result.request)
    }

    public func explain(_ invocation: ExplanationRequest) async throws -> String {
        guard invocation.destination == nil else { throw LocalModelError.invalidRequest }
        guard let model else { throw ExplanationError.noModel }
        return try await perform(invocation) { try await model.complete(invocation.prepared) }
    }

    /// The destination is fixed when preparing the preview. Neither new settings
    /// nor a credential can redirect the approved body to a different provider.
    public func sendReviewed(_ invocation: ExplanationRequest, apiKey: String) async throws -> String {
        guard let destination = invocation.destination else { throw LocalModelError.invalidRequest }
        let call = try destination.call(for: invocation.prepared, apiKey: apiKey)
        return try await perform(invocation) { try await ChatCompletions.send(call) }
    }

    private func perform(_ invocation: ExplanationRequest, send: () async throws -> String) async throws -> String {
        guard invocation.serviceID == id else { throw ExplanationError.differentVault }
        guard try VaultWriteGate.verifiedRoot(root) == root else { throw VaultConventionError.protectedVaultPath }
        try Task.checkCancellation()
        try index.checkExplanationAccess(to: invocation.material, expecting: invocation.evidence)
        let answer: String
        do {
            answer = try await send()
        } catch {
            await invocation.receipt.record(invocation.prepared)
            throw error
        }
        await invocation.receipt.record(invocation.prepared)
        try Task.checkCancellation()
        try index.checkExplanationAccess(to: invocation.material, expecting: invocation.evidence)
        guard answer.contains(where: { !$0.isWhitespace }) else { throw LocalModelError.invalidResponse }
        return answer
    }
}

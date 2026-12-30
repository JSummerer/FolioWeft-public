import Foundation
import os

/// Sentence vectors take milliseconds each, so several processors share the work.
/// The last comparison is kept: a new phrase in the same folder needs only its own vector.
final class PassageVectors: Sendable {
    typealias Model = (String) -> [Double]?

    private let last = OSAllocatedUnfairLock(initialState: (encoder: "", vectors: [String: [Double]]()))
    private let workers: Int

    /// Each model takes about 20 MB while it works.
    init(workers: Int = min(8, max(1, ProcessInfo.processInfo.activeProcessorCount - 2))) {
        self.workers = workers
    }

    /// Unit vectors. A passage is missing if the model has none for it, such as invisible characters.
    /// Each worker gets a model of its own.
    func vectors(for passages: Set<String>, encoder: String, model: () throws -> Model) throws -> [String: [Double]] {
        var found = last.withLock { $0.encoder == encoder ? $0.vectors.filter { passages.contains($0.key) } : [:] }
        let missing = passages.filter { found[$0] == nil }
        if !missing.isEmpty {
            nonisolated(unsafe) let models = try (0..<min(workers, missing.count)).map { _ in try model() }
            let texts = Array(missing), batch = models.count * 8
            for start in stride(from: 0, to: texts.count, by: batch) {
                try Task.checkCancellation()
                let part = texts[start..<min(start + batch, texts.count)]
                let results = OSAllocatedUnfairLock(initialState: [String: [Double]]())
                DispatchQueue.concurrentPerform(iterations: models.count) { worker in
                    for index in stride(from: part.startIndex + worker, to: part.endIndex, by: models.count) {
                        guard let vector = models[worker](part[index]).flatMap(Self.unit) else { continue }
                        results.withLock { $0[part[index]] = vector }
                    }
                }
                found.merge(results.withLock { $0 }) { $1 }
            }
        }
        last.withLock { [found] in $0 = (encoder, found) }
        return found
    }

    static func unit(_ vector: [Double]) -> [Double]? {
        let length = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard length.isFinite, length > 0 else { return nil }
        return vector.map { $0 / length }
    }
}

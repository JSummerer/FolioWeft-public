import Foundation
import os
@testable import FolioWeftCore
import Testing

struct PassageVectorsTests {
    private let calls = OSAllocatedUnfairLock(initialState: [String]())

    private func model() -> PassageVectors.Model {
        { [calls] text in
            calls.withLock { $0.append(text) }
            return text == "\u{200B}" ? nil : text == "zero" ? [0, 0] : [Double(text.utf8.count), 1]
        }
    }

    @Test(arguments: [1, 3, 12])
    func everyPassageIsReadOnceWhateverTheNumberOfWorkers(workers: Int) throws {
        let passages = Set((0..<200).map { "Passage \($0 * 7919)" })
        let vectors = try PassageVectors(workers: workers).vectors(for: passages, encoder: "a", model: model)
        #expect(Set(vectors.keys) == passages)
        #expect(calls.withLock { $0.sorted() } == passages.sorted())
        for (text, vector) in vectors { #expect(vector == PassageVectors.unit([Double(text.utf8.count), 1])) }
    }

    @Test func theLastComparisonIsRememberedForTheSameModel() throws {
        let store = PassageVectors(workers: 2)
        func added(_ passages: Set<String>, _ encoder: String) throws -> [String] {
            calls.withLock { $0 = [] }
            #expect(try Set(store.vectors(for: passages, encoder: encoder, model: model).keys) == passages)
            return calls.withLock { $0.sorted() }
        }
        #expect(try added(["a", "b"], "one") == ["a", "b"])
        #expect(try added(["b", "c"], "one") == ["c"])
        #expect(try added(["a", "c"], "one") == ["a"], "Only the last comparison is kept")
        #expect(try added(["a", "c"], "two") == ["a", "c"], "Another model has other vectors")
    }

    @Test func aPassageWithoutAVectorDoesNotSpoilTheRest() throws {
        let vectors = try PassageVectors().vectors(for: ["one", "\u{200B}", "zero"], encoder: "a", model: model)
        #expect(Set(vectors.keys) == ["one"])
    }

    @Test func aCancelledComparisonStops() async throws {
        let passages = Set((0..<5_000).map(String.init)), calls = calls, model = model
        let task = Task.detached {
            try PassageVectors(workers: 2).vectors(for: passages, encoder: "a") {
                let read = model()
                return { text in Thread.sleep(forTimeInterval: 0.001); return read(text) }
            }
        }
        while calls.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(calls.withLock { $0.count } < 2_500)
    }
}

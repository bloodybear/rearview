#if DEBUG
import XCTest
@testable import Rearview

@MainActor
final class TranslationSchedulingTests: XCTestCase {
    /// Block a specific call, without imposing latency assertions on busy CI hosts.
    @MainActor private final class Harness {
        let broker = TranslationBroker(direction: .japaneseToKorean, protectsNonSourceText: false)
        var batches: [[String]] = []
        var blockCall = 1
        var blocked: CheckedContinuation<Void, Never>?
        var worker: Task<Void, Never>?

        func start() async throws {
            worker = Task {
                await broker.run(prepare: {}, model: { batch in
                    self.batches.append(batch)
                    if self.batches.count == self.blockCall {
                        await withCheckedContinuation { self.blocked = $0 }
                    }
                    return batch.map { "out[\($0)]" }
                })
            }
            try await wait { self.broker.isReadyForTranslation }
        }

        func wait(_ predicate: () -> Bool) async throws {
            for _ in 0..<1000 {
                if predicate() { return }
                try await Task.sleep(for: .milliseconds(1))
            }
            throw WaitError.timeout
        }

        func release() {
            let token = blocked
            blocked = nil
            token?.resume()
        }

        func stop() {
            worker?.cancel()
            worker = nil
            release()
        }
    }

    private enum WaitError: Error { case timeout }

    func testCancelledIdleLoopRestartsAndReceivesNewWork() async throws {
        let h = Harness()
        h.blockCall = 0
        defer { h.stop() }
        for index in 0..<5 {
            try await h.start()
            let text = "入力\(index)"
            let value = try await h.broker.translate(text)
            XCTAssertEqual(value, "out[\(text)]")
            h.worker?.cancel()
            try await h.wait { !h.broker.isReadyForTranslation }
        }
        XCTAssertEqual(h.batches.count, 5)
    }

    func testNewHostReplacesInFlightWorkerWithoutLosingWakeups() async throws {
        let h = Harness()
        defer { h.stop() }
        try await h.start()
        let old = Task { try await h.broker.translate("古い申請") }
        try await h.wait { h.blocked != nil }
        let replacement = Task {
            await h.broker.run(prepare: {}, model: { $0.map { "new[\($0)]" } })
        }
        defer { replacement.cancel() }
        do { _ = try await old.value; XCTFail("superseded task completed") } catch {}
        try await h.wait { h.broker.isReadyForTranslation }
        h.release()
        await h.worker?.value
        let value = try await h.broker.translate("古い申請")
        XCTAssertEqual(value, "new[古い申請]")
        let next = try await h.broker.translate("次の申請")
        XCTAssertEqual(next, "new[次の申請]")
    }

    func testSingleParagraphKeepsContextAndDoesNotHoldUpQueuedLabels() async throws {
        let h = Harness()
        defer { h.stop() }
        try await h.start()
        let first = Task { try await h.broker.translate("開始") }
        try await h.wait { h.blocked != nil }
        let long = String(repeating: "段落の内容です。", count: 30)
        let work = Task { try await h.broker.translate(long) }
        await Task.yield()
        let labels = (0..<10).map { i in Task { try await h.broker.translate("項目\(i)") } }
        for _ in 0..<40 { await Task.yield() }
        h.release()
        _ = try await first.value
        let result = try await work.value
        XCTAssertEqual(result, "out[\(long)]")
        for task in labels { _ = try await task.value }
        XCTAssertTrue(h.batches[1].allSatisfy { $0.hasPrefix("項目") })
        XCTAssertTrue(h.batches.contains([long]))
        XCTAssertTrue(h.batches.allSatisfy { $0.count <= 4 })
    }

    func testCancelledTailNeverEntersModel() async throws {
        let h = Harness()
        defer { h.stop() }
        try await h.start()
        let tasks = (0..<24).map { i in Task { try await h.broker.translate("変更前の項目番号\(i)") } }
        try await h.wait { h.blocked != nil }
        tasks.forEach { $0.cancel() }
        for task in tasks {
            do { _ = try await task.value; XCTFail("obsolete result") } catch is CancellationError {}
        }
        let current = Task { try await h.broker.translate("最新の変更") }
        h.release()
        let value = try await current.value
        XCTAssertEqual(value, "out[最新の変更]")
        XCTAssertLessThanOrEqual(h.batches[0].count, 4)
        XCTAssertEqual(h.batches.dropFirst(), [["最新の変更"]])
    }

    func testQueuedPrefetchJoinedByVisibleRequesterSurvivesCancellation() async throws {
        let h = Harness()
        defer { h.stop() }
        try await h.start()
        let blocked = Task { try await h.broker.translate("待機中") }
        try await h.wait { h.blocked != nil }
        let token = TranslationPrefetch()
        let prefetch = Task {
            try await TranslationPrefetch.$current.withValue(token) { try await h.broker.translate("同じ文章") }
        }
        for _ in 0..<20 { await Task.yield() }
        let visible = Task { try await h.broker.translate("同じ文章") }
        for _ in 0..<20 { await Task.yield() }
        token.cancelled = true
        prefetch.cancel()
        do { _ = try await prefetch.value; XCTFail("cancelled prefetch") } catch is CancellationError {}
        h.release()
        _ = try await blocked.value
        let value = try await visible.value
        XCTAssertEqual(value, "out[同じ文章]")
        XCTAssertEqual(h.batches, [["待機中"], ["同じ文章"]])
    }

    func testChangedCodeReusesSegmentsWhileBusyAndPreservesPolicyIsolation() async throws {
        let h = Harness()
        h.blockCall = 2
        defer { h.stop() }
        try await h.start()
        let code = TranslationRequestOptions(protectsNonSourceText:true, context:"test", preservesCodeSyntax:true)
        _ = try await h.broker.translate("a = '申請' // 確認", options:code)
        let blocked = Task { try await h.broker.translate("処理中") }
        try await h.wait { h.blocked != nil }
        var output: String?
        let edited = Task { output = try await h.broker.translate("b = '申請' // 確認", options:code) }
        try await h.wait { output != nil }
        XCTAssertEqual(output, "b = 'out[申請]' // out[確認]")
        try await edited.value
        XCTAssertEqual(h.batches.count, 2)
        h.release()
        _ = try await blocked.value
        let other = TranslationRequestOptions(protectsNonSourceText:true, context:"other", preservesCodeSyntax:true)
        _ = try await h.broker.translate("b = '申請' // 確認", options:other)
        _ = try await h.broker.translate("b = '申請' // 変更", options:code)
        XCTAssertEqual(h.batches.suffix(2), [["申請", "確認"], ["変更"]])
    }
}
#endif

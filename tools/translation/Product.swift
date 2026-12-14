import Foundation
@preconcurrency import Translation
@testable import Rearview

/// Exercise the product provider, including its request keys, plan, code
/// assembly and cache. This measures translation only, never overlay FPS.
@available(macOS 26.4, *)
@MainActor
func productProbe(_ units: [Unit], session: TranslationSession) async throws {
    let broker = TranslationBroker(direction: .japaneseToKorean, protectsNonSourceText: false)
    let worker = Task { await broker.run(session: session) }
    defer { worker.cancel() }
    let deadline = ContinuousClock.now + .seconds(20)
    while !broker.isReadyForTranslation {
        guard broker.preparationError == nil, ContinuousClock.now < deadline else { throw LabError.missing }
        try await Task.sleep(for: .milliseconds(1))
    }
    let translator = AXParagraphTranslator(broker: broker, direction: .japaneseToKorean)
    struct Record: Sendable {
        let position: Int
        let text, status, error: String
        let elapsed: Double
    }
    for offset in stride(from: 0, to: units.count, by: 24) {
        let page = Array(units[offset..<min(units.count,offset+24)])
        for reading in ["initial", "repeat"] {
            let cpu = cpuMS(), start = ms()
            var results = [Record]()
            try await withThrowingTaskGroup(of: Record.self) { group in
                for (i,item) in page.enumerated() {
                    group.addTask {
                        if item.group == "vision" || item.group == "yomi" {
                            let value = try await broker.translate(item.source)
                            return Record(position:i, text:value, status:"translated", error:"", elapsed:ms()-start)
                        }
                        var request = AXTranslationRequest(plainSource:item.source)
                        request.protectNonSourceText = item.code
                        let result = try await translator.translate(request, node:offset+i)
                        guard result.sourceLanguage == "ja", result.targetLanguage == "ko",
                              result.protectNonSourceText == item.code else { throw LabError.invalid }
                        return Record(position:i, text:result.translation ?? "", status:result.status,
                                      error:result.error ?? "", elapsed:ms()-start)
                    }
                }
                for try await result in group { results.append(result) }
            }
            let duration = ms() - start
            results.sort { $0.position < $1.position }
            guard results.map(\.position) == Array(page.indices) else { throw LabError.missing }
            try emit(["event":"product", "reading":reading, "ids":page.map(\.id), "out":results.map(\.text),
                      "errors":results.map(\.error), "status":results.map(\.status), "elapsed":results.map(\.elapsed),
                      "ms":duration, "cpu":cpuMS()-cpu, "peakMB":peakMB()])
        }
    }
    worker.cancel()
    await worker.value
}

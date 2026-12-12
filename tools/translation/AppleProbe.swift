import Foundation
@preconcurrency import Translation
@testable import Rearview

@available(macOS 26.4, *)
@MainActor
func appleSession() -> TranslationSession {
    TranslationSession(installedSource: .init(identifier: "ja"), target: .init(identifier: "ko"),
                       preferredStrategy: TranslationStrategyPolicy.preferred())
}

func rotate<T>(_ list: [T], _ index: Int) -> [T] {
    let split = index % list.count
    return Array(list[split...] + list[..<split])
}

@available(macOS 26.4, *)
@MainActor
func appleProbe(_ units: [Unit], rounds: Int) async throws {
    let solo = units.filter { !$0.code && $0.segments.count == 1 }.map(\.source)
    let long = solo.max { $0.count < $1.count }!
    let short = Array(solo.filter { (3...14).contains($0.count) }.prefix(24))
    let mixed = Array(solo.filter { (20...65).contains($0.count) }.prefix(24))
    guard long.count > 250, short.count == 24, mixed.count == 24 else { throw LabError.missing }
    // Input order, not length, determines which request should finish first.
    let fragments = long.split(separator: "。", omittingEmptySubsequences: false)
    var split = fragments.enumerated().map { String($1) + ($0 == fragments.count - 1 ? "" : "。") }
    split.removeAll(where: \.isEmpty)
    guard split.joined() == long, split.count >= 2 else { throw LabError.invalid }
    let variations = [("short", short), ("long", [long]), ("split", split),
                      ("longFirst", [long] + short.prefix(3)), ("longLast", short.prefix(3) + [long])]
    let serial = appleSession()
    try await serial.prepareTranslation()
    for r in 0..<rounds {
        for (name, sources) in rotate(variations, r) {
            var out = Array(repeating: "", count: sources.count)
            var times = Array(repeating: 0.0, count: sources.count)
            let start = ms()
            try await perform(sources, session: serial) { id, text in
                times[id] = ms() - start
                out[id] = text
            }
            try emit(["event":"order", "case":name, "round":r, "duration":ms()-start,
                      "segments":sources, "times":times, "outputs":out])
        }
        for (name, sources) in [("many", mixed), ("one", [long])] {
            for mode in rotate(["wait", "task", "session", "abandon"] + (name == "many" ? ["slice4", "slice1"] : []), r) {
                try await interrupt(mode: mode, name: name, texts: sources, new: short[r % short.count], round: r)
            }
        }
    }
}

@available(macOS 26.4, *)
@MainActor
private func interrupt(mode: String, name: String, texts: [String], new: String, round: Int) async throws {
    let session = appleSession()
    try await session.prepareTranslation()
    let expected = try await session.translate(new).targetText
    let limit = mode == "slice4" ? 4 : mode == "slice1" ? 1 : texts.count
    var replies = 0, last = 0.0, obsolete = false
    let start = ms()
    let work = Task { @MainActor in
        do {
            for i in stride(from: 0, to: texts.count, by: limit) {
                if obsolete && limit < texts.count { break }
                try await perform(Array(texts[i..<min(texts.count,i+limit)]), session: session) { _, _ in
                    replies += 1
                    last = ms() - start
                    if obsolete && mode == "abandon" { throw CancellationError() }
                }
            }
            return "completed"
        } catch { return String(describing: error) }
    }
    try await Task.sleep(for: .milliseconds(70))
    let change = ms()
    obsolete = true
    if mode == "session" { session.cancel() }
    if mode == "task" { work.cancel() }
    let status = await work.value
    let end = ms()
    let replacement = mode == "session" ? appleSession() : session
    if mode == "session" { try await replacement.prepareTranslation() }
    let submit = ms()
    var actual = "", errorText = ""
    do { actual = try await replacement.translate(new).targetText }
    catch { errorText = String(describing: error) }
    try emit(["event":"interrupt","case":name,"mode":mode,"round":round,"change":change-start,
              "returned":end-change,"submitted":submit-change,"latency":ms()-change,"replies":replies,
              "last":last,"old":status,"new":actual,"error":errorText,"valid":actual == expected && !actual.isEmpty])
}

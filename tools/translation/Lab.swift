import Foundation
import Darwin
import NotionAXCore
@preconcurrency import Translation
@testable import Rearview

struct Unit: Codable {
    var id, group, source, origin: String
    var code: Bool
    var clean: String?
    var segments: [String] = []
    var eligible = false
    var direction = "ja-ko"

    enum CodingKeys: String, CodingKey { case id, group, source, origin, code, clean, segments, eligible, direction }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        group = try c.decode(String.self, forKey: .group)
        source = try c.decode(String.self, forKey: .source)
        origin = try c.decode(String.self, forKey: .origin)
        clean = try c.decodeIfPresent(String.self, forKey: .clean)
        code = try c.decode(Bool.self, forKey: .code)
        eligible = LanguageProtector.containsSourceLanguage(source, direction: .japaneseToKorean)
        if eligible {
            let plan = LanguageProtector.makeTranslationPlan(for: source, direction: .japaneseToKorean,
                protectNonSourceText: code, preserveCodeSyntax: code)
            segments = plan.segments.filter { $0.kind == .translate }.map(\.text)
        }
        if c.contains(.segments) {
            guard try c.decode([String].self, forKey: .segments) == segments,
                  try c.decode(String.self, forKey: .direction) == direction else { throw LabError.invalid }
        }
    }
}

enum LabError: Error { case invalid, missing, usage }

func ms() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
func cpuMS() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000
        + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
}
func peakMB() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Double(usage.ru_maxrss) / 1048576
}
func emit(_ fields: [String: Any]) throws {
    var data = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    data.append(10)
    FileHandle.standardOutput.write(data)
}

@main
struct TranslationLab {
    @MainActor static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "plan" {
            let entries = try JSONDecoder().decode([Unit].self, from: FileHandle.standardInput.readDataToEndOfFile())
            FileHandle.standardOutput.write(try JSONEncoder().encode(entries))
            return
        }
        guard args.count >= 2, #available(macOS 26.4, *) else { throw LabError.usage }
        let units = try JSONDecoder().decode([Unit].self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
        guard units.allSatisfy({ !$0.segments.isEmpty }) else { throw LabError.invalid }
        let begin = ms()
        let session = TranslationSession(installedSource: .init(identifier: "ja"), target: .init(identifier: "ko"),
                                         preferredStrategy: TranslationStrategyPolicy.preferred())
        try await session.prepareTranslation()
        let ready = ms()
        let warm = try await session.translate("翻訳の速度を調べています。")
        try emit(["event": "startup", "engine": "apple", "prepare": ready-begin, "first": ms()-ready,
                  "warm": warm.targetText, "peakMB": peakMB()])
        switch args[0] {
        case "product": try await productProbe(units, session: session)
        case "cadence": try await cadenceProbe(units, session: session)
        case "broker": try await brokerProbe(units, session: session, rounds: args.count > 2 ? Int(args[2])! : 3)
        case "apple": try await appleProbe(units, rounds: args.count > 2 ? Int(args[2])! : 3)
        case "engine":
            let sizes = (args.count > 2 ? args[2] : "1,2,4,8,16,24").split(separator: ",").compactMap { Int($0) }
            let rounds = args.count > 3 ? Int(args[3])! : 1
            guard !sizes.isEmpty, sizes.allSatisfy({ $0 > 0 }), rounds > 0 else { throw LabError.usage }
            if ProcessInfo.processInfo.environment["REARVIEW_LAB_BARRIER"] == "1" {
                guard readLine() == "start" else { throw LabError.invalid }
            }
            let origin = ms()
            for r in 0..<rounds {
                for i in sizes.indices {
                    let size = sizes[(i+r) % sizes.count]
                    for start in stride(from: 0, to: units.count, by: size) {
                        let batch = Array(units[start..<min(start+size, units.count)])
                        try await measure(batch, size: size, round: r, session: session, origin: origin)
                    }
                }
            }
        default: throw LabError.usage
        }
    }
}

@available(macOS 26.4, *)
@MainActor
func perform(_ texts: [String], session: TranslationSession,
             onReply: (Int, String) throws -> Void) async throws {
    nonisolated(unsafe) let requests = texts.enumerated().map {
        TranslationSession.Request(sourceText: $1, clientIdentifier: String($0))
    }
    var seen = Set<Int>()
    for try await response in session.translate(batch: requests) {
        guard let id = response.clientIdentifier.flatMap(Int.init), texts.indices.contains(id),
              seen.insert(id).inserted else { throw LabError.invalid }
        try onReply(id, response.targetText)
    }
    guard seen.count == texts.count else { throw LabError.missing }
}

@available(macOS 26.4, *)
@MainActor
func measure(_ batch: [Unit], size: Int, round: Int, session: TranslationSession, origin: Double) async throws {
    let texts = batch.flatMap(\.segments)
    var outputs = Array(repeating: "", count: texts.count)
    var elapsed = Array(repeating: -1.0, count: texts.count)
    var failure: String?
    let cpu = cpuMS(), start = ms()
    do {
        try await perform(texts, session: session) { index, output in
            outputs[index] = output
            elapsed[index] = ms() - start
        }
    } catch { failure = String(describing: error) }
    let total = ms() - start
    var row: [String: Any] = ["event": "batch", "engine": "apple", "size": size, "round": round,
        "ids": batch.map(\.id), "out": outputs, "elapsed": elapsed, "ms": total,
        "cpu": cpuMS() - cpu, "peakMB": peakMB(), "offset": start-origin]
    if let failure { row["error"] = failure }
    try emit(row)
}

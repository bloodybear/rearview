import Foundation
@preconcurrency import Translation
@testable import Rearview

/// The broker owns both caches. Use a fresh instance per cold case, a prepared
/// system session for the complete run, and the real Apple streaming callback.
@available(macOS 26.4, *)
@MainActor
private final class Trial {
    let broker = TranslationBroker(direction: .japaneseToKorean, protectsNonSourceText: false)
    var calls = [[String: Any]]()
    var submitted = [String: Double]()
    var issued = [String: Double]()
    var returned = [String: Double]()
    var start = 0.0
    var cpu = 0.0
    var worker: Task<Void, Never>?

    func begin(_ session: TranslationSession) async throws {
        worker = Task {
            await broker.runStreaming(prepare: {}, model: { texts, receive in
                let submitted = ms()
                for source in texts { self.submitted[source] = submitted }
                var times = [Double]()
                let slot = self.calls.count
                self.calls.append([:])
                defer {
                    self.calls[slot] = ["start":submitted-self.start,"end":ms()-self.start,
                                       "characters":texts.map(\.count),"count":texts.count,"times":times]
                }
                try await perform(texts, session: session) { index, value in
                    self.returned[texts[index]] = ms()
                    times.append(ms()-self.start)
                    try receive(index, value)
                }
            })
        }
        while !broker.isReadyForTranslation { try await Task.sleep(for: .microseconds(100)) }
        cpu = cpuMS()
        start = ms()
    }

    func stop() async {
        worker?.cancel()
        await worker?.value
        worker = nil
    }

    func submit(_ text: String, code: Bool = false) -> Task<String, Error> {
        Task { @MainActor in
            self.issued[text] = ms()
            return try await self.broker.translate(text, options: .init(protectsNonSourceText: code,
                context: code ? "ax-code" : "ocr", preservesCodeSyntax: code))
        }
    }

    func report(_ name: String, _ round: Int, since: Double, at: Double, end: Double,
                values: [String], extra: [String: Any] = [:]) async throws {
        // The final recipient may resume before the framework closes its stream.
        // Preserve its timestamp, but wait for the model record before serializing.
        while calls.last?.isEmpty == true { try await Task.sleep(for: .milliseconds(1)) }
        try emit(["event": "broker", "case":name, "round":round,
                  "since":since-start,"first":at-since,"total":end-since,"calls":calls,
                  "cpu":cpuMS()-cpu,"peakMB":peakMB(),"values":values,"details":extra])
    }

    func run(_ name: String, _ round: Int, short: [String], medium: [String], long: String) async throws {
        switch name {
        case "idle":
            var waits = [Double](), latencies = [Double](), assembly = [Double](), values = [String]()
            for (i,text) in short.enumerated() {
                try await Task.sleep(for: .milliseconds((i*7)%17))
                let value = try await submit(text).value
                let done = ms()
                guard let sent = issued[text], let reply = returned[text], calls.count == i+1,
                      let call = submitted[text] else { throw LabError.missing }
                waits.append(call-sent)
                latencies.append(done-sent)
                assembly.append(done-reply)
                values.append(value)
            }
            try await report(name, round, since:start, at:start+latencies[0], end:ms(), values:values,
                       extra:["queue":waits,"latencies":latencies,"delivery":assembly])
        case "change", "burst", "followUp":
            var tasks = medium.prefix(24).map { submit($0) }
            var changes = [Double]()
            for i in 0..<(name == "burst" ? 4 : 1) {
                try await Task.sleep(for: .milliseconds(name == "burst" ? 150 : 70))
                changes.append(ms()-start)
                if name != "followUp" { tasks.forEach { $0.cancel() } }
                if i < 3 && name == "burst" {
                    tasks = medium.dropFirst((i+1)*24).prefix(24).map { submit($0) }
                }
            }
            let change = ms()
            let key = short[0]
            let value = try await TranslationScheduling.$isFollowUp.withValue(name == "followUp") {
                try await submit(key).value
            }
            let done = ms()
            for t in tasks {
                if name == "followUp" { _ = try await t.value }
                else { _ = try? await t.value }
            }
            try await report(name,round,since:change,at:done,end:ms(),values:[value],
                       extra:["changes":changes,"modelReturn":(returned[key] ?? -1)-change])
        case "reuse":
            let first = "let label = \"\(short[0])\" // \(short[1])"
            let edited = "let detail = \"\(short[0])\" // \(short[1])"
            let original = try await submit(first, code:true).value
            let inFlight = submit(long)
            try await Task.sleep(for: .milliseconds(70))
            let changed = ms()
            let reused = try await submit(edited, code:true).value
            let shown = ms()
            let paragraph = try await inFlight.value
            try await report(name, round, since:changed, at:shown, end:ms(), values:[original,reused,paragraph])
        case "cache":
            let a = short[0], b = short[1], c = short[2]
            let original = "let label = \"\(a)\" // \(b)"
            let edit = "let label = \"\(a)\" // \(c)"
            let value = try await submit(original, code: true).value
            let first = ms()
            var warm = [Double]()
            for _ in 0..<100 {
                let mark = ms()
                guard try await submit(original, code: true).value == value else { throw LabError.invalid }
                warm.append(ms()-mark)
            }
            guard calls.count == 1 else { throw LabError.invalid }
            let before = ms()
            let changed = try await submit(edit, code: true).value
            let end = ms()
            try await report(name, round, since:start, at:first, end:end, values:[value,changed],
                       extra:["hits":warm, "edit":end-before])
        default:
            let texts: [String]
            switch name {
            case "mix": texts = [long] + Array(short.prefix(8))
            case "table": texts = short
            case "body": texts = Array(medium.prefix(24))
            default: throw LabError.invalid
            }
            var values = [String](repeating:"", count:texts.count)
            var times = [Double](repeating:0,count:texts.count)
            try await withThrowingTaskGroup(of: (Int,String,Double).self) { group in
                for (i,text) in texts.enumerated() {
                    group.addTask {
                        let value = try await self.broker.translate(text)
                        return (i,value,ms())
                    }
                }
                for try await (i, value, time) in group { values[i] = value; times[i] = time }
            }
            try await report(name,round,since:start,at:times.min()!,end:times.max()!,values:values,
                       extra:["times":times.map { $0-start }])
        }
    }
}

@available(macOS 26.4, *)
@MainActor
func brokerProbe(_ units: [Unit], session: TranslationSession, rounds: Int) async throws {
    let plain = units.filter { !$0.code && $0.segments.count == 1 }.map(\.source)
    let short = Array(plain.filter { (4...14).contains($0.count) }.prefix(24))
    let medium = Array(plain.filter { (20...65).contains($0.count) }.prefix(96))
    guard short.count == 24, medium.count == 96, let long = plain.max(by: { $0.count < $1.count }) else {
        throw LabError.missing
    }
    for round in 0..<rounds {
        for name in rotate(["idle","table","body","mix","change","burst","followUp","cache","reuse"],round) {
            let trial = Trial()
            try await trial.begin(session)
            do {
                try await trial.run(name, round, short:short, medium:medium, long:long)
            } catch {
                await trial.stop()
                throw error
            }
            await trial.stop()
        }
    }
}

/// A new group becomes visible every 200ms, independently of completion.
/// No OCR, render costs, reused inputs, or delay between arriving requests.
@available(macOS 26.4, *)
@MainActor
func cadenceProbe(_ units: [Unit], session: TranslationSession) async throws {
    let plain = units.filter { !$0.code && $0.segments == [$0.source] &&
        $0.source == $0.source.trimmingCharacters(in: .whitespacesAndNewlines) }
    let labels = plain.filter { (4...14).contains($0.source.count) }
    let body = plain.filter { (20...65).contains($0.source.count) }
    let ticks = 20, period = 200
    struct Reply: Sendable { let id: String, status: String, text: String, at: Double }

    for (name, pool, width) in [("label",labels,1), ("labels",labels,4),
                                ("sentence",body,1), ("sentences",body,4), ("page",body,24)] {
        guard Set(pool.map(\.source)).count == pool.count, pool.count > width*ticks else { throw LabError.missing }
        let trial = Trial()
        try await trial.begin(session)
        do {
            var waves = [[Task<Reply,Never>]](), arrivals = [Double]()
            let clock = ContinuousClock(), origin = clock.now
            for index in 0...ticks {
                try await clock.sleep(until:origin + .milliseconds(index*period), tolerance:.zero)
                arrivals.append(ms()-trial.start)
                waves.last?.forEach { $0.cancel() }
                guard index < ticks else { break }
                let window = pool[(index*width)..<((index+1)*width)]
                waves.append(window.map { unit in
                    Task { @MainActor in
                        do {
                            let output = try await trial.broker.translate(unit.source)
                            return Reply(id:unit.id, status:"returned", text:output, at:ms()-trial.start)
                        } catch {
                            return Reply(id:unit.id, status:error is CancellationError ? "cancelled" : String(describing:error),
                                         text:"", at:ms()-trial.start)
                        }
                    }
                })
            }
            let cpu = cpuMS()-trial.cpu
            var replies = [[String:Any]]()
            for (index, wave) in waves.enumerated() {
                for task in wave {
                    let reply = await task.value
                    replies.append(["tick":index,"id":reply.id,"status":reply.status,"out":reply.text,"at":reply.at])
                }
            }
            // Wait out any residual Apple work before starting another case.
            let drain = ms()
            _ = try await trial.submit(pool[width*ticks].source).value
            let drainMS = ms()-drain
            await trial.stop()
            try emit(["event":"cadence","case":name,"arrivals":arrivals,"period":period,"width":width,
                      "replies":replies,"cpu":cpu,"drain":drainMS])
        } catch {
            await trial.stop()
            throw error
        }
    }
}

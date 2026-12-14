import AppKit
import ApplicationServices
import CryptoKit

/// Compile with the NotionAXCore sources from the revision under test.
/// Reads an already replayed fixture. No clicks, recording or translation.
@main enum AXCollectionProbe {
    private struct Replay: Decodable {
        struct Step: Decodable { let item, status: String }
        struct Environment: Decodable { let pageId: String }
        struct Screenshot: Decodable { let frame, viewport: AXBox }
        let status: String
        let documentUnchanged: Bool
        let environment: Environment
        let screenshot: Screenshot
        let steps: [Step]
    }

    private struct Timing: Decodable { let totalAXCalls: Int }
    private struct Sample: Encodable {
        let start, ms, cpu: Double
        let calls, nodes, paragraphs, lines: Int
        let identity, status: String
    }

    // A page can change between successive reads. Only compare settled signatures.
    private static func identity(_ units: [AXParagraph]) throws -> String {
        struct Line: Encodable { let text: String; let box: AXBox }
        struct Unit: Encodable { let text: String; let box: AXBox; let lines: [Line] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(units.map { p in
            Unit(text: p.text, box: p.box, lines: p.lineRanges.map { Line(text: $0.text, box: $0.box) })
        })
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @MainActor static func main() async {
        do { try await measure() }
        catch {
            FileHandle.standardError.write(Data("AX probe failed: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor private static func measure() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, let count = Int(args[2]), count > 0,
              let interval = Int(args[3]), interval >= 0 else {
            FileHandle.standardError.write(Data("Usage: AXCollectionProbe result.json sample-count interval-ms\n".utf8))
            throw AXExtractionError.invalidRequest
        }
        let decoder = JSONDecoder()
        let replay = try decoder.decode(Replay.self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
        let page = replay.environment.pageId.replacingOccurrences(of: "-", with: "").lowercased()
        guard replay.documentUnchanged, !page.isEmpty, ["verified", "partial"].contains(replay.status),
              !replay.steps.isEmpty, replay.steps.allSatisfy({
                  $0.status == "verified" || ($0.item == "zoom" && $0.status == "unsupported")
              }) else { throw AXExtractionError.invalidRequest }
        guard AXIsProcessTrusted() else { throw AXExtractionError.permissionDenied }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "notion.id").first
        else { throw AXExtractionError.targetTerminated }
        let frame = replay.screenshot.frame.cgRect
        let selection = replay.screenshot.viewport.cgRect
        let windows = AXWindowMatch.visibleWindows(processID: app.processIdentifier, matching: frame)
        guard windows.count == 1, let window = windows.first else { throw AXExtractionError.windowMappingFailed }
        let provider = NativeSessionAXProvider()
        var samples = [Sample]()
        do {
            for _ in 0..<count {
                var request = AXExtractionRequest(processID: app.processIdentifier, windowID: window.id,
                    windowFrame: frame, selectionRegion: selection, pruneOffscreenBranches: true)
                request.trackGeometryObservations = true
                let start = ProcessInfo.processInfo.systemUptime
                let cpu = clock()
                let snapshot = try await provider.collect(request)
                let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
                let cpuMS = Double(clock() - cpu) * 1000 / Double(CLOCKS_PER_SEC)
                guard snapshot.documentSurfaces.contains(where: {
                    $0.url?.replacingOccurrences(of: "-", with: "").lowercased().contains(page) == true
                }) else { throw AXExtractionError.windowChanged }
                let timing = try decoder.decode(Timing.self, from: snapshot.metadata)
                let units = snapshot.paragraphUnits
                samples.append(Sample(start: start, ms: ms, cpu: cpuMS, calls: timing.totalAXCalls,
                    nodes: snapshot.observations.count, paragraphs: units.count,
                    lines: units.reduce(0) { $0 + $1.lineRanges.count },
                    identity: try identity(units), status: snapshot.status.rawValue))
                // Do not compensate for a slow sample by launching a burst.
                let remaining = Double(interval) / 1000 - (ProcessInfo.processInfo.systemUptime - start)
                if samples.count < count, remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
            }
        } catch {
            await provider.endSession()
            throw error
        }
        await provider.endSession()
        FileHandle.standardOutput.write(try JSONEncoder().encode(samples))
    }
}

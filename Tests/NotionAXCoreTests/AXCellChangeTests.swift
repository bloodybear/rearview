import AppKit
import XCTest
@testable import NotionAXCore

final class AXCellChangeTests: XCTestCase {
    func testLiveCellEditMatchesFullReadAndReusesNeighbor() throws {
        guard let executable = ProcessInfo.processInfo.environment["REARVIEW_CELL_FIXTURE"] else {
            throw XCTSkip("Provide the local two-cell AppKit fixture")
        }
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = [input.path]
        try process.run()
        defer {
            process.terminate()
            try? FileManager.default.removeItem(at: input)
        }
        let app = AXUIElementCreateApplication(process.processIdentifier)
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var result: CFTypeRef?
            AXUIElementCopyAttributeValue(element, name as CFString, &result)
            return result
        }
        func waitFor(_ check: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(5)
            while !check() {
                guard Date() < deadline else { throw CocoaError(.coderValueNotFound) }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        var cells: [AXUIElement] = []
        try waitFor {
            guard let window = (attribute(app,"AXWindows") as? [AXUIElement])?.first,
                  let children = attribute(window,"AXChildren") as? [AXUIElement] else { return false }
            cells = children.filter { attribute($0,"AXRole") as? String == "AXTextField" }
            return cells.count == 2
        }
        let first = try XCTUnwrap(cells.first { attribute($0,"AXValue") as? String == "設計" })
        let store = AXPartialReadStore()
        var dirty = CGRect.zero
        for cell in cells {
            var point = CGPoint.zero
            var size = CGSize.zero
            let position = try XCTUnwrap(attribute(cell,"AXPosition"))
            let dimensions = try XCTUnwrap(attribute(cell,"AXSize"))
            XCTAssertTrue(AXValueGetValue(position as! AXValue,.cgPoint,&point))
            XCTAssertTrue(AXValueGetValue(dimensions as! AXValue,.cgSize,&size))
            let rect = CGRect(origin:point,size:size)
            if CFEqual(cell,first) { dirty = rect }
            store.boundaries.append(.init(element:cell,role:"AXCell",frame:rect,children:[],
                                          footprint:rect,elements:[.init(value:cell)]))
            store.reads[.init(element:.init(value:cell),name:"AXValue",argument:nil)] = attribute(cell,"AXValue")
        }
        for text in ["修正済み","", "再入力"] {
            try text.write(to: input, atomically:true, encoding:.utf8)
            try waitFor { attribute(first,"AXValue") as? String == text }
            let reads = AXPartialReads(previous:store)
            try reads.prepare(dirty:[dirty])
            for cell in cells {
                let full = attribute(cell,"AXValue") as? String
                let partial = reads.read(cell,name:"AXValue",argument:nil) {
                    (.success,attribute(cell,"AXValue"))
                }
                XCTAssertEqual(partial.1 as? String,full)
                XCTAssertEqual(full,CFEqual(cell,first) ? text : "試験")
            }
            XCTAssertEqual(reads.hits,1)
            XCTAssertEqual(reads.nativeReads,1)
        }
    }
}

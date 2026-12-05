import Foundation
import CoreGraphics
import NotionAXCore

/// A frame-local rendering view. Original extraction artifacts remain untouched.
enum AXYomiGeometry {
    static func applying(_ dy: CGFloat, body: AXYomiBody,
                         to source: AXExtractionSnapshot) throws -> AXExtractionSnapshot {
        guard dy.isFinite, dy != 0 else { return source }
        var paragraphs = try JSONSerialization.jsonObject(with:source.paragraphs) as! [String:Any]
        var nodes = try JSONSerialization.jsonObject(with:source.nodes) as! [[String:Any]]
        let byID = Dictionary(uniqueKeysWithValues:nodes.compactMap { row in
            (row["id"] as? Int).map { ($0,row) }
        })
        func belongs(_ id: Int) -> Bool {
            var current: Int? = id, seen = Set<Int>()
            while let value = current, seen.insert(value).inserted {
                if body.paragraphIDs.contains(value) { return true }
                current = byID[value]?["parent"] as? Int
            }
            return false
        }
        func box(_ value: Any?) -> CGRect? {
            guard let b=value as? [String:Double],let x=b["x"],let y=b["y"],let w=b["width"],let h=b["height"] else {return nil}
            return CGRect(x:x,y:y,width:w,height:h)
        }
        func encoded(_ r: CGRect) -> [String:Double] {
            ["x":r.minX,"y":r.minY,"width":r.width,"height":r.height]
        }
        func moved(_ value: Any) -> Any {
            if let rect=box(value) { return encoded(rect.offsetBy(dx:0,dy:dy)) }
            if let array=value as? [Any] {return array.map(moved)}
            if let object=value as? [String:Any] {return object.mapValues(moved)}
            return value
        }
        paragraphs["units"] = (paragraphs["units"] as? [[String:Any]] ?? []).map { original -> [String:Any] in
            guard let id=original["node"] as? Int,body.paragraphIDs.contains(id) else {return original}
            var unit=original.mapValues(moved)
            // AXPosition/AXSize of Chromium text containers can ALREADY be
            // clipped to the scroller. A viewport edge is not a content edge.
            // Only reopen that rendering clip when native uncut line geometry
            // proves text crosses it. Raw extraction and line sizes are unchanged.
            if let native=box(original["originalBox"] ?? original["box"]) {
                let content=native.offsetBy(dx:0,dy:dy)
                var rawLines=original["lineRanges"] as? [[String:Any]] ?? []
                for part in original["inlineContent"] as? [[String:Any]] ?? [] where part["kind"] as? String == "text" {
                    rawLines += part["lineRanges"] as? [[String:Any]] ?? []
                }
                let lineBoxes=rawLines.compactMap { box($0["box"]) }
                let clippedTop=abs(native.minY-body.viewport.minY)<=1 && lineBoxes.contains {$0.minY<native.minY-1}
                let clippedBottom=abs(native.maxY-body.viewport.maxY)<=1 && lineBoxes.contains {$0.maxY>native.maxY+1}
                let top=clippedTop ? body.viewport.minY:content.minY
                let bottom=clippedBottom ? body.viewport.maxY:content.maxY
                let exposed=CGRect(x:content.minX,y:top,width:content.width,height:max(0,bottom-top))
                let clipped=exposed.intersection(body.viewport)
                unit["box"]=encoded(content)
                unit["originalBox"]=encoded(content)
                unit["visibleBoxes"]=clipped.isNull || clipped.isEmpty ? []:[encoded(clipped)]
                if original["displayBoxes"] != nil {
                    let right=original["layoutExpansionRight"] as? Double ?? native.maxX
                    let display=CGRect(x:exposed.minX,y:exposed.minY,width:max(exposed.width,right-exposed.minX),height:exposed.height).intersection(body.viewport)
                    unit["displayBoxes"]=display.isNull || display.isEmpty ? []:[encoded(display)]
                }
            }
            // Existing collection occlusions are fixed in capture coordinates.
            var masks=original["occlusionBoxes"] as? [[String:Double]] ?? []
            masks += body.exclusions.map(encoded)
            unit["occlusionBoxes"]=masks
            return unit
        }
        for index in nodes.indices {
            if let id=nodes[index]["id"] as? Int,belongs(id),let frame=nodes[index]["frame"] {
                nodes[index]["frame"]=moved(frame)
            }
        }
        let options: JSONSerialization.WritingOptions = [.sortedKeys]
        return try AXExtractionSnapshot(nodes:JSONSerialization.data(withJSONObject:nodes,options:options),
            selected:source.selected,paragraphs:JSONSerialization.data(withJSONObject:paragraphs,options:options),metadata:source.metadata)
    }
}

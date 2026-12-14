import Foundation
import CoreGraphics
import NotionAXCore

/// A frame-local rendering view. Original extraction artifacts remain untouched.
enum AXYomiGeometry {
    static func applying(_ dy: CGFloat, body: AXYomiBody,
                         to source: AXExtractionSnapshot, plan: AXYomiTemporalCorrection? = nil,
                         record: ((AXYomiTemporalCorrection.Record) -> Void)? = nil) throws -> AXExtractionSnapshot {
        guard dy.isFinite, dy != 0 || plan != nil else { return source }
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
            let paragraphDecision=plan?.decision(observation:AXCoordinateObservation.decode(original["boxObservation"]))
            let paragraphDY=paragraphDecision?.dy ?? dy
            if let paragraphDecision { record?(.init(node:id,geometry:"paragraph",observation:AXCoordinateObservation.decode(original["boxObservation"]),decision:paragraphDecision)) }
            var unit=plan == nil ? original.mapValues(moved):original
            let main=original["lineRanges"] as? [[String:Any]] ?? []
            func correctedLine(_ row:[String:Any],identity:AXYomiTemporalCorrection.Identity?,label:String) -> [String:Any] {
                guard let plan,let rect=box(row["box"]) else {return row}
                let observation=AXCoordinateObservation.decode(row["boxObservation"])
                let decision=plan.decision(observation:observation,identity:identity)
                record?(.init(node:id,geometry:label,observation:observation,decision:decision))
                var result=row;result["box"]=encoded(rect.offsetBy(dx:0,dy:decision.dy));return result
            }
            if plan != nil {
                unit["lineRanges"]=main.enumerated().map { correctedLine($0.element,identity:.init(node:id,line:$0.offset),label:"line:\($0.offset)") }
                if let content=original["inlineContent"] as? [[String:Any]] {
                    unit["inlineContent"]=content.map { part -> [String:Any] in
                        guard part["kind"] as? String == "text" else {return part}
                        var value=part
                        value["lineRanges"]=(part["lineRanges"] as? [[String:Any]] ?? []).map { line in
                            let index=main.firstIndex { ($0["segment"] as? Int)==(part["id"] as? Int) && ($0["segmentRangeStart"] as? Int)==(line["rangeStart"] as? Int) && ($0["rangeLength"] as? Int)==(line["rangeLength"] as? Int) }
                            return correctedLine(line,identity:index.map{.init(node:id,line:$0)},label:"segment:\(part["id"] ?? "?"):\(line["rangeStart"] ?? "?")")
                        }
                        return value
                    }
                }
                if let segments=original["codeSegments"] as? [[String:Any]] {
                    unit["codeSegments"]=segments.map { segment -> [String:Any] in
                        var value=segment
                        value["pieces"]=(segment["pieces"] as? [[String:Any]] ?? []).map { piece in
                            let index=main.firstIndex { ($0["rangeStart"] as? Int)==(piece["rangeStart"] as? Int) && ($0["rangeLength"] as? Int)==(piece["rangeLength"] as? Int) }
                            return correctedLine(piece,identity:index.map{.init(node:id,line:$0)},label:"code:\(segment["id"] ?? "?"):\(piece["rangeStart"] ?? "?")")
                        }
                        return value
                    }
                }
            }
            // AXPosition/AXSize of Chromium text containers can ALREADY be
            // clipped to the scroller. A viewport edge is not a content edge.
            // Only reopen that rendering clip when native uncut line geometry
            // proves text crosses it. Raw extraction and line sizes are unchanged.
            if let native=box(original["originalBox"] ?? original["box"]) {
                let content=native.offsetBy(dx:0,dy:paragraphDY)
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
                if let plan,let rect=box(frame) {
                    let observation=AXCoordinateObservation.decode(nodes[index]["frameObservation"])
                    let decision=plan.decision(observation:observation,node:id)
                    nodes[index]["frame"]=encoded(rect.offsetBy(dx:0,dy:decision.dy))
                    record?(.init(node:id,geometry:"node",observation:observation,decision:decision))
                } else { nodes[index]["frame"]=moved(frame) }
            }
        }
        // This is an in-memory rendering snapshot, not a canonical disk artifact.
        // Sorting every observation dictionary dominates the small geometry pass.
        if plan != nil { return try AXExtractionSnapshot(rendering:source,nodes:nodes,paragraphs:paragraphs) }
        let options: JSONSerialization.WritingOptions = [.sortedKeys]
        return try AXExtractionSnapshot(nodes:JSONSerialization.data(withJSONObject:nodes,options:options),
            selected:source.selected,paragraphs:JSONSerialization.data(withJSONObject:paragraphs,options:options),metadata:source.metadata)
    }
}

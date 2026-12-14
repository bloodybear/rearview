import Foundation

// Geometry-only copies preserve already decoded text/style/observation values.
// Keep the JSON report representation in sync without decoding it a second time.
private func geometryBox(_ raw:Any?) throws -> AXBox? {
    guard let raw else {return nil}
    guard let b=raw as? [String:Double],let x=b["x"],let y=b["y"],let w=b["width"],let h=b["height"],
          [x,y,w,h].allSatisfy(\.isFinite) else {throw CocoaError(.coderInvalidValue)}
    return AXBox(x:x,y:y,width:w,height:h)
}
private func geometryBoxes(_ raw:Any?) throws -> [AXBox]? {
    guard let raw else {return nil}
    guard let boxes=raw as? [[String:Any]] else {throw CocoaError(.coderInvalidValue)}
    return try boxes.map {guard let b=try geometryBox($0) else {throw CocoaError(.coderInvalidValue)};return b}
}
private func geometryLines(_ source:[AXLine],_ raw:Any?) throws -> [AXLine] {
    guard let rows=raw as? [[String:Any]],rows.count==source.count else {throw CocoaError(.coderInvalidValue)}
    var result=source
    for i in rows.indices {
        guard rows[i]["rangeStart"] as? Int == source[i].rangeStart,rows[i]["rangeLength"] as? Int == source[i].rangeLength,
              let b=try geometryBox(rows[i]["box"]) else {throw CocoaError(.coderInvalidValue)}
        result[i].box=b
    }
    return result
}
private func geometryParagraph(_ source:AXParagraph,_ row:[String:Any]) throws -> AXParagraph {
    guard row["node"] as? Int == source.node,let b=try geometryBox(row["box"]) else {throw CocoaError(.coderInvalidValue)}
    var result=source
    result.box=b;result.originalBox=try geometryBox(row["originalBox"])
    result.visibleBoxes=try geometryBoxes(row["visibleBoxes"])
    result.displayBoxes=try geometryBoxes(row["displayBoxes"])
    result.occlusionBoxes=try geometryBoxes(row["occlusionBoxes"])
    result.lineRanges=try geometryLines(source.lineRanges,row["lineRanges"])
    if var content=source.inlineContent {
        guard let rows=row["inlineContent"] as? [[String:Any]],rows.count==content.count else {throw CocoaError(.coderInvalidValue)}
        for i in content.indices {
            guard rows[i]["id"] as? Int == content[i].id else {throw CocoaError(.coderInvalidValue)}
            if let lines=content[i].lineRanges {content[i].lineRanges=try geometryLines(lines,rows[i]["lineRanges"])}
        }
        result.inlineContent=content
    }
    if var code=source.codeSegments {
        guard let rows=row["codeSegments"] as? [[String:Any]],rows.count==code.count else {throw CocoaError(.coderInvalidValue)}
        for i in code.indices {
            guard rows[i]["id"] as? Int == code[i].id,let pieces=rows[i]["pieces"] as? [[String:Any]],pieces.count==code[i].pieces.count else {throw CocoaError(.coderInvalidValue)}
            for j in pieces.indices {code[i].pieces[j].box=try geometryBox(pieces[j]["box"])}
        }
        result.codeSegments=code
    }
    return result
}
extension AXExtractionSnapshot {
    package init(rendering source:AXExtractionSnapshot,nodes:[[String:Any]],paragraphs:[String:Any]) throws {
        guard nodes.count==source.observations.count,let units=paragraphs["units"] as? [[String:Any]],units.count==source.paragraphUnits.count else {throw CocoaError(.coderInvalidValue)}
        var observations=source.observations
        for i in nodes.indices {
            guard nodes[i]["id"] as? Int == observations[i].id else {throw CocoaError(.coderInvalidValue)}
            observations[i].frame=try geometryBox(nodes[i]["frame"])
        }
        self.observations=observations
        paragraphUnits=try zip(source.paragraphUnits,units).map {try geometryParagraph($0,$1)}
        self.nodes=try JSONSerialization.data(withJSONObject:nodes)
        self.paragraphs=try JSONSerialization.data(withJSONObject:paragraphs)
        selected=source.selected;metadata=source.metadata
        imageViewerActive=source.imageViewerActive;prefetchCandidateCount=source.prefetchCandidateCount;status=source.status
    }
}

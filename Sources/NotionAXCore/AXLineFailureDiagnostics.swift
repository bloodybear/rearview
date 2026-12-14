import Foundation
import ApplicationServices

/// Numeric and fixed-label evidence only. IDs are local to one collection attempt.
public struct AXLineFailureDiagnostics: Codable, Sendable {
    public var schemaVersion = 1
    public var finalAttempt = 0
    public var total = 0
    public var omitted = 0
    public var aggregates: [String:Int] = [:]
    public var samples: [[String:String]] = []
}

package final class AXLineFailureRecorder {
    var value = AXLineFailureDiagnostics()
    private var nextScope = 0
    func beginAttempt() { value.finalAttempt += 1 }
    func beginScope() -> Int { nextScope += 1; return nextScope }
    func record(reason:String, code:Int32?, text:String, start:Int, scope:Int, context:[String:String], box:CGRect?) {
        value.total += 1
        let kind = Self.textKind(text)
        var fields = context
        fields.merge(["attempt":String(value.finalAttempt),"scope":String(scope),"reason":reason,
                      "textKind":kind,"rangeStart":String(start),"rangeLength":String(text.utf16.count),
                      "sourceValidated":"true"]) { _,new in new }
        for (name,label) in [("reason",reason),("path",context["path"] ?? "unknown"),("textKind",kind)] {
            value.aggregates["attempt.\(value.finalAttempt).\(name).\(label)",default:0] += 1
        }
        guard value.samples.count < 32 else { value.omitted += 1; return }
        if let code { fields["code"] = String(code) }
        if let box { Self.addBox(box,prefix:"returned",to:&fields) }
        value.samples.append(fields)
    }
    func finish(scope:Int, lines:Int, covered:Int, discovered:Int, pending:Int, discoveryComplete:Bool) {
        for i in value.samples.indices where value.samples[i]["scope"] == String(scope) {
            value.samples[i].merge(["successfulLines":String(lines),"coveredUTF16Length":String(covered),
                "discoveredLines":String(discovered),"pendingBounds":String(pending),
                "discoveryComplete":String(discoveryComplete)]) { _,new in new }
        }
    }
    // Resolve only retained samples against the final units already constructed.
    // The owner frame and the selected paragraph frame have different meanings.
    func resolveParagraphBoxes(_ paragraphs:[[String:Any]]) {
        for i in value.samples.indices where value.samples[i]["attempt"] == String(value.finalAttempt) {
            guard let owner=value.samples[i]["paragraphNode"].flatMap(Int.init) else { continue }
            guard let paragraph=paragraphs.first(where:{ $0["node"] as? Int == owner }),
                  let b=(paragraph["originalBox"] ?? paragraph["box"]) as? [String:Double],
                  let x=b["x"],let y=b["y"],let w=b["width"],let h=b["height"] else {
                value.samples[i]["selectedParagraphFound"]="false";continue
            }
            value.samples[i]["selectedParagraphFound"]="true"
            Self.addBox(CGRect(x:x,y:y,width:w,height:h),prefix:"paragraph",to:&value.samples[i])
        }
    }
    static func textKind(_ text:String) -> String {
        if text.isEmpty { return "empty" }
        var newline = false, space = false
        for scalar in text.unicodeScalars {
            if CharacterSet.newlines.contains(scalar) { newline = true }
            else if CharacterSet.whitespaces.contains(scalar) { space = true }
            else { return "text" }
        }
        return newline ? (space ? "whitespace_newlines" : "newlines") : "whitespace"
    }
    static func addBox(_ box:CGRect,prefix:String,to fields:inout [String:String]) {
        for (key,v) in [("X",box.origin.x),("Y",box.origin.y),("Width",box.width),("Height",box.height)] where v.isFinite {
            fields[prefix+key] = String(Double(v))
        }
    }
}

/// Decodes the already-returned value. Does not make any AX calls.
package struct AXLineBoundsObservation {
    let box: CGRect?
    let reason: String?
    let valid: Bool
    static func decode(error:AXError?, value:CFTypeRef?, blocked:String? = nil) -> Self {
        if let blocked { return .init(box:nil,reason:blocked,valid:false) }
        guard error == .success else { return .init(box:nil,reason:"api_error",valid:false) }
        guard let value else { return .init(box:nil,reason:"missing_value",valid:false) }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return .init(box:nil,reason:"wrong_type",valid:false) }
        var box=CGRect.zero
        guard AXValueGetValue(value as! AXValue,.cgRect,&box) else { return .init(box:nil,reason:"conversion_failed",valid:false) }
        guard box.origin.x.isFinite,box.origin.y.isFinite,box.width.isFinite,box.height.isFinite else { return .init(box:box,reason:"nonfinite",valid:false) }
        guard box.width>0,box.height>0 else { return .init(box:box,reason:"nonpositive",valid:false) }
        return .init(box:box,reason:nil,valid:true)
    }
}

extension RangeInvestigator {
    var lineFailureRecorder: AXLineFailureRecorder? {
        (Thread.current.threadDictionary["rearview.ax.diagnostics"] as? AXQueryDiagnostics)?.lineFailures
    }
    func lineFailure(_ observation:AXLineBoundsObservation,code:Int32?,text:String,start:Int,scope:Int,context:[String:String]) {
        guard let reason=observation.reason else { return }
        var context=context
        context.merge(lineContext) { current,_ in current }
        for (key,prefix) in [("sourceNode","node"),("firstSourceNode","firstNode"),("lastSourceNode","lastNode")] {
            if let id=context[key].flatMap(Int.init), let box=lineNodeBoxes[id] {
                AXLineFailureRecorder.addBox(box,prefix:prefix,to:&context)
                context[prefix+"IntersectsViewport"]=String(box.intersects(lineViewport))
                if let capture=Self.captureBox(context) { context[prefix+"IntersectsCapture"]=String(box.intersects(capture)) }
            }
        }
        AXLineFailureRecorder.addBox(lineViewport,prefix:"viewport",to:&context)
        context["returnedGeometryValid"]=String(observation.valid)
        // An invalid/empty box does not establish that the text is off-screen.
        lineFailureRecorder?.record(reason:reason,code:code,text:text,start:start,scope:scope,context:context,box:observation.box)
    }
    private static func captureBox(_ context:[String:String]) -> CGRect? {
        guard let x=context["captureX"].flatMap(Double.init),let y=context["captureY"].flatMap(Double.init),
              let w=context["captureWidth"].flatMap(Double.init),let h=context["captureHeight"].flatMap(Double.init) else { return nil }
        return CGRect(x:x,y:y,width:w,height:h)
    }

}

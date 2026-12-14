import Foundation
import ApplicationServices

public struct AXCollectionDiagnostics: Codable, Sendable {
    public var fields: [String:String]
    public var lineFailures: AXLineFailureDiagnostics?
    public var queryResults: [String:Int]
    public init(fields:[String:String] = [:],queryResults:[String:Int] = [:],lineFailures:AXLineFailureDiagnostics? = nil) { self.fields=fields;self.queryResults=queryResults;self.lineFailures=lineFailures }
}

/// Capture-local aggregates; never retain AX arguments, values, or descriptions.
package final class AXQueryDiagnostics {
    static let buckets: [Double] = [0.0001,0.0005,0.001,0.005,0.020,0.100,0.350]
    final class Timing {
        var count = 0, total = 0.0, maximum = 0.0, slow = 0
        var histogram = [Int](repeating:0,count:8)
        var errors: [Int32:Int] = [:]
    }
    let collectsTimings: Bool
    init(collectsTimings:Bool = true) { self.collectsTimings = collectsTimings }
    let lineFailures = AXLineFailureRecorder()
    var counts: [String:Int] = [:]
    var timings: [String:Timing] = [:]
    var slowest: [(String,String,Double,Int32,Int?,AXUIElement?)] = []
    var onStage: (@Sendable (String,UInt64) -> Void)?
    private var stageStarted = DispatchTime.now().uptimeNanoseconds
    private(set) var stage = "request"
    private var stages: [String:Double] = [:]
    func enter(_ name:String) {
        guard collectsTimings else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        stages[stage,default:0] += Double(now-stageStarted)/1e9
        stage = name; stageStarted = now
        onStage?(name,now)
    }
    func duration(_ name:String, started:UInt64, result:AXError, element:AXUIElement? = nil, ended:UInt64 = DispatchTime.now().uptimeNanoseconds) {
        guard collectsTimings else { return }
        let key: String
        if timings[name] != nil { key = name }
        else { key = timings.count < 64 && name.hasPrefix("AX") && name.count < 100 && name.allSatisfy({ $0.isLetter || $0 == "+" }) ? name : "other" }
        let seconds = Double(ended-started)/1e9
        let value:Timing
        if let existing=timings[key] { value=existing }
        else { value=Timing();timings[key]=value }
        value.count += 1; value.total += seconds; value.maximum = max(value.maximum,seconds)
        if result != .success { value.errors[result.rawValue,default:0] += 1 }
        if seconds > 0.020 { value.slow += 1 }
        value.histogram[Self.buckets.firstIndex(where:{seconds <= $0}) ?? 7] += 1
        if seconds > 0.020 {
            slowest.append((key,stage,seconds,result.rawValue,nil,element))
            slowest.sort { $0.2 > $1.2 }; if slowest.count > 16 { slowest.removeLast() }
        }
    }
    var timingFields: [String:String] {
        guard collectsTimings else { return [:] }
        var fields: [String:String] = ["stageTimingVersion":"2"]
        for (name,v) in timings {
            let prefix = "api.\(name)."
            fields[prefix+"count"] = String(v.count); fields[prefix+"seconds"] = String(v.total)
            fields[prefix+"maxSeconds"] = String(v.maximum); fields[prefix+"slowCount"] = String(v.slow)
            for (code,count) in v.errors { fields[prefix+"error"+String(code).replacingOccurrences(of:"-",with:"Negative")] = String(count) }
            for (i,n) in v.histogram.enumerated() { fields[prefix+"bucket\(i)"] = String(n) }
        }
        var completed = stages
        completed[stage,default:0] += Double(DispatchTime.now().uptimeNanoseconds-stageStarted)/1e9
        for (name,seconds) in completed { fields["stage."+name+".seconds"] = String(seconds) }
        for (i,v) in slowest.enumerated() {
            fields["slow.\(i).api"] = v.0; fields["slow.\(i).stage"] = v.1
            fields["slow.\(i).seconds"] = String(v.2); fields["slow.\(i).result"] = String(v.3)
            if let node=v.4 { fields["slow.\(i).node"] = String(node) }
        }
        return fields
    }
    func resolveSlowNodes(_ elements:[AXUIElement]) {
        for i in slowest.indices {
            if let element=slowest[i].5 { slowest[i].4 = elements.firstIndex(where:{CFEqual($0,element)}) }
            slowest[i].5 = nil
        }
    }
    func record(_ name:String,_ result:AXError) {
        let key="\(name):\(result.rawValue)"
        if counts.count < 200 || counts[key] != nil { counts[key,default:0]+=1 }
        else { counts["other",default:0]+=1 }
    }
}
package func recordAXResult(_ name:String,_ result:AXError) {
    recordAXResult(name, result, cache: AXPartialReads.current,
                   metrics: Thread.current.threadDictionary["rearview.ax.diagnostics"] as? AXQueryDiagnostics)
}
func recordAXResult(_ name: String, _ result: AXError, cache: AXPartialReads?, metrics: AXQueryDiagnostics?) {
    if let cache, cache.lastReadWasCached { cache.lastReadWasCached = false; return }
    metrics?.record(name, result)
}
package func enterAXStage(_ name:String) {
    (Thread.current.threadDictionary["rearview.ax.diagnostics"] as? AXQueryDiagnostics)?.enter(name)
}
private func nativeAXAttribute(_ element:AXUIElement,_ name:CFString,_ output:UnsafeMutablePointer<CFTypeRef?>) -> AXError {
    guard let metrics = Thread.current.threadDictionary["rearview.ax.diagnostics"] as? AXQueryDiagnostics, metrics.collectsTimings else { return AXUIElementCopyAttributeValue(element,name,output) }
    let start = DispatchTime.now().uptimeNanoseconds
    let result = AXUIElementCopyAttributeValue(element,name,output)
    metrics.duration(name as String,started:start,result:result,element:element); return result
}
private func nativeAXParameter(_ element:AXUIElement,_ name:CFString,_ argument:CFTypeRef,_ output:UnsafeMutablePointer<CFTypeRef?>) -> AXError {
    guard let metrics = Thread.current.threadDictionary["rearview.ax.diagnostics"] as? AXQueryDiagnostics, metrics.collectsTimings else { return AXUIElementCopyParameterizedAttributeValue(element,name,argument,output) }
    let start = DispatchTime.now().uptimeNanoseconds
    let result = AXUIElementCopyParameterizedAttributeValue(element,name,argument,output)
    metrics.duration(name as String,started:start,result:result,element:element); return result
}
private func nativeAXMultiple(_ element:AXUIElement,_ names:CFArray,_ options:AXCopyMultipleAttributeOptions,_ output:UnsafeMutablePointer<CFArray?>, metrics: AXQueryDiagnostics?) -> AXError {
    guard let metrics, metrics.collectsTimings else { return AXUIElementCopyMultipleAttributeValues(element,names,options,output) }
    let start = DispatchTime.now().uptimeNanoseconds
    let result = AXUIElementCopyMultipleAttributeValues(element,names,options,output)
    metrics.duration("AXMultipleAttributes",started:start,result:result,element:element); return result
}

/// Readable during a blocked AX call without waiting for the AX serial queue.
package final class AXCollectionProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var fields: [String:String] = [:]
    func update(request:UUID,stage:String,started:UInt64) {
        lock.lock(); defer { lock.unlock() }
        fields = ["requestID":request.uuidString,"stage":stage,"startedNanoseconds":String(started)]
    }
    func snapshot() -> [String:String] {
        lock.lock(); defer { lock.unlock() }
        var value=fields;value["observedNanoseconds"]=String(DispatchTime.now().uptimeNanoseconds);return value
    }
}

package func timedAXSet(_ element:AXUIElement,_ name:CFString,_ value:CFTypeRef) -> AXError {
    guard let metrics = Thread.current.threadDictionary["rearview.ax.diagnostics"] as? AXQueryDiagnostics, metrics.collectsTimings else { return AXUIElementSetAttributeValue(element,name,value) }
    let start = DispatchTime.now().uptimeNanoseconds
    let result = AXUIElementSetAttributeValue(element,name,value)
    metrics.duration((name as String)+"Set",started:start,result:result,element:element); metrics.record((name as String)+"Set",result); return result
}
package func timedAXTimeout(_ element:AXUIElement,_ timeout:Float) -> AXError {
    guard let metrics = Thread.current.threadDictionary["rearview.ax.diagnostics"] as? AXQueryDiagnostics, metrics.collectsTimings else { return AXUIElementSetMessagingTimeout(element,timeout) }
    let start = DispatchTime.now().uptimeNanoseconds
    let result = AXUIElementSetMessagingTimeout(element,timeout)
    metrics.duration("AXSetMessagingTimeout",started:start,result:result,element:element); metrics.record("AXSetMessagingTimeout",result); return result
}

package func timedAXAttribute(_ element: AXUIElement, _ name: CFString, _ output: UnsafeMutablePointer<CFTypeRef?>) -> AXError {
    let cache = AXPartialReads.current
    return AXCoordinateTracking.read(element, name: name as String, argument: nil, cache: cache) {
        guard let cache else { return nativeAXAttribute(element, name, output) }
        let result = cache.read(element, name: name as String, argument: nil) {
            var value: CFTypeRef?
            let error = nativeAXAttribute(element, name, &value)
            return (error, value)
        }
        output.pointee = result.1
        return result.0
    }
}

package func timedAXParameter(_ element: AXUIElement, _ name: CFString, _ argument: CFTypeRef,
                              _ output: UnsafeMutablePointer<CFTypeRef?>) -> AXError {
    let cache = AXPartialReads.current
    return AXCoordinateTracking.read(element, name: name as String, argument: argument, cache: cache) {
        guard let cache else { return nativeAXParameter(element, name, argument, output) }
        let result = cache.read(element, name: name as String, argument: argument) {
            var value: CFTypeRef?
            let error = nativeAXParameter(element, name, argument, &value)
            return (error, value)
        }
        output.pointee = result.1
        return result.0
    }
}

/// Resolve the queue's capture-local objects once per tree walk. A fallback
/// collection installs a new read store and creates a new context.
struct AXMultipleReadContext {
    let cache = AXPartialReads.current
    let tracker = AXCoordinateTracking.current
    let metrics = Thread.current.threadDictionary["rearview.ax.diagnostics"] as? AXQueryDiagnostics
    let cancellation = Thread.current.threadDictionary["rearview.ax.cancellation"] as? AXCancellation

    func read(_ element: AXUIElement, _ names: CFArray, _ options: AXCopyMultipleAttributeOptions,
              _ output: UnsafeMutablePointer<CFArray?>, tracksGeometry: Bool) -> AXError {
        let name = options.isEmpty ? "multiple:0" : "multiple:\(options.rawValue)"
        return AXCoordinateTracking.read(element, name: name, argument: names, tracksGeometry: tracksGeometry,
                                         tracker: tracker, cache: cache) {
            guard let cache else { return nativeAXMultiple(element, names, options, output, metrics: metrics) }
            let result = cache.read(element, name: name, argument: names) {
                var value: CFArray?
                let error = nativeAXMultiple(element, names, options, &value, metrics: metrics)
                return (error, value)
            }
            output.pointee = result.1 as! CFArray?
            return result.0
        }
    }
}

package func timedAXMultiple(_ element: AXUIElement, _ names: CFArray, _ options: AXCopyMultipleAttributeOptions,
                             _ output: UnsafeMutablePointer<CFArray?>, tracksGeometry: Bool = true) -> AXError {
    AXMultipleReadContext().read(element, names, options, output, tracksGeometry: tracksGeometry)
}

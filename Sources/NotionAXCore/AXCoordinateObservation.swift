import Foundation
import ApplicationServices

/// Client-side observation interval, not the renderer's internal layout timestamp.
public struct AXCoordinateObservation: Codable, Sendable, Equatable {
    public let request: String
    public let startedNanoseconds, endedNanoseconds: UInt64
    public var provenance: String
    public var projectedY: Double? = nil
    public var midpoint: UInt64 { startedNanoseconds + (endedNanoseconds >= startedNanoseconds ? (endedNanoseconds-startedNanoseconds)/2:0) }
    public var isNative: Bool { provenance == "native" && endedNanoseconds >= startedNanoseconds && !request.isEmpty }
    public var json: [String:Any] {
        var value:[String:Any]=["request":request,"startedNanoseconds":startedNanoseconds,"endedNanoseconds":endedNanoseconds,"provenance":provenance]
        if let projectedY {value["projectedY"]=projectedY};return value
    }
    public static func decode(_ value: Any?) -> Self? {
        guard let row=value as? [String:Any],let request=row["request"] as? String,
              let start=(row["startedNanoseconds"] as? NSNumber)?.uint64Value,
              let end=(row["endedNanoseconds"] as? NSNumber)?.uint64Value,end>=start,
              let provenance=row["provenance"] as? String else {return nil}
        var result=Self(request:request,startedNanoseconds:start,endedNanoseconds:end,provenance:provenance)
        result.projectedY=row["projectedY"] as? Double
        return result
    }
}

/// Queue confined; installed only for captures requesting Yomi alignment.
package final class AXCoordinateTracking {
    static let key="rearview.ax.coordinateTracking"
    static var current: AXCoordinateTracking? { Thread.current.threadDictionary[key] as? AXCoordinateTracking }
    let request: String
    var last: AXCoordinateObservation?
    init(request: UUID) { self.request=request.uuidString }
    static func read<T>(_ element: AXUIElement, name: String, argument: CFTypeRef?, tracksGeometry: Bool = true,
                        tracker: AXCoordinateTracking? = current, cache: AXPartialReads? = AXPartialReads.current,
                        _ body: () -> T) -> T {
        guard let tracker else { return body() }
        let geometry=["AXPosition","AXFrame","AXBoundsForRange","AXBoundsForTextMarkerRange"].contains(name) || name.hasPrefix("multiple:")
        guard tracksGeometry && geometry else { tracker.last=nil; return body() }
        let started=DispatchTime.now().uptimeNanoseconds
        let result=body()
        let key=AXPartialReadStore.Key(element:.init(value:element),name:name,argument:argument.map { .init(value:$0) })
        if let cache, cache.lastReadWasCached {
            var observation=cache.previous?.coordinateObservations[key]
            let shift=cache.coordinateDisplacement(for:key.element)
            observation?.provenance=shift == 0 ? "cached" : "scroll_reused"
            if var value=observation {value.projectedY=(value.projectedY ?? 0)+Double(shift);observation=value}
            tracker.last=observation
        } else {
            tracker.last=AXCoordinateObservation(request:tracker.request,startedNanoseconds:started,
                endedNanoseconds:DispatchTime.now().uptimeNanoseconds,provenance:"native")
        }
        if let cache,cache.output.reads[key] != nil,let observation=tracker.last {
            cache.output.coordinateObservations[key]=observation
        }
        return result
    }
}

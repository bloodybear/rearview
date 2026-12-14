import Foundation
import NotionAXCore

/// Capture-local anchors. Time is only a client observation proxy; no AX calls.
struct AXYomiTemporalCorrection {
    struct Identity: Hashable { let node, line: Int }
    struct Anchor {
        let identity: Identity
        let observation: AXCoordinateObservation
        let dy: Double
    }
    struct Decision: Codable {
        let dy: Double
        let method: String
        var evidenceNode: Int? = nil
        var evidenceLine: Int? = nil
        var distanceNanoseconds: UInt64? = nil
    }
    struct Record: Codable {
        let node: Int
        let geometry: String
        let observation: AXCoordinateObservation?
        let decision: Decision
    }
    let direct: [Identity:Decision]
    let directNodes: [Int:Decision]
    struct Timeline: Hashable {
        let request: String
        let projection: Double
        let reused: Bool
        init?(_ observation:AXCoordinateObservation) {
            guard observation.endedNanoseconds>=observation.startedNanoseconds,!observation.request.isEmpty,
                  ["native","cached","scroll_reused"].contains(observation.provenance),
                  (observation.projectedY ?? 0).isFinite else {return nil}
            request=observation.request;projection=observation.projectedY ?? 0;reused = !observation.isNative
        }
    }
    let timelines: [Timeline:[Anchor]]
    let hasObservations: Bool

    init(snapshot: AXExtractionSnapshot, body: AXYomiBody, matches: [AXYomiMatching.Match]) {
        let paragraphs=snapshot.paragraphUnits.filter { body.paragraphIDs.contains($0.node) }
        hasObservations=paragraphs.contains { $0.boxObservation != nil || $0.lineRanges.contains { $0.boxObservation != nil } }
        let groups=Dictionary(grouping:matches,by:{Identity(node:$0.node,line:$0.line)})
        var direct:[Identity:Decision]=[:], directNodes:[Int:Decision]=[:], anchors:[Anchor]=[]
        let nodes=Dictionary(uniqueKeysWithValues:snapshot.observations.map {($0.id,$0)})
        for p in paragraphs {
            for (index,line) in p.lineRanges.enumerated() {
                let id=Identity(node:p.node,line:index)
                guard let values=groups[id]?.map(\.dy).sorted(),let first=values.first,let last=values.last,last-first<=4 else {continue}
                let dy=(values[(values.count-1)/2]+values[values.count/2])/2
                direct[id]=Decision(dy:dy,method:"direct",evidenceNode:p.node,evidenceLine:index,distanceNanoseconds:0)
                if let observation=line.boxObservation,Timeline(observation) != nil {
                    anchors.append(Anchor(identity:id,observation:observation,dy:dy))
                }
                // A leaf's frame starts at its first native text line. When this
                // very line starts at that leaf's UTF-16 start, the existing OCR
                // correspondence also observes the early tree-read position.
                // Interior wrapped lines cannot anchor a whole leaf frame.
                guard groups[id]?.contains(where:{$0.startsSourceLine == true}) == true else {continue}
                var base=0
                for nodeID in p.lineSourceNodes ?? p.members {
                    guard let node=nodes[nodeID] else {continue}
                    let text=node.recoveredText ?? node.value
                    defer {base += text.utf16.count}
                    guard !text.isEmpty,!AXEmojiClassification.isSingleEmoji(text),base==line.rangeStart,node.mathOwner==nil,
                          let frame=node.frame,frame.width>1,frame.height>1 else {continue}
                    let nodeDY=line.box.y+dy-frame.y
                    directNodes[nodeID]=Decision(dy:nodeDY,method:"direct_source_start",evidenceNode:p.node,evidenceLine:index,distanceNanoseconds:0)
                    if let observation=node.frameObservation,Timeline(observation) != nil {
                        anchors.append(Anchor(identity:Identity(node:nodeID,line:-1),observation:observation,dy:nodeDY))
                    }
                }
            }
        }
        self.direct=direct
        self.directNodes=directNodes
        timelines=Dictionary(grouping:anchors,by:{Timeline($0.observation)!}).mapValues { list in
            list.sorted {
                if $0.observation.midpoint != $1.observation.midpoint {return $0.observation.midpoint < $1.observation.midpoint}
                return ($0.identity.node,$0.identity.line) < ($1.identity.node,$1.identity.line)
            }
        }
    }
    /// Local reuse alone does not prove that AX caught up with the image.
    /// Check independent lines and the earlier leaf-frame reads as well.
    /// Never apply this tolerance to a scroll or an unknown motion state.
    func agreesWithNativeGeometry(matches: [AXYomiMatching.Match]) -> Bool {
        let tolerance = 1.5
        return direct.count >= 3
            && matches.allSatisfy { abs($0.dy) <= tolerance }
            && directNodes.values.allSatisfy { abs($0.dy) <= tolerance }
    }

    func decision(observation: AXCoordinateObservation?, identity: Identity? = nil, node: Int? = nil) -> Decision {
        if let node,let direct=directNodes[node] {return direct}
        if let identity,let found=direct[identity] {return found}
        guard let observation,let timeline=Timeline(observation),let anchors=timelines[timeline],!anchors.isEmpty else {
            return Decision(dy:0,method:observation?.isNative == false ? "retained_reused":"retained_no_evidence")
        }
        let time=observation.midpoint
        var lo=0,hi=anchors.count
        while lo<hi {let mid=(lo+hi)/2;if anchors[mid].observation.midpoint < time {lo=mid+1}else{hi=mid}}
        func distance(_ anchor: Anchor) -> UInt64 {let t=anchor.observation.midpoint;return t>time ? t-time:time-t}
        let selected:Anchor
        if lo==0 {selected=anchors[0]}
        else if lo==anchors.count {selected=anchors[lo-1]}
        else {selected=distance(anchors[lo-1])<=distance(anchors[lo]) ? anchors[lo-1]:anchors[lo]}
        return Decision(dy:selected.dy,method:"nearest_query_time",evidenceNode:selected.identity.node,
            evidenceLine:selected.identity.line,distanceNanoseconds:distance(selected))
    }
}

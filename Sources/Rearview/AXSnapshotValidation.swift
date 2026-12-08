import Foundation
import NotionAXCore

/// Reject ambiguous identity before geometry, translation, or layout consumes it.
/// Original extraction documents remain available in the diagnostic bundle.
struct AXSnapshotIdentityFailure: Error, LocalizedError, Codable, Sendable {
    struct Collision: Codable, Sendable {
        let kind: String
        let id: Int
        let indices: [Int]
    }
    let phase: String
    let frameID: UInt64
    let collisions: [Collision]
    var errorDescription: String? { "AX snapshot contains duplicate identities (\(phase))" }

    static func validate(_ snapshot: AXExtractionSnapshot, phase: String, frameID: UInt64) throws {
        func duplicates(_ ids: [Int], kind: String) -> [Collision] {
            var indices: [Int:[Int]] = [:]
            for (index,id) in ids.enumerated() { indices[id,default:[]].append(index) }
            return indices.keys.sorted().compactMap { id in
                let positions = indices[id]!
                return positions.count > 1 ? Collision(kind:kind,id:id,indices:positions) : nil
            }
        }
        let collisions = duplicates(snapshot.observations.map(\.id),kind:"observation") +
            duplicates(snapshot.paragraphUnits.map(\.node),kind:"paragraph")
        if !collisions.isEmpty { throw Self(phase:phase,frameID:frameID,collisions:collisions) }
    }
}


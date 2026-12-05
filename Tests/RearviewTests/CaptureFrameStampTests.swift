import Foundation
import Testing
@testable import Rearview

struct CaptureFrameStampTests {
    @Test func rejectsLateFramesAfterStreamReplacementOrReconfiguration() {
        let stamp = CaptureFrameStamp(), old = NSObject(), current = NSObject()
        stamp.activate(old)
        let token = stamp.begin(old)!
        #expect(stamp.publish(old, generation: token, frameID: 1))
        #expect(stamp.token(for: 1) == token)
        #expect(stamp.token(for: 2) == nil)
        stamp.activate(current)
        #expect(stamp.begin(old) == nil)
        #expect(!stamp.publish(old, generation: token, frameID: 3))
        let newToken = stamp.begin(current)!
        stamp.invalidate()
        #expect(!stamp.publish(current, generation: newToken, frameID: 4))
        let configured = stamp.begin(current)!
        #expect(stamp.publish(current, generation: configured, frameID: 5))
        #expect(stamp.token(for: 5) == configured)
        stamp.deactivate()
        #expect(stamp.token(for: 5) == nil)
        #expect(stamp.begin(current) == nil)
    }
}

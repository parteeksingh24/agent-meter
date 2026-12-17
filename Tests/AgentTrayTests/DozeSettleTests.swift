import SwiftUI
import Testing
@testable import AgentTray

/// The dozing 0% settles and breathes once, slowly, and never tilts
@Suite("Doze settle")
struct DozeSettleTests {
    @Test("One breath: in over 1.2 s after a 0.25 s pause, out over 1.6 s, flattening from the baseline at its deepest")
    func oneSlowBreath() {
        let timeline = KeyframeTimeline(initialValue: DozeBreath()) { DozeBreath.keyframes }
        #expect(abs(timeline.duration - 3.05) < 0.001)
        let deepest = timeline.value(time: 1.45)
        #expect(abs(deepest.width - 1.015) < 0.001)
        #expect(abs(deepest.height - 0.96) < 0.001)
        let after = timeline.value(time: 3.05)
        #expect(after.width == 1 && after.height == 1)
    }

}

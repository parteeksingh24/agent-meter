import CoreGraphics
import Testing
@testable import AgentTray

private func close(_ pose: DozeZPose, _ offset: CGSize, scale: CGFloat, tilt: Double) -> Bool {
    abs(pose.offset.width - offset.width) < 1e-9 && abs(pose.offset.height - offset.height) < 1e-9
        && abs(pose.scale - scale) < 1e-9 && abs(pose.tilt - tilt) < 1e-9
}

@Test("A drifting z hits the doze lab's keyframes and moves in a straight line between them")
func dozeZPoses() {
    let poses = Theme.Motion.Egg.zPoses
    #expect(close(.at(0, in: poses), .zero, scale: 0.06, tilt: 0))
    #expect(close(.at(0.15, in: poses), CGSize(width: 2, height: -1.5), scale: 0.555, tilt: 0.5))
    #expect(close(.at(0.3, in: poses), CGSize(width: 4, height: -3), scale: 1.05, tilt: 1))
    #expect(close(.at(0.94, in: poses), CGSize(width: 13.5, height: -7.5), scale: 0.6, tilt: -0.5))
    #expect(close(.at(1, in: poses), CGSize(width: 14, height: -8), scale: 0.05, tilt: 0))
}

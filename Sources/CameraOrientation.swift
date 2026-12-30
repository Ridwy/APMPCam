import CoreMotion
import simd

/// Tells how the back camera is tilted relative to the horizon.
///
/// Motion updates run alongside the capture session, so that the tilt at
/// the moment a recording starts can be read without waiting for a sample.
nonisolated final class CameraOrientation {
    private let motionManager = CMMotionManager()

    func startUpdates() {
        guard motionManager.isDeviceMotionAvailable else {
            print("Device motion not available; recordings will not be leveled")
            return
        }
        motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
        motionManager.startDeviceMotionUpdates()
    }

    func stopUpdates() {
        motionManager.stopDeviceMotionUpdates()
    }

    /// The camera-to-world rotation at this moment, or nil if there is no
    /// motion data (yet).
    var current: simd_quatf? {
        guard let gravity = motionManager.deviceMotion?.gravity else { return nil }
        return Self.cameraToWorld(
            deviceGravity: SIMD3(Float(gravity.x), Float(gravity.y), Float(gravity.z))
        )
    }

    /// Computes the camera's pitch and roll from gravity in Core Motion's
    /// device coordinates. Gravity says nothing about the heading, so yaw
    /// is zero and the video stays in front of the viewer.
    static func cameraToWorld(deviceGravity gravity: SIMD3<Float>) -> simd_quatf {
        // Device axes are defined in portrait (+X right, +Y top, +Z out of
        // the screen). The unrotated back camera image is in landscape with
        // the top of the device on its left, and APMP camera coordinates are
        // +X right, +Y up, +Z toward the viewer.
        let gravityInCamera = SIMD3(-gravity.y, gravity.x, gravity.z)
        let up = -gravityInCamera

        let horizontal = simd_length(SIMD2(up.x, up.y))
        let pitch = atan2(-up.z, horizontal)
        // Near straight up or down (within about 6°), a slight hand movement
        // changes the roll a lot, so treat it as zero.
        let roll = horizontal > 0.1 ? atan2(up.x, up.y) : 0

        return simd_quatf(angle: pitch, axis: [1, 0, 0]) * simd_quatf(angle: roll, axis: [0, 0, 1])
    }
}

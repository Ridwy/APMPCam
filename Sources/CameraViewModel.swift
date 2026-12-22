import Observation

@MainActor
@Observable
final class CameraViewModel {
    private(set) var isRecording = false
    let cameraManager = CameraManager()

    func startSession() {
        cameraManager.startSession()
    }

    func stopSession() {
        cameraManager.stopSession()
    }

    func startRecording() {
        if cameraManager.startRecording() {
            isRecording = true
        }
    }

    func stopRecording() {
        Task {
            // The manager is no longer recording once this returns, even
            // when the recording was discarded.
            _ = await cameraManager.stopRecording()
            isRecording = false
        }
    }
}

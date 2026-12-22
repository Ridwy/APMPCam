import Observation

@Observable
final class CameraViewModel {
    private(set) var isRecording = false
    /// True from stopping a recording until it is written and saved.
    private(set) var isSaving = false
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
        isRecording = false
        isSaving = true
        Task {
            _ = await cameraManager.stopRecording()
            isSaving = false
        }
    }
}

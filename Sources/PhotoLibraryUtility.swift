import Photos

nonisolated enum PhotoLibraryUtility {
    /// Saves the movie at `url` to the photo library, then deletes the file.
    /// Returns whether the movie was saved.
    static func saveVideo(at url: URL) async -> Bool {
        defer { try? FileManager.default.removeItem(at: url) }

        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
            print("Photo library access denied")
            return false
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            print("Video saved to photo library")
            return true
        } catch {
            print("Failed to save video: \(error)")
            return false
        }
    }
}

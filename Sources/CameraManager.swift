import AVFoundation
import VideoToolbox
import CoreMedia

/// Capture delegates are called synchronously on dispatch queues, so this
/// class stays off the main actor and guards its state with a serial queue
/// rather than an actor.
nonisolated final class CameraManager: NSObject, @unchecked Sendable {
    private let queue = DispatchQueue(label: "camera.manager.queue")
    private var _isRecording = false
    private var isRecording: Bool {
        get { queue.sync { _isRecording } }
        set { queue.sync { _isRecording = newValue } }
    }

    let captureSession = AVCaptureSession()
    private var assetWriter: AVAssetWriter?
    private var assetWriterInput: AVAssetWriterInput?
    private var isSessionStarted = false
    // Of the latest video frame, guarded by `queue`.
    private var latestIntrinsics: matrix_float3x3?
    private var latestImageSize: CGSize?
    private let videoQueue = DispatchQueue(label: "video.queue")
    private let audioRecorder = AudioRecorder()
    private let cameraOrientation = CameraOrientation()

    override init() {
        super.init()
        setupCamera()
    }
    
    private func setupCamera() {
        captureSession.beginConfiguration()
        captureSession.sessionPreset = .high
        
        guard let camera = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) else {
            print("Ultra wide camera not available")
            return
        }
        
        do {
            let input = try AVCaptureDeviceInput(device: camera)
            if captureSession.canAddInput(input) {
                captureSession.addInput(input)
            }
            
            let output = AVCaptureVideoDataOutput()
            output.setSampleBufferDelegate(self, queue: videoQueue)
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]

            if captureSession.canAddOutput(output) {
                captureSession.addOutput(output)
            }
            
            if let connection = output.connection(with: .video) {
                connection.isCameraIntrinsicMatrixDeliveryEnabled = true
                
                // Disable video stabilization (expected wider angle but not much difference)
//                if connection.isVideoStabilizationSupported {
//                    connection.preferredVideoStabilizationMode = .off
//                    print("Video stabilization disabled on connection")
//                }
            }
            
            try camera.lockForConfiguration()
            // Enable geometric distortion correction (default is true)
            camera.isGeometricDistortionCorrectionEnabled = true
            
            camera.videoZoomFactor = camera.minAvailableVideoZoomFactor
            
            if let format = selectBestFormat(for: camera) {
                camera.activeFormat = format
            }
            camera.unlockForConfiguration()
            
        } catch {
            print("Failed to setup camera: \(error)")
        }

        audioRecorder.configure(session: captureSession)

        captureSession.commitConfiguration()
    }
    
    private func selectBestFormat(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        let formats = device.formats

        // Find maximum FOV first
        guard let maxFoV = formats.map(\.videoFieldOfView).max() else { return nil }
        let maxFoVFormats = formats.filter { $0.videoFieldOfView == maxFoV }

        // Among max FOV formats, find maximum resolution
        guard let maxWidth = maxFoVFormats
            .map({ CMVideoFormatDescriptionGetDimensions($0.formatDescription).width })
            .max() else { return maxFoVFormats.first }

        var finalFormats = maxFoVFormats
            .filter { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width == maxWidth }

        // Prefer 420v format if available
        let _420vFormats = finalFormats.filter {
            CMFormatDescriptionGetMediaSubType($0.formatDescription) == 875704438
        }

        if !_420vFormats.isEmpty {
            finalFormats = _420vFormats
        }

        // Filter to only formats with the highest frame rate
        let maxFps = finalFormats
            .flatMap { $0.videoSupportedFrameRateRanges.map(\.maxFrameRate) }
            .max() ?? 0

        if maxFps > 0 {
            finalFormats = finalFormats.filter { format in
                format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate == maxFps }
            }
        }
        
        // Log details of final format candidates
        print("=== Final Format Candidates ===")
        for (index, format) in finalFormats.enumerated() {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let frameRates = format.videoSupportedFrameRateRanges
            let pixelFormatType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            let pixelFormatString = String(format: "%c%c%c%c",
                                          UInt8((pixelFormatType >> 24) & 0xff),
                                          UInt8((pixelFormatType >> 16) & 0xff),
                                          UInt8((pixelFormatType >> 8) & 0xff),
                                          UInt8(pixelFormatType & 0xff))

            print("Format \(index):")
            print("  Resolution: \(dimensions.width) x \(dimensions.height)")
            print("  FOV: \(format.videoFieldOfView)°")
            print("  HDR: \(format.isVideoHDRSupported)")
            print("  Pixel Format: \(pixelFormatString)")
            print("  Frame Rate Ranges:")
            for range in frameRates {
                print("    \(range.minFrameRate) - \(range.maxFrameRate) fps")
            }
            print("  Binned: \(format.isVideoBinned)")
            print("  Stabilization Supported: \(format.isVideoStabilizationModeSupported(.standard))")
        }
        print("===============================")

        return finalFormats.last
    }
    
    func startSession() {
        cameraOrientation.startUpdates()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            if !self.captureSession.isRunning {
                self.captureSession.startRunning()
            }
        }
    }

    func stopSession() {
        cameraOrientation.stopUpdates()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            if self.captureSession.isRunning {
                self.captureSession.stopRunning()
            }
        }
    }

    func startRecording() -> Bool {
        return queue.sync {
            guard !_isRecording else { return false }
            guard let imageSize = latestImageSize, let intrinsics = latestIntrinsics else { return false }

            // The metadata is fixed for the whole track once the writer is
            // configured, so it describes the camera as of right now.
            let orientation = cameraOrientation.current
            logIntrinsics(intrinsics, imageSize: imageSize)
            logOrientation(orientation)

            let documentsPath = NSTemporaryDirectory()
            let outputPath = (documentsPath as NSString).appendingPathComponent("video_\(Int(Date().timeIntervalSince1970)).mov")
            let outputURL = URL(fileURLWithPath: outputPath)

            do {
                assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mov)

                let compressionProperties = WideFOVMetadata.createCompressionProperties(
                    intrinsicMatrix: intrinsics,
                    imageSize: imageSize,
                    cameraToWorld: orientation
                )
                let videoSettings: [String: Any] = [
                    AVVideoCodecKey: AVVideoCodecType.hevc,
                    AVVideoWidthKey: Int(imageSize.width),
                    AVVideoHeightKey: Int(imageSize.height),
                    AVVideoCompressionPropertiesKey: compressionProperties
                ]

                assetWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
                assetWriterInput?.expectsMediaDataInRealTime = true

                if let input = assetWriterInput, assetWriter?.canAdd(input) == true {
                    assetWriter?.add(input)
                }
                if let assetWriter {
                    audioRecorder.addInputs(to: assetWriter)
                }

                isSessionStarted = false
                _isRecording = true

                return true

            } catch {
                print("Failed to start recording: \(error)")
                return false
            }
        }
    }
    
    /// Returns whether the recording was saved to the photo library.
    /// `@concurrent` keeps the writer teardown off the caller's (main) actor.
    @concurrent func stopRecording() async -> Bool {
        let (writerInput, writer) = queue.sync { () -> (AVAssetWriterInput?, AVAssetWriter?) in
            guard _isRecording else { return (nil, nil) }
            _isRecording = false
            return (assetWriterInput, assetWriter)
        }

        guard let assetWriterInput = writerInput, let assetWriter = writer else { return false }
        defer {
            queue.sync {
                self.assetWriter = nil
                self.assetWriterInput = nil
                self.isSessionStarted = false
            }
        }

        // Not writing: stopped before the first video frame, or the writer failed.
        guard assetWriter.status == .writing else {
            print("Recording discarded: \(String(describing: assetWriter.error))")
            audioRecorder.discard()
            assetWriter.cancelWriting()
            return false
        }

        await audioRecorder.finish()

        assetWriterInput.markAsFinished()
        let outputURL = assetWriter.outputURL
        await assetWriter.finishWriting()

        guard assetWriter.status == .completed else {
            print("Failed to finish writing: \(String(describing: assetWriter.error))")
            return false
        }

        return await PhotoLibraryUtility.saveVideo(at: outputURL)
    }
    
    func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        // Keep the latest intrinsics for the start of the next recording;
        // they can change from frame to frame, e.g. with focus.
        if let intrinsics = extractIntrinsics(from: sampleBuffer),
           let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            let imageSize = CGSize(
                width: CVPixelBufferGetWidth(imageBuffer),
                height: CVPixelBufferGetHeight(imageBuffer)
            )
            queue.sync {
                latestIntrinsics = intrinsics
                latestImageSize = imageSize
            }
        }

        queue.sync {
            guard _isRecording else { return }

            // Start the timeline at the first video frame's own timestamp,
            // so audio and video buffers can be appended without retiming.
            if !isSessionStarted {
                let startTime = sampleBuffer.presentationTimeStamp
                assetWriter?.startWriting()
                assetWriter?.startSession(atSourceTime: startTime)
                audioRecorder.startAppending(at: startTime)
                isSessionStarted = true
            }

            if assetWriterInput?.isReadyForMoreMediaData == true {
                assetWriterInput?.append(sampleBuffer)
            }
        }
    }

}

nonisolated extension CameraManager {
    private func extractIntrinsics(from sampleBuffer: CMSampleBuffer) -> matrix_float3x3? {
        guard let cameraIntrinsicMatrix = CMGetAttachment(
            sampleBuffer,
            key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
            attachmentModeOut: nil
        ) as? Data else {
            return nil
        }
        
        let matrix = cameraIntrinsicMatrix.withUnsafeBytes { bytes in
            bytes.bindMemory(to: matrix_float3x3.self).baseAddress?.pointee
        }
        
        return matrix
    }

    private func logIntrinsics(_ intrinsics: matrix_float3x3, imageSize: CGSize) {
        print("=== Camera Intrinsics ===")
        print("Image Size: \(Int(imageSize.width)) x \(Int(imageSize.height))")
        print("Intrinsic Matrix:")
        print("  fx: \(intrinsics[0][0])")
        print("  fy: \(intrinsics[1][1])")
        print("  cx: \(intrinsics[2][0])")
        print("  cy: \(intrinsics[2][1])")
        
        // Calculate FOV
        let horizontalFOV = 2.0 * atan(Float(imageSize.width) / (2.0 * intrinsics[0][0])) * 180.0 / Float.pi
        let verticalFOV = 2.0 * atan(Float(imageSize.height) / (2.0 * intrinsics[1][1])) * 180.0 / Float.pi
        print("Field of View:")
        print("  Horizontal: \(horizontalFOV)°")
        print("  Vertical: \(verticalFOV)°")
        print("========================")
    }

    private func logOrientation(_ cameraToWorld: simd_quatf?) {
        guard let q = cameraToWorld else {
            print("Camera orientation: unknown, not leveled")
            return
        }
        print("Camera orientation (ix, iy, iz): \(q.imag.x), \(q.imag.y), \(q.imag.z)")
    }
}

nonisolated extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        processSampleBuffer(sampleBuffer)
    }
}

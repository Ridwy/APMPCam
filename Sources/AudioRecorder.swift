import AVFoundation

/// Records the microphone into the same AVAssetWriter as the video:
/// as Spatial Audio on devices that can capture first-order Ambisonics
/// (FOA), as a plain AAC track on the others.
///
/// Off the main actor for the same reason as `CameraManager`.
nonisolated final class AudioRecorder: NSObject, @unchecked Sendable {
    private let queue = DispatchQueue(label: "audio.queue")

    private let stereoOutput = AVCaptureAudioDataOutput()
    private var spatialOutput: AVCaptureAudioDataOutput?
    private var metadataGenerator: AVCaptureSpatialAudioMetadataSampleGenerator?

    // Per-recording state, touched only on `queue`.
    private var stereoInput: AVAssetWriterInput?
    private var spatialInput: AVAssetWriterInput?
    private var metadataInput: AVAssetWriterInput?
    private var sessionStartTime: CMTime?

    /// Call between `beginConfiguration()` and `commitConfiguration()`.
    func configure(session: AVCaptureSession) {
        guard let microphone = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: microphone),
              session.canAddInput(input) else {
            print("Microphone not available; recording video only")
            return
        }
        session.addInput(input)

        // In FOA mode one microphone input can feed two data outputs,
        // each asking for its own channel layout: a stereo downmix and
        // the 4-channel Ambisonics signal itself.
        if input.isMultichannelAudioModeSupported(.firstOrderAmbisonics) {
            input.multichannelAudioMode = .firstOrderAmbisonics
            stereoOutput.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_Stereo

            let spatialOutput = AVCaptureAudioDataOutput()
            spatialOutput.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_HOA_ACN_SN3D | 4
            spatialOutput.setSampleBufferDelegate(self, queue: queue)
            if session.canAddOutput(spatialOutput) {
                session.addOutput(spatialOutput)
                self.spatialOutput = spatialOutput
                metadataGenerator = AVCaptureSpatialAudioMetadataSampleGenerator()
            }
        }

        stereoOutput.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(stereoOutput) {
            session.addOutput(stereoOutput)
        }
    }

    /// Call before `startWriting()`.
    func addInputs(to writer: AVAssetWriter) {
        queue.sync {
            // The recommended settings are AAC for the stereo output and
            // APAC (Apple Positional Audio Codec) for the FOA output.
            let stereo = makeWriterInput(for: stereoOutput)
            writer.add(stereo)
            stereoInput = stereo

            guard let spatialOutput, let metadataGenerator else { return }
            let spatial = makeWriterInput(for: spatialOutput)
            writer.add(spatial)
            spatialInput = spatial

            // The two audio tracks are alternates of each other: the AAC
            // track is the enabled default, and the APAC track names it as
            // its fallback for players that cannot decode APAC.
            writer.add(AVAssetWriterInputGroup(inputs: [stereo, spatial], defaultInput: stereo))
            spatial.addTrackAssociation(
                withTrackOf: stereo,
                type: AVAssetTrack.AssociationType.audioFallback.rawValue
            )

            // A timed metadata track with one sample of Audio Mix
            // parameters, which the Photos app uses to remix the voices
            // and the background of a Spatial Audio recording.
            let metadata = AVAssetWriterInput(
                mediaType: .metadata,
                outputSettings: nil,
                sourceFormatHint: metadataGenerator.timedMetadataSampleBufferFormatDescription
            )
            metadata.expectsMediaDataInRealTime = true
            writer.add(metadata)
            metadataInput = metadata
        }
    }

    /// Call right after `startSession(atSourceTime:)`. Audio and video
    /// share the capture session's clock, so buffers are appended with
    /// their original timestamps; anything earlier than `time` is dropped.
    func startAppending(at time: CMTime) {
        queue.sync { sessionStartTime = time }
    }

    /// Stops appending and finishes the audio and metadata inputs.
    /// Call before `finishWriting()`, while the writer is still writing.
    func finish() async {
        let metadataInput = queue.sync {
            sessionStartTime = nil
            stereoInput?.markAsFinished()
            spatialInput?.markAsFinished()
            return self.metadataInput
        }

        if let metadataInput {
            await withCheckedContinuation { continuation in
                metadataInput.requestMediaDataWhenReady(on: queue) { [self] in
                    appendMetadataSample()
                    continuation.resume()
                }
            }
        }

        queue.sync { clearRecordingState() }
    }

    /// The metadata sample summarizes every analyzed FOA buffer, so it can
    /// only be produced once the last one is in. Runs on `queue`.
    private func appendMetadataSample() {
        guard let metadataInput else { return }
        // Also resets the generator for the next recording.
        if let sample = metadataGenerator?.newTimedMetadataSampleBufferAndResetAnalyzer()?
            .takeRetainedValue() {
            metadataInput.append(sample)
        } else {
            print("No Spatial Audio metadata could be generated")
        }
        metadataInput.markAsFinished()
    }

    /// Stops appending without finishing, for a recording that is being cancelled.
    func discard() {
        queue.sync {
            metadataGenerator?.resetAnalyzer()
            clearRecordingState()
        }
    }

    private func clearRecordingState() {
        stereoInput = nil
        spatialInput = nil
        metadataInput = nil
        sessionStartTime = nil
    }

    private func makeWriterInput(for output: AVCaptureAudioDataOutput) -> AVAssetWriterInput {
        let input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: output.recommendedAudioSettingsForAssetWriter(writingTo: .mov)
        )
        input.expectsMediaDataInRealTime = true
        return input
    }
}

nonisolated extension AudioRecorder: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let sessionStartTime,
              sampleBuffer.presentationTimeStamp >= sessionStartTime else { return }

        if output === spatialOutput {
            // The generator must see exactly the FOA buffers that end up
            // in the file.
            guard let spatialInput, spatialInput.isReadyForMoreMediaData,
                  spatialInput.append(sampleBuffer) else { return }
            let status = metadataGenerator?.analyzeAudioSample(sampleBuffer) ?? noErr
            if status != noErr {
                print("Spatial Audio metadata analysis failed: \(status)")
            }
        } else if let stereoInput, stereoInput.isReadyForMoreMediaData {
            stereoInput.append(sampleBuffer)
        }
    }
}

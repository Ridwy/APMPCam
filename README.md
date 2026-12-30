# APMPCam - Wide FOV Video Recording with APMP Metadata

An iOS/iPadOS camera application that demonstrates recording ultra-wide angle video with embedded Wide FOV APMP (Apple Projected Media Profile) metadata using Video Toolbox APIs.

While iPhone's ultra-wide camera captures approximately 105° field of view (not quite reaching 120°), it provides valuable samples for APMP specification research and development. Recorded videos are automatically saved to the Camera Roll and can be transferred to Vision Pro via AirDrop for projected playback.

## Requirements

- Xcode 26.0+
- iOS/iPadOS 26.0+
- Device with ultra-wide camera
- For Spatial Audio: a device that supports first-order Ambisonics capture (other devices record the microphone as a single AAC track)

## Installation

1. Generate the Xcode project:
```bash
xcodegen
```

2. Open the project:
```bash
open APMPCam.xcodeproj
```

3. Configure your Developer Team in Xcode project settings

4. Build and run on a physical device (camera not available in simulator)

## Technical Details

### APMP Wide FOV Metadata

When a recording starts, the app takes the camera intrinsic parameters from the latest CMSampleBuffer and the camera's tilt from Core Motion, and embeds them as Video Toolbox compression properties:

- **Intrinsic Matrix (K-matrix)**: Contains focal length (fx, fy) and principal point (cx, cy)
- **Horizontal FOV**: Calculated from intrinsic matrix and image dimensions
- **Extrinsic orientation**: Pitch and roll of the camera relative to gravity, so that the horizon is level in projected playback

The orientation is fixed for the whole video. If the device is tilted differently during the recording, playback does not follow.

Since geometric distortion correction is enabled, other lens parameters remain at their default values.

### Spatial Audio

`AudioRecorder` writes the microphone into the same `AVAssetWriter` as the video. On devices that support first-order Ambisonics (FOA) capture, the microphone input is switched to FOA mode and feeds two `AVCaptureAudioDataOutput`s, which produce three tracks:

- a stereo AAC track (enabled),
- a 4-channel FOA track encoded as APAC, grouped with the stereo track as alternates and naming it as its fallback,
- a timed metadata track with the Audio Mix parameters produced by `AVCaptureSpatialAudioMetadataSampleGenerator` from the FOA buffers.

On other devices the microphone is recorded as a single AAC track.

## Contributing

Contributions are welcome! Please feel free to submit issues or pull requests.

## Acknowledgments

This app was created for research supporting @Ridwy's talk at iOSDC Japan 2025 and made public in response to requests from attendees. Many thanks to this wonderful conference.

[Presentation Slide](https://speakerdeck.com/ridwy/kong-jian-zai-xian-li-nojian-apmpwodu-mijie-ku)

## Note

This is a proof-of-concept implementation focused on demonstrating APMP vexu box embedding, now with spatial audio recorded alongside. Production use may require additional error handling and feature enhancements.
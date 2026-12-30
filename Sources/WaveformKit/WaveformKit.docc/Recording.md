# Recording from the Microphone

Record audio and draw it as it arrives.

## Overview

```swift
@State private var recorder = MicrophoneRecorder(
    bandCount:       32,
    binsPerSecond:   20,
    maximumDuration: 60,
    outputURL:       FileManager.default.temporaryDirectory.appendingPathComponent("memo.caf")
)
```

Call `start()` (it asks for permission), then `pause()`, `resume()` and `stop()`. Bind
`recorder.summary`, `currentTime`, `currentAmplitude` and `bands` to a `WaveformView` as below.
With `outputURL` set, the audio is also written to that file.

```swift
WaveformView(
    summary:     recorder.summary,
    currentTime: recorder.currentTime,
    amplitude:   recorder.currentAmplitude,
    bands:       recorder.bands,
    style:       .mirroredBars(count: 80),
    movement:    .reactive(boost: 1.4)
)
.task { try? await recorder.start() }
```

- Add `NSMicrophoneUsageDescription` to your Info.plist.
- Phone calls and route changes are handled. Pass `autoResumeAfterInterruption: false` to stay
  paused afterwards, or `onInterruption:` to react yourself.
- Memory stays bounded: past `maxBins` (default 4 000) points, neighbouring points are merged, so
  even a 24-hour recording stays under 16 KB.

## See Also

- ``MicrophoneRecorder``
- <doc:RealtimeSafety>

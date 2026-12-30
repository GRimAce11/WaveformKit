# How It Works

The path from an audio file to pixels, and from the audio thread to the view.

## Overview

```
┌───────────────────────────────────────────────────────────────────┐
│  Decoding + Caching                                               │
│                                                                   │
│  AudioDecoder (AVAssetReader, or AVAudioFile on watchOS)          │
│      └──► WaveformSummary (amplitudes + pyramid, duration, …)     │
│               └──► WaveformCache (disk, file-identity key)        │
│                         │                                         │
│                  WaveformLoader (@Observable, async, cancellable) │
│                         └──► WaveformState                        │
└─────────────────────────────────┬─────────────────────────────────┘
                                  │
┌─────────────────────────────────▼─────────────────────────────────┐
│  Rendering                                                        │
│                                                                   │
│  WaveformView                                                     │
│      ◄── WaveformSummary                                          │
│      ◄── PlayerAdapter.currentTime  (30 Hz, @Observable)          │
│      ◄── AmplitudeTap.currentAmplitude + .bands                   │
│      ◄── WaveformViewport? (visible time range)                   │
│                                                                   │
│  ResampleCache (keyed by summary + bar count + visible slice)     │
│  WaveformRenderer → 6 built-in styles + .custom · Canvas or Metal │
└─────────────────────────────────┬─────────────────────────────────┘
                                  │
┌─────────────────────────────────▼─────────────────────────────────┐
│  Realtime Audio Pipeline                                          │
│                                                                   │
│  MTAudioProcessingTap / AVAudioEngine installTap (render thread)  │
│      └──► FFTAnalyzer (1024-pt vDSP, ring buffer, zero allocs)    │
│               └──► AmplitudeTapStorage                            │
│                     ├── bandScratch (audio thread only)           │
│                     └── os_unfair_lock → bands (main thread)      │
└───────────────────────────────────────────────────────────────────┘
```

- **Decoding** reads the file once, computing RMS levels with `vDSP_rmsqv` for the bars and the
  pyramid in the same pass, then caches the result. Later opens skip decoding.
- **Rendering** resamples once per summary, bar count and visible slice, and caches it, so the
  30–60 Hz redraws of reactive styles are a dictionary lookup.
- **The audio thread** never allocates. FFT buffers are allocated up front, copies use
  `memmove`-level pointer operations, and the only lock is held for a copy of the band values
  (about 20 ns for 32 bands).

Measured on Apple Silicon (macOS 14, Release, 10 000 iterations), and checked by the test suite:

| Operation | Measured | Budget |
|---|---|---|
| `FFTAnalyzer.computeBands` (1024-pt, 32 bands) | **6.4 µs** | < 200 µs |
| `FFTAnalyzer.push` (512 frames) | **0.20 µs** | < 20 µs |

At 44.1 kHz with 1024-frame buffers, that is under 0.03 % of the audio thread's time.

## See Also

- <doc:RealtimeSafety>
- <doc:Loading>

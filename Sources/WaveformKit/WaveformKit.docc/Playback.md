# Playback and Live Audio

Follow a player and drive the waveform from its audio.

## Overview

Three adapters publish a player's position for `currentTime:`. Pick by what you play:

| You play… | Use | Live FFT bands |
|---|---|---|
| Streams or local files with `AVPlayer` | `AVPlayerAdapter` + `AVPlayerAmplitudeTap` | ✅ (not on watchOS) |
| Local files, with a spectrum | `AVAudioEnginePlayer` (adapter and tap in one) | ✅ |
| Local files, simply | `AVAudioPlayerAdapter` + `AVAudioPlayerAmplitudeTap` | — amplitude only |

```swift
// AVAudioEnginePlayer drives everything from one object
let player = try AVAudioEnginePlayer(url: url, bandCount: 32)
player.play()

WaveformView(
    summary:     summary,
    currentTime: player.currentTime,
    amplitude:   player.currentAmplitude,
    bands:       player.bands,
    style:       .dancingBars(count: 32),
    movement:    .reactive(),
    onSeek:      { player.seek(to: $0) }
)
```

```swift
// AVPlayer, for streaming
let player  = AVPlayer(url: url)
let adapter = AVPlayerAdapter(player: player)
let tap     = AVPlayerAmplitudeTap(player: player, bandCount: 32)
```

The FFT is a 1024-point, Hann-windowed transform on the audio render thread, with bands spaced
logarithmically from 40 Hz to 16 kHz. `bands` holds `bandCount` values in `0...1`;
`currentAmplitude` is the smoothed level. When there are at least as many bands as bars,
`.dancingBars` drives each bar from its own frequency range.

## See Also

- <doc:RealtimeSafety>
- ``AmplitudeTap``
- ``WaveformPlayerAdapter``

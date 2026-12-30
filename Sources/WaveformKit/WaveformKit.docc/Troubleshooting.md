# Troubleshooting

Common problems and what causes them.

## Overview

**The waveform stays a flat shimmer.** The loader has not reached `.loaded`. Check
`loader.state` — a `.failed` error tells you why. The decoder and cache expect a local file URL,
so download remote audio first and load the downloaded file.

**The playhead doesn't move.** `currentTime:` must change as playback moves. Use one of the
<doc:Playback> — a raw `AVPlayer.currentTime()` is not observable.

**Dancing bars barely move.** They need live data: pass `amplitude:` and `bands:` from an
amplitude tap or `AVAudioEnginePlayer`, and use `.reactive` or `.combined` movement.
`AVAudioPlayerAmplitudeTap` gives amplitude only, never bands.

**My list won't scroll over the waveforms.** Use `zoom: .inScrollView` on the rows.

**Recording fails straight away.** Add `NSMicrophoneUsageDescription` to Info.plist, and check
`recorder.lastError`.

## See Also

- <doc:GettingStarted>
- ``WaveformLoader``

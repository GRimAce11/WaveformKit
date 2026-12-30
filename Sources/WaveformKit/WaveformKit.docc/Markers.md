# Seeking, Markers and Accessibility

Turn the waveform into a seek bar and label parts of the audio.

## Overview

Pass `onSeek:` and the waveform becomes a seek bar: tap to jump, drag to scrub. Linear styles
seek along the width; `.circular` seeks by angle.

Markers label points or regions of the audio:

```swift
let markers: [WaveformMarker] = [
    WaveformMarker(time: 12,               color: .yellow, label: "Intro"),
    WaveformMarker(time: 48, duration: 22, color: .orange, label: "Verse 1"),
    WaveformMarker(time: 95,               color: .pink,   label: "Drop"),
]

WaveformView(
    summary:     summary,
    currentTime: t,
    markers:     markers,
    onSeek:      { player.seek(to: $0) },
    onMarkerTap: { marker in player.seek(to: marker.time) }
)
```

- A **point marker** (`duration: 0`) draws a line and a dot; a **region** draws a translucent band.
- A tap on a marker calls `onMarkerTap`; a drag always seeks.
- Every style supports markers, and they follow the view when zoomed.

## Accessibility

- **VoiceOver** reads the waveform as one adjustable element — *"0:42 of 3:14"* — and swiping up
  or down seeks by 5 % through `onSeek`.
- **Markers** are their own elements: *"Intro, at 0:12"*, *"Verse, 0:48 to 1:10"*. Reuse the
  phrasing with `WaveformView.markerAccessibilityLabel(for:)`.
- **Selection** can be made and edited without sight: a *Select from playhead* action, adjustable
  *Selection start* and *Selection end* elements, and *Clear selection*.
- **Right-to-left** layouts are handled for you (see <doc:RightToLeft>), and VoiceOver always visits markers
  in time order.

## See Also

- <doc:RegionSelection>
- ``WaveformMarker``

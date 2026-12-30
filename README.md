# WaveformKit

**Interactive audio waveforms for SwiftUI.** Point it at an audio file and get a waveform your
users can play, scrub, zoom, mark up and select from — on iPhone, iPad, Mac, Apple Vision Pro,
Apple Watch and Apple TV. Decoding, caching, live FFT and rendering are all included, with zero
external dependencies.

<p align="center">
  <img src=".github/media/waveform-hero.gif" alt="A mirrored-bars waveform reacting to live audio" width="100%" />
</p>

![Swift](https://img.shields.io/badge/Swift-6.0+-orange?logo=swift)
![Platforms](https://img.shields.io/badge/Platforms-iOS%2017%20%7C%20macOS%2014%20%7C%20tvOS%2017%20%7C%20visionOS%201%20%7C%20watchOS%2010-blue)
![License](https://img.shields.io/badge/License-MIT-green)
[![Documentation](https://img.shields.io/badge/Docs-Swift%20Package%20Index-F05138)](https://swiftpackageindex.com/GRimAce11/WaveformKit/documentation/waveformkit)
![Tests](https://img.shields.io/badge/Tests-206%20passing-brightgreen)

```swift
@State private var loader = WaveformLoader()

WaveformView(loader: loader, currentTime: player.currentTime, onSeek: { player.seek(to: $0) })
    .waveformStateOverlay(loader.state)
    .frame(height: 80)
    .task { loader.load(url: audioURL) }
```

That is a complete, scrubbable waveform: it decodes the file in the background, shows a shimmer
and progress bar while it works, caches the result on disk, and draws the played portion as
playback moves.

## Why WaveformKit

- **It is a control, not only a picture.** Seek, zoom, pan, add markers and select a range, with
  no gesture code of your own.
- **Live spectrum built in,** from `AVPlayer`, `AVAudioEngine` or the microphone, with no
  allocation on the audio thread.
- **Usable without sight and in right-to-left languages,** including VoiceOver selection editing.
- **All five Apple platforms,** including Digital Crown zoom on Apple Watch and Siri Remote
  seeking on Apple TV.
- **No third-party dependencies.**

## Contents

[Why](#why-waveformkit) · [Installation](#installation) · [Getting started](#getting-started) ·
[Recipes](#recipes) · [Documentation](#documentation) · [Known limitations](#known-limitations) ·
[Roadmap](#roadmap) · [Contributing](#contributing)

---

<p align="center">
  <img src=".github/media/styles.gif" alt="bars, mirroredBars and dancingBars animating under reactive movement" width="660" />
</p>

<p align="center"><em>From the demo app — <code>.bars</code>, <code>.mirroredBars</code> and <code>.dancingBars</code> under <code>.reactive</code> movement.</em></p>

<table>
<tr>
<td width="50%" align="center" valign="top">
<img src=".github/media/selection.png" alt="Waveform with a highlighted range and two orange edge handles" width="100%" /><br />
<b>Region selection</b><br />Drag to select, then adjust either edge.
</td>
<td width="50%" align="center" valign="top">
<img src=".github/media/zoom.png" alt="Zoomed waveform with a bar showing the visible range from 0:22 to 0:37" width="100%" /><br />
<b>Zoom and pan</b><br />The demo at 4×, with its visible range.
</td>
</tr>
<tr>
<td width="50%" align="center" valign="top">
<img src=".github/media/markers.png" alt="Partly played waveform with Intro, Verse and Outro markers" width="100%" /><br />
<b>Markers and regions</b><br />Label points and stretches of the audio.
</td>
<td width="50%" align="center" valign="top">
<img src=".github/media/watch.png" alt="Apple Watch showing a waveform at 2× zoom with zoom and play buttons" width="200" /><br />
<b>Apple Watch</b><br />Zoom with the Digital Crown or the buttons.
</td>
</tr>
</table>

## Platforms

| | iOS / iPadOS | macOS | visionOS | watchOS | tvOS |
|---|:-:|:-:|:-:|:-:|:-:|
| Decode, cache and draw | ✅ | ✅ | ✅ | ✅ | ✅ |
| Tap and drag to seek | ✅ | ✅ | ✅ | ✅ | Siri Remote |
| Zoom | Pinch | Pinch | Pinch | Digital Crown | Your own controls |
| Markers and selection | ✅ | ✅ | ✅ | ✅ | Display only |
| FFT bands from `AVPlayer` | ✅ | ✅ | ✅ | — | ✅ |
| FFT bands from `AVAudioEngine` | ✅ | ✅ | ✅ | ✅ | ✅ |
| Microphone recording | ✅ | ✅ | ✅ | ✅ | untested |
| Metal backend | ✅ | ✅ | ✅ | — | ✅ |

---

## Installation

**Requirements:** iOS 17 / macOS 14 / tvOS 17 / visionOS 1 / watchOS 10, and Xcode 16 or later
(Swift 6 toolchain).

**In Xcode:** File → Add Package Dependencies… → paste `https://github.com/GRimAce11/WaveformKit.git`.

**In `Package.swift`:**

```swift
dependencies: [
    .package(url: "https://github.com/GRimAce11/WaveformKit.git", from: "0.8.1")
]
```

The latest release is 0.8.1. `Int32` and packed `Int24` support in the live taps is on `main` and
ships in the [next release](https://github.com/GRimAce11/WaveformKit/issues/8).

The package builds cleanly under the Swift 6 language mode. It also declares Swift 5 mode, so it
still compiles if your project pins one — but the toolchain itself must be Swift 6.0 or newer.

**Try the demo first.** Open [`Demo/Test Waveform.xcodeproj`](Demo/) and run it — it uses the
package from this folder, generates its own test tone, and needs no network. It has a screen for
each major feature: style gallery, playback with markers, async loading, microphone, custom
renderers, zoom and pan, and selection (with a right-to-left toggle). The same project has small
**Watch Demo** and **TV Demo** apps for Digital Crown zoom and Siri Remote seeking.

---

## Getting started

### 1. Show a waveform

No audio file yet? `WaveformSummary.demo(...)` makes a realistic one, which is also handy in
previews:

```swift
import SwiftUI
import WaveformKit

struct ContentView: View {
    var body: some View {
        WaveformView(summary: .demo(duration: 30), currentTime: 12)
            .frame(height: 80)
            .padding()
    }
}
```

### 2. Load a real file and play it

`WaveformLoader` decodes the file; `AVPlayerAdapter` publishes the player's position; the
optional `AVPlayerAmplitudeTap` adds live spectrum bands for reactive styles.

```swift
import AVFoundation
import SwiftUI
import WaveformKit

struct PlayerView: View {
    let url: URL

    @State private var loader  = WaveformLoader()
    @State private var adapter = AVPlayerAdapter(player: AVPlayer())
    @State private var tap: AVPlayerAmplitudeTap?

    var body: some View {
        WaveformView(
            loader:      loader,
            currentTime: adapter.currentTime,
            amplitude:   tap?.currentAmplitude ?? 0,
            bands:       tap?.bands ?? [],
            style:       .dancingBars(count: 32),
            movement:    .reactive(boost: 1.4),
            colors:      WaveformColors(played: .accentColor, unplayed: .secondary.opacity(0.25)),
            onSeek:      { adapter.seek(to: $0) }
        )
        .waveformStateOverlay(loader.state)
        .frame(height: 80)
        .task {
            let player = AVPlayer(url: url)
            adapter = AVPlayerAdapter(player: player)
            tap     = AVPlayerAmplitudeTap(player: player, bandCount: 32)
            loader.load(url: url)
            player.play()
        }
    }
}
```

While the file decodes, the view shows a shimmer and `.waveformStateOverlay` adds a progress bar
(and an error view if decoding fails). The second time the same file opens, it comes straight
from the disk cache.

---

## Recipes

### Voice note bubble

```swift
WaveformView(
    summary:     note.summary,
    currentTime: player.currentTime,
    style:       .mirroredBars(count: 40, spacing: 2, cornerRadius: 1.5),
    colors:      WaveformColors(played: .white, unplayed: .white.opacity(0.4)),
    onSeek:      { player.seek(to: $0) }
)
.frame(width: 180, height: 32)
```

### Podcast episodes in a list

`.inScrollView` lets vertical drags scroll the list while taps and horizontal drags still seek.
For long lists of rows that never play, a [snapshot](https://github.com/GRimAce11/WaveformKit/blob/main/Sources/WaveformKit/WaveformKit.docc/Styles.md) is cheaper still.

```swift
List(episodes) { episode in
    WaveformView(
        summary:     episode.summary,
        currentTime: episode.position,
        zoom:        .inScrollView,
        onSeek:      { seek(episode, to: $0) }
    )
    .frame(height: 44)
}
```

### Live recording meter

```swift
@State private var recorder = MicrophoneRecorder(maximumDuration: 60)

WaveformView(
    summary:     recorder.summary,
    currentTime: recorder.currentTime,
    amplitude:   recorder.currentAmplitude,
    bands:       recorder.bands,
    style:       .mirroredBars(count: 80),
    movement:    .reactive(boost: 1.4)
)
.frame(height: 60)
.task { try? await recorder.start() }
```

Add `NSMicrophoneUsageDescription` to your Info.plist. See
[Recording](https://github.com/GRimAce11/WaveformKit/blob/main/Sources/WaveformKit/WaveformKit.docc/Recording.md).

### Editor timeline: zoom, pan, markers and a selection

```swift
// In a view that is handed `summary`:
@State private var viewport: WaveformViewport
@State private var selection: ClosedRange<TimeInterval>?

init(summary: WaveformSummary) {
    self.summary = summary
    _viewport = State(initialValue: WaveformViewport(duration: summary.duration))
}

// In body:

WaveformView(
    summary:          summary,
    currentTime:      player.currentTime,
    style:            .bars(count: 300, spacing: 1),
    markers:          chapters,
    viewport:         $viewport,
    zoom:             .editor,          // drag pans while zoomed
    selection:        $selection,
    selectionOptions: .editor,          // drag selects; taps still seek
    onSeek:           { player.seek(to: $0) },
    onMarkerTap:      { player.seek(to: $0.time) }
)
.frame(height: 120)

Button("Trim to selection") { trim(to: selection!) }
    .disabled(selection == nil)
```

---

## Documentation

| Guide | |
|---|---|
| Load audio, progress, caching | [Read](https://github.com/GRimAce11/WaveformKit/blob/main/Sources/WaveformKit/WaveformKit.docc/Loading.md) |
| Styles, colours, custom renderers, Metal | [Read](https://github.com/GRimAce11/WaveformKit/blob/main/Sources/WaveformKit/WaveformKit.docc/Styles.md) |
| Players and live spectrum | [Read](https://github.com/GRimAce11/WaveformKit/blob/main/Sources/WaveformKit/WaveformKit.docc/Playback.md) |
| Seeking, markers, VoiceOver | [Read](https://github.com/GRimAce11/WaveformKit/blob/main/Sources/WaveformKit/WaveformKit.docc/Markers.md) |
| Zoom and pan | [Read](https://swiftpackageindex.com/GRimAce11/WaveformKit/main/documentation/waveformkit/zoomandpan) |
| Region selection | [Read](https://swiftpackageindex.com/GRimAce11/WaveformKit/main/documentation/waveformkit/regionselection) |
| Microphone recording | [Read](https://github.com/GRimAce11/WaveformKit/blob/main/Sources/WaveformKit/WaveformKit.docc/Recording.md) |
| Apple Watch | [Read](https://swiftpackageindex.com/GRimAce11/WaveformKit/main/documentation/waveformkit/applewatch) |
| Apple TV | [Read](https://swiftpackageindex.com/GRimAce11/WaveformKit/main/documentation/waveformkit/appletv) |
| Right-to-left languages | [Read](https://swiftpackageindex.com/GRimAce11/WaveformKit/main/documentation/waveformkit/righttoleft) |
| Troubleshooting | [Read](https://github.com/GRimAce11/WaveformKit/blob/main/Sources/WaveformKit/WaveformKit.docc/Troubleshooting.md) |
| How it works | [Read](https://github.com/GRimAce11/WaveformKit/blob/main/Sources/WaveformKit/WaveformKit.docc/HowItWorks.md) |

---

## Known limitations

- **`AVAudioPlayer` has no spectrum** — `AVAudioPlayerAmplitudeTap.bands` is always empty. Use
  `AVAudioEnginePlayer` for local files with bands.
- **Unusual PCM formats** — the live taps read `Float32` and `Int16` audio, plus `Int32` and packed
  `Int24` from the next release.
  24-bit samples padded to 32 bits and big-endian streams read as silence.
- **iOS 17 / macOS 14 minimum** — the package uses `@Observable`. An iOS 16 backport is not
  scheduled.
- **Swift 6 toolchain required** — Xcode 15 cannot resolve the package. The language *mode* is
  still your choice.
- **watchOS and tvOS differ** — see [Apple Watch](https://swiftpackageindex.com/GRimAce11/WaveformKit/main/documentation/waveformkit/applewatch) and [Apple TV](https://swiftpackageindex.com/GRimAce11/WaveformKit/main/documentation/waveformkit/appletv).
- **Very long recordings lose old detail** — `MicrophoneRecorder` merges points past `maxBins`,
  so the oldest parts of a long take get coarser.
- **Zoom detail has a ceiling** — past about 80× (for 200 bars at the default pyramid), bars repeat
  rather than showing more. Raise `pyramidResolution` for long files you zoom deeply. Summaries
  without a pyramid (recordings, `demo(...)`, server JSON that omits it) stretch instead.
- **Metal covers bar styles only** — other styles always use `Canvas`. Display P3 colours render
  as their nearest sRGB value on the Metal path.
- **Custom renderers flip as a whole in right-to-left layouts** — any text they draw reads
  backwards. Draw labels in an overlay, or pin `.waveformTimelineDirection(.leftToRight)`.
- **Selection does not auto-scroll** — while zoomed, an edge stops at the edge of the view. Pan
  or zoom out to go further.
- **Pinch on `.circular`** anchors horizontally, which is arbitrary on a circle. It works, but it
  is not the intended pairing.

---

## Roadmap

**Planned**, in the [issues](https://github.com/GRimAce11/WaveformKit/issues): a loudness option
([#6](https://github.com/GRimAce11/WaveformKit/issues/6)), a hover time preview
([#7](https://github.com/GRimAce11/WaveformKit/issues/7)), stereo display
([#9](https://github.com/GRimAce11/WaveformKit/issues/9)), loading from a web URL
([#10](https://github.com/GRimAce11/WaveformKit/issues/10)) and colour by frequency
([#11](https://github.com/GRimAce11/WaveformKit/issues/11)).

Release-by-release detail is in the [changelog](CHANGELOG.md).

---

## Contributing

Bug reports, ideas and pull requests are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md). Full API
documentation is hosted on the Swift Package Index.

## Support

If this project saves you time, you can support its upkeep.

[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-support-FFDD00?style=flat-square&logo=buymeacoffee&logoColor=black)](https://buymeacoffee.com/chethannayak)

## License

[MIT](LICENSE)

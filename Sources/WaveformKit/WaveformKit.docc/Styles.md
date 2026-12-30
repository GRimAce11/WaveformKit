# Styles and Rendering

Choose a style and colours, draw your own, or render with Metal.

## Overview

| Style | Looks like | Good for |
|---|---|---|
| `.bars` | Vertical bars rising from the bottom | Podcast and music seek bars |
| `.mirroredBars` | Bars centred on the midline | Voice notes |
| `.dancingBars` | Bouncing equalizer bars | "Now playing" and live audio |
| `.line` | A smooth filled mirrored curve | Minimal, editorial layouts |
| `.dots` | Capsules along the midline | Minimal voice notes |
| `.circular` | Radial bars around a centre | Album-art overlays |

```swift
WaveformView(summary: s, currentTime: t, style: .bars(count: 120))
WaveformView(summary: s, currentTime: t, style: .line(thickness: 1.5))
WaveformView(summary: s, currentTime: t, style: .circular(count: 64))
    .aspectRatio(1, contentMode: .fit)
```

**Movement** — how the bars animate:

| Mode | What it does |
|---|---|
| `.progress` *(default)* | Static waveform with a played / unplayed colour split |
| `.reactive(boost:)` | Bars move with the live amplitude (pass `amplitude:` and `bands:`) |
| `.combined(boost:)` | Progress split *and* live movement on the played part |
| `.idle` | A gentle shimmer, for loading or paused states |

**Colours** — solid or gradient, separately for the played and unplayed parts:

```swift
WaveformColors(
    played:           .pink,
    unplayed:         .gray.opacity(0.25),
    playedGradient:   Gradient(colors: [.pink, .purple]),   // overrides `played`
    unplayedGradient: nil
)
```

Gradients run horizontally on linear styles and around the circle on `.circular`.

**Resample mode** — when a summary has more points than you have bars, each bar stands for
several of them. `.peak` *(default)* keeps the loudest, so drum hits and edits stay visible;
`.mean` averages them for a smoother, flatter look:

```swift
WaveformView(summary: s, currentTime: t, style: .bars(count: 60), resampleMode: .mean)
```

## Custom renderers

Conform to `WaveformRenderer` to draw anything:

```swift
struct OscilloscopeRenderer: WaveformRenderer {
    func draw(
        context: inout GraphicsContext,
        size: CGSize,
        amplitudes: [Float],
        progress: Double,
        amplitudeScale: CGFloat,
        showsProgress: Bool,
        colors: WaveformColors
    ) {
        guard amplitudes.count > 1 else { return }
        let midY = size.height / 2
        var path = Path()
        path.move(to: CGPoint(x: 0, y: midY))
        for (i, amp) in amplitudes.enumerated() {
            let x = size.width * CGFloat(i) / CGFloat(amplitudes.count - 1)
            let y = midY - CGFloat(amp) * amplitudeScale * midY
            path.addLine(to: CGPoint(x: x, y: y))
        }
        context.stroke(path, with: .color(colors.played), lineWidth: 1.5)
    }
}

WaveformView(summary: summary, currentTime: t,
             style: .custom(renderer: OscilloscopeRenderer(), barCount: 200))
```

Renderers must be `Sendable`. A stateless struct, like this one, is the easy way.

## Metal rendering

`Canvas` is ideal for a seek bar of a hundred bars. An editor timeline showing thousands can opt
into Metal, which draws every bar in one GPU call:

```swift
WaveformView(summary: summary, currentTime: t, style: .bars(count: 2_000, spacing: 0))
    .waveformRenderingBackend(.automatic())   // Metal at 512+ bars, Canvas below
```

| Backend | `.bars` and `.mirroredBars` draw with |
|---|---|
| `.canvas` *(default)* | `Canvas` |
| `.metal` | Metal, at any bar count |
| `.automatic(minimumBarCount: 512)` | Metal at or above the threshold |

Other styles always use `Canvas`. If Metal is unavailable — or for the first few milliseconds
while its shader compiles — the view quietly uses `Canvas`, so it is never blank. Your project
needs no Metal toolchain. At very high bar counts, pass `spacing: 0` so the bars fit.

## Snapshots and previews

Render a waveform to an image for thumbnails, share sheets or long lists:

```swift
if let cg = WaveformView.snapshot(
    summary: summary,
    size:    CGSize(width: 300, height: 60),
    style:   .mirroredBars(count: 80),
    colors:  WaveformColors(played: .accentColor)
) {
    let image = UIImage(cgImage: cg)   // NSImage(cgImage:size:) on macOS
}
```

In Xcode previews, `.demo(duration:bars:seed:)` gives you a deterministic waveform with no audio
file:

```swift
#Preview {
    WaveformView(summary: .demo(duration: 30, bars: 120), currentTime: 12)
        .frame(height: 80)
        .padding()
}
```

## See Also

- ``WaveformStyle``
- ``WaveformColors``
- ``WaveformRenderer``

# Zoom and Pan

Let people pinch into a waveform, and decide what a one-finger drag means.

## Overview

Pass a ``WaveformViewport`` binding and the view becomes zoomable: pinch to zoom, drag to pan,
double-tap to reset. Without a binding there is no zoom state to drive, and the gestures stay
inert — so adding zoom is opt-in and changes nothing for views that do not want it.

```swift
// In a view that is handed `summary`:
@State private var viewport: WaveformViewport

init(summary: WaveformSummary) {
    self.summary = summary
    _viewport = State(initialValue: WaveformViewport(duration: summary.duration))
}

// In body:
WaveformView(
    summary:     summary,
    currentTime: player.currentTime,
    viewport:    $viewport,
    onSeek:      { player.seek(to: $0) }
)
```

A pinch is anchored at the gesture centroid, so the audio under your fingers stays put. For
`.circular`, the angle runs clockwise from the top, just as when seeking. A pinch at the exact
centre keeps the middle of the visible range in place.

Zoom is clamped by ``WaveformZoomOptions/maxZoomFactor`` and ``WaveformZoomOptions/minVisibleDuration``,
whichever binds first.

### What should a drag do?

Pinch always zooms. The ambiguous input is the one-finger drag — it could mean "scrub" or
"scroll the timeline" — so ``WaveformZoomOptions/DragBehavior`` decides:

- ``WaveformZoomOptions/DragBehavior/seek`` (default): a drag always seeks. Right for players,
  where scrubbing is the primary interaction. Panning is still reachable by pinching off-centre.
- ``WaveformZoomOptions/DragBehavior/panWhenZoomed``: a drag pans while zoomed in and seeks at
  1x. Right for editors, where the waveform reads as a timeline.

Three presets cover most apps:

```swift
.disabled      // no gestures; drive the viewport in code only
.editor        // dragBehavior = .panWhenZoomed
.inScrollView  // vertical drags scroll the enclosing list instead of seeking
```

### Inside a scroll view

A waveform row in a list has a real conflict: a zero-distance drag claims the touch immediately
and the list stops scrolling. ``WaveformZoomOptions/inScrollView`` resolves it by attaching the
gesture simultaneously rather than exclusively, and by withholding any seek or pan until the
touch has travelled ``WaveformZoomOptions/scrollIntentThreshold`` points — at which point a drag
taller than it is wide is abandoned for the rest of the gesture. Taps still seek.

### Double-tap

Double-tapping resets to the full duration. The first tap of the pair still seeks: on a waveform
a tap means "play from here", and suppressing it would mean delaying every tap by the double-tap
interval. Set ``WaveformZoomOptions/resetsOnDoubleTap`` to `false` to turn it off.

### Driving it from code

``WaveformViewport`` is an ordinary value type, so gestures and code move the same state:

```swift
viewport.visibleRange = 95...125                 // jump to a region
viewport.zoom(to: 4, anchor: 0.5)                // 4x, centred
viewport.pan(by: 10)                             // forward ten seconds
viewport.resetZoom()
```

## Detail at high zoom

A summary's ``WaveformSummary/amplitudes`` are decoded at a fixed, small resolution, which runs
out quickly once you zoom in. ``AudioDecoder`` therefore also builds a
``WaveformSummaryPyramid`` — a fine base level plus coarser levels, each half the last — and
``WaveformView`` draws from the coarsest level that still has a bin for every bar. Zooming keeps
revealing real transients, and the cost per frame follows the bar count, not the file length.

Pyramids are on by default. Pass `pyramidResolution:` to ``WaveformLoader`` or ``AudioDecoder``
to trade detail for cache size, or `0` to skip it.

> Note: Detail stops at the pyramid's base level. Beyond that zoom factor the view repeats base
> bins. Summaries without a pyramid fall back to stretching their flat amplitudes.

## See Also

- ``WaveformViewport``
- ``WaveformZoomOptions``
- ``WaveformSummaryPyramid``

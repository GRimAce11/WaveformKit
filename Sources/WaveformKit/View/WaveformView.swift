import SwiftUI

/// A SwiftUI waveform view that doubles as a seek control.
///
/// Reactive usage with an FFT-capable tap:
/// ```swift
/// WaveformView(
///     summary: summary,
///     currentTime: adapter.currentTime,
///     amplitude: tap.currentAmplitude,
///     bands: tap.bands,
///     style: .dancingBars(count: 32),
///     movement: .reactive(boost: 1.5),
///     onSeek: { adapter.seek(to: $0) }
/// )
/// ```
public struct WaveformView: View {
    private let summary: WaveformSummary
    private let currentTime: TimeInterval
    private let amplitude: Float
    private let bands: [Float]
    private let style: WaveformStyle
    private let movement: WaveformMovement
    private let resampleMode: WaveformResampleMode
    private let colors: WaveformColors
    private let markers: [WaveformMarker]
    private let viewportBinding: Binding<WaveformViewport>?
    private let zoomOptions: WaveformZoomOptions
    private let selectionBinding: Binding<ClosedRange<TimeInterval>?>?
    private let selectionOptions: WaveformSelectionOptions
    private let onSeek: ((TimeInterval) -> Void)?
    private let onMarkerTap: ((WaveformMarker) -> Void)?

    @State private var dragState = DragState()
    /// Survives across gestures so the second tap of a double-tap can be recognised.
    @State private var tapState = TapState()
    /// Per-view-identity cache for resampled amplitude arrays.
    /// Lives in @State so SwiftUI preserves the same instance across re-renders.
    @State private var resampleCache = ResampleCache()

    /// The app's layout direction, read before the view forces left-to-right on its own
    /// content.  Combined with `timelineDirection` to decide which way time runs.
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.waveformTimelineDirection) private var timelineDirection
    @Environment(\.waveformAbsoluteLevel) private var absoluteLevel

    public init(
        summary: WaveformSummary,
        currentTime: TimeInterval,
        amplitude: Float = 0,
        bands: [Float] = [],
        style: WaveformStyle = .bars(),
        movement: WaveformMovement = .progress,
        resampleMode: WaveformResampleMode = .peak,
        colors: WaveformColors = WaveformColors(),
        markers: [WaveformMarker] = [],
        viewport: Binding<WaveformViewport>? = nil,
        zoom: WaveformZoomOptions = WaveformZoomOptions(),
        selection: Binding<ClosedRange<TimeInterval>?>? = nil,
        selectionOptions: WaveformSelectionOptions = .default,
        onSeek: ((TimeInterval) -> Void)? = nil,
        onMarkerTap: ((WaveformMarker) -> Void)? = nil
    ) {
        self.summary        = summary
        self.currentTime    = currentTime
        self.amplitude      = amplitude
        self.bands          = bands
        self.style          = style
        self.movement       = movement
        self.resampleMode   = resampleMode
        self.colors         = colors
        self.markers        = markers
        self.viewportBinding = viewport
        self.zoomOptions    = zoom
        self.selectionBinding = selection
        self.selectionOptions = selectionOptions
        self.onSeek         = onSeek
        self.onMarkerTap    = onMarkerTap
    }

    public var body: some View {
        GeometryReader { geo in
            content(width: geo.size.width, height: geo.size.height)
        }
        // Everything inside works in physical, left-to-right coordinates, and right-to-left
        // time is handled explicitly — by mirroring the renderers and through
        // `WaveformTimeline`.  Forcing it here means nothing is flipped twice, whatever SwiftUI
        // would otherwise do with `Canvas`, `.position`, or gesture anchors in an RTL layout.
        .environment(\.layoutDirection, .leftToRight)
    }

    /// Time runs right to left: the timeline direction resolved against the app's layout
    /// direction.  Never for `.circular`, which stays clockwise like a clock face.
    private var runsRightToLeft: Bool {
        if case .circular = style { return false }
        return timelineDirection.isRightToLeft(in: layoutDirection)
    }

    @ViewBuilder
    private func content(width: CGFloat, height: CGFloat) -> some View {
        let size = CGSize(width: width, height: height)
        ZStack {
            if case .idle = movement {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { timeline in
                    let phase = Self.idleProgress(at: timeline.date.timeIntervalSinceReferenceDate, cycle: 2.5)
                    renderer(progressOverride: phase, forceShowsProgress: true)
                        .scaleEffect(x: runsRightToLeft ? -1 : 1, y: 1)
                }
            } else {
                // Mirroring the finished drawing flips every bar style — Canvas or Metal, built-in
                // or custom — along with its played colouring and gradients, in one place.
                renderer(progressOverride: nil, forceShowsProgress: false)
                    .scaleEffect(x: runsRightToLeft ? -1 : 1, y: 1)
                    .animation(.linear(duration: 0.05), value: currentTime)
            }
            if let range = displayedSelection {
                SelectionOverlay(
                    selection: range,
                    timeline: timeline(width: width),
                    tint: selectionOptions.tint ?? colors.played
                )
            }
            if shouldRenderMarkers {
                MarkersOverlay(
                    markers: markers,
                    duration: summary.duration,
                    visibleRange: timeline(width: width).visibleRange,
                    rightToLeft: runsRightToLeft,
                    style: style
                )
            }
        }
        .frame(width: width, height: height)
        .contentShape(Rectangle())
        #if os(tvOS)
        // No touch screen: the Siri Remote seeks instead.  See `WaveformRemoteModifier`.
        .modifier(WaveformRemoteModifier(
            currentTime: currentTime,
            duration: summary.duration,
            viewport: viewportBinding,
            rightToLeft: runsRightToLeft,
            onSeek: onSeek
        ))
        #else
        // Exactly one of these two is live.  Inside a scroll view the gesture must be
        // *simultaneous* so the scroll view keeps receiving the same touch; everywhere else an
        // exclusive gesture gives crisper scrubbing.
        .gesture(
            interactionGesture(size: size),
            including: zoomOptions.yieldsToVerticalScroll ? .subviews : .all
        )
        .simultaneousGesture(
            interactionGesture(size: size),
            including: zoomOptions.yieldsToVerticalScroll ? .all : .subviews
        )
        #endif
        .modifier(WaveformMagnifyModifier(
            viewport: viewportBinding,
            options: zoomOptions,
            isEnabled: zoomEnabled,
            style: style,
            size: size,
            rightToLeft: runsRightToLeft
        ))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityValue(accessibilityValueText)
        .accessibilityAdjustableAction { direction in
            guard summary.duration > 0 else { return }
            let stepSize = max(1, summary.duration * 0.05)
            switch direction {
            case .increment:
                onSeek?(min(summary.duration, currentTime + stepSize))
            case .decrement:
                onSeek?(max(0, currentTime - stepSize))
            @unknown default:
                break
            }
        }
        .accessibilityActions {
            if selectionEnabled {
                if selectionBinding?.wrappedValue == nil {
                    Button("Select from playhead") { selectFromPlayhead() }
                } else {
                    Button("Clear selection") { selectionBinding?.wrappedValue = nil }
                }
            }
        }
        .accessibilityChildren {
            markerAccessibilityChildren
            selectionAccessibilityChildren
        }
    }

    /// Two adjustable elements — the selection's start and end — so VoiceOver users can edit a
    /// selection by swiping up and down, one `accessibilityStep` at a time.
    @ViewBuilder
    private var selectionAccessibilityChildren: some View {
        if selectionEnabled, let current = selectionBinding?.wrappedValue {
            GeometryReader { geo in
                let line = timeline(width: geo.size.width)
                ForEach([SelectionEdge.start, .end], id: \.self) { edge in
                    let time = edge == .start ? current.lowerBound : current.upperBound
                    Color.clear
                        .frame(width: 44, height: 44)
                        .position(x: min(geo.size.width, max(0, line.x(for: time))), y: geo.size.height / 2)
                        .accessibilityElement()
                        .accessibilityLabel(edge == .start ? "Selection start" : "Selection end")
                        .accessibilitySortPriority(edge == .start ? 1 : 0)
                        .accessibilityValue(Self.formatTime(time))
                        .accessibilityAdjustableAction { direction in
                            let step = selectionOptions.accessibilityStep(duration: summary.duration)
                            let delta: TimeInterval
                            switch direction {
                            case .increment: delta = step
                            case .decrement: delta = -step
                            @unknown default: return
                            }
                            moveSelectionEdge(edge, by: delta)
                        }
                }
            }
        }
    }

    /// VoiceOver's way in: a selection from the playhead, a tenth of the file long (at least the
    /// minimum length), shifted back if it would run past the end.
    private func selectFromPlayhead() {
        let length = max(selectionOptions.minimumLength, summary.duration * 0.1)
        let start = max(0, min(currentTime, summary.duration - length))
        selectionBinding?.wrappedValue = selectionOptions.range(
            from: start, to: start + length, duration: summary.duration
        )
    }

    /// Nudge one edge, refusing any move that would leave the selection shorter than the minimum.
    private func moveSelectionEdge(_ edge: SelectionEdge, by delta: TimeInterval) {
        guard let current = selectionBinding?.wrappedValue else { return }
        let moved = edge == .start
            ? (current.lowerBound + delta, current.upperBound)
            : (current.lowerBound, current.upperBound + delta)
        guard moved.0 < moved.1,
              let next = selectionOptions.range(from: moved.0, to: moved.1, duration: summary.duration)
        else { return }
        selectionBinding?.wrappedValue = next
    }

    /// Invisible accessibility-only overlay that exposes each `WaveformMarker` as a focusable
    /// VoiceOver element. Positioned at the marker's visual location so "explore by touch"
    /// works; default action invokes `onMarkerTap`.
    @ViewBuilder
    private var markerAccessibilityChildren: some View {
        if !markers.isEmpty, summary.duration > 0 {
            GeometryReader { geo in
                ForEach(markersOnScreen(width: geo.size.width)) { marker in
                    let position = markerAccessibilityPosition(marker, in: geo.size)
                    Color.clear
                        .frame(width: 30, height: 30)
                        .position(position)
                        .accessibilityElement()
                        .accessibilityLabel(Self.markerAccessibilityLabel(for: marker))
                        // Chronological order whichever way time runs on screen: higher
                        // priority is read first, so earlier markers get the larger value.
                        .accessibilitySortPriority(-marker.time)
                        .accessibilityAddTraits(onMarkerTap != nil ? .isButton : [])
                        .accessibilityAction {
                            onMarkerTap?(marker)
                        }
                }
            }
        }
    }

    private func markerAccessibilityPosition(_ marker: WaveformMarker, in size: CGSize) -> CGPoint {
        guard summary.duration > 0 else { return .zero }
        if case .circular = style {
            let side = min(size.width, size.height)
            let outerR = side / 2
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            // Stay in CGFloat throughout so `cos` / `sin` resolve unambiguously on toolchains
            // (Swift 6.0 / Xcode 16) where the Double and CGFloat overloads are both visible.
            let progressFrac = CGFloat((marker.time + marker.duration / 2) / summary.duration)
            let angle: CGFloat = -.pi / 2 + progressFrac * 2 * .pi
            return CGPoint(x: center.x + cos(angle) * outerR, y: center.y + sin(angle) * outerR)
        }
        // Centre of the part of the marker that is on screen, so a zoomed region whose middle is
        // off screen is still reachable by touch.
        let line = timeline(width: size.width)
        let lo = max(marker.time, line.visibleRange.lowerBound)
        let hi = min(marker.time + marker.duration, line.visibleRange.upperBound)
        let x = line.x(for: (lo + hi) / 2)
        return CGPoint(x: min(size.width, max(0, x)), y: size.height / 2)
    }

    /// Markers that overlap the visible range.  All of them unless zoomed, or on `.circular`.
    private func markersOnScreen(width: CGFloat) -> [WaveformMarker] {
        if case .circular = style { return markers }
        let visible = timeline(width: width).visibleRange
        return markers.filter {
            $0.time <= visible.upperBound && $0.time + $0.duration >= visible.lowerBound
        }
    }

    // The static helpers below are pure functions over their arguments.  `View` is a
    // `@MainActor` protocol, so without `nonisolated` they inherit that isolation and cannot be
    // called from a plain synchronous context — including from tests — under Swift 6.

    /// Public so apps with custom accessibility wrappers can reuse the same phrasing.
    nonisolated public static func markerAccessibilityLabel(for marker: WaveformMarker) -> String {
        let startStr = formatTime(marker.time)
        let name = marker.label?.trimmingCharacters(in: .whitespaces)
        if marker.isRegion {
            let endStr = formatTime(marker.time + marker.duration)
            if let name, !name.isEmpty {
                return "\(name), \(startStr) to \(endStr)"
            }
            return "Region, \(startStr) to \(endStr)"
        } else {
            if let name, !name.isEmpty {
                return "\(name), at \(startStr)"
            }
            return "Marker at \(startStr)"
        }
    }

    private var accessibilityLabelText: String {
        let base = summary.duration > 0 ? "Audio waveform" : "Audio waveform, no audio loaded"
        var parts = [base]
        if !markers.isEmpty {
            parts.append(markers.count == 1 ? "1 marker" : "\(markers.count) markers")
        }
        if selectionEnabled, let range = selectionBinding?.wrappedValue {
            parts.append("selected \(Self.formatTime(range.lowerBound)) to \(Self.formatTime(range.upperBound))")
        }
        return parts.joined(separator: ", ")
    }

    private var accessibilityValueText: String {
        guard summary.duration > 0 else { return "no audio loaded" }
        return "\(Self.formatTime(currentTime)) of \(Self.formatTime(summary.duration))"
    }

    /// Render a static snapshot of a waveform view as a `CGImage`. Useful for voice-memo
    /// thumbnails, share-sheet previews, App Store screenshots, and any cell-list rendering
    /// where running a live `Canvas` per row would be wasteful.
    ///
    /// Wrap the result in `UIImage(cgImage:)` (iOS / tvOS / visionOS) or
    /// `NSImage(cgImage:size:)` (macOS) as needed.
    ///
    /// A snapshot does not inherit the app's environment, so pass `absoluteLevel` here rather
    /// than using `View.waveformAbsoluteLevel(_:)`.
    @MainActor
    public static func snapshot(
        summary: WaveformSummary,
        size: CGSize,
        currentTime: TimeInterval = 0,
        amplitude: Float = 0,
        bands: [Float] = [],
        style: WaveformStyle = .bars(),
        movement: WaveformMovement = .progress,
        resampleMode: WaveformResampleMode = .peak,
        colors: WaveformColors = WaveformColors(),
        markers: [WaveformMarker] = [],
        scale: CGFloat = 2,
        layoutDirection: LayoutDirection = .leftToRight,
        absoluteLevel: Bool = false
    ) -> CGImage? {
        let view = WaveformView(
            summary: summary,
            currentTime: currentTime,
            amplitude: amplitude,
            bands: bands,
            style: style,
            movement: movement,
            resampleMode: resampleMode,
            colors: colors,
            markers: markers
        )
        .frame(width: size.width, height: size.height)
        // `ImageRenderer` cannot capture a UIKit/AppKit-backed view, so a snapshot always uses
        // Canvas whatever backend the app has chosen.
        .waveformRenderingBackend(.canvas)
        .waveformAbsoluteLevel(absoluteLevel)
        // A snapshot has no app environment to inherit, so the direction is a parameter.
        .environment(\.layoutDirection, layoutDirection)
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        return renderer.cgImage
    }

    /// `m:ss`, or `h:mm:ss` from an hour.  Never traps: a non-finite time (an unready player's
    /// NaN) reads as 0:00, negatives clamp to 0, and anything past about 68 years is capped.
    nonisolated static func formatTime(_ t: TimeInterval) -> String {
        guard t.isFinite else { return "0:00" }
        let total = Int(min(max(0, t), Double(Int32.max)).rounded())
        let minutes = total / 60
        let seconds = total % 60
        if minutes >= 60 {
            let hours = minutes / 60
            let remMin = minutes % 60
            return String(format: "%d:%02d:%02d", hours, remMin, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    private var shouldRenderMarkers: Bool {
        guard !markers.isEmpty, summary.duration > 0 else { return false }
        return true
    }

    @ViewBuilder
    private func renderer(progressOverride: Double?, forceShowsProgress: Bool) -> some View {
        let activeProgress = progressOverride ?? progress
        let activeShowsProgress = forceShowsProgress || movement.showsProgress
        switch style {
        case let .bars(count, spacing, cornerRadius):
            BarsView(
                amplitudes: resampled(to: count),
                progress: activeProgress,
                amplitudeScale: amplitudeScale,
                showsProgress: activeShowsProgress,
                spacing: spacing,
                cornerRadius: cornerRadius,
                colors: colors,
                mirrored: false
            )
        case let .mirroredBars(count, spacing, cornerRadius):
            BarsView(
                amplitudes: resampled(to: count),
                progress: activeProgress,
                amplitudeScale: amplitudeScale,
                showsProgress: activeShowsProgress,
                spacing: spacing,
                cornerRadius: cornerRadius,
                colors: colors,
                mirrored: true
            )
        case let .dancingBars(count, spacing, cornerRadius):
            DancingBarsRenderer(
                count: count,
                amplitude: amplitude,
                bands: bands,
                progress: activeProgress,
                showsProgress: activeShowsProgress,
                spacing: spacing,
                cornerRadius: cornerRadius,
                colors: colors
            )
        case let .line(thickness):
            LineRenderer(
                amplitudes: resampled(to: max(2, min(400, summary.amplitudes.count))),
                progress: activeProgress,
                amplitudeScale: amplitudeScale,
                showsProgress: activeShowsProgress,
                thickness: thickness,
                colors: colors
            )
        case let .dots(count, dotSize, spacing):
            DotsRenderer(
                amplitudes: resampled(to: count),
                progress: activeProgress,
                amplitudeScale: amplitudeScale,
                showsProgress: activeShowsProgress,
                dotSize: dotSize,
                spacing: spacing,
                colors: colors
            )
        case let .circular(count, innerRadiusFraction, barWidth):
            CircularBarsRenderer(
                amplitudes: resampled(to: count),
                progress: activeProgress,
                amplitudeScale: amplitudeScale,
                showsProgress: activeShowsProgress,
                innerRadiusFraction: innerRadiusFraction,
                barWidth: barWidth,
                colors: colors
            )
        case let .custom(renderer, barCount):
            CustomRendererView(
                renderer: renderer,
                amplitudes: resampled(to: barCount),
                progress: activeProgress,
                amplitudeScale: amplitudeScale,
                showsProgress: activeShowsProgress,
                colors: colors
            )
        }
    }

    /// Smooth ping-pong shimmer in `[0, 1]` for `.idle` movement. Continuous and seamless across
    /// cycle boundaries (no jumps to 0). Pure function for unit testing.
    nonisolated static func idleProgress(at time: TimeInterval, cycle: TimeInterval) -> Double {
        guard cycle > 0 else { return 0 }
        let theta = (time / cycle) * 2 * .pi
        return (1 - cos(theta)) / 2
    }

    private var progress: Double {
        guard summary.duration > 0 else { return 0 }
        // When a viewport is active and zoomed, progress is relative to the visible span.
        if let vp = viewportBinding?.wrappedValue, vp.isZoomed {
            return vp.visibleProgress(for: currentTime) ?? (currentTime < vp.visibleRange.lowerBound ? 0 : 1)
        }
        return min(1, max(0, currentTime / summary.duration))
    }

    private var amplitudeScale: CGFloat {
        let boost = movement.reactiveBoost
        guard boost > 0 else { return 1 }
        return 1 + boost * CGFloat(amplitude)
    }

    /// `true` when gestures have something to drive: zoom is enabled *and* a viewport binding
    /// was supplied.  Without a binding there is no zoom state, so every gesture below is inert.
    private var zoomEnabled: Bool {
        zoomOptions.isEnabled && viewportBinding != nil
    }

    /// `true` when a one-finger drag should pan the timeline rather than seek.
    private var dragPans: Bool {
        guard zoomEnabled, zoomOptions.dragBehavior == .panWhenZoomed else { return false }
        return viewportBinding?.wrappedValue.isZoomed == true
    }

    /// The single drag gesture behind scrubbing, panning, marker taps, and double-tap-to-reset.
    ///
    /// These all share one `DragGesture` rather than composing several recognisers, because they
    /// are interpretations of the same touch and SwiftUI offers no way to arbitrate between
    /// separate gestures after the fact.  Resolution order per touch:
    ///
    /// 1. Predominantly vertical, and `yieldsToVerticalScroll` is set → abandon, let the scroll
    ///    view have it.
    /// 2. Started on a selection edge → drag that edge.
    /// 3. Started on a marker and never moved → `onMarkerTap`.
    /// 4. Moved past `dragThreshold` → start a selection if its activation is met (a long-press
    ///    hold, or any drag under `.drag`); otherwise pan (`.panWhenZoomed` while zoomed) or seek.
    /// 5. Never moved → a tap, resolved on release so the second tap of a double-tap can reset
    ///    the zoom instead of seeking.  A tap outside the selection may also clear it.
    ///
    /// Not on tvOS, where `DragGesture` is unavailable; the Siri Remote seeks there instead.
    #if !os(tvOS)
    private func interactionGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard summary.duration > 0, size.width > 0, !dragState.rejected else { return }

                let travelled = hypot(value.translation.width, value.translation.height)

                // Resolve the selection-edge and marker hit-tests first.  They claim nothing and
                // cost one pass each, and they have to happen before the scroll gate below: a
                // tap never travels far enough to clear that gate, so testing later would lose
                // every marker tap in `.inScrollView` mode.
                if !dragState.checkedFirstTouch {
                    dragState.checkedFirstTouch = true
                    dragState.touchDownTime = value.time
                    dragState.originalSelection = selectionBinding?.wrappedValue
                    // Selection handles sit on top of markers, so they win a shared touch.
                    if selectionEnabled, let current = selectionBinding?.wrappedValue,
                       let edge = SelectionEdge.hitTest(
                           x: value.startLocation.x, selection: current, timeline: timeline(width: size.width)
                       ) {
                        dragState.isSelecting = true
                        dragState.selectionAnchor = edge == .start ? current.upperBound : current.lowerBound
                    } else if onMarkerTap != nil, !markers.isEmpty {
                        dragState.startedOnMarker = Self.hitTestMarker(
                            markers,
                            at: value.startLocation,
                            in: size,
                            duration: summary.duration,
                            style: style,
                            visibleRange: timeline(width: size.width).visibleRange,
                            rightToLeft: runsRightToLeft
                        )
                    }
                }

                // Scroll arbitration: hold off on moving anything until the touch has travelled
                // far enough to reveal its direction, then give vertical drags to the scroll view.
                if zoomOptions.yieldsToVerticalScroll, !dragState.resolvedScrollIntent {
                    guard travelled > zoomOptions.scrollIntentThreshold else { return }
                    dragState.resolvedScrollIntent = true
                    if abs(value.translation.height) > abs(value.translation.width) {
                        dragState.rejected = true
                        return
                    }
                }

                if travelled > Self.dragThreshold { dragState.hasDragged = true }

                // Still a candidate marker tap — suppress movement handling so the marker's
                // callback fires cleanly on release.
                if dragState.startedOnMarker != nil, !dragState.hasDragged { return }
                // A stationary touch stays a tap candidate and resolves in `onEnded`.
                guard dragState.hasDragged else { return }

                // The first real movement decides, once, whether this drag makes a new selection.
                // Deciding at the first movement is what makes long-press work: the hold is the
                // time between touch-down and that movement.
                if !dragState.decidedSelection {
                    dragState.decidedSelection = true
                    if !dragState.isSelecting, selectionEnabled,
                       selectionOptions.activatesSelection(
                           touchDown: dragState.touchDownTime ?? value.time, firstMove: value.time
                       ) {
                        dragState.isSelecting = true
                        dragState.selectionAnchor = timeline(width: size.width)
                            .time(forX: value.startLocation.x)
                        dragState.startedOnMarker = nil
                    }
                }

                if dragState.isSelecting {
                    updateSelection(to: value.location, size: size)
                    return
                }

                if dragPans {
                    applyPan(totalTranslation: value.translation.width, size: size)
                } else {
                    applySeek(at: value.location, size: size)
                }
            }
            .onEnded { value in
                let state = dragState
                dragState = DragState()

                guard summary.duration > 0, size.width > 0, !state.rejected else { return }

                if state.isSelecting {
                    // Touching a handle without moving it changes nothing — and does not seek.
                    guard state.hasDragged, let anchor = state.selectionAnchor else { return }
                    let t = timeline(width: size.width).time(forX: value.location.x)
                    // Too short to keep: fall back to whatever was selected before this gesture.
                    let committed = selectionOptions.range(from: anchor, to: t, duration: summary.duration)
                    selectionBinding?.wrappedValue = committed ?? state.originalSelection
                    return
                }

                if let marker = state.startedOnMarker, !state.hasDragged {
                    onMarkerTap?(marker)
                    return
                }
                guard !state.hasDragged else { return }

                // Stationary touch → a tap.  Check for a double-tap before seeking.
                if zoomEnabled, zoomOptions.resetsOnDoubleTap,
                   Self.isDoubleTap(previous: tapState, location: value.location, time: value.time) {
                    tapState = TapState()   // consume, so a triple tap is not two resets
                    viewportBinding?.wrappedValue.resetZoom()
                    return
                }
                tapState = TapState(lastTapTime: value.time, lastTapLocation: value.location)
                if selectionEnabled, selectionOptions.clearsOnTapOutside,
                   let current = selectionBinding?.wrappedValue,
                   !current.contains(timeline(width: size.width).time(forX: value.location.x)) {
                    selectionBinding?.wrappedValue = nil
                }
                applySeek(at: value.location, size: size)
            }
    }
    #endif

    // MARK: - Selection

    /// Selection needs a binding to write to and a linear layout to map time onto.
    private var selectionEnabled: Bool {
        guard selectionBinding != nil, summary.duration > 0 else { return false }
        if case .circular = style { return false }
        return true
    }

    /// The range to draw: the in-progress one under the finger, else the bound value.
    private var displayedSelection: ClosedRange<TimeInterval>? {
        guard selectionEnabled else { return nil }
        if dragState.isSelecting, let live = dragState.liveSelection { return live }
        return selectionBinding?.wrappedValue
    }

    private func timeline(width: CGFloat) -> WaveformTimeline {
        WaveformTimeline(
            duration: summary.duration, viewport: viewportBinding?.wrappedValue, width: width,
            rightToLeft: runsRightToLeft
        )
    }

    /// Move the free end of an in-progress selection to the finger.  The minimum length is not
    /// enforced here — a selection starts at zero length — only when the finger lifts.
    private func updateSelection(to location: CGPoint, size: CGSize) {
        guard let anchor = dragState.selectionAnchor else { return }
        let t = timeline(width: size.width).time(forX: location.x)
        let live = selectionOptions.range(
            from: anchor, to: t, duration: summary.duration, enforcingMinimum: false
        )
        dragState.liveSelection = live
        if selectionOptions.updatesWhileDragging, let live {
            selectionBinding?.wrappedValue = live
        }
    }

    /// Pan the viewport by the movement since the previous callback.
    ///
    /// `DragGesture` reports cumulative translation, so the incremental delta is tracked here;
    /// the first frame of a pan only establishes the baseline, since by then the touch has
    /// already travelled `dragThreshold` points that must not be applied as a jump.
    private func applyPan(totalTranslation: CGFloat, size: CGSize) {
        guard let binding = viewportBinding else { return }
        guard dragState.isPanning else {
            dragState.isPanning = true
            dragState.lastPanTranslation = totalTranslation
            return
        }
        let delta = totalTranslation - dragState.lastPanTranslation
        dragState.lastPanTranslation = totalTranslation

        var vp = binding.wrappedValue
        let span = vp.visibleRange.upperBound - vp.visibleRange.lowerBound
        vp.pan(by: WaveformZoomOptions.panSeconds(
            deltaPoints: delta, visibleSpan: span, width: size.width, rightToLeft: runsRightToLeft
        ))
        binding.wrappedValue = vp
    }

    /// Map a touch location to a time and report it through `onSeek`, respecting any viewport.
    private func applySeek(at location: CGPoint, size: CGSize) {
        let seekTime: TimeInterval
        if case .circular = style {
            let p = Self.seekProgress(for: location, in: size, style: style)
            if let vp = viewportBinding?.wrappedValue, vp.isZoomed {
                seekTime = vp.time(forVisibleProgress: p)
            } else {
                seekTime = p * summary.duration
            }
        } else {
            // The timeline already accounts for the viewport and for right-to-left time.
            seekTime = timeline(width: size.width).time(forX: location.x)
        }
        onSeek?(seekTime)
    }

    /// Does this tap close a double-tap with the previous one? Pure, so it can be tested
    /// without a gesture in flight.
    nonisolated static func isDoubleTap(previous: TapState, location: CGPoint, time: Date) -> Bool {
        let elapsed = time.timeIntervalSince(previous.lastTapTime)
        guard elapsed >= 0, elapsed < doubleTapInterval else { return false }
        let drift = hypot(
            location.x - previous.lastTapLocation.x,
            location.y - previous.lastTapLocation.y
        )
        return drift < doubleTapSlop
    }

    /// Maximum gap between the two taps of a double-tap.  Matches the platform default.
    nonisolated static let doubleTapInterval: TimeInterval = 0.3
    /// How far the second tap may land from the first and still count.
    nonisolated static let doubleTapSlop: CGFloat = 32

    private static let dragThreshold: CGFloat = 4

    /// Map the pinch centroid to progress through the visible range.
    nonisolated static func pinchAnchor(
        _ point: UnitPoint, in size: CGSize, style: WaveformStyle, rightToLeft: Bool
    ) -> Double {
        if case .circular = style {
            // At the centre there is no angle, so keep the middle of the visible range pinned.
            guard point != .center, size.width > 0, size.height > 0 else { return 0.5 }
            // Resolve the unit point before measuring the angle: the view need not be square.
            let location = CGPoint(x: point.x * size.width, y: point.y * size.height)
            return seekProgress(for: location, in: size, style: style)
        }
        let x = Double(point.x)
        return rightToLeft ? 1 - x : x
    }

    /// Map a touch point to 0...1 progress. Linear for X-axis styles, angular for circular.
    nonisolated private static func seekProgress(for location: CGPoint, in size: CGSize, style: WaveformStyle) -> Double {
        switch style {
        case .circular:
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let dx = Double(location.x - center.x)
            let dy = Double(location.y - center.y)
            // Match the renderer: angle 0 is at the top, sweeping clockwise.
            var angle = atan2(dy, dx) + .pi / 2
            if angle < 0 { angle += 2 * .pi }
            return min(1, max(0, angle / (2 * .pi)))
        default:
            return min(1, max(0, Double(location.x) / Double(size.width)))
        }
    }

    /// Returns the marker nearest to `location` within `hitRadius` points (measured as horizontal
    /// distance for linear styles, arc length for `.circular`), or `nil` if none qualify. Region
    /// markers report a distance of 0 when the touch is inside their span.  `visibleRange` is the
    /// span the width covers when zoomed; `nil` means the whole file.
    nonisolated static func hitTestMarker(
        _ markers: [WaveformMarker],
        at location: CGPoint,
        in size: CGSize,
        duration: TimeInterval,
        style: WaveformStyle,
        visibleRange: ClosedRange<TimeInterval>? = nil,
        rightToLeft: Bool = false,
        hitRadius: CGFloat = 14
    ) -> WaveformMarker? {
        guard duration > 0, size.width > 0, !markers.isEmpty else { return nil }
        if case .circular = style {
            return hitTestCircular(markers, at: location, in: size, duration: duration, hitRadius: hitRadius)
        }
        // Map through the visible range so a zoomed view hit-tests where the markers are drawn.
        let timeline = WaveformTimeline(
            visibleRange: visibleRange ?? 0...duration, width: size.width, rightToLeft: rightToLeft
        )
        var best: WaveformMarker?
        var bestDistance: CGFloat = .infinity
        for m in markers {
            let startX = timeline.x(for: m.time)
            let dx: CGFloat
            if m.isRegion {
                let endX = timeline.x(for: m.time + m.duration)
                // The start is the right edge when time runs right to left.
                let left = min(startX, endX)
                let right = max(startX, endX)
                if location.x >= left, location.x <= right {
                    dx = 0
                } else {
                    dx = min(abs(location.x - left), abs(location.x - right))
                }
            } else {
                dx = abs(location.x - startX)
            }
            if dx <= hitRadius, dx < bestDistance {
                best = m
                bestDistance = dx
            }
        }
        return best
    }

    /// Angular hit-test for circular style. Compare arc-length distances along the outer ring.
    nonisolated private static func hitTestCircular(
        _ markers: [WaveformMarker],
        at location: CGPoint,
        in size: CGSize,
        duration: TimeInterval,
        hitRadius: CGFloat
    ) -> WaveformMarker? {
        let side = min(size.width, size.height)
        let outerR = side / 2
        guard outerR > 0 else { return nil }
        let circumference = 2 * .pi * outerR
        let tapProgress = Self.seekProgress(for: location, in: size, style: .circular())
        var best: WaveformMarker?
        var bestDistance: CGFloat = .infinity
        for m in markers {
            let startP = m.time / duration
            let endP = (m.time + m.duration) / duration
            let arcDistance: CGFloat
            if m.isRegion, tapProgress >= startP, tapProgress <= endP {
                arcDistance = 0
            } else {
                let dStart = Self.angularDistance(tapProgress, startP) * circumference
                let dEnd = m.isRegion ? Self.angularDistance(tapProgress, endP) * circumference : .infinity
                arcDistance = min(dStart, dEnd)
            }
            if arcDistance <= hitRadius, arcDistance < bestDistance {
                best = m
                bestDistance = arcDistance
            }
        }
        return best
    }

    /// Minimum distance between two normalized [0, 1] progress values on a circular ring.
    nonisolated private static func angularDistance(_ a: Double, _ b: Double) -> CGFloat {
        let raw = abs(a - b)
        return CGFloat(min(raw, 1 - raw))
    }

    /// Returns resampled amplitudes for the current viewport and bar count.
    ///
    /// Draws from `summary.pyramid` when the summary has one — at every zoom level, not only
    /// when zoomed, so bar heights stay on one scale through a pinch instead of jumping when
    /// the source switches.  Otherwise slices the flat `amplitudes` array.
    ///
    /// Results are cached in `resampleCache` keyed by (summaryID, count, level, visibleSlice).
    /// Under reactive or dancing-bars movement (30–60 Hz re-renders) this eliminates
    /// the per-frame `[Float]` allocation that the original uncached implementation incurred.
    private func resampled(to count: Int) -> [Float] {
        let src = summary.amplitudes
        guard !src.isEmpty || summary.pyramid?.isEmpty == false else {
            if case .idle = movement { return Self.placeholderAmplitudes(count: count) }
            return []
        }
        guard count > 0 else { return [] }

        let zoomedViewport = viewportBinding?.wrappedValue.isZoomed == true
            ? viewportBinding?.wrappedValue : nil

        // Pick the source array and the slice of it that is visible.
        let level: Int
        let levelData: [Float]
        let startIdx: Int
        let endIdx: Int
        var peak = summary.normalizationPeak
        if let pyramid = summary.pyramid,
           let slice = pyramid.slice(for: zoomedViewport?.normalizedRange ?? 0...1, count: count) {
            level     = slice.level
            levelData = pyramid.level(slice.level, mode: resampleMode)
            startIdx  = slice.start
            endIdx    = slice.end
            peak      = pyramid.normalizationPeak ?? peak
        } else if let vp = zoomedViewport {
            let range = vp.visibleIndices(totalBars: src.count)
            level     = ResampleCache.flatLevel
            levelData = src
            startIdx  = range.lowerBound
            endIdx    = range.upperBound
        } else {
            level     = ResampleCache.flatLevel
            levelData = src
            startIdx  = 0
            endIdx    = src.count
        }
        guard startIdx < endIdx else { return [] }

        let gain = absoluteLevel ? Self.absoluteGain(peak: peak) : 1

        if let cached = resampleCache.get(
            summaryID: summary.id, count: count, level: level,
            startIdx: startIdx, endIdx: endIdx, mode: resampleMode, gain: gain
        ) {
            return cached
        }

        var result = resampleAmplitudes(
            src: levelData, startIdx: startIdx, endIdx: endIdx,
            targetCount: count, mode: resampleMode
        )
        if gain != 1 { result = result.map { min(1, $0 * gain) } }
        resampleCache.set(
            result, summaryID: summary.id, count: count, level: level,
            startIdx: startIdx, endIdx: endIdx, mode: resampleMode, gain: gain
        )
        return result
    }

    /// The RMS level drawn at full height under absolute level: that of a full-scale sine,
    /// 3 dB below a sample of 1.  Only square-like audio is louder, whereas measuring against 1
    /// would leave even loud masters well short of the top.
    nonisolated static let fullScaleLevel = Float(0.5.squareRoot())

    /// What turns amplitudes normalised to `peak` back into heights relative to full scale.
    nonisolated static func absoluteGain(peak: Float?) -> Float {
        guard let peak, peak.isFinite else { return 1 }
        return max(0, peak) / fullScaleLevel
    }

    /// Rolling sinusoidal placeholder used when `.idle` is requested with no loaded summary, so
    /// loading-skeleton UIs render a sensible shape for the shimmer to scan across.
    nonisolated static func placeholderAmplitudes(count: Int) -> [Float] {
        guard count > 0 else { return [] }
        var out: [Float] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let t = Float(i) / Float(max(1, count - 1))
            let value = 0.15 + 0.45 * (0.5 + 0.5 * sin(t * .pi * 4))
            out.append(value)
        }
        return out
    }
}

private struct DragState {
    var checkedFirstTouch: Bool = false
    var startedOnMarker: WaveformMarker?
    var hasDragged: Bool = false
    /// Set once a `yieldsToVerticalScroll` drag has moved far enough to judge its direction.
    var resolvedScrollIntent: Bool = false
    /// The drag was judged vertical and handed to the enclosing scroll view.
    var rejected: Bool = false
    var isPanning: Bool = false
    var lastPanTranslation: CGFloat = 0

    // Selection
    var touchDownTime: Date?
    /// The selection when the touch went down, restored if the gesture ends too short.
    var originalSelection: ClosedRange<TimeInterval>?
    /// Set once the first movement has been judged for selection activation.
    var decidedSelection: Bool = false
    /// This touch is creating a selection or dragging one of its edges.
    var isSelecting: Bool = false
    /// The end that stays put while the other follows the finger.
    var selectionAnchor: TimeInterval?
    /// The range under the finger, drawn even when the binding is only written on release.
    var liveSelection: ClosedRange<TimeInterval>?
}

/// Timestamp and location of the last completed tap, kept across gestures to recognise a
/// double-tap.  Internal rather than private so `isDoubleTap` is reachable from tests.
struct TapState {
    var lastTapTime: Date = .distantPast
    var lastTapLocation: CGPoint = .zero
}

/// Attaches the pinch-zoom gesture, or on watchOS the Digital Crown.
///
/// Split into its own modifier so the platform differences stay out of `WaveformView.body`:
/// `MagnifyGesture` does not exist on tvOS or watchOS, and a watch has no pinch to give it.
private struct WaveformMagnifyModifier: ViewModifier {
    let viewport: Binding<WaveformViewport>?
    let options: WaveformZoomOptions
    let isEnabled: Bool
    let style: WaveformStyle
    let size: CGSize
    /// Time runs right to left, so the anchor's position is measured from the right edge.
    let rightToLeft: Bool

    /// Zoom factor when the current pinch began.  `nil` between gestures.
    @State private var baseZoomFactor: Double?

    #if os(watchOS)
    /// Digital Crown position, in `options.crownRange`.
    @State private var crownValue: Double = 0
    #endif

    func body(content: Content) -> some View {
        #if os(tvOS)
        content
        #elseif os(watchOS)
        // In a scrolling list the crown belongs to the list: since watchOS 10 it is the
        // primary navigation input, so a row must not take it over.
        if isEnabled, let viewport, options.maxZoomFactor > 1, !options.yieldsToVerticalScroll {
            crownZoom(content, viewport: viewport)
        } else {
            content
        }
        #else
        content.simultaneousGesture(magnify, including: isEnabled ? .all : .subviews)
        #endif
    }

    #if os(watchOS)
    /// Turning the crown zooms about the centre of the visible range.  The waveform takes the
    /// crown once it has focus, which a tap on it gives.
    private func crownZoom(_ content: Content, viewport: Binding<WaveformViewport>) -> some View {
        let range = options.crownRange
        return content
            .focusable()
            .digitalCrownRotation(
                $crownValue,
                from: range.lowerBound,
                through: range.upperBound,
                sensitivity: .low,
                isContinuous: false,
                isHapticFeedbackEnabled: true
            )
            .onChange(of: crownValue) { _, value in
                let target = options.zoomFactor(crownValue: value)
                var vp = viewport.wrappedValue
                guard abs(vp.zoomFactor - target) > 0.001 else { return }
                vp.zoom(to: target, anchor: 0.5, minSpan: options.minVisibleDuration)
                viewport.wrappedValue = vp
            }
            // Follow zoom changes that did not come from the crown — a double-tap reset, the
            // app setting the viewport, or `minVisibleDuration` stopping the zoom short — so the
            // next turn continues from where the waveform actually is.
            .onChange(of: viewport.wrappedValue.zoomFactor, initial: true) { _, factor in
                let value = options.crownValue(zoomFactor: factor)
                if abs(value - crownValue) > 0.001 { crownValue = value }
            }
    }
    #endif

    #if !os(tvOS) && !os(watchOS)
    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                guard let viewport else { return }
                // `magnification` is cumulative from the start of the gesture, so it is applied
                // against the factor captured on the first callback rather than the live one.
                if baseZoomFactor == nil { baseZoomFactor = viewport.wrappedValue.zoomFactor }
                let target = options.zoomTarget(
                    base: baseZoomFactor ?? 1,
                    magnification: value.magnification
                )
                var vp = viewport.wrappedValue
                // `startAnchor` keeps the audio under the pinch centroid pinned in place.
                vp.zoom(
                    to: target,
                    anchor: WaveformView.pinchAnchor(
                        value.startAnchor, in: size, style: style, rightToLeft: rightToLeft
                    ),
                    minSpan: options.minVisibleDuration
                )
                viewport.wrappedValue = vp
            }
            .onEnded { _ in baseZoomFactor = nil }
    }
    #endif
}

// MARK: - WaveformLoader convenience init

extension WaveformView {
    /// Initialise a `WaveformView` driven directly by a `WaveformLoader`.
    ///
    /// While `loader.state` is `.idle` or `.loading`, the view renders a skeleton shimmer
    /// (`.idle` movement) so the layout placeholder has the correct size immediately.
    /// Once the summary is available (`.loaded`) the view transitions to the requested
    /// `movement` with a SwiftUI animation.
    ///
    /// Combine with `.waveformStateOverlay(_:)` to show a progress bar or error UI:
    ///
    /// ```swift
    /// WaveformView(loader: loader, currentTime: player.currentTime, onSeek: { ... })
    ///     .waveformStateOverlay(loader.state)
    /// ```
    public init(
        loader: WaveformLoader,
        currentTime: TimeInterval,
        amplitude: Float = 0,
        bands: [Float] = [],
        style: WaveformStyle = .bars(),
        movement: WaveformMovement = .progress,
        resampleMode: WaveformResampleMode = .peak,
        colors: WaveformColors = WaveformColors(),
        markers: [WaveformMarker] = [],
        viewport: Binding<WaveformViewport>? = nil,
        zoom: WaveformZoomOptions = WaveformZoomOptions(),
        selection: Binding<ClosedRange<TimeInterval>?>? = nil,
        selectionOptions: WaveformSelectionOptions = .default,
        onSeek: ((TimeInterval) -> Void)? = nil,
        onMarkerTap: ((WaveformMarker) -> Void)? = nil
    ) {
        switch loader.state {
        case .loaded(let summary):
            self.init(
                summary: summary, currentTime: currentTime,
                amplitude: amplitude, bands: bands,
                style: style, movement: movement, resampleMode: resampleMode,
                colors: colors,
                markers: markers, viewport: viewport, zoom: zoom,
                selection: selection, selectionOptions: selectionOptions,
                onSeek: onSeek, onMarkerTap: onMarkerTap
            )
        default:
            // Not yet loaded — show skeleton shimmer with correct geometry.
            self.init(
                summary: .empty, currentTime: 0,
                amplitude: amplitude, bands: bands,
                style: style, movement: .idle, resampleMode: resampleMode, colors: colors
            )
        }
    }
}

// MARK: - waveformAbsoluteLevel modifier

private struct WaveformAbsoluteLevelKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var waveformAbsoluteLevel: Bool {
        get { self[WaveformAbsoluteLevelKey.self] }
        set { self[WaveformAbsoluteLevelKey.self] = newValue }
    }
}

extension View {
    /// Draws the `WaveformView`s inside this view at their real loudness, so a quiet clip
    /// stands lower than a loud one.  By default every summary fills the height with its own
    /// loudest bin.
    ///
    /// Full height is the RMS level of a full-scale sine (about 0.707, or -3 dB); anything
    /// louder is clipped to it.  Summaries without ``WaveformSummary/normalizationPeak`` draw
    /// as usual, including ones cached before it existed — remove those with `WaveformCache`
    /// to have them decoded again.  `.dancingBars` follows the live signal and is unaffected.
    ///
    /// `WaveformView.snapshot` takes an `absoluteLevel` argument instead.
    ///
    /// - Parameter isEnabled: Pass `false` to go back to the default inside a view that turned
    ///   it on.
    public func waveformAbsoluteLevel(_ isEnabled: Bool = true) -> some View {
        environment(\.waveformAbsoluteLevel, isEnabled)
    }
}

// MARK: - waveformStateOverlay modifier

extension View {
    /// Overlays loading-progress and error UI on any view based on a `WaveformState`.
    ///
    /// - A `.loading(progress:)` state with `progress > 0.02` shows a thin progress bar
    ///   anchored to the bottom edge, animated via SwiftUI's `.linear` timing.
    /// - A `.failed` state shows a centred icon + message using `.regularMaterial` fill.
    /// - All other states leave the view unchanged.
    ///
    /// ```swift
    /// WaveformView(loader: loader, currentTime: 0)
    ///     .waveformStateOverlay(loader.state)
    /// ```
    @ViewBuilder
    public func waveformStateOverlay(_ state: WaveformState) -> some View {
        switch state {
        case .failed(let error):
            overlay {
                ZStack {
                    Rectangle().fill(.regularMaterial)
                    VStack(spacing: 6) {
                        Image(systemName: "waveform.slash")
                            .font(.headline)
                        Text(error.localizedDescription)
                            .font(.caption2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }
                    .foregroundStyle(.secondary)
                }
            }
        case .loading(let progress) where progress > 0.02:
            overlay(alignment: .bottom) {
                GeometryReader { geo in
                    Rectangle()
                        .fill(.tint.opacity(0.7))
                        .frame(width: geo.size.width * CGFloat(progress), height: 2)
                        .animation(.linear(duration: 0.08), value: progress)
                }
                .frame(height: 2)
            }
        default:
            self
        }
    }
}

// MARK: - Previews

#Preview("Bars — progress") {
    WaveformView(
        summary: .demo(),
        currentTime: 12,
        style: .bars(count: 120),
        colors: WaveformColors(played: .accentColor, unplayed: .secondary.opacity(0.3))
    )
    .frame(height: 80)
    .padding()
}

#Preview("Mirrored bars — voice memo") {
    WaveformView(
        summary: .demo(duration: 18),
        currentTime: 9,
        style: .mirroredBars(count: 80),
        colors: WaveformColors(played: .red, unplayed: .red.opacity(0.25))
    )
    .frame(height: 60)
    .padding()
}

#Preview("Dancing bars — reactive") {
    WaveformView(
        summary: .demo(),
        currentTime: 10,
        amplitude: 0.6,
        style: .dancingBars(count: 32),
        movement: .reactive(boost: 1.4)
    )
    .frame(height: 80)
    .padding()
}

#Preview("Line") {
    WaveformView(
        summary: .demo(),
        currentTime: 18,
        style: .line(thickness: 2)
    )
    .frame(height: 80)
    .padding()
}

#Preview("Dots") {
    WaveformView(
        summary: .demo(),
        currentTime: 14,
        style: .dots(count: 60)
    )
    .frame(height: 60)
    .padding()
}

#Preview("Circular") {
    WaveformView(
        summary: .demo(),
        currentTime: 12,
        style: .circular(count: 64),
        colors: WaveformColors(played: .purple, unplayed: .purple.opacity(0.25))
    )
    .aspectRatio(1, contentMode: .fit)
    .frame(width: 220)
    .padding()
}

#Preview("Idle — loading shimmer") {
    WaveformView(
        summary: .empty,
        currentTime: 0,
        style: .bars(count: 80),
        movement: .idle,
        colors: WaveformColors(played: .accentColor, unplayed: .gray.opacity(0.2))
    )
    .frame(height: 60)
    .padding()
}

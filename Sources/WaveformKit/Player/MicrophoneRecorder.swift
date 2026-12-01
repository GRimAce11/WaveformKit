import Foundation
import AVFoundation
import Accelerate
import Observation

public enum MicrophoneRecorderError: Error, Sendable {
    case permissionDenied
    case alreadyRecording
    case engineStartFailed(underlying: NSError)
    case audioSessionFailed(underlying: NSError)
    case fileCreationFailed(underlying: NSError)
}

/// Live microphone capture that drives the same `WaveformView` API as the file-playback adapters.
///
/// Usage:
/// ```swift
/// let recorder = MicrophoneRecorder()
/// try await recorder.start()
/// // ...later
/// recorder.stop()
///
/// WaveformView(
///     summary: recorder.summary,
///     currentTime: recorder.currentTime,
///     amplitude: recorder.currentAmplitude,
///     bands: recorder.bands,
///     style: .mirroredBars(),
///     movement: .reactive(boost: 1.5)
/// )
/// ```
///
/// Apps must declare `NSMicrophoneUsageDescription` in Info.plist. To persist the recording, pass
/// `outputURL:` at init — buffers are written to disk during capture.
@Observable
@MainActor
public final class MicrophoneRecorder: WaveformPlayerAdapter {
    public private(set) var isRecording: Bool = false
    public private(set) var isPaused: Bool = false
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var currentAmplitude: Float = 0
    public private(set) var bands: [Float]
    public private(set) var summary: WaveformSummary
    public private(set) var lastError: MicrophoneRecorderError?
    public private(set) var recordedFileURL: URL?

    /// Mirrors `WaveformPlayerAdapter`. Equals `maximumDuration` while recording, falls back to
    /// `currentTime` afterward so progress-style views still render correctly.
    public var duration: TimeInterval {
        if let max = maximumDuration { return max }
        return currentTime
    }

    /// Recording doesn't have a seekable timeline, but conformance requires the method. No-op.
    public func seek(to time: TimeInterval) {}

    public var isPlaying: Bool { isRecording && !isPaused }

    public let bandCount: Int
    public let binsPerSecond: Double
    public let maximumDuration: TimeInterval?
    public let autoResumeAfterInterruption: Bool
    /// Soft cap on `summary.amplitudes.count` during a running recording. When exceeded the
    /// array is halved in place by averaging adjacent pairs — bounded memory at the cost of
    /// coarser temporal resolution on older parts of the recording. Default `4000` keeps
    /// memory under ~16 KB even for multi-hour captures.
    public let maxBins: Int

    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var storage: AmplitudeTapStorage
    @ObservationIgnored private var amplitudes: [Float] = []
    @ObservationIgnored private var wallStartedAt: TimeInterval = 0
    @ObservationIgnored private var pausedAccumulator: TimeInterval = 0
    @ObservationIgnored private var pausedAt: TimeInterval?
    /// Polling tickers.  `Task`s rather than `Timer`s: they are `Sendable` so `deinit` can
    /// cancel them, and unlike default-mode `Timer`s they keep firing while the user scrolls.
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var binTask: Task<Void, Never>?
    @ObservationIgnored private var amplitudeEnvelope = AmplitudeEnvelope()
    @ObservationIgnored private var bandEnvelopes: [AmplitudeEnvelope]
    @ObservationIgnored private let pollInterval: TimeInterval
    @ObservationIgnored private let binInterval: TimeInterval
    @ObservationIgnored private let outputURL: URL?
    @ObservationIgnored private var outputFile: AVAudioFile?
    @ObservationIgnored private let onInterruption: (@MainActor (MicrophoneInterruption) -> Void)?
    /// Holds the notification observers and the engine shutdown, so they are released from a
    /// nonisolated `deinit` that is allowed to touch them.  See `AudioTeardown`.
    @ObservationIgnored private let teardown = AudioTeardown()
    @ObservationIgnored private var summaryPublishCounter: Int = 0
    @ObservationIgnored private let summaryPublishEveryNBins: Int
    /// `start()` is between its guard and `isRecording = true`.  It suspends while asking for
    /// permission, so without this a second call in that window would pass the guard and
    /// install a second tap on the input bus, which AVAudioEngine answers with an exception.
    @ObservationIgnored private var isStarting = false

    #if os(iOS) || os(visionOS)
    /// `AVAudioSession.CategoryOptions.allowBluetooth` was renamed to `.allowBluetoothHFP` in
    /// the iOS 26 / visionOS 26 SDKs — same option, same raw value, different spelling.  Naming
    /// either one directly breaks a build against the other SDK (deprecation warning one way,
    /// unknown member the other), and CI compiles with `-warnings-as-errors`.  Building it from
    /// the raw value is the one spelling that works against both.
    private static let allowBluetoothHFP = AVAudioSession.CategoryOptions(rawValue: 0x4)
    #endif

    public init(
        bandCount: Int = 32,
        binsPerSecond: Double = 20,
        pollRate: Double = 30,
        maximumDuration: TimeInterval? = nil,
        outputURL: URL? = nil,
        autoResumeAfterInterruption: Bool = true,
        maxBins: Int = 4000,
        onInterruption: (@MainActor (MicrophoneInterruption) -> Void)? = nil
    ) {
        let bandCount = max(0, bandCount)   // 0 turns the spectrum off; negative would trap
        self.bandCount = bandCount
        self.binsPerSecond = max(1, binsPerSecond)
        self.maximumDuration = maximumDuration
        self.outputURL = outputURL
        self.autoResumeAfterInterruption = autoResumeAfterInterruption
        self.maxBins = max(64, maxBins)
        self.onInterruption = onInterruption
        self.pollInterval = 1.0 / max(1, pollRate)
        self.binInterval = 1.0 / max(1, binsPerSecond)
        // Republish the WaveformSummary ~4 times per second regardless of bin rate. The bar
        // array is still appended every bin tick (cheap O(1) amortized), but observable summary
        // updates are throttled to avoid 20 Hz view re-renders during long recordings.
        self.summaryPublishEveryNBins = max(1, Int((binsPerSecond / 4).rounded()))
        self.bands = [Float](repeating: 0, count: bandCount)
        self.bandEnvelopes = Array(repeating: AmplitudeEnvelope(), count: bandCount)
        self.storage = AmplitudeTapStorage(bandCount: bandCount, sampleRate: 44100)
        self.summary = WaveformSummary(
            amplitudes: [],
            duration: 0,
            sampleRate: 0,
            channelCount: 1
        )

        // Capture the engine only — never `self`, or the recorder would never deallocate and
        // this cleanup would never run.
        teardown.onDeinit = { [engine] in
            if engine.isRunning {
                engine.stop()
                engine.inputNode.removeTap(onBus: 0)
            }
        }
    }

    public func start() async throws {
        guard !isRecording, !isStarting else { throw MicrophoneRecorderError.alreadyRecording }
        isStarting = true
        defer { isStarting = false }

        guard await Self.requestPermission() else {
            lastError = .permissionDenied
            throw MicrophoneRecorderError.permissionDenied
        }

        #if os(iOS) || os(tvOS) || os(visionOS) || os(watchOS)
        do {
            let session = AVAudioSession.sharedInstance()
            #if os(watchOS) || os(tvOS)
            // `.defaultToSpeaker` is unavailable on watchOS and tvOS, and `.allowBluetoothHFP`
            // needs watchOS 11, so these take the system's default routing.
            try session.setCategory(.playAndRecord, mode: .measurement, options: [])
            #else
            try session.setCategory(
                .playAndRecord, mode: .measurement,
                options: [.defaultToSpeaker, Self.allowBluetoothHFP]
            )
            #endif
            try session.setActive(true)
        } catch {
            let mapped = MicrophoneRecorderError.audioSessionFailed(underlying: error as NSError)
            lastError = mapped
            throw mapped
        }
        #endif

        amplitudes.removeAll(keepingCapacity: true)
        currentTime = 0
        currentAmplitude = 0
        pausedAccumulator = 0
        pausedAt = nil
        lastError = nil
        summaryPublishCounter = 0

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        storage = AmplitudeTapStorage(bandCount: bandCount, sampleRate: Float(format.sampleRate))
        bands = [Float](repeating: 0, count: bandCount)
        bandEnvelopes = Array(repeating: AmplitudeEnvelope(), count: bandCount)
        summary = WaveformSummary(
            amplitudes: [],
            duration: 0,
            sampleRate: format.sampleRate,
            channelCount: Int(format.channelCount)
        )

        if let outputURL {
            do {
                outputFile = try AVAudioFile(forWriting: outputURL, settings: format.settings)
                recordedFileURL = outputURL
            } catch {
                let mapped = MicrophoneRecorderError.fileCreationFailed(underlying: error as NSError)
                lastError = mapped
                throw mapped
            }
        }

        inputNode.installTap(
            onBus: 0, bufferSize: 1024, format: format,
            block: Self.makeTap(storage: storage, file: outputFile)
        )

        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            outputFile = nil
            recordedFileURL = nil
            let mapped = MicrophoneRecorderError.engineStartFailed(underlying: error as NSError)
            lastError = mapped
            throw mapped
        }

        wallStartedAt = Date.timeIntervalSinceReferenceDate
        isRecording = true
        isPaused = false
        startTickTimers()
        installSystemObservers()
    }

    public func pause() {
        guard isRecording, !isPaused else { return }
        engine.pause()
        pausedAt = Date.timeIntervalSinceReferenceDate
        isPaused = true
    }

    public func resume() {
        guard isRecording, isPaused else { return }
        if let pausedAt {
            pausedAccumulator += Date.timeIntervalSinceReferenceDate - pausedAt
        }
        pausedAt = nil
        do {
            try engine.start()
            isPaused = false
        } catch {
            lastError = .engineStartFailed(underlying: error as NSError)
        }
    }

    public func stop() {
        guard isRecording else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        stopTickTimers()
        isRecording = false
        isPaused = false
        removeSystemObservers()

        outputFile = nil
        summary = WaveformSummary(
            amplitudes: amplitudes,
            duration: currentTime,
            sampleRate: summary.sampleRate,
            channelCount: summary.channelCount
        )

        #if os(iOS) || os(tvOS) || os(visionOS) || os(watchOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        #endif
    }

    // MARK: - System event observers

    private func installSystemObservers() {
        #if os(iOS) || os(tvOS) || os(visionOS) || os(watchOS)
        // Tokens are appended, so guard against a second install leaking the first pair.
        guard teardown.observers.isEmpty else { return }
        let center = NotificationCenter.default
        teardown.observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            // Pull the Sendable primitives out here, on the notification's own thread:
            // `userInfo` is `[AnyHashable: Any]?`, which cannot cross into the main actor
            // under the Swift 6 language mode.
            let rawType    = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleInterruption(rawType: rawType, rawOptions: rawOptions)
            }
        })
        teardown.observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let rawReason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleRouteChange(rawReason: rawReason)
            }
        })
        #endif
    }

    private func removeSystemObservers() {
        teardown.removeObservers()
    }

    #if os(iOS) || os(tvOS) || os(visionOS) || os(watchOS)
    private func handleInterruption(rawType: UInt?, rawOptions: UInt?) {
        guard isRecording,
              let rawType,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        switch type {
        case .began:
            // The system has already paused our engine. Sync state so the UI reflects that.
            if !isPaused {
                pausedAt = Date.timeIntervalSinceReferenceDate
                isPaused = true
            }
            onInterruption?(.began)
        case .ended:
            let opts = AVAudioSession.InterruptionOptions(rawValue: rawOptions ?? 0)
            let shouldResume = opts.contains(.shouldResume)
            onInterruption?(.ended(shouldResume: shouldResume))
            if shouldResume, autoResumeAfterInterruption, isPaused {
                resume()
            }
        @unknown default:
            break
        }
    }

    private func handleRouteChange(rawReason: UInt?) {
        guard isRecording,
              let rawReason,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }
        let mapped: MicrophoneInterruption.RouteChangeReason
        switch reason {
        case .oldDeviceUnavailable: mapped = .oldDeviceUnavailable
        case .newDeviceAvailable:   mapped = .newDeviceAvailable
        default:                    mapped = .other
        }
        onInterruption?(.audioRouteChanged(reason: mapped))
    }
    #else
    private func handleInterruption(rawType: UInt?, rawOptions: UInt?) {}
    private func handleRouteChange(rawReason: UInt?) {}
    #endif

    /// Drop the in-progress (or just-finished) capture, including any file written via `outputURL`.
    /// Safe to call whether or not a recording is active.
    public func reset() {
        let url = recordedFileURL
        if isRecording { stop() }
        amplitudes.removeAll()
        currentTime = 0
        currentAmplitude = 0
        bands = [Float](repeating: 0, count: bandCount)
        summary = WaveformSummary(amplitudes: [], duration: 0, sampleRate: summary.sampleRate, channelCount: summary.channelCount)
        lastError = nil
        recordedFileURL = nil
        if let url { try? FileManager.default.removeItem(at: url) }
    }

    private func startTickTimers() {
        stopTickTimers()
        let tickInterval = Duration.seconds(pollInterval)
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: tickInterval)
                guard !Task.isCancelled, let self else { return }
                self.tick()
            }
        }
        let binSleep = Duration.seconds(binInterval)
        binTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: binSleep)
                guard !Task.isCancelled, let self else { return }
                self.appendBin()
            }
        }
    }

    private func stopTickTimers() {
        tickTask?.cancel()
        tickTask = nil
        binTask?.cancel()
        binTask = nil
    }

    private func tick() {
        let (rawAmp, rawBands) = storage.snapshot()
        currentAmplitude = amplitudeEnvelope.step(target: rawAmp, dt: Float(pollInterval))
        let n = min(rawBands.count, bands.count, bandEnvelopes.count)
        for i in 0..<n {
            bands[i] = bandEnvelopes[i].step(target: rawBands[i], dt: Float(pollInterval))
        }
        if !isPaused {
            let now = Date.timeIntervalSinceReferenceDate
            currentTime = now - wallStartedAt - pausedAccumulator
            if let cap = maximumDuration, currentTime >= cap {
                currentTime = cap
                stop()
            }
        }
    }

    private func appendBin() {
        guard isRecording, !isPaused else { return }
        amplitudes.append(currentAmplitude)

        var didCompact = false
        if amplitudes.count > maxBins {
            amplitudes = Self.halveByAveraging(amplitudes)
            didCompact = true
        }

        summaryPublishCounter += 1
        if didCompact || summaryPublishCounter >= summaryPublishEveryNBins {
            summaryPublishCounter = 0
            summary = WaveformSummary(
                amplitudes: amplitudes,
                duration: currentTime,
                sampleRate: summary.sampleRate,
                channelCount: summary.channelCount
            )
        }
    }

    /// Compact a bin array to half its length by averaging adjacent pairs. Used during long
    /// recordings to keep memory bounded; older bins lose temporal resolution while newer bins
    /// continue at full resolution until the next compaction cycle.
    nonisolated static func halveByAveraging(_ input: [Float]) -> [Float] {
        guard input.count >= 2 else { return input }
        let pairCount = input.count / 2
        var out: [Float] = []
        out.reserveCapacity(pairCount + (input.count.isMultiple(of: 2) ? 0 : 1))
        for i in 0..<pairCount {
            out.append((input[2 * i] + input[2 * i + 1]) * 0.5)
        }
        if !input.count.isMultiple(of: 2) { out.append(input[input.count - 1]) }
        return out
    }

    // Called from AVAudioEngine's internal render thread — must be allocation-free.
    // bandScratch is pre-allocated in AmplitudeTapStorage.init and never touched from
    // the main thread, so no lock is needed for it here.
    nonisolated private static func processBuffer(
        _ buffer: AVAudioPCMBuffer,
        storage: AmplitudeTapStorage,
        file: AVAudioFile?
    ) {
        guard let channelData = buffer.floatChannelData else { return }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return }
        let ch0 = channelData[0]

        var rms: Float = 0
        vDSP_rmsqv(ch0, 1, &rms, vDSP_Length(frameLength))
        storage.analyzer.push(samples: ch0, count: frameLength)
        // Write into pre-allocated scratch — zero heap allocation on the render thread.
        storage.analyzer.computeBands(out: &storage.bandScratch)
        storage.writeFromAudioThread(amplitude: min(1, max(0, rms)))

        if let file {
            try? file.write(from: buffer)
        }
    }

    /// The tap block, built outside the main actor.  AVAudioEngine calls it on the audio render
    /// thread, and `AVAudioNodeTapBlock` is not `@Sendable`: a closure written inside this
    /// main-actor class would inherit main-actor isolation, and Swift 6 traps the first time the
    /// render thread calls it.
    nonisolated private static func makeTap(
        storage: AmplitudeTapStorage,
        file: AVAudioFile?
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in processBuffer(buffer, storage: storage, file: file) }
    }

    deinit {
        // Only `Task`s here — they are Sendable, so a nonisolated deinit may cancel them.
        // Observer removal and engine shutdown belong to `teardown`, which this releases
        // on the way out.
        tickTask?.cancel()
        binTask?.cancel()
    }

    private static func requestPermission() async -> Bool {
        #if os(iOS) || os(tvOS) || os(visionOS) || os(watchOS)
        if #available(iOS 17, tvOS 17, visionOS 1, watchOS 10, *) {
            return await AVAudioApplication.requestRecordPermission()
        } else {
            #if os(tvOS)
            // Unreachable: the package's tvOS floor is 17.  The pre-17 API never existed on tvOS.
            return false
            #else
            return await withCheckedContinuation { cont in
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    cont.resume(returning: granted)
                }
            }
            #endif
        }
        #elseif os(macOS)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
        #else
        return false
        #endif
    }
}

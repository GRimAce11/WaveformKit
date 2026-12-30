// MediaToolbox (and with it `MTAudioProcessingTap`) does not exist on watchOS, so this tap is
// unavailable there.  `AmplitudeTapStorage`, which the engine player and the recorder share,
// lives in its own file for that reason.
#if canImport(MediaToolbox)
import Foundation
import AVFoundation
import MediaToolbox
import Accelerate
import Observation
import os

@Observable
@MainActor
public final class AVPlayerAmplitudeTap: AmplitudeTap {
    public private(set) var currentAmplitude: Float = 0
    public private(set) var bands: [Float]

    @ObservationIgnored private let storage: AmplitudeTapStorage
    @ObservationIgnored private var tap: MTAudioProcessingTap?
    @ObservationIgnored private weak var item: AVPlayerItem?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var amplitudeEnvelope = AmplitudeEnvelope()
    @ObservationIgnored private var bandEnvelopes: [AmplitudeEnvelope]
    @ObservationIgnored private let pollInterval: TimeInterval

    public init(player: AVPlayer, bandCount: Int = 32, pollRate: Double = 30) {
        let bandCount = max(0, bandCount)   // 0 turns the spectrum off; negative would trap
        self.pollInterval = 1.0 / max(1, pollRate)
        self.storage = AmplitudeTapStorage(bandCount: bandCount, sampleRate: 44100)
        self.bands = [Float](repeating: 0, count: bandCount)
        self.bandEnvelopes = Array(repeating: AmplitudeEnvelope(), count: bandCount)
        startPolling()
        Task { [weak self] in
            await self?.attach(to: player)
        }
    }

    private func attach(to player: AVPlayer) async {
        guard let item = player.currentItem else { return }
        let asset = item.asset
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            return
        }
        guard let track = tracks.first else { return }

        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(storage).toOpaque(),
            init: amplitudeTapInit,
            finalize: amplitudeTapFinalize,
            prepare: amplitudeTapPrepare,
            unprepare: amplitudeTapUnprepare,
            process: amplitudeTapProcess
        )

        // Swift's importer toggles MTAudioProcessingTapCreate's out-parameter between
        // `UnsafeMutablePointer<MTAudioProcessingTap?>` (Xcode 26+/Swift 6.2+) and
        // `UnsafeMutablePointer<Unmanaged<MTAudioProcessingTap>?>` (earlier toolchains) depending
        // on SDK header annotations. We compile against whichever the local toolchain expects.
        let createdTap: MTAudioProcessingTap?
        let status: OSStatus
        #if compiler(>=6.2)
        var tapOut: MTAudioProcessingTap?
        status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tapOut
        )
        createdTap = (status == noErr) ? tapOut : nil
        #else
        var tapOut: Unmanaged<MTAudioProcessingTap>?
        status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &tapOut
        )
        createdTap = (status == noErr) ? tapOut?.takeRetainedValue() : nil
        #endif

        guard let createdTap else {
            Unmanaged.passUnretained(storage).release()
            return
        }
        self.tap = createdTap
        self.item = item

        let inputParams = AVMutableAudioMixInputParameters(track: track)
        inputParams.audioTapProcessor = createdTap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [inputParams]
        item.audioMix = mix
    }

    private func startPolling() {
        pollTask?.cancel()
        let interval = Duration.seconds(pollInterval)
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        let (rawAmp, rawBands) = storage.snapshot()
        currentAmplitude = amplitudeEnvelope.step(target: rawAmp, dt: Float(pollInterval))
        let n = min(rawBands.count, bands.count, bandEnvelopes.count)
        for i in 0..<n {
            bands[i] = bandEnvelopes[i].step(target: rawBands[i], dt: Float(pollInterval))
        }
    }

    deinit {
        // `Task` is Sendable, so cancelling from a nonisolated deinit is legal under Swift 6.
        pollTask?.cancel()
        Task { @MainActor [weak item] in
            item?.audioMix = nil
        }
    }
}

private let amplitudeTapInit: MTAudioProcessingTapInitCallback = { _, clientInfo, tapStorageOut in
    tapStorageOut.pointee = clientInfo
}

private let amplitudeTapFinalize: MTAudioProcessingTapFinalizeCallback = { tap in
    let storagePtr = MTAudioProcessingTapGetStorage(tap)
    Unmanaged<AmplitudeTapStorage>.fromOpaque(storagePtr).release()
}

private let amplitudeTapPrepare: MTAudioProcessingTapPrepareCallback = { tap, maxFrames, formatPtr in
    let storagePtr = MTAudioProcessingTapGetStorage(tap)
    let storage = Unmanaged<AmplitudeTapStorage>.fromOpaque(storagePtr).takeUnretainedValue()
    storage.prepare(maxFrames: Int(maxFrames), format: formatPtr.pointee)
}

private let amplitudeTapUnprepare: MTAudioProcessingTapUnprepareCallback = { tap in
    let storagePtr = MTAudioProcessingTapGetStorage(tap)
    let storage = Unmanaged<AmplitudeTapStorage>.fromOpaque(storagePtr).takeUnretainedValue()
    storage.unprepare()
}

private let amplitudeTapProcess: MTAudioProcessingTapProcessCallback = {
    tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in

    let status = MTAudioProcessingTapGetSourceAudio(
        tap, numberFrames, bufferListInOut, flagsOut, nil, numberFramesOut
    )
    guard status == noErr else { return }

    let storagePtr = MTAudioProcessingTapGetStorage(tap)
    let storage = Unmanaged<AmplitudeTapStorage>.fromOpaque(storagePtr).takeUnretainedValue()
    amplitudeTapMeasure(UnsafeMutableAudioBufferListPointer(bufferListInOut), into: storage)
}

/// Everything the process callback does once it has the source audio.  A function of its own so
/// tests can hand it buffers in any PCM format.  Runs on the audio thread.
func amplitudeTapMeasure(_ abl: UnsafeMutableAudioBufferListPointer, into storage: AmplitudeTapStorage) {
    let isFloat: Bool
    let integerBytes: Int   // bytes per integer sample; 0 for a layout the tap can't read
    if let fmt = storage.sourceFormat {
        guard (fmt.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0 else { return }   // Nothing below swaps bytes.
        isFloat = (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        integerBytes = isFloat ? 0 : bytesPerIntegerSample(fmt)
    } else {
        // No prepare callback fired yet — assume the historical default of Float32 PCM.
        isFloat = true
        integerBytes = 0
    }
    guard isFloat || integerBytes > 0 else { return }   // Unsupported layout — skip cleanly.

    var sumSquares: Float = 0
    var totalCount: Float = 0
    var firstChannelReady = false

    for buf in abl {
        guard let data = buf.mData, buf.mDataByteSize > 0 else { continue }
        // More than one when interleaved.  The FFT then gets the first channel only, as it does
        // for separate buffers: all in turn would lower every frequency.  Realtime-safe: a
        // strided copy, no allocation.
        let channels = max(1, Int(buf.mNumberChannels))

        if isFloat {
            // ── Float32 path ──────────────────────────────────────────────────────────────
            // `data` is owned by the tap's ABL for the duration of this callback; the pointer
            // is valid here without any closure wrapping.
            let sampleCount = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            guard sampleCount > 0 else { continue }
            let floatPtr = data.assumingMemoryBound(to: Float.self)

            var rms: Float = 0
            vDSP_rmsqv(floatPtr, 1, &rms, vDSP_Length(sampleCount))
            sumSquares += rms * rms * Float(sampleCount)
            totalCount += Float(sampleCount)

            if !firstChannelReady {
                storage.analyzer.push(samples: floatPtr, count: sampleCount / channels, stride: channels)
                firstChannelReady = true
            }
        } else {
            // ── Integer path ──────────────────────────────────────────────────────────────
            // Convert to Float32 in the pre-allocated conversionScratch.  All pointer
            // usage (vDSP calls, FFT push) stays inside the single exclusive borrow of
            // conversionScratch so no pointer escapes the closure.  This eliminates the
            // original bug where `floatPtr` was extracted from withUnsafeBufferPointer and
            // used after the closure's exclusive borrow had ended (undefined behaviour).
            let sampleCount = Int(buf.mDataByteSize) / integerBytes
            guard sampleCount > 0, sampleCount <= storage.conversionScratch.count else { continue }

            var rms: Float = 0
            let shouldPush = !firstChannelReady   // capture by value before the closure

            storage.conversionScratch.withUnsafeMutableBufferPointer { scratch in
                guard let base = scratch.baseAddress else { return }
                // Integer → Float32 in [-1, 1]: convert then scale.  Realtime-safe at every width:
                // vDSP writes straight into the scratch, so there is no heap allocation.
                var scale: Float
                switch integerBytes {
                case 2:
                    vDSP_vflt16(data.assumingMemoryBound(to: Int16.self), 1, base, 1, vDSP_Length(sampleCount))
                    scale = 1.0 / 32_768.0
                case 3:
                    vDSP_vflt24(data.assumingMemoryBound(to: vDSP_int24.self), 1, base, 1, vDSP_Length(sampleCount))
                    scale = 1.0 / 8_388_608.0
                default:
                    vDSP_vflt32(data.assumingMemoryBound(to: Int32.self), 1, base, 1, vDSP_Length(sampleCount))
                    scale = 1.0 / 2_147_483_648.0
                }
                vDSP_vsmul(base, 1, &scale, base, 1, vDSP_Length(sampleCount))
                // RMS and FFT push happen inside the closure — pointer stays valid.
                vDSP_rmsqv(base, 1, &rms, vDSP_Length(sampleCount))
                if shouldPush {
                    storage.analyzer.push(samples: base, count: sampleCount / channels, stride: channels)
                }
            }
            sumSquares += rms * rms * Float(sampleCount)
            totalCount += Float(sampleCount)
            if shouldPush { firstChannelReady = true }
        }
    }

    // ── FFT + publish ─────────────────────────────────────────────────────────────────────
    // computeBands writes into storage.bandScratch (pre-allocated in AmplitudeTapStorage.init).
    // writeFromAudioThread then copies bandScratch → bands under os_unfair_lock.
    // Zero heap allocations in this entire callback.
    let amplitude = totalCount > 0 ? sqrt(sumSquares / totalCount) : 0
    storage.analyzer.computeBands(out: &storage.bandScratch)
    storage.writeFromAudioThread(amplitude: min(1, max(0, amplitude)))
}

/// Size of one sample in the integer layouts the tap converts, or 0 for any other.  24-bit samples
/// count only when packed: vDSP reads them back to back, without the padding of a 32-bit slot.
private func bytesPerIntegerSample(_ format: AudioStreamBasicDescription) -> Int {
    guard (format.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 else { return 0 }
    switch format.mBitsPerChannel {
    case 16: return 2
    case 24: return (format.mFormatFlags & kAudioFormatFlagIsPacked) != 0 ? 3 : 0
    case 32: return 4
    default: return 0
    }
}

#endif

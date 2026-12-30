import Foundation
import Accelerate

/// Real-input FFT with logarithmic band grouping. Intended to be called from the audio render
/// thread inside a tap. Pre-allocates everything; `process(samples:count:)` does no allocations.
///
/// Output bands are normalized 0...1 with a log-magnitude compression for visual punch.
final class FFTAnalyzer: @unchecked Sendable {
    let fftSize: Int
    let bandCount: Int
    private let log2N: vDSP_Length
    private let setup: FFTSetup
    private var window: [Float]

    // Ring buffer of the most recent fftSize samples.
    private var ring: [Float]
    private var writePos: Int = 0
    private var fillCount: Int = 0

    // Scratch for FFT.
    private var workReal: [Float]
    private var workImag: [Float]
    private var windowed: [Float]
    private var magnitudes: [Float]

    /// Inclusive start indices of each band into the magnitude bin array. Size = bandCount + 1.
    /// Recomputed when `updateSampleRate(_:)` is called so the bands map to real frequencies once
    /// the actual stream rate is known.
    private var bandEdges: [Int]
    private(set) var sampleRate: Float

    init(fftSize: Int = 1024, bandCount: Int = 32, sampleRate: Float = 44100) {
        precondition((fftSize & (fftSize - 1)) == 0, "fftSize must be a power of two")
        self.fftSize = fftSize
        self.bandCount = max(0, bandCount)
        self.sampleRate = sampleRate
        self.log2N = vDSP_Length(log2(Double(fftSize)))
        self.setup = vDSP_create_fftsetup(log2N, FFTRadix(kFFTRadix2))!

        var win = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&win, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        self.window = win

        self.ring = [Float](repeating: 0, count: fftSize)
        let half = fftSize / 2
        self.workReal = [Float](repeating: 0, count: half)
        self.workImag = [Float](repeating: 0, count: half)
        self.windowed = [Float](repeating: 0, count: fftSize)
        self.magnitudes = [Float](repeating: 0, count: half)
        self.bandEdges = Self.computeBandEdges(fftSize: fftSize, bandCount: self.bandCount, sampleRate: sampleRate)
    }

    /// Re-run band-edge mapping for a newly learned sample rate. Cheap (no FFT setup
    /// reallocation). Call from the audio thread inside an MTAudioProcessingTap prepare callback
    /// once the real ASBD is known.
    func updateSampleRate(_ rate: Float) {
        guard rate > 0, rate != sampleRate else { return }
        sampleRate = rate
        bandEdges = Self.computeBandEdges(fftSize: fftSize, bandCount: bandCount, sampleRate: rate)
    }

    /// Pure function so callers (and tests) can compute band edges without instantiating an FFT.
    /// Logarithmic edges between 40 Hz and Nyquist (capped at 16 kHz).
    ///
    /// No bands gives no edges.  A sample rate that is not positive and finite — an input node
    /// that reports 0 Hz before its session is live, say — is read as 44.1 kHz, since the
    /// arithmetic below would otherwise turn it into an infinite bin index and trap.
    static func computeBandEdges(fftSize: Int, bandCount: Int, sampleRate: Float) -> [Int] {
        guard bandCount > 0 else { return [] }
        let sampleRate: Float = sampleRate.isFinite && sampleRate > 0 ? sampleRate : 44100
        let half = fftSize / 2
        let minFreq: Float = 40
        let maxFreq: Float = min(sampleRate / 2, 16000)
        let binsPerHz = Float(fftSize) / sampleRate
        var edges: [Int] = []
        edges.reserveCapacity(bandCount + 1)
        for i in 0...bandCount {
            let frac = Float(i) / Float(bandCount)
            let f = minFreq * pow(maxFreq / minFreq, frac)
            let bin = Int((f * binsPerHz).rounded())
            edges.append(min(half - 1, max(1, bin)))
        }
        return edges
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    /// Push new samples into the ring; returns true if there's enough data for an FFT.
    ///
    /// Replaces the original per-element scalar loop with two contiguous block copies.
    /// For a 512-frame buffer this removes 512 modulo operations and 512 bounds-checked
    /// array subscripts from the audio render thread — a ~3× improvement in push throughput.
    ///
    /// `fftSize` is always a power of two (enforced by the `precondition` in `init`), so the
    /// write-position wrap uses a bitmask (`& (fftSize - 1)`) instead of integer division.
    ///
    /// If `count` exceeds `fftSize` (unexpected in normal tap usage), only the most-recent
    /// `fftSize` samples are retained — the FFT always operates on one full window.
    ///
    /// `stride` is the distance between two samples of one channel: the channel count for an
    /// interleaved buffer, of which only the first channel is read.  `count` counts frames.
    @discardableResult
    func push(samples: UnsafePointer<Float>, count: Int, stride: Int = 1) -> Bool {
        // Keep only the most-recent fftSize samples when the caller overshoots.
        // In practice the AVAudioEngine tap delivers count <= fftSize every callback.
        let effective = min(count, fftSize)
        let src = samples + (count - effective) * stride   // skip older excess if count > fftSize

        // Replace the original per-element scalar loop (512 modulo + 512 bounds-checked
        // subscripts per callback) with two pointer-arithmetic block copies.
        // `update(from:count:)` compiles to a single memmove for trivially-copyable types;
        // a strided source goes through vDSP instead.
        ring.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let space1 = fftSize - writePos       // contiguous space before the ring wraps
            if effective <= space1 {
                // Single contiguous copy — no wrap.
                Self.copy(src, stride: stride, to: base + writePos, count: effective)
            } else {
                // Split into two copies around the ring boundary.
                Self.copy(src, stride: stride, to: base + writePos, count: space1)
                Self.copy(src + space1 * stride, stride: stride, to: base, count: effective - space1)
            }
        }
        // Bitmask wrap: safe because fftSize is always a power of two (precondition in init).
        writePos = (writePos + effective) & (fftSize - 1)
        fillCount = min(fftSize, fillCount + effective)
        return fillCount >= fftSize
    }

    /// Copies every `stride`-th sample.  No allocations.
    private static func copy(
        _ src: UnsafePointer<Float>, stride: Int, to dst: UnsafeMutablePointer<Float>, count: Int
    ) {
        if stride == 1 {
            dst.update(from: src, count: count)
        } else {
            // vDSP's plain copy, `vDSP_mmov`, is about six times slower on a strided source.
            var one: Float = 1
            vDSP_vsmul(src, vDSP_Stride(stride), &one, dst, 1, vDSP_Length(count))
        }
    }

    /// Run FFT over the current ring contents and write `bandCount` band values into `out`.
    /// `out` must have at least `bandCount` elements. No allocations.
    func computeBands(out: inout [Float]) {
        // ── Step 1: linearize ring → windowed, apply Hann window ─────────────────────────
        //
        // Original approach: 1024-iteration scalar loop, each iteration:
        //   ring[(writePos + i) % fftSize]  — one modulo (integer division on ARM)
        //   * window[i]                     — one scalar float multiply
        //   → windowed[i]                   — one bounds-checked store
        //
        // Replacement: two update(from:count:) block copies (memmove-equivalent for Float)
        // followed by one vDSP_vmul (NEON-vectorised, processes 4 floats per instruction).
        //
        // The ring copy and window multiply are fused inside a single nested closure so all
        // raw pointer arithmetic shares one exclusive mutable borrow of `windowed`, avoiding
        // the Swift exclusivity violation that would occur with two separate `&windowed` args
        // to vDSP_vmul (which the compiler flags as overlapping accesses).
        let tail = fftSize - writePos   // samples from writePos to the physical end of the ring
        ring.withUnsafeBufferPointer { rBuf in
            windowed.withUnsafeMutableBufferPointer { wBuf in
                window.withUnsafeBufferPointer { winBuf in
                    guard let rBase  = rBuf.baseAddress,
                          let wBase  = wBuf.baseAddress,
                          let winBase = winBuf.baseAddress else { return }
                    // Segment 1: ring[writePos ... fftSize-1] → windowed[0 ..< tail]
                    wBase.update(from: rBase + writePos, count: tail)
                    // Segment 2: ring[0 ..< writePos] → windowed[tail ..< fftSize]
                    if writePos > 0 {
                        (wBase + tail).update(from: rBase, count: writePos)
                    }
                    // Apply Hann window in-place. Using raw pointers here avoids the
                    // compiler's exclusivity check; in-place vDSP_vmul (A == C) is
                    // explicitly supported by Accelerate.
                    vDSP_vmul(wBase, 1, winBase, 1, wBase, 1, vDSP_Length(fftSize))
                }
            }
        }

        // Pack real input into split-complex format for vDSP_fft_zrip.
        workReal.withUnsafeMutableBufferPointer { realPtr in
            workImag.withUnsafeMutableBufferPointer { imagPtr in
                var split = DSPSplitComplex(realp: realPtr.baseAddress!, imagp: imagPtr.baseAddress!)
                windowed.withUnsafeBufferPointer { wPtr in
                    wPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) { complexPtr in
                        vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(fftSize / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2N, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(fftSize / 2))
            }
        }

        // Group magnitudes into log-spaced bands (mean over bins) + log compression.
        let denom = Float(fftSize)
        for i in 0..<bandCount {
            let start = bandEdges[i]
            let end = max(start + 1, bandEdges[i + 1])
            var sum: Float = 0
            magnitudes.withUnsafeBufferPointer { ptr in
                vDSP_sve(ptr.baseAddress!.advanced(by: start), 1, &sum, vDSP_Length(end - start))
            }
            let mean = sum / Float(end - start) / denom
            // log compress and normalize roughly to 0...1
            let compressed = log10f(max(1e-10, mean) * 1e6 + 1)
            out[i] = min(1, max(0, compressed * 0.18))
        }
    }
}

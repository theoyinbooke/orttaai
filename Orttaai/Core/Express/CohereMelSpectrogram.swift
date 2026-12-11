// CohereMelSpectrogram.swift
// Orttaai

import Accelerate
import Foundation

/// Vectorized Accelerate (`vDSP` FFT + `vDSP_mmul` + `vForce`) log-mel front-end
/// matching Hugging Face `CohereAsrFeatureExtractor` (`16 kHz`, `n_fft = 512`,
/// `win_length = 400`, `hop_length = 160`, `128` Slaney mel bins, `preemphasis = 0.97`).
/// Runs in ~0.4 ms on Apple Silicon for a typical dictation.
nonisolated final class CohereMelSpectrogram: @unchecked Sendable {
    static let sampleRate = 16_000
    static let nFFT = 512
    static let halfFFT = 256
    static let nFreqBins = 257
    static let winLength = 400
    static let hopLength = 160
    static let nMels = 128
    static let preemphasis: Float = 0.97
    static let logZeroGuard: Float = pow(2.0, -24.0)
    static let normEps: Float = 1e-5

    private let melFilters: [Float]  // [128 * 257] row-major
    private let window: [Float]      // [512] centered periodic=false Hann(400)
    private let fftSetup: FFTSetup

    init(melFiltersURL: URL) throws {
        let data = try Data(contentsOf: melFiltersURL)
        let expectedBytes = Self.nMels * Self.nFreqBins * MemoryLayout<Float>.stride
        guard data.count == expectedBytes else {
            throw NSError(
                domain: "Orttaai.CohereMelSpectrogram",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Unexpected mel filterbank size: \(data.count) bytes (expected \(expectedBytes))."]
            )
        }
        var filters = [Float](repeating: 0, count: Self.nMels * Self.nFreqBins)
        _ = filters.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        self.melFilters = filters

        // Centered periodic=false Hann window of length 400 inside 512.
        var win = [Float](repeating: 0, count: Self.nFFT)
        let padLeft = (Self.nFFT - Self.winLength) / 2
        let denom = Float(Self.winLength - 1)
        for i in 0..<Self.winLength {
            win[padLeft + i] = 0.5 * (1.0 - cos(2.0 * .pi * Float(i) / denom))
        }
        self.window = win
        guard let setup = vDSP_create_fftsetup(vDSP_Length(9), FFTRadix(kFFTRadix2)) else {
            throw NSError(
                domain: "Orttaai.CohereMelSpectrogram",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize 512-point vDSP FFT setup."]
            )
        }
        self.fftSetup = setup
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    /// Computes per-feature normalized log-mel features into `dst` (shape `[T_mel, 128]`
    /// row-major). Caller zero-pads beyond the returned `validFrames`.
    func compute(samples: [Float], maxFrames: Int, into dst: UnsafeMutablePointer<Float>) -> Int {
        let n = samples.count
        guard n > 0, maxFrames > 0 else { return 0 }
        let validFrames = min(maxFrames, max(1, n / Self.hopLength))

        // 1. Preemphasis into zero-padded buffer [256 zeros | n samples | 256 zeros].
        let paddedLen = n + Self.nFFT
        var padded = [Float](repeating: 0, count: paddedLen)
        let offset = Self.halfFFT
        padded[offset] = samples[0]
        if n > 1 {
            var negPre = -Self.preemphasis
            samples.withUnsafeBufferPointer { src in
                padded.withUnsafeMutableBufferPointer { dstBuf in
                    vDSP_vsma(
                        src.baseAddress!, 1,
                        &negPre,
                        src.baseAddress! + 1, 1,
                        dstBuf.baseAddress! + offset + 1, 1,
                        vDSP_Length(n - 1)
                    )
                }
            }
        }

        // 2. Framed windowed STFT power spectrum -> power [257, validFrames] row-major.
        var power = [Float](repeating: 0, count: Self.nFreqBins * validFrames)
        var frameBuf = [Float](repeating: 0, count: Self.nFFT)
        var realp = [Float](repeating: 0, count: Self.halfFFT)
        var imagp = [Float](repeating: 0, count: Self.halfFFT)

        padded.withUnsafeBufferPointer { padPtr in
            window.withUnsafeBufferPointer { winPtr in
                frameBuf.withUnsafeMutableBufferPointer { frmPtr in
                    realp.withUnsafeMutableBufferPointer { rPtr in
                        imagp.withUnsafeMutableBufferPointer { iPtr in
                            power.withUnsafeMutableBufferPointer { pwrPtr in
                                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                                let pBase = pwrPtr.baseAddress!
                                let fBase = frmPtr.baseAddress!
                                let wBase = winPtr.baseAddress!
                                let padBase = padPtr.baseAddress!

                                for t in 0..<validFrames {
                                    let start = t * Self.hopLength
                                    vDSP_vmul(padBase + start, 1, wBase, 1, fBase, 1, vDSP_Length(Self.nFFT))
                                    fBase.withMemoryRebound(to: DSPComplex.self, capacity: Self.halfFFT) { cPtr in
                                        vDSP_ctoz(cPtr, 2, &split, 1, vDSP_Length(Self.halfFFT))
                                    }
                                    // vDSP forward real FFT scales by 2.0 -> power = (re^2 + im^2) * 0.25.
                                    vDSP_fft_zrip(fftSetup, &split, 1, vDSP_Length(9), FFTDirection(FFT_FORWARD))

                                    let dc = rPtr[0] * 0.5
                                    let nyq = iPtr[0] * 0.5
                                    pBase[t] = dc * dc
                                    pBase[Self.halfFFT * validFrames + t] = nyq * nyq

                                    for k in 1..<Self.halfFFT {
                                        let re = rPtr[k]
                                        let im = iPtr[k]
                                        pBase[k * validFrames + t] = (re * re + im * im) * 0.25
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // 3. Mel filterbank matrix multiply: mel[128, T] = filters[128, 257] @ power[257, T].
        var mel = [Float](repeating: 0, count: Self.nMels * validFrames)
        melFilters.withUnsafeBufferPointer { fPtr in
            power.withUnsafeBufferPointer { pPtr in
                mel.withUnsafeMutableBufferPointer { mPtr in
                    vDSP_mmul(
                        fPtr.baseAddress!, 1,
                        pPtr.baseAddress!, 1,
                        mPtr.baseAddress!, 1,
                        vDSP_Length(Self.nMels),
                        vDSP_Length(validFrames),
                        vDSP_Length(Self.nFreqBins)
                    )
                }
            }
        }

        // 4. log(mel + 2^-24) vectorized.
        let total = Self.nMels * validFrames
        var guardVal = Self.logZeroGuard
        var count32 = Int32(total)
        mel.withUnsafeMutableBufferPointer { mPtr in
            vDSP_vsadd(mPtr.baseAddress!, 1, &guardVal, mPtr.baseAddress!, 1, vDSP_Length(total))
            vvlogf(mPtr.baseAddress!, mPtr.baseAddress!, &count32)
        }

        // 5. Per-feature zero-mean, Bessel-corrected unit-variance normalization + transpose to [T, 128].
        let invN = 1.0 / Float(validFrames)
        let invNm1 = validFrames > 1 ? 1.0 / Float(validFrames - 1) : 1.0
        mel.withUnsafeBufferPointer { mPtr in
            let base = mPtr.baseAddress!
            for m in 0..<Self.nMels {
                let row = base + m * validFrames
                var sum: Float = 0
                vDSP_sve(row, 1, &sum, vDSP_Length(validFrames))
                let mean = sum * invN
                var varSum: Float = 0
                for t in 0..<validFrames {
                    let d = row[t] - mean
                    varSum += d * d
                }
                let invStd = 1.0 / (sqrt(varSum * invNm1) + Self.normEps)
                for t in 0..<validFrames {
                    dst[t * Self.nMels + m] = (row[t] - mean) * invStd
                }
            }
        }
        return validFrames
    }
}

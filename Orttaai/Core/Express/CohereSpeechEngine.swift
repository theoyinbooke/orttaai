// CohereSpeechEngine.swift
// Orttaai

import Accelerate
@preconcurrency import CoreML
import ExpressAudio
import Foundation

/// Native Core ML engine for Cohere Transcribe 2.0 Nano (`Express Core`):
/// - Vectorized `CohereMelSpectrogram` (`vDSP` + `vDSP_mmul`, ~0.4 ms)
/// - Weight-shared bucketed ANE encoder (`8s` / `16s` / `35s`) with precomputed
///   cross-attention K/V and built-in 80 ms CTC + 10 ms word-boundary heads
/// - Weight-shared stateful `MLState` decoder (1-shot 6-token prompt prefill +
///   on-device greedy argmax, zero KV copies across Core ML)
/// - Built-in `CohereCTCAligner` producing `[TokenTiming]` for Word Boost & Sound Anchors
///
/// Serialized by `ExpressTranscriber`'s actor isolation; not internally thread-safe.
@available(macOS 15, *)
nonisolated final class CohereSpeechEngine: @unchecked Sendable {
    static let manifestFileName = "cohere_manifest.json"
    static let encoderBundleName = "CohereEncoder_int8.mlmodelc"
    static let decoderBundleName = "CohereDecoder_int8.mlmodelc"

    struct Manifest: Decodable {
        struct BucketSpec: Decodable {
            let name: String
            let t_mel: Int
            let t_enc: Int
        }
        let decoder_start_id: Int
        let startofcontext_id: Int
        let startoftranscript_id: Int
        let pnc_id: Int
        let verbatim_id: Int
        let clean_id: Int
        let unklang_id: Int
        let eos_id: Int
        let languages: [String: Int]
        let buckets: [BucketSpec]
        let max_dec_len: Int
        let max_enc_len: Int
    }

    private struct BucketRuntime {
        let name: String
        let tMel: Int
        let tEnc: Int
        let encoder: MLModel
        let prefill: MLModel
        let decode: MLModel
        let state: MLState
        let melBuffer: MLMultiArray
        let melLenBuffer: MLMultiArray
        let promptBuffer: MLMultiArray
        let inputIDBuffer: MLMultiArray
        let posIDBuffer: MLMultiArray
    }

    private let manifest: Manifest
    private let mel: CohereMelSpectrogram
    private let aligner: CohereCTCAligner
    private let vocab: [String]
    /// All three buckets (`8s`, `16s`, `35s`) are loaded concurrently at model
    /// init and kept resident so dictations of any length never stall on Core ML
    /// / ANE bucket compilation or reload.
    private let buckets: [BucketRuntime]

    static func isCohereFolder(_ folder: URL, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: folder.appendingPathComponent(manifestFileName).path)
    }

    init(
        modelDir: URL,
        computeUnits: MLComputeUnits = .cpuAndNeuralEngine
    ) throws {
        let manifestData = try Data(contentsOf: modelDir.appendingPathComponent(Self.manifestFileName))
        self.manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)

        self.mel = try CohereMelSpectrogram(
            melFiltersURL: modelDir.appendingPathComponent("mel_filters_128x257_f32.bin")
        )
        self.aligner = try CohereCTCAligner(
            alignmentVocabURL: modelDir.appendingPathComponent("alignment_vocab.json")
        )

        let vocabData = try Data(contentsOf: modelDir.appendingPathComponent("vocab.json"))
        let vocabDict = try JSONDecoder().decode([String: String].self, from: vocabData)
        var vocabArr = [String](repeating: "", count: vocabDict.count)
        for (key, value) in vocabDict {
            if let index = Int(key), index >= 0, index < vocabArr.count {
                vocabArr[index] = value
            }
        }
        self.vocab = vocabArr

        let encoderURL = modelDir.appendingPathComponent(Self.encoderBundleName)
        let decoderURL = modelDir.appendingPathComponent(Self.decoderBundleName)
        let specs = manifest.buckets
        guard !specs.isEmpty else {
            throw ASRError.processingFailed("Cohere manifest declares no buckets.")
        }

        // Load all bucket functions concurrently so cold ANE compilation runs in
        // parallel during model load rather than stalling any dictation.
        let lock = NSLock()
        var loaded = [BucketRuntime?](repeating: nil, count: specs.count)
        var firstError: Error?
        DispatchQueue.concurrentPerform(iterations: specs.count) { index in
            do {
                let runtime = try Self.loadBucket(
                    spec: specs[index],
                    encoderURL: encoderURL,
                    decoderURL: decoderURL,
                    computeUnits: computeUnits
                )
                lock.lock()
                loaded[index] = runtime
                lock.unlock()
            } catch {
                lock.lock()
                if firstError == nil { firstError = error }
                lock.unlock()
            }
        }
        if let firstError { throw firstError }
        self.buckets = loaded.compactMap { $0 }
    }

    /// Runs one minimal pass through every bucket's encoder and prefill graph so
    /// even the first medium (`16s`) or long (`35s`) dictation avoids ANE first-
    /// prediction latency.
    func warmUp() {
        let silent = [Float](repeating: 0, count: 1_600)
        for bucket in buckets {
            _ = try? transcribeChunk(
                silent,
                bucket: bucket,
                language: "en",
                cleanMode: true,
                alignWords: false
            )
        }
    }

    private static func loadBucket(
        spec: Manifest.BucketSpec,
        encoderURL: URL,
        decoderURL: URL,
        computeUnits: MLComputeUnits
    ) throws -> BucketRuntime {
        let encCfg = MLModelConfiguration()
        encCfg.computeUnits = computeUnits
        encCfg.functionName = "encode_\(spec.name)"
        let encModel = try MLModel(contentsOf: encoderURL, configuration: encCfg)

        let preCfg = MLModelConfiguration()
        preCfg.computeUnits = computeUnits
        preCfg.functionName = "prefill_\(spec.name)"
        let preModel = try MLModel(contentsOf: decoderURL, configuration: preCfg)

        let decCfg = MLModelConfiguration()
        decCfg.computeUnits = computeUnits
        decCfg.functionName = "decode_\(spec.name)"
        let decModel = try MLModel(contentsOf: decoderURL, configuration: decCfg)

        return BucketRuntime(
            name: spec.name,
            tMel: spec.t_mel,
            tEnc: spec.t_enc,
            encoder: encModel,
            prefill: preModel,
            decode: decModel,
            state: decModel.makeState(),
            melBuffer: try MLMultiArray(shape: [1, NSNumber(value: spec.t_mel), 128], dataType: .float32),
            melLenBuffer: try MLMultiArray(shape: [1], dataType: .int32),
            promptBuffer: try MLMultiArray(shape: [1, 6], dataType: .int32),
            inputIDBuffer: try MLMultiArray(shape: [1, 1], dataType: .int32),
            posIDBuffer: try MLMultiArray(shape: [1], dataType: .int32)
        )
    }

    /// Transcribes 16 kHz mono Float32 audio (energy-splitting recordings over 30 s
    /// into <=35 s chunks) in `clean` mode by default, returning cleaned text and
    /// optional 80 ms word-level `TokenTiming` entries for Word Boost and Sound Anchors.
    func transcribe(
        _ samples: [Float],
        language: String?,
        cleanMode: Bool = true,
        alignWords: Bool = true
    ) throws -> (text: String, tokenTimings: [TokenTiming]) {
        guard !samples.isEmpty else { return ("", []) }

        let normalizedLang: String? = {
            guard let language else { return nil }
            let lower = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.isEmpty || lower == "auto" { return nil }
            return lower
        }()

        let chunks = splitLongAudio(samples)
        if chunks.count == 1 {
            let chunk = chunks[0].samples
            let estFrames = max(1, chunk.count / CohereMelSpectrogram.hopLength)
            let bucket = selectBucket(forMelFrames: estFrames)
            return try transcribeChunk(
                chunk,
                bucket: bucket,
                language: normalizedLang,
                cleanMode: cleanMode,
                alignWords: alignWords
            )
        }

        var texts: [String] = []
        var allTimings: [TokenTiming] = []
        for chunk in chunks {
            try Task.checkCancellation()
            let estFrames = max(1, chunk.samples.count / CohereMelSpectrogram.hopLength)
            let bucket = selectBucket(forMelFrames: estFrames)
            let res = try transcribeChunk(
                chunk.samples,
                bucket: bucket,
                language: normalizedLang,
                cleanMode: cleanMode,
                alignWords: alignWords
            )
            if !res.text.isEmpty {
                texts.append(res.text)
            }
            let offsetSec = Double(chunk.startSample) / Double(CohereMelSpectrogram.sampleRate)
            for timing in res.tokenTimings {
                allTimings.append(TokenTiming(
                    token: timing.token,
                    tokenId: timing.tokenId,
                    startTime: timing.startTime + offsetSec,
                    endTime: timing.endTime + offsetSec,
                    confidence: timing.confidence
                ))
            }
        }

        let separator = (normalizedLang == "zh" || normalizedLang == "ja") ? "" : " "
        return (texts.joined(separator: separator), allTimings)
    }

    private func selectBucket(forMelFrames frames: Int) -> BucketRuntime {
        for bucket in buckets where frames <= bucket.tMel {
            return bucket
        }
        return buckets.last!
    }

    private func splitLongAudio(_ samples: [Float]) -> [(startSample: Int, samples: [Float])] {
        // The 35 s bucket holds 3504 mel frames (35.04 s); keep recordings up
        // to 34 s in a single pass to preserve full context and avoid a seam.
        let fastThreshold = 34 * CohereMelSpectrogram.sampleRate
        if samples.count <= fastThreshold {
            return [(0, samples)]
        }
        let chunkSize = 34 * CohereMelSpectrogram.sampleRate
        let overlap = 5 * CohereMelSpectrogram.sampleRate
        let win = 1_600
        var chunks: [(Int, [Float])] = []
        var idx = 0
        while idx < samples.count {
            if idx + chunkSize >= samples.count {
                chunks.append((idx, Array(samples[idx..<samples.count])))
                break
            }
            let searchStart = max(idx, idx + chunkSize - overlap)
            let searchEnd = min(idx + chunkSize, samples.count)
            var bestIdx = searchStart
            var bestEnergy = Float.greatestFiniteMagnitude
            var i = searchStart
            while i + win <= searchEnd {
                var rms: Float = 0
                samples.withUnsafeBufferPointer { ptr in
                    vDSP_rmsqv(ptr.baseAddress! + i, 1, &rms, vDSP_Length(win))
                }
                if rms < bestEnergy {
                    bestEnergy = rms
                    bestIdx = i
                }
                i += win
            }
            let split = max(idx + 1, min(bestIdx, samples.count))
            chunks.append((idx, Array(samples[idx..<split])))
            idx = split
        }
        return chunks
    }

    private func transcribeChunk(
        _ samples: [Float],
        bucket: BucketRuntime,
        language: String?,
        cleanMode: Bool,
        alignWords: Bool
    ) throws -> (text: String, tokenTimings: [TokenTiming]) {
        try autoreleasepool {
        var validFrames = 0
        bucket.melBuffer.withUnsafeMutableBytes { rawBuf, _ in
            guard let base = rawBuf.baseAddress else { return }
            let dst = base.assumingMemoryBound(to: Float.self)
            validFrames = mel.compute(samples: samples, maxFrames: bucket.tMel, into: dst)
            if validFrames < bucket.tMel {
                let remFloats = (bucket.tMel - validFrames) * CohereMelSpectrogram.nMels
                memset(dst + validFrames * CohereMelSpectrogram.nMels, 0, remFloats * MemoryLayout<Float>.stride)
            }
        }
        bucket.melLenBuffer.withUnsafeMutableBytes { ptr, _ in
            ptr.bindMemory(to: Int32.self)[0] = Int32(validFrames)
        }

        let encInput = try MLDictionaryFeatureProvider(dictionary: [
            "input_features": MLFeatureValue(multiArray: bucket.melBuffer),
            "mel_length": MLFeatureValue(multiArray: bucket.melLenBuffer),
        ])
        let encOut = try bucket.encoder.prediction(from: encInput)
        guard
            let crossK = encOut.featureValue(for: "cross_k")?.multiArrayValue,
            let crossV = encOut.featureValue(for: "cross_v")?.multiArrayValue,
            let ctcLogits = encOut.featureValue(for: "ctc_logits")?.multiArrayValue,
            let encLenArr = encOut.featureValue(for: "enc_len")?.multiArrayValue
        else {
            throw ASRError.processingFailed("Missing expected outputs from Cohere Core ML encoder.")
        }
        let validEncFrames = Int(encLenArr[0].int32Value)

        let modeID = cleanMode ? manifest.clean_id : manifest.verbatim_id
        let langID = language.flatMap { manifest.languages[$0] } ?? manifest.unklang_id
        let prompt: [Int32] = [
            Int32(manifest.decoder_start_id),
            Int32(manifest.startofcontext_id),
            Int32(manifest.startoftranscript_id),
            Int32(manifest.pnc_id),
            Int32(modeID),
            Int32(langID),
        ]
        bucket.promptBuffer.withUnsafeMutableBytes { ptr, _ in
            let dst = ptr.bindMemory(to: Int32.self)
            for i in 0..<6 { dst[i] = prompt[i] }
        }
        let preInput = try MLDictionaryFeatureProvider(dictionary: [
            "prompt_ids": MLFeatureValue(multiArray: bucket.promptBuffer),
            "cross_k": MLFeatureValue(multiArray: crossK),
            "cross_v": MLFeatureValue(multiArray: crossV),
            "enc_len": MLFeatureValue(multiArray: encLenArr),
        ])
        let preOut = try bucket.prefill.prediction(from: preInput, using: bucket.state)
        guard let firstTokArr = preOut.featureValue(for: "next_token")?.multiArrayValue else {
            throw ASRError.processingFailed("Missing next_token from Cohere Core ML prefill.")
        }
        var tok = Int(firstTokArr[0].int32Value)

        var tokens: [Int] = []
        tokens.reserveCapacity(64)
        let eosID = manifest.eos_id
        let maxPos = manifest.max_dec_len - 1
        var pos: Int32 = 6

        let decInput = try MLDictionaryFeatureProvider(dictionary: [
            "input_id": MLFeatureValue(multiArray: bucket.inputIDBuffer),
            "pos_id": MLFeatureValue(multiArray: bucket.posIDBuffer),
            "enc_len": MLFeatureValue(multiArray: encLenArr),
        ])

        while tok != eosID && Int(pos) <= maxPos {
            tokens.append(tok)
            if Self.hasTrailingRepetitionLoop(tokens) {
                // Keep one copy of the repeated unit, so a runaway loop never
                // reaches the text.
                tokens = Self.trimmingRepetitionTail(tokens)
                break
            }
            bucket.inputIDBuffer.withUnsafeMutableBytes { ptr, _ in
                ptr.bindMemory(to: Int32.self)[0] = Int32(tok)
            }
            bucket.posIDBuffer.withUnsafeMutableBytes { ptr, _ in
                ptr.bindMemory(to: Int32.self)[0] = pos
            }
            let stepOut = try bucket.decode.prediction(from: decInput, using: bucket.state)
            guard let nextArr = stepOut.featureValue(for: "next_token")?.multiArrayValue else { break }
            tok = Int(nextArr[0].int32Value)
            pos += 1
        }

        let text = decodeTokens(tokens)
        let timings: [TokenTiming] = (alignWords && !text.isEmpty)
            ? aligner.align(transcript: text, ctcLogits: ctcLogits, validFrames: validEncFrames)
            : []
        return (text, timings)
        }
    }

    /// Consecutive copies of a `period`-token unit at the end of the decode
    /// that mark a decoder loop (on pure noise or a mic bump). A single token
    /// needs 8, so digit runs spelled one digit per piece ("555-5555",
    /// "10000") and natural repeats ("no no no no") survive; a 2-token unit
    /// needs 6; 3...6-token units need 4. Matches the Windows and Linux app.
    static func loopCopies(period: Int) -> Int {
        switch period {
        case 1: return 8
        case 2: return 6
        default: return 4
        }
    }

    /// The unit length (1...6 tokens) of a repetition loop the decode ends in.
    static func repetitionLoopPeriod(_ tokens: [Int]) -> Int? {
        let n = tokens.count
        for period in 1...6 {
            let needed = period * loopCopies(period: period)
            guard n >= needed else { continue }
            let unitStart = n - period
            var repeated = true
            var copyStart = n - needed
            while repeated && copyStart < unitStart {
                for offset in 0..<period where tokens[copyStart + offset] != tokens[unitStart + offset] {
                    repeated = false
                    break
                }
                copyStart += period
            }
            if repeated { return period }
        }
        return nil
    }

    static func hasTrailingRepetitionLoop(_ tokens: [Int]) -> Bool {
        repetitionLoopPeriod(tokens) != nil
    }

    /// Cuts a repetition loop off the end of the decode, keeping one copy of
    /// the repeated unit.
    static func trimmingRepetitionTail(_ tokens: [Int]) -> [Int] {
        guard let period = repetitionLoopPeriod(tokens) else { return tokens }
        return Array(tokens.dropLast(period * (loopCopies(period: period) - 1)))
    }

    /// SentencePiece detokenizer with `<0xNN>` UTF-8 byte fallback.
    private func decodeTokens(_ tokenIDs: [Int]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(tokenIDs.count * 6)
        for id in tokenIDs {
            guard id >= 0, id < vocab.count else { continue }
            let piece = vocab[id]
            // Pieces that stand for no text: `<|…|>` task tokens, `<unk>`, `<pad>`.
            if piece == "<unk>" || piece == "<pad>" || (piece.hasPrefix("<|") && piece.hasSuffix("|>")) { continue }
            if piece.hasPrefix("<0x") && piece.hasSuffix(">") && piece.count == 6 {
                let hex = piece.dropFirst(3).dropLast(1)
                if let byte = UInt8(hex, radix: 16) {
                    bytes.append(byte)
                    continue
                }
            }
            bytes.append(contentsOf: piece.replacingOccurrences(of: "▁", with: " ").utf8)
        }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

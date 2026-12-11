// CohereCTCAligner.swift
// Orttaai

import Accelerate
@preconcurrency import CoreML
import ExpressAudio
import Foundation

/// Pure-Swift CTC Viterbi forced aligner for Cohere Transcribe 2.0 Nano's
/// built-in 80 ms word-timestamp head (`ctc_logits` shape `[1, T_enc, 14965]`).
/// Produces `[TokenTiming]` in <1 ms, directly powering Orttaai's Word Boost
/// and Sound Anchors.
nonisolated final class CohereCTCAligner: @unchecked Sendable {
    static let frameDurationSeconds: Double = 0.08

    private struct VocabFile: Decodable {
        let vocab_size: Int
        let blank_id: Int
        let token_to_id: [String: Int]
    }

    let vocabSize: Int
    let blankID: Int
    private let tokenToID: [String: Int]
    private let maxPieceLen: Int

    init(alignmentVocabURL: URL) throws {
        let data = try Data(contentsOf: alignmentVocabURL)
        let parsed = try JSONDecoder().decode(VocabFile.self, from: data)
        self.vocabSize = parsed.vocab_size
        self.blankID = parsed.blank_id
        self.tokenToID = parsed.token_to_id
        self.maxPieceLen = parsed.token_to_id.keys.map(\.count).max() ?? 16
    }

    /// Greedy longest-match SentencePiece encoding for one normalized word,
    /// matching Cohere's alignment tokenizer (NFKC + lowercase + `▁` prefix).
    func encodeWord(_ rawWord: String) -> [Int] {
        let folded = rawWord.precomposedStringWithCompatibilityMapping.lowercased()
        var cleaned = ""
        let chars = Array(folded)
        for (i, ch) in chars.enumerated() {
            if ch.isLetter || ch.isNumber || ch == "'" {
                cleaned.append(ch)
            } else if ch == ".", i > 0, i + 1 < chars.count, chars[i - 1].isNumber, chars[i + 1].isNumber {
                cleaned.append(ch)
            }
        }
        guard !cleaned.isEmpty else { return [] }

        let target = Array("▁" + cleaned)
        var ids: [Int] = []
        var idx = 0
        while idx < target.count {
            let maxLen = min(maxPieceLen, target.count - idx)
            var matched = false
            for len in stride(from: maxLen, through: 1, by: -1) {
                let piece = String(target[idx..<(idx + len)])
                if let id = tokenToID[piece], id != blankID {
                    ids.append(id)
                    idx += len
                    matched = true
                    break
                }
            }
            if !matched {
                idx += 1
            }
        }
        return ids
    }

    /// Strips leading and trailing punctuation so `TokenTiming.token` carries
    /// only the word itself (preserving internal apostrophes, hyphens, and
    /// decimals). That keeps Word Boost and Sound Anchors from absorbing
    /// trailing commas/periods or polluting CTC token scoring.
    static func stripEdgePunctuation(_ rawWord: String) -> String {
        guard let first = rawWord.firstIndex(where: { $0.isLetter || $0.isNumber }),
              let last = rawWord.lastIndex(where: { $0.isLetter || $0.isNumber }) else {
            return ""
        }
        return String(rawWord[first...last])
    }

    /// Aligns `transcript` against `ctcLogits` (`[1, T_enc, vocabSize]`, FP16 or FP32)
    /// over `validFrames` encoder frames and returns word-level `[TokenTiming]`.
    func align(
        transcript: String,
        ctcLogits: MLMultiArray,
        validFrames: Int
    ) -> [TokenTiming] {
        let rawWords = transcript.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !rawWords.isEmpty, validFrames > 0 else { return [] }

        var wordLabels: [(word: String, labels: [Int])] = []
        var flatLabels: [Int] = []
        for w in rawWords {
            let clean = Self.stripEdgePunctuation(w)
            guard !clean.isEmpty else { continue }
            let ids = encodeWord(clean)
            wordLabels.append((clean, ids))
            flatLabels.append(contentsOf: ids)
        }
        guard !flatLabels.isEmpty else { return [] }

        var repeats = 0
        for i in 1..<flatLabels.count where flatLabels[i] == flatLabels[i - 1] {
            repeats += 1
        }
        let split: Int
        if validFrames >= flatLabels.count + repeats {
            split = 1
        } else if validFrames * 2 >= flatLabels.count + repeats {
            split = 2
        } else {
            return []
        }

        // Compute log-softmax only for the blank token + unique target labels.
        let uniqueIDs = Array(Set(flatLabels + [blankID]))
        var idToCol: [Int: Int] = [:]
        idToCol.reserveCapacity(uniqueIDs.count)
        for (col, id) in uniqueIDs.enumerated() { idToCol[id] = col }
        let blankCol = idToCol[blankID]!
        let numCols = uniqueIDs.count

        let T = validFrames * split
        var colLogProbs = [Float](repeating: -1e9, count: T * numCols)
        let vocab = ctcLogits.shape[2].intValue
        let tStride = ctcLogits.strides[1].intValue
        let dataType = ctcLogits.dataType

        var rowFloat = [Float](repeating: 0, count: vocab)
        var expBuf = [Float](repeating: 0, count: vocab)

        ctcLogits.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            for f in 0..<validFrames {
                if dataType == .float16 {
                    let srcPtr = base.assumingMemoryBound(to: UInt16.self) + f * tStride
                    var src = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcPtr),
                        height: 1,
                        width: vImagePixelCount(vocab),
                        rowBytes: vocab * MemoryLayout<UInt16>.stride
                    )
                    _ = rowFloat.withUnsafeMutableBufferPointer { dstBuf in
                        var dst = vImage_Buffer(
                            data: dstBuf.baseAddress!,
                            height: 1,
                            width: vImagePixelCount(vocab),
                            rowBytes: vocab * MemoryLayout<Float>.stride
                        )
                        vImageConvert_Planar16FtoPlanarF(&src, &dst, vImage_Flags(kvImageNoFlags))
                    }
                } else {
                    let srcPtr = base.assumingMemoryBound(to: Float.self) + f * tStride
                    _ = rowFloat.withUnsafeMutableBufferPointer { dstBuf in
                        memcpy(dstBuf.baseAddress!, srcPtr, vocab * MemoryLayout<Float>.stride)
                    }
                }

                var maxVal: Float = 0
                var sumExp: Float = 0
                var n32 = Int32(vocab)
                rowFloat.withUnsafeBufferPointer { rPtr in
                    expBuf.withUnsafeMutableBufferPointer { ePtr in
                        vDSP_maxv(rPtr.baseAddress!, 1, &maxVal, vDSP_Length(vocab))
                        var negMax = -maxVal
                        vDSP_vsadd(rPtr.baseAddress!, 1, &negMax, ePtr.baseAddress!, 1, vDSP_Length(vocab))
                        vvexpf(ePtr.baseAddress!, ePtr.baseAddress!, &n32)
                        vDSP_sve(ePtr.baseAddress!, 1, &sumExp, vDSP_Length(vocab))
                    }
                }
                let lse = maxVal + logf(max(sumExp, 1e-30))

                for s in 0..<split {
                    let outRow = (f * split + s) * numCols
                    for (col, tokID) in uniqueIDs.enumerated() {
                        colLogProbs[outRow + col] = rowFloat[tokID] - lse
                    }
                }
            }
        }

        // Standard CTC Viterbi DP over S = 2*U + 1 states (even = blank, odd = label).
        let U = flatLabels.count
        let S = 2 * U + 1
        let negInf: Float = -1e30
        var prev = [Float](repeating: negInf, count: S)
        var curr = [Float](repeating: negInf, count: S)
        var back = [UInt8](repeating: 0, count: T * S)

        let labelCols = flatLabels.map { idToCol[$0]! }
        prev[0] = colLogProbs[blankCol]
        if S > 1 {
            prev[1] = colLogProbs[labelCols[0]]
        }

        for t in 1..<T {
            let rowOff = t * numCols
            let backOff = t * S
            for s in 0..<S {
                let emit = (s & 1) == 0 ? colLogProbs[rowOff + blankCol] : colLogProbs[rowOff + labelCols[s >> 1]]
                var best = prev[s]
                var move: UInt8 = 0
                if s >= 1, prev[s - 1] > best {
                    best = prev[s - 1]
                    move = 1
                }
                if (s & 1) == 1, s >= 3 {
                    let curLabel = flatLabels[s >> 1]
                    let prevLabel = flatLabels[(s >> 1) - 1]
                    if curLabel != prevLabel, prev[s - 2] > best {
                        best = prev[s - 2]
                        move = 2
                    }
                }
                curr[s] = best + emit
                back[backOff + s] = move
            }
            swap(&prev, &curr)
        }

        var state = (S >= 2 && prev[S - 2] > prev[S - 1]) ? (S - 2) : (S - 1)
        var labelStart = [Int](repeating: T, count: U)
        var labelEnd = [Int](repeating: 0, count: U)

        for t in stride(from: T - 1, through: 0, by: -1) {
            if (state & 1) == 1 {
                let u = state >> 1
                if t < labelStart[u] { labelStart[u] = t }
                if t + 1 > labelEnd[u] { labelEnd[u] = t + 1 }
            }
            if t > 0 {
                let move = Int(back[t * S + state])
                state -= move
            }
        }

        let stepSeconds = Self.frameDurationSeconds / Double(split)
        var timings: [TokenTiming] = []
        timings.reserveCapacity(wordLabels.count)
        var cursor = 0
        var lastEnd: Double = 0
        for (idx, item) in wordLabels.enumerated() {
            let count = item.labels.count
            let startSec: Double
            let endSec: Double
            if count > 0 {
                let sFrame = labelStart[cursor]
                let eFrame = labelEnd[cursor + count - 1]
                startSec = Double(sFrame) * stepSeconds
                endSec = max(startSec + stepSeconds, Double(eFrame) * stepSeconds)
                cursor += count
                lastEnd = endSec
            } else {
                startSec = lastEnd
                endSec = lastEnd
            }
            timings.append(
                TokenTiming(
                    token: "▁" + item.word,
                    tokenId: idx,
                    startTime: startSec,
                    endTime: endSec,
                    confidence: 1.0
                )
            )
        }
        return timings
    }
}

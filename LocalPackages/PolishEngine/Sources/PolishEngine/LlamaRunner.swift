// LlamaRunner.swift
// PolishEngine
//
// Adapted from the Oyinbooke chat kit's ChatLlama/LlamaRunner.swift, which
// runs S1-mini in Orttakey on the iPhone. The Mac has no rule against GPU
// work from an app in the background, so here the model can run on Metal.

import Accelerate
import Foundation
import llama
import os

/// One GGUF model in llama.cpp, on the GPU (Metal) or the CPU.
///
/// Not thread-safe: one generation at a time, from one thread. `S1MiniPolisher` serializes them.
public nonisolated final class LlamaRunner: @unchecked Sendable {
    public nonisolated struct Sampling: Sendable, Equatable {
        public var temperature: Double
        public var topP: Double
        public var topK: Int
        public var repetitionPenalty: Double

        public init(temperature: Double = 0, topP: Double = 1, topK: Int = 0, repetitionPenalty: Double = 1) {
            self.temperature = temperature
            self.topP = topP
            self.topK = topK
            self.repetitionPenalty = repetitionPenalty
        }

        /// The same text for the same prompt: what clean-up and formatting want.
        public static let greedy = Sampling()
    }

    public nonisolated struct Output: Sendable {
        public let text: String
        public let promptTokens: Int
        public let generatedTokens: Int
        public let prefillSeconds: TimeInterval
        public let generateSeconds: TimeInterval
        public let timeToFirstToken: TimeInterval
        /// Cut off at `maxTokens` instead of ending on its own.
        public let hitLimit: Bool
        public let cancelled: Bool
    }

    public nonisolated enum Failure: LocalizedError {
        case loadFailed(String)
        case contextFailed
        case tokenizeFailed
        case promptTooLong(tokens: Int, context: Int)
        case decodeFailed(Int32)

        public var errorDescription: String? {
            switch self {
            case .loadFailed(let path): "Couldn't load the model at \(path)."
            case .contextFailed: "Couldn't set up the model's memory."
            case .tokenizeFailed: "Couldn't read the prompt."
            case .promptTooLong(let tokens, let context): "The prompt has \(tokens) tokens; the model holds \(context)."
            case .decodeFailed(let code): "The model stopped with error \(code)."
            }
        }
    }

    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocab: OpaquePointer
    private let threads: Int32
    private let useGPU: Bool
    private let quantizeKVCache: Bool
    /// Prompt tokens currently resident in `self.context`'s KV cache, used to
    /// skip re-prefilling shared prefixes (such as S1-mini's constant system +
    /// control header or multi-turn chat history).
    private var cachedTokens: [llama_token] = []
    private var pieceBuffer = [CChar](repeating: 0, count: 64)
    /// Tokens the context kept loaded holds: prompt and answer together.
    public let contextLength: Int
    /// A prompt and answer that need more than `contextLength` get a context
    /// of their own for that generation, up to this many tokens.
    public let maxContextLength: Int
    /// Seconds from the call to a ready context.
    public let loadSeconds: TimeInterval
    /// The weights' size, which is also about the memory they take: they are read in, not memory-mapped.
    public let modelBytes: UInt64

    private static let backend: Void = {
        llama_log_set({ level, text, _ in
            guard level.rawValue >= GGML_LOG_LEVEL_WARN.rawValue, let text else { return }
            Logger(subsystem: "com.orttaai.Orttaai", category: "llama").notice("\(String(cString: text), privacy: .public)")
        }, nil)
        llama_backend_init()
    }()

    /// What llama.cpp was built with (CPU features), for diagnostics.
    public static var systemInfo: String {
        _ = backend
        return String(cString: llama_print_system_info())
    }

    /// CPU threads for the parts the GPU doesn't take.
    public static var defaultThreads: Int32 {
        Int32(max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
    }

    /// - Parameters:
    ///   - contextLength: the context kept loaded, whose memory is held as long as the model is.
    ///     1,024 tokens covers paragraphs up to ~270 words at roughly half the resident KV memory
    ///     of 2,048 (~112 MB vs ~224 MB) at identical speed; longer paragraphs use a temporary
    ///     context up to `maxContextLength`.
    ///   - useGPU: every layer on Metal (the default on a Mac), or the CPU only.
    public init(
        path: String,
        contextLength: Int = 1_024,
        maxContextLength: Int = 4_096,
        threads: Int32 = LlamaRunner.defaultThreads,
        useGPU: Bool = true,
        quantizeKVCache: Bool = false
    ) throws {
        _ = Self.backend
        let started = Date()

        // The CPU device alone when the GPU isn't wanted, so nothing goes to Metal.
        let devices = UnsafeMutablePointer<ggml_backend_dev_t?>.allocate(capacity: 2)
        defer { devices.deallocate() }
        devices[0] = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_CPU)
        devices[1] = nil

        var modelParams = llama_model_default_params()
        // Read the weights into memory instead of mapping the file. A mapped
        // model needs its drive for as long as it's loaded: once an external
        // one drops out, even if it comes straight back, the next page the
        // model touches can't be read and macOS kills the app with SIGBUS.
        // Read in, the drive only matters here, and a failed read is an error.
        modelParams.load_mode = LLAMA_LOAD_MODE_NONE
        if useGPU {
            modelParams.n_gpu_layers = 999
        } else {
            modelParams.devices = devices
            modelParams.n_gpu_layers = 0
        }
        guard let model = llama_model_load_from_file(path, modelParams) else {
            throw Failure.loadFailed(path)
        }

        guard let context = Self.makeContext(model, length: contextLength, threads: threads, useGPU: useGPU, quantizeKVCache: quantizeKVCache) else {
            llama_model_free(model)
            throw Failure.contextFailed
        }

        self.model = model
        self.context = context
        self.vocab = llama_model_get_vocab(model)
        self.threads = threads
        self.useGPU = useGPU
        self.quantizeKVCache = quantizeKVCache
        self.contextLength = contextLength
        self.maxContextLength = max(contextLength, maxContextLength)
        self.modelBytes = llama_model_size(model)
        self.loadSeconds = Date().timeIntervalSince(started)
    }

    deinit {
        llama_free(context)
        llama_model_free(model)
    }

    private static func makeContext(
        _ model: OpaquePointer,
        length: Int,
        threads: Int32,
        useGPU: Bool,
        quantizeKVCache: Bool
    ) -> OpaquePointer? {
        var contextParams = llama_context_default_params()
        contextParams.n_ctx = UInt32(length)
        contextParams.n_batch = 512
        contextParams.n_ubatch = 512
        contextParams.n_threads = threads
        contextParams.n_threads_batch = threads
        contextParams.offload_kqv = useGPU
        contextParams.op_offload = useGPU
        if useGPU {
            if quantizeKVCache {
                contextParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
                contextParams.type_k = GGML_TYPE_Q8_0
                contextParams.type_v = GGML_TYPE_Q8_0
                contextParams.no_perf = true
                if let ctx = llama_init_from_model(model, contextParams) {
                    return ctx
                }
                // Fall back to default F16 KV + auto Flash Attention if a model
                // architecture rejects Q8_0 KV or forced Flash Attention.
                contextParams = llama_context_default_params()
                contextParams.n_ctx = UInt32(length)
                contextParams.n_batch = 512
                contextParams.n_ubatch = 512
                contextParams.n_threads = threads
                contextParams.n_threads_batch = threads
                contextParams.offload_kqv = true
                contextParams.op_offload = true
            }
            contextParams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO
        }
        contextParams.no_perf = true
        return llama_init_from_model(model, contextParams)
    }

    /// `prompt` is already in the model's chat format: special tokens in it are parsed, and the
    /// model's own BOS is added when it wants one. `draftSource`, when provided with greedy
    /// sampling on GPU, enables copy-ahead speculative decoding from the input text (verifying
    /// up to 12 verbatim lookahead tokens per Metal decode batch with greedy acceptance).
    /// `onText` receives each new piece of text (whole UTF-8 characters only) and returns false to stop.
    public func generate(
        prompt: String,
        maxTokens: Int,
        sampling: Sampling = .greedy,
        draftSource: String? = nil,
        onText: (String) -> Bool = { _ in true }
    ) throws -> Output {
        let started = Date()
        var tokens = tokenize(prompt)
        guard !tokens.isEmpty else { throw Failure.tokenizeFailed }

        // Most prompts and their answers fit the kept context; a longer one
        // gets a context of its own, freed when it's done.
        var context = self.context
        var length = contextLength
        if tokens.count + maxTokens > contextLength, maxContextLength > contextLength {
            length = min(maxContextLength, tokens.count + maxTokens)
            guard let larger = Self.makeContext(model, length: length, threads: threads, useGPU: useGPU, quantizeKVCache: quantizeKVCache) else {
                throw Failure.contextFailed
            }
            context = larger
        }
        defer { if context != self.context { llama_free(context) } }
        let usingResidentContext = (context == self.context)
        let memory = llama_get_memory(context)
        let sampler = makeSampler(sampling)
        defer { llama_sampler_free(sampler) }

        // Pure greedy sampling has no sampler state or penalties. Reduce
        // the logits directly instead of constructing a candidate record
        // for every vocabulary entry at every verified draft position.
        let greedy = sampling == .greedy
        let vocabSize = vDSP_Length(llama_vocab_n_tokens(vocab))
        func sample(_ index: Int32) -> llama_token {
            if greedy, let logits = llama_get_logits_ith(context, index) {
                // Like llama.cpp greedy, maxvi selects the first maximum.
                var best: Float = 0
                var token: vDSP_Length = 0
                vDSP_maxvi(logits, 1, &best, &token, vocabSize)
                if best.isFinite { return llama_token(token) }
            }
            return llama_sampler_sample(sampler, context, index)
        }

        let room = max(0, length - tokens.count)
        guard room > 0 else { throw Failure.promptTooLong(tokens: tokens.count, context: length) }
        let limit = min(maxTokens, room)

        var offset = 0
        if usingResidentContext, !cachedTokens.isEmpty {
            // Keep at least one prompt token to decode so logits exist at `-1`.
            let maxReusable = min(cachedTokens.count, tokens.count - 1)
            var lcp = 0
            while lcp < maxReusable, cachedTokens[lcp] == tokens[lcp] {
                lcp += 1
            }
            cachedTokens = []
            if lcp > 0, llama_memory_seq_rm(memory, 0, llama_pos(lcp), -1) {
                offset = lcp
            } else {
                llama_memory_clear(memory, false)
            }
        } else {
            if usingResidentContext { cachedTokens = [] }
            llama_memory_clear(memory, false)
        }

        while offset < tokens.count {
            let count = min(512, tokens.count - offset)
            let status = tokens.withUnsafeMutableBufferPointer { buffer in
                llama_decode(context, llama_batch_get_one(buffer.baseAddress! + offset, Int32(count)))
            }
            guard status == 0 else { throw Failure.decodeFailed(status) }
            offset += count
        }
        if usingResidentContext {
            cachedTokens = tokens
        }
        let prefillSeconds = Date().timeIntervalSince(started)

        let decodeStarted = Date()
        var bytes: [UInt8] = []
        var emitted = 0
        var generated = 0
        var hitLimit = true
        var cancelled = false
        var firstToken: TimeInterval?

        let sourceTokens: [llama_token]
        if useGPU, greedy, let draftSource, !draftSource.isEmpty {
            sourceTokens = tokenize(draftSource, addSpecial: false)
        } else {
            sourceTokens = []
        }

        if !sourceTokens.isEmpty {
            let maxDraft = 12
            var batch = llama_batch_init(Int32(1 + maxDraft), 0, 1)
            defer { llama_batch_free(batch) }
            var curPos = llama_pos(tokens.count)
            var emittedTokens: [llama_token] = []
            emittedTokens.reserveCapacity(limit)
            var sourceCursor = 0

            func emit(_ token: llama_token) {
                bytes += piece(token)
                generated += 1
                emittedTokens.append(token)
                let ready = Self.completePrefixLength(bytes)
                if ready > emitted {
                    let text = String(decoding: bytes[emitted..<ready], as: UTF8.self)
                    emitted = ready
                    if !onText(text) {
                        cancelled = true
                        hitLimit = false
                    }
                }
            }

            var nextToken = sample(-1)
            firstToken = Date().timeIntervalSince(started)

            while generated < limit {
                if llama_vocab_is_eog(vocab, nextToken) {
                    hitLimit = false
                    break
                }
                emit(nextToken)
                if cancelled || generated >= limit { break }

                let remainingOutput = limit - generated
                let remainingContext = max(0, length - Int(curPos) - 1)
                let draftBudget = min(maxDraft, remainingOutput, remainingContext)
                let draft = Self.copyAheadDraft(
                    after: emittedTokens,
                    in: sourceTokens,
                    cursor: &sourceCursor,
                    maxCount: draftBudget
                )

                // Batch [nextToken, draft[0], ..., draft[k-1]] with logits at every position.
                let batchCount = 1 + draft.count
                batch.n_tokens = Int32(batchCount)
                batch.token[0] = nextToken
                batch.pos[0] = curPos
                batch.n_seq_id[0] = 1
                batch.seq_id[0]![0] = 0
                batch.logits[0] = 1
                for i in 0..<draft.count {
                    let idx = i + 1
                    batch.token[idx] = draft[i]
                    batch.pos[idx] = curPos + llama_pos(idx)
                    batch.n_seq_id[idx] = 1
                    batch.seq_id[idx]![0] = 0
                    batch.logits[idx] = 1
                }

                let status = llama_decode(context, batch)
                guard status == 0 else {
                    if usingResidentContext { cachedTokens = [] }
                    throw Failure.decodeFailed(status)
                }

                var verified = 0
                var finishedEarly = false
                while verified < draft.count {
                    let predicted = sample(Int32(verified))
                    if predicted == draft[verified] {
                        if llama_vocab_is_eog(vocab, predicted) {
                            hitLimit = false
                            finishedEarly = true
                            break
                        }
                        emit(predicted)
                        verified += 1
                        if cancelled || generated >= limit {
                            finishedEarly = true
                            break
                        }
                    } else {
                        // Mismatch at draft[verified]: keep KV up to curPos + verified, drop the rest.
                        let keepEnd = curPos + llama_pos(verified + 1)
                        _ = llama_memory_seq_rm(memory, 0, keepEnd, -1)
                        curPos = keepEnd
                        nextToken = predicted
                        finishedEarly = true
                        break
                    }
                }
                if finishedEarly {
                    if cancelled || !hitLimit || generated >= limit { break }
                    continue
                }
                // All drafted tokens matched; sample the bonus token after the last draft position.
                curPos += llama_pos(batchCount)
                nextToken = sample(Int32(draft.count))
            }
        } else {
            while generated < limit {
                var token = sample(-1)
                if firstToken == nil { firstToken = Date().timeIntervalSince(started) }
                if llama_vocab_is_eog(vocab, token) {
                    hitLimit = false
                    break
                }
                bytes += piece(token)
                generated += 1
                // Hand over only complete characters; a multi-byte one can span tokens.
                let ready = Self.completePrefixLength(bytes)
                if ready > emitted {
                    let text = String(decoding: bytes[emitted..<ready], as: UTF8.self)
                    emitted = ready
                    if !onText(text) {
                        cancelled = true
                        hitLimit = false
                        break
                    }
                }
                let status = llama_decode(context, llama_batch_get_one(&token, 1))
                guard status == 0 else {
                    if usingResidentContext { cachedTokens = [] }
                    throw Failure.decodeFailed(status)
                }
            }
        }
        if !cancelled, emitted < bytes.count {
            _ = onText(String(decoding: bytes[emitted...], as: UTF8.self))
        }

        return Output(
            text: String(decoding: bytes, as: UTF8.self),
            promptTokens: tokens.count,
            generatedTokens: generated,
            prefillSeconds: prefillSeconds,
            generateSeconds: Date().timeIntervalSince(decodeStarted),
            timeToFirstToken: firstToken ?? prefillSeconds,
            hitLimit: hitLimit,
            cancelled: cancelled
        )
    }

    /// Finds the longest recent n-gram match of `emitted` in `source` (preferring
    /// positions at or after `cursor`, since polish progresses left-to-right) and
    /// returns up to `maxCount` following tokens as a speculative draft.
    static func copyAheadDraft(
        after emitted: [llama_token],
        in source: [llama_token],
        cursor: inout Int,
        maxCount: Int
    ) -> [llama_token] {
        guard maxCount > 0, !emitted.isEmpty, source.count >= 2 else { return [] }
        let maxN = min(3, emitted.count)
        let searchRanges: [Range<Int>] = cursor > 0 && cursor < source.count
            ? [cursor..<source.count, 0..<cursor]
            : [0..<source.count]

        for n in stride(from: maxN, through: 1, by: -1) {
            let needleStart = emitted.count - n
            for range in searchRanges {
                let start = max(range.lowerBound, n - 1)
                let end = min(range.upperBound, source.count - 1)
                guard start < end else { continue }
                for matchEnd in start..<end {
                    var matched = true
                    for offset in 0..<n {
                        if source[matchEnd - n + 1 + offset] != emitted[needleStart + offset] {
                            matched = false
                            break
                        }
                    }
                    if matched {
                        let draftStart = matchEnd + 1
                        let draftEnd = min(source.count, draftStart + maxCount)
                        cursor = draftStart
                        return Array(source[draftStart..<draftEnd])
                    }
                }
            }
        }
        return []
    }

    /// Token count for `text` as the model reads it.
    public func tokenCount(_ text: String) -> Int {
        tokenize(text).count
    }

    private func tokenize(_ text: String, addSpecial: Bool = true) -> [llama_token] {
        let length = Int32(text.utf8.count)
        var tokens = [llama_token](repeating: 0, count: Int(length) + 8)
        let count = llama_tokenize(vocab, text, length, &tokens, Int32(tokens.count), addSpecial, addSpecial)
        guard count >= 0 else { return [] }
        return Array(tokens.prefix(Int(count)))
    }

    private func piece(_ token: llama_token) -> [UInt8] {
        var count = llama_token_to_piece(vocab, token, &pieceBuffer, Int32(pieceBuffer.count), 0, false)
        if count < 0 {
            pieceBuffer = [CChar](repeating: 0, count: Int(-count))
            count = llama_token_to_piece(vocab, token, &pieceBuffer, Int32(pieceBuffer.count), 0, false)
        }
        let n = Int(max(count, 0))
        guard n > 0 else { return [] }
        return pieceBuffer.withUnsafeBytes { raw in
            Array(raw.prefix(n))
        }
    }

    private func makeSampler(_ sampling: Sampling) -> UnsafeMutablePointer<llama_sampler> {
        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())!
        if sampling.repetitionPenalty > 1 {
            llama_sampler_chain_add(chain, llama_sampler_init_penalties(llama_vocab_n_tokens(vocab), 64, Float(sampling.repetitionPenalty), 0, 0))
        }
        if sampling.temperature <= 0.01 {
            llama_sampler_chain_add(chain, llama_sampler_init_greedy())
            return chain
        }
        if sampling.topK > 0 { llama_sampler_chain_add(chain, llama_sampler_init_top_k(Int32(sampling.topK))) }
        if sampling.topP < 1 { llama_sampler_chain_add(chain, llama_sampler_init_top_p(Float(sampling.topP), 1)) }
        llama_sampler_chain_add(chain, llama_sampler_init_temp(Float(sampling.temperature)))
        llama_sampler_chain_add(chain, llama_sampler_init_dist(UInt32.random(in: 0...UInt32.max)))
        return chain
    }

    /// Bytes up to the last complete UTF-8 character.
    static func completePrefixLength(_ bytes: [UInt8]) -> Int {
        var index = bytes.count
        var continuation = 0
        while index > 0, continuation < 4 {
            let byte = bytes[index - 1]
            if byte & 0b1100_0000 == 0b1000_0000 {
                continuation += 1
                index -= 1
                continue
            }
            let width = byte < 0x80 ? 1 : byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
            return continuation + 1 >= width ? bytes.count : index - 1
        }
        return bytes.count
    }
}

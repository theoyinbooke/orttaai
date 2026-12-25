import Foundation
@testable import PolishEngine
import Testing

/// What happens to Polish when the drive holding its model goes away. No drive
/// is touched: a file cut to nothing under a loaded model fails the same way,
/// because a mapped page that can no longer be read from it is a SIGBUS.
///
/// If the model is ever memory-mapped again, the first test doesn't report a
/// failure: it takes the test process down, as it did the app.
@Suite(.serialized)
struct ModelFileLossTests {
    @Test("A loaded model still works after its file is gone", arguments: [true, false])
    func survivesLosingTheFile(useGPU: Bool) throws {
        let file = try TinyModel.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let runner = try LlamaRunner(path: file.path, contextLength: 128, useGPU: useGPU)
        let before = try runner.generate(prompt: "abc", maxTokens: 4)

        try cutToNothing(file)

        let after = try runner.generate(prompt: "abc", maxTokens: 4)
        #expect(after.promptTokens == before.promptTokens)
        #expect(after.text == before.text)
        // Letters the first prompt never touched, so their weights come from
        // pages that were never read from the file before it went.
        #expect(try runner.generate(prompt: "xyz XYZ 789", maxTokens: 4).promptTokens > 0)
    }

    @Test("A model file that can't be read in full is an error, not a crash")
    func unreadableFileThrows() throws {
        let file = try TinyModel.write()
        defer { try? FileManager.default.removeItem(at: file) }
        let size = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: size / 2)
        try handle.close()

        #expect(throws: LlamaRunner.Failure.self) {
            try LlamaRunner(path: file.path, contextLength: 128, useGPU: false)
        }
    }

    @Test("A missing model file is an error, not a crash")
    func missingFileThrows() {
        #expect(throws: LlamaRunner.Failure.self) {
            try LlamaRunner(path: "/nonexistent/\(UUID().uuidString).gguf", useGPU: false)
        }
    }

    private func cutToNothing(_ file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.close()
    }
}

/// A one-layer Llama with made-up weights and a byte vocabulary, about 1.6 MB,
/// so these tests run on a Mac without any Polish model.
private enum TinyModel {
    private static let width = 256
    private static let heads = 4
    private static let feedForward = 32

    static func write() throws -> URL {
        // <unk>, <s>, </s>, then every byte.
        let tokens = ["<unk>", "<s>", "</s>"] + (0..<256).map { String(format: "<0x%02X>", $0) }
        let types: [Int32] = [2, 3, 3] + [Int32](repeating: 6, count: 256)

        var metadata = Data()
        var metadataCount: UInt64 = 0
        func key(_ name: String, _ type: UInt32) {
            metadata.append(string: name)
            metadata.append(value: type)
            metadataCount += 1
        }
        func set(_ name: String, _ value: String) { key(name, 8); metadata.append(string: value) }
        func set(_ name: String, _ value: UInt32) { key(name, 4); metadata.append(value: value) }
        func set(_ name: String, _ value: Float) { key(name, 6); metadata.append(value: value) }
        set("general.architecture", "llama")
        set("llama.context_length", UInt32(512))
        set("llama.embedding_length", UInt32(width))
        set("llama.block_count", UInt32(1))
        set("llama.feed_forward_length", UInt32(feedForward))
        set("llama.attention.head_count", UInt32(heads))
        set("llama.attention.layer_norm_rms_epsilon", Float(1e-5))
        set("tokenizer.ggml.model", "llama")
        set("tokenizer.ggml.bos_token_id", UInt32(1))
        set("tokenizer.ggml.eos_token_id", UInt32(2))
        set("tokenizer.ggml.unknown_token_id", UInt32(0))
        key("tokenizer.ggml.tokens", 9)
        metadata.append(value: UInt32(8))
        metadata.append(value: UInt64(tokens.count))
        tokens.forEach { metadata.append(string: $0) }
        key("tokenizer.ggml.scores", 9)
        metadata.append(value: UInt32(6))
        metadata.append(value: UInt64(tokens.count))
        tokens.forEach { _ in metadata.append(value: Float(0)) }
        key("tokenizer.ggml.token_type", 9)
        metadata.append(value: UInt32(5))
        metadata.append(value: UInt64(tokens.count))
        types.forEach { metadata.append(value: $0) }

        let tensors: [(name: String, shape: [Int])] = [
            ("token_embd.weight", [width, tokens.count]),
            ("output_norm.weight", [width]),
            ("output.weight", [width, tokens.count]),
            ("blk.0.attn_norm.weight", [width]),
            ("blk.0.attn_q.weight", [width, width]),
            ("blk.0.attn_k.weight", [width, width]),
            ("blk.0.attn_v.weight", [width, width]),
            ("blk.0.attn_output.weight", [width, width]),
            ("blk.0.ffn_norm.weight", [width]),
            ("blk.0.ffn_gate.weight", [width, feedForward]),
            ("blk.0.ffn_down.weight", [feedForward, width]),
            ("blk.0.ffn_up.weight", [width, feedForward]),
        ]
        var descriptions = Data()
        var weights = Data()
        var seed: UInt32 = 1
        for tensor in tensors {
            descriptions.append(string: tensor.name)
            descriptions.append(value: UInt32(tensor.shape.count))
            tensor.shape.forEach { descriptions.append(value: UInt64($0)) }
            descriptions.append(value: UInt32(0)) // F32
            descriptions.append(value: UInt64(weights.count))
            for _ in 0..<tensor.shape.reduce(1, *) {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                weights.append(value: tensor.shape.count == 1 ? Float(1) : Float(seed >> 16) / 65_536 - 0.5)
            }
            weights.pad(to: 32)
        }

        var file = Data("GGUF".utf8)
        file.append(value: UInt32(3))
        file.append(value: UInt64(tensors.count))
        file.append(value: metadataCount)
        file.append(metadata)
        file.append(descriptions)
        file.pad(to: 32)
        file.append(weights)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tiny-\(UUID().uuidString).gguf")
        try file.write(to: url)
        return url
    }
}

private extension Data {
    /// GGUF is little-endian, and so is every Mac this runs on.
    mutating func append<T: BitwiseCopyable>(value: T) {
        Swift.withUnsafeBytes(of: value) { append(contentsOf: $0) }
    }

    mutating func append(string: String) {
        append(value: UInt64(string.utf8.count))
        append(contentsOf: string.utf8)
    }

    mutating func pad(to alignment: Int) {
        let extra = count % alignment
        if extra > 0 { append(Data(count: alignment - extra)) }
    }
}

// ExpressModelStore.swift
// Orttaai

import CryptoKit
import Foundation
import os

nonisolated enum ExpressModelStoreError: LocalizedError, Equatable {
    case downloadFailed(file: String, status: Int)
    case verificationFailed(file: String)
    case blockedByNetwork(file: String, host: String, detail: String)
    case tlsFailure(host: String, detail: String)
    case stalled(file: String, host: String)

    var errorDescription: String? {
        switch self {
        case .downloadFailed(let file, let status):
            return "Downloading \(file) failed (HTTP \(status))."
        case .verificationFailed(let file):
            return "\(file) did not match its published checksum, so it was not installed."
        case .blockedByNetwork(let file, let host, let detail):
            return "Couldn't download \(file) from \(host): \(detail). Check Wi-Fi sign-in, VPN, or corporate firewall rules for huggingface.co and *.hf.co."
        case .tlsFailure(let host, let detail):
            return "Secure connection to \(host) failed (\(detail)). On a managed Mac, your network proxy may be inspecting or blocking Hugging Face downloads."
        case .stalled(let file, let host):
            return "Download of \(file) from \(host) stalled after retrying. Check your connection or firewall rules for huggingface.co and *.hf.co, then try again — progress is saved."
        }
    }
}

/// One pinned Hugging Face model package Express installs.
nonisolated struct ExpressModelPackage: Sendable, Equatable {
    struct File: Sendable, Equatable {
        /// Path in the Hugging Face repository.
        let remotePath: String
        /// Path inside the installed folder. Differs only for the joint,
        /// which FluidAudio's `.ultra` loader reads as JointDecisionv3.mlmodelc.
        let localPath: String
        let size: Int64
        let sha256: String
    }

    let name: String
    /// "owner/name" on Hugging Face; also the folder path below `models/`.
    let repository: String
    let revision: String
    let files: [File]

    var totalBytes: Int64 {
        files.reduce(0) { $0 + $1.size }
    }

    /// Base URL for pinned file downloads. Honors `HF_ENDPOINT` (standard
    /// Hugging Face mirror env var) or `huggingFaceMirrorURL` in UserDefaults
    /// so managed enterprise Macs can route through an internal mirror.
    var sourceBase: URL {
        Self.resolvedSourceBase(
            repository: repository,
            revision: revision,
            environment: ProcessInfo.processInfo.environment,
            defaults: .standard
        )
    }

    static func resolvedSourceBase(
        repository: String,
        revision: String,
        environment: [String: String],
        defaults: UserDefaults
    ) -> URL {
        let rawHost = [
            environment["HF_ENDPOINT"],
            defaults.string(forKey: "huggingFaceMirrorURL"),
        ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let baseString: String
        if let rawHost,
           let parsed = URL(string: rawHost),
           let scheme = parsed.scheme?.lowercased(),
           (scheme == "https" || scheme == "http"),
           parsed.host != nil {
            baseString = rawHost.hasSuffix("/") ? String(rawHost.dropLast()) : rawHost
        } else {
            baseString = "https://huggingface.co"
        }
        return URL(string: "\(baseString)/\(repository)/resolve/\(revision)/")!
    }
}

/// Express's model packages on disk. They live in the selected model storage
/// folder beside the Whisper models, in Hugging Face style paths, each pinned
/// to one repository revision: every file is checked against the size and
/// SHA-256 recorded here before it is used.
nonisolated enum ExpressModelStore {
    typealias File = ExpressModelPackage.File

    /// Fluid Speech Mini: everything `AsrModels.loadLocal(version: .ultra)`
    /// reads, plus the licence and notice its CC BY 4.0 attribution travels
    /// with. The revision benchmarked in gauntlet/asr_eval (2026-10-13).
    static let speech = ExpressModelPackage(
        name: "Fluid Speech Mini",
        repository: "FluidVoice-Labs/fluid-speech-mini-coreml",
        revision: "d81c3160dfe5a5e1f8f7267164a07d30617a3a1a",
        files: [
            file("Preprocessor.mlmodelc/analytics/coremldata.bin", 243, "c9beeb989c8d66f8be11df59bc6df277ec76cee404f6865b46243835ef562f6d"),
            file("Preprocessor.mlmodelc/coremldata.bin", 486, "dbde3f2300842c1fd51ef3ff948a0bcffe65ffd2dca10707f2509f32c1d65b1d"),
            file("Preprocessor.mlmodelc/metadata.json", 2_841, "2a98699e22d279dd37fa1d238aeb1c6db1df0d6fad687775324157689d8f3acf"),
            file("Preprocessor.mlmodelc/model.mil", 28_181, "4b8518a956450fec57f06c2a21bdffc26973f7f1fa6842fb38fe917f896b6b93"),
            file("Preprocessor.mlmodelc/weights/weight.bin", 491_072, "129b76e3aeafa8afa3ea76d995b964b145fe83700d579f6ff42c4c38fa0968ea"),
            file("Encoder.mlmodelc/analytics/coremldata.bin", 243, "3a3caa2c6aec983d94a5659eff09a00f77077147ea6726b8ddfdf022f0238ce9"),
            file("Encoder.mlmodelc/coremldata.bin", 427, "494d8e2ce30b37bcdf494b3ba7ddf6e1bc921b9a59e369a9efd44d013ca3bf7d"),
            file("Encoder.mlmodelc/metadata.json", 2_906, "1a2229e2cc4c271e4876715c9e36aef18bc7287e35690022c7f3939d85260ea9"),
            file("Encoder.mlmodelc/model.mil", 712_643, "f96b7707936ea7ce5517c5b0f5c15cc634006bc58af1fe2587ac5979dd180343"),
            file("Encoder.mlmodelc/weights/weight.bin", 233_096_704, "cf0b61022de8c698984a8c7185c2d093fa744694621881ff062c46fee2546131"),
            file("Decoder.mlmodelc/analytics/coremldata.bin", 243, "d4beee43a6eab29b2adcc298f2e8582e8fb79d5fe3aa9f1ab692ade681ca369d"),
            file("Decoder.mlmodelc/coremldata.bin", 491, "6094d06d05c1ca4599c7b13c9a4ca7c00826ee2396796cf3084ce602a9884468"),
            file("Decoder.mlmodelc/metadata.json", 3_373, "13fcb358af8b028703dc7f424fd149ce9524642de510f3d682b75d471b1a001d"),
            file("Decoder.mlmodelc/model.mil", 13_411, "4ccd8ecbc7eb59bed7ad38d471bf6b78ef52a24500bf64619c549ed45fbee4e9"),
            file("Decoder.mlmodelc/weights/weight.bin", 11_845_120, "d173e381488d07fd7648e2ccecbfb1bceff0457d75461550b26ba7fa2d23309a"),
            file("JointDecision.mlmodelc/analytics/coremldata.bin", 243, "9e767d69e1092b27b28d9f236b9cbcded58ff3891e320cba7855e2c24e803d69"),
            file("JointDecision.mlmodelc/coremldata.bin", 462, "284b235c08cd4769202af017f854deace69c0209c29f2253a2073bb68d58d38d"),
            file("JointDecision.mlmodelc/metadata.json", 2_790, "fe1ce083f9ff57524926a92fc264b0cf7d88f3ba9852f7acf9f59dcdf427e01f"),
            file("JointDecision.mlmodelc/model.mil", 7_547, "1109ce72f6d014a6b99e49b41e83b3082d7555d74a6275838e7cbea42a6bd0ee"),
            file("JointDecision.mlmodelc/weights/weight.bin", 6_350_284, "f991f65979c1b3fee3db39a645aa87e6bef1a304ed1816d074b17479bea797fc"),
            file("parakeet_vocab.json", 151_122, "7ec60e05f1b24480736ec0eed40900f4626bce1fa9a60fd700ec7e2a59198735"),
            file("config.json", 314, "5e6e1189fd8e9da59633b929a977c716d696b84aff6ab9b040423bc8b9c8b3be"),
            file("LICENSE", 18_657, "9ba9550ad48438d0836ddab3da480b3b69ffa0aac7b7878b5a0039e7ab429411"),
            file("NOTICE", 690, "05119420d65cf41d7434a83027c23f1360740d7e8c25d6b47263698ffe1f4c86"),
        ]
    )

    /// Cohere Transcribe 2.0 Nano (`Express Core`, default): 455.9M parameters,
    /// 14 global languages + auto-detect, bucketed ANE INT8 encoder with built-in
    /// 80 ms CTC and 10 ms word-boundary alignment heads + stateful MLState INT8
    /// decoder, Apache 2.0.
    static let speechCore = ExpressModelPackage(
        name: "Cohere Transcribe 2.0 Nano",
        repository: "theoyinbooke/cohere-transcribe-2.0-nano-coreml",
        revision: "c46c7c0bc1f2343059325e719c4b62c8dc06c532",
        files: [
            file("CohereDecoder_int8.mlmodelc/analytics/coremldata.bin", 243, "5c086ff8b9d63e2d0f7d55313adce2b016ecbcc199df985da5a853854222a594"),
            file("CohereDecoder_int8.mlmodelc/coremldata.bin", 1_774, "c4cf32635ed901152de678e57eaeaa60e183410fbc3e6491cbd35915fa8cdfca"),
            file("CohereDecoder_int8.mlmodelc/metadata.json", 28_214, "ee4a67137505fdcb7d734e3fd41952714a228f9e4450aa400013ac2948a2800b"),
            file("CohereDecoder_int8.mlmodelc/model.mil", 1_006_064, "eea53bf943582dfc6440fb96ee27f34aad128c90de72906709b9ae269023098a"),
            file("CohereDecoder_int8.mlmodelc/weights/weight.bin", 75_785_688, "c4da5cd35950602667c01431d16cd0907b91da702a5a30527b06123373996abb"),
            file("CohereEncoder_int8.mlmodelc/analytics/coremldata.bin", 243, "6f9f5f90d9823211c8053a0e72b18af0346f3beb54eccab6ce1510ba3a72db73"),
            file("CohereEncoder_int8.mlmodelc/coremldata.bin", 778, "282715d0b4bd7ad2f19777ddc46d2513e5d588570e8bea16e6a8bdd2c6c41bf3"),
            file("CohereEncoder_int8.mlmodelc/metadata.json", 14_468, "35ba90af83d6f8ad17477bea52a7c8d4e9af764534303868d1976bfafecc2cd8"),
            file("CohereEncoder_int8.mlmodelc/model.mil", 3_222_269, "4babeeda678a299d82c88994d24a7b4e709c5f7990a292348d8a3ca48a78305d"),
            file("CohereEncoder_int8.mlmodelc/weights/weight.bin", 381_983_808, "d51ad3ffc3bc9c2ce016c9f78fc29e55fe3f3b3ef709ca17571462dbab5a5f05"),
            file("README.md", 2_071, "3c1c8c1b85cab5ebc477aaea99927def0f98346fabd468445c8cb4aa761279b3"),
            file("alignment_vocab.json", 243_609, "31891bfa1fc5ac96a42eb3e32645a06260bd56aa504f04ed2765cac16988569a"),
            file("cohere_manifest.json", 682, "4b1ac277c40abc222e6a4831756ac3aa053024240beffa978b2d77788044b5e3"),
            file("mel_filters_128x257_f32.bin", 131_584, "bce5ec5f194a5913f6508cee5a85512e7bad2352db8fc28f5c6ff75af8b09137"),
            file("vocab.json", 305_745, "6789f3c260661ac352b06d88c68430256bb85d9f0a9e09ae94f016dd9d36b455"),
        ]
    )

    /// Fluid Speech Pro, the optional Express Fluid model: 0.63B parameters,
    /// 25 languages, the encoder in 8-bit weights. Same files and contract as
    /// Mini, so it loads the same way. The revision benchmarked in
    /// gauntlet/asr_eval/fluid_speech_pro_comparison.json (2026-11-13).
    static let speechPro = ExpressModelPackage(
        name: "Fluid Speech Pro",
        repository: "FluidVoice-Labs/fluid-speech-pro-coreml",
        revision: "3b9d38a93d606f84011e5a0a669b7ea146375a22",
        files: [
            file("Preprocessor.mlmodelc/analytics/coremldata.bin", 243, "886396da81b6b29d60d79d903bd5d1f00077a7a4323f40cd2e9214d4205d8e6b"),
            file("Preprocessor.mlmodelc/coremldata.bin", 429, "38f130eac9ffde8c684043d76e3eecdd3b6f9564d9efa59f7a87a34a272a4901"),
            file("Preprocessor.mlmodelc/metadata.json", 2_606, "c25d98c19a181b7fa65ee50c34f5066f67172c22f0bf116a42b59443ee4bc37d"),
            file("Preprocessor.mlmodelc/model.mil", 11_891, "71d4ad016334b3ad73ea7b69b6813feefe3b81f59e0b5e924f90f088cb02a7c9"),
            file("Preprocessor.mlmodelc/weights/weight.bin", 2_150_580, "44180071e400951080786feb46452bffc4fb26363a703655ebadb760c8ad4030"),
            file("Encoder.mlmodelc/analytics/coremldata.bin", 243, "ac53d09c1b1f7f00fd1a07a630d57c4193089b19fe0d3b1571a3ecf91be62aa4"),
            file("Encoder.mlmodelc/coremldata.bin", 427, "abfbc09cc0b8aba7911e38390390f1c5850e3665862238035052e015659ebb74"),
            file("Encoder.mlmodelc/metadata.json", 2_758, "cc74be4442be9fe7d6428aa238364d40e91d3c0ca4ce3cfa2f4fef4ad7a42cee"),
            file("Encoder.mlmodelc/model.mil", 621_903, "f71d68afe10e227c39d43af07c1aa1a88dd0eb2f63109a3e03711066e38a2e9d"),
            file("Encoder.mlmodelc/weights/weight.bin", 613_088_448, "4abdc3b4af2ff9b2843105f29677f0e674d2b08638b1ce6feac60876c235c659"),
            file("Decoder.mlmodelc/analytics/coremldata.bin", 243, "d172cb80cbf3a2cd768952557164db1b50b9c6aef16af3653d2fd7c03d9fe8e5"),
            file("Decoder.mlmodelc/coremldata.bin", 491, "5059c27aa8cc44eb735247d335e18da599d15e30d67b3d2d5633679fc5806f8a"),
            file("Decoder.mlmodelc/metadata.json", 3_311, "47ee2ad3514945b6ee3ccd4171ed3b2318e38f3b929e4398ce33b50aca606083"),
            file("Decoder.mlmodelc/model.mil", 11_823, "9d605291dfdaef07ef88b8d3dbf0702766f1ceea5649d5d6dee4d2322d8fa678"),
            file("Decoder.mlmodelc/weights/weight.bin", 23_604_992, "7b3e3a4e3fbb580ae990613915f8ea2309226d85999ae37120912b8352d1df9e"),
            file("JointDecision.mlmodelc/analytics/coremldata.bin", 243, "3dd0d66c51f69d683c587d5c88f3256d5e1690105ecf9d8ca4b0c2b8e1c883c7"),
            file("JointDecision.mlmodelc/coremldata.bin", 462, "febdb37a5ad1a119539c33cf68fac1c51f80f40f82c90b6ef312033191ff4063"),
            file("JointDecision.mlmodelc/metadata.json", 2_728, "36fa268dd3c132c7305bbe1f17b5891a00f91caf0a883782375c35a97e2f4ada"),
            file("JointDecision.mlmodelc/model.mil", 7_178, "618bc532db01d5d80da27d0137e4b50cf2f56dde54e0686a4a1e732d74c1a55c"),
            file("JointDecision.mlmodelc/weights/weight.bin", 12_642_764, "f0939e8807dded497926a7c3634af698557ec8b155d804f8f40e367e97f90849"),
            file("parakeet_vocab.json", 151_122, "7ec60e05f1b24480736ec0eed40900f4626bce1fa9a60fd700ec7e2a59198735"),
            file("config.json", 646, "b688c4d174c4fb043b368dad402ae91d4ae68cf2a53db42ff663340913c907db"),
            file("LICENSE", 18_657, "9ba9550ad48438d0836ddab3da480b3b69ffa0aac7b7878b5a0039e7ab429411"),
            file("NOTICE", 451, "fb46bca8b337792a755ec6c77e0e33ebd27d181f46540e4b88382d179942625c"),
        ]
    )

    /// Parakeet CTC 110M, the Word Boost model: everything
    /// `CtcModels.loadDirect` and `CtcTokenizer.load` read, plus the model
    /// card that carries its licence (CC BY 4.0, from NVIDIA's original).
    static let wordBoost = ExpressModelPackage(
        name: "Parakeet CTC 110M",
        repository: "FluidInference/parakeet-ctc-110m-coreml",
        revision: "accdafd8cf8a2ff1cabe3c11e54416b405d409aa",
        files: [
            file("MelSpectrogram.mlmodelc/analytics/coremldata.bin", 243, "22f2a8cba1de25c984050566b534a1d8caf22a82f9fe6c1c6f3149a0dd7e8ae3"),
            file("MelSpectrogram.mlmodelc/coremldata.bin", 330, "3a32ec67c76aa0aa2faef518413c311493e89aeb7fa11289fa4b8653ab8a160c"),
            file("MelSpectrogram.mlmodelc/metadata.json", 1_962, "5e11d21a65c02bcfc37db43e941978e5d60d59e0efeadfda08e41f33b4f835d3"),
            file("MelSpectrogram.mlmodelc/model.mil", 12_584, "0a7cb5693b39667295218bac5c7c09053f6bcd4b32699a83d06ac35d14ac6b79"),
            file("MelSpectrogram.mlmodelc/weights/weight.bin", 567_712, "0a89c055bfde9022029d3cc59a23e949385e063974460d8eaec3a7614c3eaaa8"),
            file("AudioEncoder.mlmodelc/analytics/coremldata.bin", 243, "8906c823e9bb3bf6b16d9f0308f98cd70573526333ad85dd767dc3f9ae6b25fa"),
            file("AudioEncoder.mlmodelc/coremldata.bin", 505, "a88b002b58193b4c31211754cdfdf220a85f9651dc61caf336ab84400cbc191a"),
            file("AudioEncoder.mlmodelc/metadata.json", 3_456, "4f288bfe5cbe867ef1e592cdae33578b2fe59ada69182fc12209879558f985c2"),
            file("AudioEncoder.mlmodelc/model.mil", 1_060_924, "2f84ef93a69115e55f3b5d8ce695b3c937de1833d4d229620634fae967cd587e"),
            file("AudioEncoder.mlmodelc/weights/weight.bin", 100_778_304, "af0734b4a5d7465ad9e8bb170f0c53c5e6b91ebb75a9bdf88d3f59ae4ad6aebd"),
            file("vocab.json", 16_086, "319d386eead79aadc80df9c3ecc8340d1a727efb7c02a8847eb940380dd61e1f"),
            file("tokenizer.json", 360_106, "9f7c517c0bf644b1b690ab037bab4d4c53aecd38e047e7154d011013ab9160db"),
            file("tokenizer_config.json", 632, "7a29ed0fec88768d8666d65be8dc00ae41a60c4b7758c4df99a912108e62a23a"),
            file("special_tokens_map.json", 279, "af8c98917af6cb493513e5f1f8a35efdc28fa82cac15b2bb5f065d64f8bc904d"),
            file("config.json", 121, "1fd77c83ea89285c242608d95a7992f146867481adc3938be730a064f3a63305"),
            file("README.md", 7_419, "1aa99e33e37d4d36f01f15b7d81f878a43a85210c184aebebf1f27d5a4c3b189"),
        ]
    )

    /// S1-mini by Superwhisper, for Polish: Qwen3 0.6B fine-tuned for
    /// dictation clean-up, run in-process by PolishEngine. Its own download,
    /// not part of Express; the licence and notice travel with it (Apache 2.0,
    /// credited as "S1-mini" by "Superwhisper"). The revision Orttakey uses.
    static let s1Mini = ExpressModelPackage(
        name: "S1-mini",
        repository: "superwhisper/s1-mini-GGUF",
        revision: "34add00a48a2e5d24e5a4ee5405a99620a3a240c",
        files: [
            file("s1-mini-q4_k_m.gguf", 484_219_808, "3b41ebe2502cbd03e811d5d16b022f5ab551eda58d62597d152f89535003c634"),
            file("LICENSE", 12_033, "f715982df6ce767ae64864d74b95644e5d658aab54717dbceeb252eb3cbcb421"),
            file("NOTICE", 507, "6eb1e98a0d0046dd1b71da19d3b64ebccc12622e7d62e5efcad10298b4d66292"),
        ]
    )

    /// OrttaKey Polish Pro v3: Qwen3-0.6B 28L pruned to 32k vocab (473M params,
    /// Q4_K_M with in-domain imatrix, 291 MB), fine-tuned for dictation polish
    /// and voice edits with `[Words:]` personal vocabulary hints. Run
    /// in-process by PolishEngine on Metal GPU.
    static let polishProV3 = ExpressModelPackage(
        name: "OrttaKey Polish Pro v3",
        repository: "theoyinbooke/orttakey-polish-pro-GGUF",
        revision: "0edce449469e73134d128a5a61271a631f768d7e",
        files: [
            file("orttakey-polish-pro-v3-q4_k_m.gguf", 291_122_848, "e58b6eb7c2f2cb9a27ad83b7483d2a4cde373229b8db40518e2f24abe33a5fe7"),
            file("README.md", 2_094, "01f4a0487d2c3ec2fbed923334f1772c6c6442353507155c754c59ab261e262c"),
        ]
    )

    /// Silero VAD, which tells hands-free dictation when you've stopped
    /// talking (HandsFreeAutoStopPolicy). About 1 MB, for every engine, not
    /// only Express. The model card carries its MIT licence.
    static let voiceDetector = ExpressModelPackage(
        name: "Silero VAD",
        repository: "FluidInference/silero-vad-coreml",
        revision: "b419383c55c110e2c9271fa6ee0ea83d03c70d96",
        files: [
            file("silero-vad-unified-256ms-v6.2.1.mlmodelc/analytics/coremldata.bin", 243, "8067594eb3126ab8318af507f0c00cabfed40d5fedb8a0ee5075dd02e903d909"),
            file("silero-vad-unified-256ms-v6.2.1.mlmodelc/coremldata.bin", 625, "7db35a4fd995222a7fb0129713473b15d1462572ab4a2e5e4d56bcaad9e40f41"),
            file("silero-vad-unified-256ms-v6.2.1.mlmodelc/metadata.json", 3_335, "2740be542c611e1ba358e1849b4e265c65cdf0b17192767e1e5de86a31ac94d6"),
            file("silero-vad-unified-256ms-v6.2.1.mlmodelc/model.mil", 176_918, "c6a9d1bf22d413265da0a07a1d14151c3ea2fad296b3aa5859275b33ef1c3270"),
            file("silero-vad-unified-256ms-v6.2.1.mlmodelc/weights/weight.bin", 882_304, "53ecc8b5081146140ab654c89109cf001f2183abddd7a2411c5081feeffff063"),
            file("README.md", 2_472, "c31dbec3e24a014a51fc06c645b3cb04897c97ecdbad9a90645466019c933ef4"),
        ]
    )

    /// Default Express model's packages (`Express Core` + Word Boost).
    static let packages = packages(for: .defaultModel)

    /// Everything turning Express on downloads by default.
    static var totalBytes: Int64 {
        totalBytes(for: .defaultModel)
    }

    static func speech(for model: ExpressModel) -> ExpressModelPackage {
        switch model {
        case .mini: return speech
        case .core: return speechCore
        case .pro: return speechPro
        }
    }

    /// The speech model and Word Boost: everything `model` needs.
    static func packages(for model: ExpressModel) -> [ExpressModelPackage] {
        [speech(for: model), wordBoost]
    }

    static func totalBytes(for model: ExpressModel) -> Int64 {
        packages(for: model).reduce(0) { $0 + $1.totalBytes }
    }

    /// Every Express package, all three speech models included.
    static let allPackages = [speech, speechCore, speechPro, wordBoost]

    /// `<storage base>/models/<owner>/<name>`, e.g.
    /// `models/FluidVoice-Labs/fluid-speech-mini-coreml`.
    static func folder(for package: ExpressModelPackage = speech, in storageBase: URL) -> URL {
        storageBase
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(package.repository, isDirectory: true)
    }

    /// Every file present at its recorded size. Checksums are verified once,
    /// at install; this check runs before each load and must stay cheap.
    static func isInstalled(
        _ package: ExpressModelPackage = speech,
        in storageBase: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let folder = folder(for: package, in: storageBase)
        return package.files.allSatisfy { file in
            let path = folder.appendingPathComponent(file.localPath).path
            let size = (try? fileManager.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
            return size == file.size
        }
    }

    /// Installs every package that is not already on disk, reporting progress
    /// across all of them.
    @concurrent
    static func installMissing(
        for model: ExpressModel = .defaultModel,
        into storageBase: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let missing = packages(for: model).filter { !isInstalled($0, in: storageBase) }
        let total = Double(missing.reduce(0) { $0 + $1.totalBytes })
        var done: Int64 = 0
        for package in missing {
            let base = done
            try await install(package, into: storageBase) { fraction in
                progress(min(1, (Double(base) + fraction * Double(package.totalBytes)) / max(total, 1)))
            }
            done += package.totalBytes
        }
        progress(1)
    }

    /// Deterministic resumable staging folder beside `destination` for `package`.
    static func stagingFolder(for package: ExpressModelPackage, in storageBase: URL) -> URL {
        let destination = folder(for: package, in: storageBase)
        let revTag = String(package.revision.prefix(12))
        return destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).partial-\(revTag)", isDirectory: true)
    }

    /// Downloads one package's pinned revision into a resumable staging folder
    /// beside the final one, verifies every file, then atomically moves the
    /// folder into place.
    ///
    /// - Reuses one `URLSession` across all files (no repeated TLS/proxy handshakes).
    /// - Disables HTTP/3 (QUIC) to avoid UDP-443 blackholing on managed corporate firewalls.
    /// - Streams directly into `.part` files on the target volume with HTTP `Range`
    ///   resume + stall detection + automatic retries, so interrupted large downloads
    ///   (613 MB Fluid Pro / 291 MB Polish Pro v3) pick up where they left off.
    /// - Removes the staging folder on checksum mismatch or successful install.
    @concurrent
    static func install(
        _ package: ExpressModelPackage,
        into storageBase: URL,
        sourceBase: URL? = nil,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let fileManager = FileManager.default
        let destination = folder(for: package, in: storageBase)
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = stagingFolder(for: package, in: storageBase)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)

        let source = sourceBase ?? package.sourceBase
        let total = Double(max(package.totalBytes, 1))
        let downloader = ExpressFileDownloader()
        defer { downloader.invalidate() }

        var completed: Int64 = 0
        // Credit files already verified in a previous resumable attempt first
        // so the progress bar immediately reflects resumed work.
        var verifiedPaths: Set<String> = []
        for file in package.files {
            let target = staging.appendingPathComponent(file.localPath)
            if verify(target, size: file.size, sha256: file.sha256) {
                verifiedPaths.insert(file.localPath)
                completed += file.size
            }
        }
        progress(min(1, Double(completed) / total))

        for file in package.files {
            try Task.checkCancellation()
            if verifiedPaths.contains(file.localPath) {
                continue
            }
            let target = staging.appendingPathComponent(file.localPath)
            try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let base = completed
            let fileURL = source.appendingPathComponent(file.remotePath)
            try await downloader.fetchWithRetry(
                fileURL,
                to: target,
                expectedSize: file.size,
                fileLabel: file.remotePath,
                onBytes: { written in
                    let clamped = min(written, file.size)
                    progress(min(1, Double(base + clamped) / total))
                }
            )
            guard verify(target, size: file.size, sha256: file.sha256) else {
                try? fileManager.removeItem(at: staging)
                throw ExpressModelStoreError.verificationFailed(file: file.remotePath)
            }
            completed += file.size
            progress(min(1, Double(completed) / total))
        }

        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.moveItem(at: staging, to: destination)
        Logger.model.info("\(package.name, privacy: .public) installed at \(destination.path, privacy: .public)")
    }

    /// Removes every Express package (Lite, Core, Fluid, Word Boost) and any
    /// leftover resumable `.partial-*` staging folders.
    @concurrent
    static func remove(from storageBase: URL) async throws {
        let fileManager = FileManager.default
        for package in allPackages {
            let folder = folder(for: package, in: storageBase)
            if fileManager.fileExists(atPath: folder.path) {
                try fileManager.removeItem(at: folder)
            }
            let staging = stagingFolder(for: package, in: storageBase)
            if fileManager.fileExists(atPath: staging.path) {
                try? fileManager.removeItem(at: staging)
            }
        }
    }

    /// Size and SHA-256, hashed in 1 MB chunks so a 233 MB weight file is
    /// never held in memory at once.
    static func verify(_ url: URL, size: Int64, sha256: String) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.size] as? NSNumber)?.int64Value == size,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return digest == sha256.lowercased()
    }

    private static func file(_ remotePath: String, _ size: Int64, _ sha256: String) -> File {
        let localPath = remotePath.replacingOccurrences(
            of: "JointDecision.mlmodelc/",
            with: "JointDecisionv3.mlmodelc/"
        )
        return File(remotePath: remotePath, localPath: localPath, size: size, sha256: sha256)
    }
}

/// Managed-network-resilient file downloader shared across all files in one
/// package install:
/// - Single `ephemeral` `URLSession` (inherits macOS/MDM system proxy settings,
///   no URLCache disk thrashing, `waitsForConnectivity = false`, 30s request timeout).
/// - Forces HTTP/2 over TCP (`assumesHTTP3Capable = false`) to avoid silent
///   UDP-443 QUIC blackholing on corporate firewalls (Zscaler, Netskope, etc.).
/// - Streams directly to `<destination>.part` on the target volume with HTTP
///   `Range` resume, active stall watchdog, captive-portal HTML detection, and
///   lock-protected continuation state so cancellation can never race or hang.
nonisolated final class ExpressFileDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let defaultMaxAttempts = 4
    static let defaultStallTimeout: TimeInterval = 25

    private struct Transfer {
        let partURL: URL
        let destination: URL
        let fileLabel: String
        let expectedSize: Int64
        let onBytes: @Sendable (Int64) -> Void
        var requestedOffset: Int64
        var writtenBytes: Int64
        var fileHandle: FileHandle?
        var lastProgressAt: Date
        var activeHost: String
        var terminalError: Error?
        var stalled: Bool = false
        var continuation: CheckedContinuation<Void, Error>?
        var completed: Result<Void, Error>?
    }

    private let lock = OSAllocatedUnfairLock<[Int: Transfer]>(initialState: [:])
    private let stallTimeout: TimeInterval
    private let maxAttempts: Int
    private var session: URLSession!

    init(
        configuration: URLSessionConfiguration? = nil,
        stallTimeout: TimeInterval = ExpressFileDownloader.defaultStallTimeout,
        maxAttempts: Int = ExpressFileDownloader.defaultMaxAttempts
    ) {
        self.stallTimeout = stallTimeout
        self.maxAttempts = max(1, maxAttempts)
        super.init()
        let config = configuration ?? Self.makeSessionConfiguration()
        self.session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3_600
        config.httpMaximumConnectionsPerHost = 4
        config.httpShouldSetCookies = false
        config.httpAdditionalHeaders = [
            "User-Agent": "Orttaai/1.0 (macOS)",
        ]
        return config
    }

    func invalidate() {
        session.finishTasksAndInvalidate()
    }

    func fetchWithRetry(
        _ source: URL,
        to destination: URL,
        expectedSize: Int64,
        fileLabel: String,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws {
        if source.isFileURL {
            try copyLocalFile(source, to: destination, onBytes: onBytes)
            return
        }

        let partURL = destination.appendingPathExtension("part")
        var lastError: Error?

        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            let existingSize = Self.fileSize(at: partURL)
            if existingSize > expectedSize {
                try? FileManager.default.removeItem(at: partURL)
            } else if existingSize == expectedSize, expectedSize > 0 {
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: partURL, to: destination)
                onBytes(expectedSize)
                return
            }

            let offset = Self.fileSize(at: partURL)
            if offset > 0 {
                onBytes(offset)
            }

            do {
                try await fetchOnce(
                    source,
                    partURL: partURL,
                    to: destination,
                    offset: offset,
                    expectedSize: expectedSize,
                    fileLabel: fileLabel,
                    onBytes: onBytes
                )
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let classified = Self.classify(error: error, fileLabel: fileLabel, host: source.host ?? "huggingface.co")
                lastError = classified
                guard attempt < maxAttempts, Self.isRetryable(classified) else {
                    throw classified
                }
                let delaySeconds = min(8.0, pow(2.0, Double(attempt - 1)))
                Logger.model.warning(
                    "Download attempt \(attempt, privacy: .public)/\(self.maxAttempts, privacy: .public) for \(fileLabel, privacy: .public) failed (\(classified.localizedDescription, privacy: .public)); retrying in \(Int(delaySeconds), privacy: .public)s"
                )
                try await Task.sleep(for: .seconds(delaySeconds))
            }
        }

        throw lastError ?? ExpressModelStoreError.stalled(file: fileLabel, host: source.host ?? "huggingface.co")
    }

    private func copyLocalFile(
        _ source: URL,
        to destination: URL,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) throws {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: destination)
        try fileManager.copyItem(at: source, to: destination)
        onBytes(Self.fileSize(at: destination))
    }

    private func fetchOnce(
        _ source: URL,
        partURL: URL,
        to destination: URL,
        offset: Int64,
        expectedSize: Int64,
        fileLabel: String,
        onBytes: @escaping @Sendable (Int64) -> Void
    ) async throws {
        var request = URLRequest(url: source)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        request.assumesHTTP3Capable = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 {
            request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }

        let task = session.dataTask(with: request)
        let id = task.taskIdentifier
        let initialHost = source.host ?? "huggingface.co"

        lock.withLock {
            $0[id] = Transfer(
                partURL: partURL,
                destination: destination,
                fileLabel: fileLabel,
                expectedSize: expectedSize,
                onBytes: onBytes,
                requestedOffset: offset,
                writtenBytes: offset,
                fileHandle: nil,
                lastProgressAt: Date(),
                activeHost: initialHost
            )
        }

        let watchdog = Task { [weak self] in
            guard let self else { return }
            let pollInterval = min(2.0, max(0.05, self.stallTimeout / 4.0))
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(pollInterval))
                guard !Task.isCancelled else { return }
                let shouldCancel: Bool = self.lock.withLock { map in
                    guard var transfer = map[id], transfer.completed == nil else { return false }
                    if Date().timeIntervalSince(transfer.lastProgressAt) >= self.stallTimeout {
                        transfer.stalled = true
                        transfer.terminalError = ExpressModelStoreError.stalled(
                            file: transfer.fileLabel,
                            host: transfer.activeHost
                        )
                        map[id] = transfer
                        return true
                    }
                    return false
                }
                if shouldCancel {
                    task.cancel()
                    return
                }
            }
        }
        defer { watchdog.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let earlyResult: Result<Void, Error>? = lock.withLock { map in
                    guard var transfer = map[id] else { return .failure(CancellationError()) }
                    if let completed = transfer.completed {
                        map.removeValue(forKey: id)
                        return completed
                    }
                    transfer.continuation = continuation
                    map[id] = transfer
                    return nil
                }
                if let earlyResult {
                    continuation.resume(with: earlyResult)
                    return
                }
                task.resume()
            }
        } onCancel: {
            task.cancel()
            let cont: CheckedContinuation<Void, Error>? = lock.withLock { map in
                guard var transfer = map[id] else { return nil }
                try? transfer.fileHandle?.close()
                transfer.fileHandle = nil
                if let c = transfer.continuation {
                    map.removeValue(forKey: id)
                    return c
                }
                transfer.completed = .failure(CancellationError())
                map[id] = transfer
                return nil
            }
            cont?.resume(throwing: CancellationError())
        }
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var updated = request
        updated.assumesHTTP3Capable = false
        updated.cachePolicy = .reloadIgnoringLocalCacheData
        updated.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let id = task.taskIdentifier
        let offset: Int64? = lock.withLock { map in
            guard var transfer = map[id] else { return nil }
            if let host = request.url?.host, !host.isEmpty {
                transfer.activeHost = host
            }
            transfer.lastProgressAt = Date()
            map[id] = transfer
            return transfer.requestedOffset
        }
        if let offset, offset > 0 {
            updated.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
        }
        completionHandler(updated)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let id = dataTask.taskIdentifier
        let responseHost = response.url?.host ?? dataTask.originalRequest?.url?.host ?? "huggingface.co"

        let disposition: URLSession.ResponseDisposition = lock.withLock { map in
            guard var transfer = map[id] else { return .cancel }
            transfer.activeHost = responseHost
            transfer.lastProgressAt = Date()

            if let http = response as? HTTPURLResponse {
                let status = http.statusCode
                if status == 407 {
                    transfer.terminalError = ExpressModelStoreError.blockedByNetwork(
                        file: transfer.fileLabel,
                        host: responseHost,
                        detail: "Proxy authentication required (HTTP 407)"
                    )
                    map[id] = transfer
                    return .cancel
                }
                if status == 403 {
                    transfer.terminalError = ExpressModelStoreError.blockedByNetwork(
                        file: transfer.fileLabel,
                        host: responseHost,
                        detail: "Access denied by firewall or proxy (HTTP 403)"
                    )
                    map[id] = transfer
                    return .cancel
                }
                if status == 416 {
                    // Requested range past EOF (e.g. corrupt/oversized .part) — reset .part and fail to trigger retry.
                    try? FileManager.default.removeItem(at: transfer.partURL)
                    transfer.terminalError = ExpressModelStoreError.downloadFailed(
                        file: transfer.fileLabel,
                        status: status
                    )
                    map[id] = transfer
                    return .cancel
                }
                guard status == 200 || status == 206 else {
                    transfer.terminalError = ExpressModelStoreError.downloadFailed(
                        file: transfer.fileLabel,
                        status: status
                    )
                    map[id] = transfer
                    return .cancel
                }
                let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                let expectsHTML = transfer.fileLabel.lowercased().hasSuffix(".html")
                    || transfer.fileLabel.lowercased().hasSuffix(".htm")
                if !expectsHTML && contentType.contains("text/html") {
                    transfer.terminalError = ExpressModelStoreError.blockedByNetwork(
                        file: transfer.fileLabel,
                        host: responseHost,
                        detail: "Network returned a web page instead of the model file (Wi-Fi sign-in or firewall block)"
                    )
                    map[id] = transfer
                    return .cancel
                }

                // If we asked for a Range offset but the server/proxy returned
                // 200 OK instead of 206 Partial Content, restart from byte 0.
                let append = (status == 206 && transfer.requestedOffset > 0)
                do {
                    if !append || !FileManager.default.fileExists(atPath: transfer.partURL.path) {
                        FileManager.default.createFile(atPath: transfer.partURL.path, contents: nil)
                        transfer.writtenBytes = 0
                    }
                    let handle = try FileHandle(forWritingTo: transfer.partURL)
                    if append {
                        try handle.seekToEnd()
                    } else {
                        try handle.truncate(atOffset: 0)
                    }
                    transfer.fileHandle = handle
                } catch {
                    transfer.terminalError = error
                    map[id] = transfer
                    return .cancel
                }
            } else {
                do {
                    FileManager.default.createFile(atPath: transfer.partURL.path, contents: nil)
                    let handle = try FileHandle(forWritingTo: transfer.partURL)
                    try handle.truncate(atOffset: 0)
                    transfer.writtenBytes = 0
                    transfer.fileHandle = handle
                } catch {
                    transfer.terminalError = error
                    map[id] = transfer
                    return .cancel
                }
            }

            map[id] = transfer
            return .allow
        }

        completionHandler(disposition)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        let progressUpdate: ((@Sendable (Int64) -> Void), Int64)? = lock.withLock { map in
            guard var transfer = map[id], let handle = transfer.fileHandle else { return nil }
            do {
                try handle.write(contentsOf: data)
                transfer.writtenBytes += Int64(data.count)
                transfer.lastProgressAt = Date()
                map[id] = transfer
                return (transfer.onBytes, transfer.writtenBytes)
            } catch {
                transfer.terminalError = error
                map[id] = transfer
                dataTask.cancel()
                return nil
            }
        }
        if let (onBytes, written) = progressUpdate {
            onBytes(written)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        let outcome: (CheckedContinuation<Void, Error>?, Result<Void, Error>)? = lock.withLock { map in
            guard var transfer = map[id] else { return nil }
            try? transfer.fileHandle?.close()
            transfer.fileHandle = nil

            let result: Result<Void, Error>
            if let terminal = transfer.terminalError {
                result = .failure(terminal)
            } else if let error {
                result = .failure(Self.classify(error: error, fileLabel: transfer.fileLabel, host: transfer.activeHost))
            } else {
                do {
                    try? FileManager.default.removeItem(at: transfer.destination)
                    try FileManager.default.moveItem(at: transfer.partURL, to: transfer.destination)
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
            }

            if let cont = transfer.continuation {
                map.removeValue(forKey: id)
                return (cont, result)
            }
            transfer.completed = result
            map[id] = transfer
            return (nil, result)
        }
        if let (cont, result) = outcome, let cont {
            cont.resume(with: result)
        }
    }

    // MARK: - Helpers

    private static func fileSize(at url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func classify(error: Error, fileLabel: String, host: String) -> Error {
        if error is ExpressModelStoreError || error is CancellationError {
            return error
        }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return error }
        switch nsError.code {
        case NSURLErrorTimedOut:
            return ExpressModelStoreError.stalled(file: fileLabel, host: host)
        case NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateNotYetValid,
             NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired,
             NSURLErrorSecureConnectionFailed:
            return ExpressModelStoreError.tlsFailure(host: host, detail: nsError.localizedDescription)
        case NSURLErrorCancelled:
            return CancellationError()
        default:
            return error
        }
    }

    static func isRetryable(_ error: Error) -> Bool {
        if let storeError = error as? ExpressModelStoreError {
            switch storeError {
            case .stalled:
                return true
            case .downloadFailed(_, let status):
                return status == 408 || status == 416 || status == 429 || (500..<600).contains(status)
            case .blockedByNetwork, .tlsFailure, .verificationFailed:
                return false
            }
        }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch nsError.code {
        case NSURLErrorTimedOut,
             NSURLErrorCannotFindHost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorResourceUnavailable,
             NSURLErrorInternationalRoamingOff,
             NSURLErrorDataNotAllowed:
            return true
        default:
            return false
        }
    }
}

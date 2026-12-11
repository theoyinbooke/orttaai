// ExpressEngine.swift
// Orttaai

import ExpressAudio
import Foundation

/// The speech model Express runs.
/// - `mini` ("Express Lite"): Fluid Speech Mini — compact 241 MB, English only.
/// - `core` ("Express Core", default): Cohere Transcribe 2.0 Nano — 440 MB
///   bucketed ANE + MLState Core ML with built-in alignment heads, 14 global
///   languages + automatic language detection, Apache 2.0.
/// - `pro` ("Express Fluid"): Fluid Speech Pro — 622 MB, 25 European languages.
nonisolated enum ExpressModel: String, CaseIterable, Sendable {
    case mini
    case core
    case pro

    /// Default Express model for new installs.
    static let defaultModel: ExpressModel = .core

    /// The id TranscriptionService loads this model under. It is never a
    /// WhisperKit variant, and never stored as `activeModelId` or
    /// `selectedModelId`: those keep naming the Whisper model Express falls
    /// back to.
    var modelID: String {
        switch self {
        case .mini: return "fluid-speech-mini"
        case .core: return "cohere-transcribe-2.0-nano"
        case .pro: return "fluid-speech-pro"
        }
    }

    var displayName: String {
        switch self {
        case .mini: return "Fluid Speech Mini"
        case .core: return "Cohere Transcribe 2.0 Nano"
        case .pro: return "Fluid Speech Pro"
        }
    }

    /// The name Settings shows: "Express Lite", "Express Core", or "Express Fluid".
    var productName: String {
        switch self {
        case .mini: return "Express Lite"
        case .core: return "Express Core"
        case .pro: return "Express Fluid"
        }
    }

    /// Attribution credit line.
    var attribution: String {
        switch self {
        case .mini: return "\(displayName) by FluidVoice"
        case .core: return "\(displayName) by Cohere"
        case .pro: return "\(displayName) by FluidVoice"
        }
    }

    /// Dictation languages this model was trained and measured on.
    /// `core` covers 14 global languages and automatic language detection ("auto").
    /// `pro` covers 25 European languages (explicit language selection).
    /// `mini` covers English only.
    var languages: Set<String> {
        switch self {
        case .mini:
            return ["en"]
        case .core:
            return [
                "auto", "ar", "de", "el", "en", "es", "fr", "it",
                "ja", "ko", "nl", "pl", "pt", "vi", "zh",
            ]
        case .pro:
            return [
                "en", "bg", "hr", "cs", "da", "nl", "et", "fi", "fr", "de", "el", "hu", "it",
                "lv", "lt", "mt", "pl", "pt", "ro", "sk", "sl", "es", "sv", "ru", "uk",
            ]
        }
    }

    func supportsLanguage(_ language: String) -> Bool {
        languages.contains(language)
    }

    init?(modelID: String) {
        guard let model = Self.allCases.first(where: { $0.modelID == modelID }) else { return nil }
        self = model
    }
}

/// Express: Apple Neural Engine speech recognition (`Express Core` via Cohere
/// Transcribe 2.0 Nano Core ML, plus `Express Lite` and `Express Fluid` via
/// FluidAudio). All three models require macOS 15 (Core ML `MLState` / ANE
/// packages), so every Express code path sits behind this gate and the app
/// keeps running, with Express hidden, on 14.6.
nonisolated enum ExpressEngine {
    /// Core's model id, the default Express model.
    static let modelID = ExpressModel.defaultModel.modelID
    static let displayName = ExpressModel.defaultModel.displayName
    static let attribution = ExpressModel.defaultModel.attribution

    /// Whether `modelID` names any Express model (Lite, Core, or Fluid).
    static func isModelID(_ modelID: String) -> Bool {
        ExpressModel(modelID: modelID) != nil
    }

    /// Word Boost's model and the number formatter are English, so they
    /// only run on English dictation.
    static func usesEnglishPostProcessing(language: String) -> Bool {
        language == "en"
    }

    static let minimumOSVersion = OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0)

    /// Whether this Mac can run Express. Settings hides Express when false.
    static var isSupported: Bool {
        isSupported(on: ProcessInfo.processInfo.operatingSystemVersion)
    }

    static func isSupported(on version: OperatingSystemVersion) -> Bool {
        (version.majorVersion, version.minorVersion, version.patchVersion)
            >= (minimumOSVersion.majorVersion, minimumOSVersion.minorVersion, minimumOSVersion.patchVersion)
    }

    /// Whether the default Express model (`core`) covers `language`.
    static func supportsLanguage(_ language: String) -> Bool {
        ExpressModel.defaultModel.supportsLanguage(language)
    }

    /// Fluid Speech Mini and Pro load through FluidAudio as `.ultra`: the same
    /// encoder, decoder and joint contract, with the joint installed as
    /// JointDecisionv3.mlmodelc. Always load with `AsrModels.loadLocal`;
    /// `load(from:)` downloads the version's own repository beside the folder.
    @available(macOS 15, *)
    static let modelVersion: AsrModelVersion = .ultra
}

extension Notification.Name {
    /// Posted when a dictation could not load Express and used Whisper
    /// instead. The object is the load error's description.
    static let expressEngineDidFallBack = Notification.Name("Orttaai.expressEngineDidFallBack")
}

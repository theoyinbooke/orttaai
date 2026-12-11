// S1MiniPolishRow.swift
// Orttaai

import SwiftUI

/// Settings > Model > AI Features > Text Polish, when a built-in GGUF model
/// (`OrttaKey Polish Pro v3` or `S1-mini`) is the engine: its direct
/// Hugging Face download, whether it's loaded, and its license note.
struct S1MiniPolishRow: View {
    let controller: S1MiniPolishController
    let model: BuiltInPolishModel

    init(controller: S1MiniPolishController, model: BuiltInPolishModel = .polishProV3) {
        self.controller = controller
        self.model = model
    }

    private var downloadSizeText: String {
        ByteCountFormatter.string(
            fromByteCount: model.package.totalBytes,
            countStyle: .file
        )
    }

    private var modelStatus: S1MiniStatus {
        controller.status(for: model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            SettingsRow(
                title: model.displayName,
                info: "\(model.shortDescription) Downloaded once, \(downloadSizeText)."
            ) {
                accessory
            }

            if case .downloading(let progress) = modelStatus {
                let totalBytes = model.package.totalBytes
                let downloadedText = ByteCountFormatter.string(
                    fromByteCount: Int64((Double(totalBytes) * max(0, min(progress, 1))).rounded()),
                    countStyle: .file
                )
                let label = progress < 0.005
                    ? "Connecting to download \(model.displayName)…"
                    : "Downloading \(model.displayName)… \(downloadedText) of \(downloadSizeText) (\(Int(progress * 100))%)"
                HStack(alignment: .center, spacing: Spacing.sm) {
                    ProgressView(value: max(0, min(progress, 1))) {
                        Text(label)
                            .font(.Orttaai.caption)
                            .foregroundStyle(Color.Orttaai.textSecondary)
                    }
                    .tint(Color.Orttaai.accent)

                    Button("Cancel") {
                        controller.cancelInstall(model)
                    }
                    .buttonStyle(OrttaaiButtonStyle(.ghost, size: .small))
                }
            }

            if case .failed(let message) = modelStatus {
                SettingsNotice(kind: .error, message: "\(model.displayName) couldn't start: \(message)")
            }

            SettingsFootnote(model.footnote)
        }
        .task(id: model) {
            await controller.refresh(for: model)
        }
    }

    @ViewBuilder
    private var accessory: some View {
        switch modelStatus {
        case .checking:
            ProgressView().controlSize(.small)
        case .notInstalled:
            Button("Download \(downloadSizeText)") {
                controller.startInstall(model)
            }
            .buttonStyle(OrttaaiButtonStyle(.primary, size: .small))
        case .failed:
            Button("Retry") {
                controller.startInstall(model)
            }
            .buttonStyle(OrttaaiButtonStyle(.primary, size: .small))
        case .downloading(let progress):
            Text("\(Int(progress * 100))%")
                .font(.Orttaai.caption)
                .monospacedDigit()
                .foregroundStyle(Color.Orttaai.textSecondary)
        case .loading:
            Text("Loading…")
                .font(.Orttaai.caption)
                .foregroundStyle(Color.Orttaai.textSecondary)
        case .installed:
            Text("Downloaded")
                .font(.Orttaai.caption)
                .foregroundStyle(Color.Orttaai.textSecondary)
        case .ready:
            Label("Ready", systemImage: "checkmark.circle.fill")
                .font(.Orttaai.caption)
                .foregroundStyle(Color.Orttaai.success)
        }
    }
}

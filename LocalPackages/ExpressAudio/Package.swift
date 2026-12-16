// swift-tools-version: 6.2
import PackageDescription

// The app depends on FluidAudio through this package because Xcode project
// package references cannot choose package traits. Express runs speech
// recognition only (all FluidAudio traits off, avoiding Pocket TTS / ESpeakNG
// and NemoTextProcessing bloat), while Coach's natural voices run Gradium's
// Phonon 13.3M on Apple Neural Engine through xn-ptts 0.9.0.
let package = Package(
    name: "ExpressAudio",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ExpressAudio", targets: ["ExpressAudio"]),
    ],
    dependencies: [
        // The revision every gauntlet/asr_eval benchmark ran on.
        .package(
            url: "https://github.com/FluidInference/FluidAudio.git",
            revision: "c79c4106b954f81205113c3343e5a7e59a1089b5",
            traits: []
        ),
        // Gradium Phonon 13.3M Core ML ANE streaming TTS runtime (MIT / Apache-2.0).
        .package(
            url: "https://github.com/gradium-ai/xn-ptts.git",
            exact: "0.9.0"
        ),
    ],
    targets: [
        .target(
            name: "ExpressAudio",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "ptts", package: "xn-ptts"),
            ]
        ),
    ]
)

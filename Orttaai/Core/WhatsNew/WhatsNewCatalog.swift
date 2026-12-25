// WhatsNewCatalog.swift
// Orttaai

import Foundation

/// The picture at the top of a What's New card, drawn in vectors.
nonisolated enum WhatsNewArt: Hashable, Sendable {
    /// A milestone badge with rays.
    case milestones
    /// A misheard word fixed to the right one.
    case learning
    /// The sidebar's download ring.
    case updates
    /// Any SF Symbol, in the accent rings, for a highlight without its own picture.
    case symbol(String)
}

nonisolated struct WhatsNewItem: Identifiable, Hashable, Sendable {
    let id: String
    /// Short: about four words.
    let title: String
    /// One or two sentences.
    let detail: String
    let art: WhatsNewArt
}

nonisolated struct WhatsNewRelease: Hashable, Sendable {
    let version: String
    let items: [WhatsNewItem]
}

/// What's New for each release, newest first. Every release adds an entry
/// before it ships (scripts/release_dmg.sh refuses one without it): at most
/// three highlights, the ones people will notice, in plain words. See
/// docs/whats-new.md.
nonisolated enum WhatsNewCatalog {
    static let maxItems = 3
    static let maxTitleLength = 32
    static let maxDetailLength = 140

    static let releases: [WhatsNewRelease] = [
        WhatsNewRelease(version: "1.26.1", items: [
            WhatsNewItem(
                id: "1.26.1-safe-dictations",
                title: "Your words are kept",
                detail: "If Orttaai quits while polishing, your dictation is waiting in History, unpolished, the next time it opens.",
                art: .symbol("checkmark.shield")
            ),
            WhatsNewItem(
                id: "1.26.1-external-drive",
                title: "Steadier on external drives",
                detail: "With models on an external drive, a brief disconnect no longer crashes Orttaai while it polishes.",
                art: .symbol("externaldrive")
            ),
        ]),
        WhatsNewRelease(version: "1.26.0", items: [
            WhatsNewItem(
                id: "1.26.0-faster-polish",
                title: "Faster, sharper Polish Pro v3",
                detail: "Built-in Polish Pro v3 runs 35% faster, ranks hints by usage, preserves casing, and catches dropped clauses or garbled words.",
                art: .symbol("sparkles")
            ),
            WhatsNewItem(
                id: "1.26.0-phonon-13m",
                title: "Phonon 13.3M Coach voices",
                detail: "Coach voices now run Phonon 13.3M on Apple Neural Engine: 2x faster, clearer numbers, and 34 MB instead of 700 MB.",
                art: .symbol("waveform")
            ),
            WhatsNewItem(
                id: "1.26.0-steady-link",
                title: "Wi-Fi Link stays connected",
                detail: "Orttaai Link keeps port 47821 across restarts and refreshes discovery after sleep so Windows and Linux PCs stay synced.",
                art: .symbol("wifi")
            ),
        ]),
        WhatsNewRelease(version: "1.25.1", items: [
            WhatsNewItem(
                id: "1.25.1-forge-4-2-0",
                title: "Forge 4.2.0 built in",
                detail: "One-click Forge upgrades to v4.2.0 with 1M context support, stronger structured output, and automatic updates for managed installs.",
                art: .symbol("cpu")
            ),
            WhatsNewItem(
                id: "1.25.1-forge-thinking",
                title: "Reliable Forge thinking answers",
                detail: "When thinking is on, Forge now caps reasoning tokens automatically so Chat AI and Insights always have room to finish your answer.",
                art: .symbol("sparkles")
            ),
        ]),
        WhatsNewRelease(version: "1.25.0", items: [
            WhatsNewItem(
                id: "1.25.0-forge",
                title: "Forge in one click",
                detail: "Pick Forge in AI Features and Orttaai downloads, checks and runs this fast Metal 4 engine on your Mac for Chat AI and more.",
                art: .symbol("cpu")
            ),
            WhatsNewItem(
                id: "1.25.0-memory-suggestions",
                title: "Suggestions beside your words",
                detail: "Suggested words now sit above your Dictionary in Memory, so you can add a misheard name without switching tabs.",
                art: .learning
            ),
            WhatsNewItem(
                id: "1.25.0-pc-discovery",
                title: "PCs find your Mac on Wi-Fi",
                detail: "Windows and Linux PCs running Orttaai now find this Mac even on networks that block Bonjour, so Link connects first time.",
                art: .symbol("wifi")
            ),
        ]),
        WhatsNewRelease(version: "1.24.0", items: [
            WhatsNewItem(
                id: "1.24.0-polish-pro-v3",
                title: "OrttaKey Polish Pro v3",
                detail: "Our 291 MB custom polish model cleans dictation, respects your Words, and handles voice edits on your GPU — faster in 40% less space.",
                art: .symbol("sparkles")
            ),
            WhatsNewItem(
                id: "1.24.0-express-core",
                title: "Express Core in 14 languages",
                detail: "Cohere Transcribe 2.0 Nano is now the default Express engine with auto language detection and higher accuracy across 14 global languages.",
                art: .symbol("bolt.fill")
            ),
            WhatsNewItem(
                id: "1.24.0-resilient-downloads",
                title: "Steadier model downloads",
                detail: "Downloads now resume where they left off, recover from stalled Wi-Fi or corporate proxies, and let you cancel or retry anytime.",
                art: .updates
            ),
        ]),
        WhatsNewRelease(version: "1.23.1", items: [
            WhatsNewItem(
                id: "1.23.1-faster-finish",
                title: "Faster from stop to paste",
                detail: "Word Boost, S1-mini polish, and clipboard prep run faster on Apple Silicon, cutting wait times and memory use.",
                art: .symbol("bolt.fill")
            ),
            WhatsNewItem(
                id: "1.23.1-sound-anchors-stability",
                title: "Steadier sound anchors",
                detail: "Fixed a crash when a learned word ends a dictation and cleaned up stale entries so only your real fixes stay.",
                art: .symbol("waveform")
            ),
            WhatsNewItem(
                id: "1.23.1-smoother-paste",
                title: "No pauses at paste time",
                detail: "Your clipboard is saved while you speak, so slow Universal Clipboard items and sound cues never hold up a paste.",
                art: .symbol("doc.on.clipboard")
            ),
        ]),
        WhatsNewRelease(version: "1.23.0", items: [
            WhatsNewItem(
                id: "1.23-sound-anchors",
                title: "Fixes learn how words sound",
                detail: "Correct a name once and Orttaai learns its sound: say the name and you get it, say the everyday word and it stays.",
                art: .symbol("waveform")
            ),
            WhatsNewItem(
                id: "1.23-voice-edit",
                title: "Voice edits you can trust",
                detail: "Edits keep your line breaks, wait for a model that's still loading, and \"put it on the list\" is just dictation.",
                art: .symbol("pencil.line")
            ),
        ]),
        WhatsNewRelease(version: "1.22.1", items: [
            WhatsNewItem(
                id: "1.22.1-ready-sooner",
                title: "Ready when you let go",
                detail: "The speech model loads as you start talking, so the text comes right after you release the key.",
                art: .symbol("bolt.fill")
            ),
            WhatsNewItem(
                id: "1.22.1-long-dictations",
                title: "Long dictations finish faster",
                detail: "Pauses in a long dictation no longer pile up work for the end, so the last words arrive sooner.",
                art: .symbol("text.alignleft")
            ),
            WhatsNewItem(
                id: "1.22.1-press-again",
                title: "Press again right away",
                detail: "A key press while a message shows starts your next dictation instead of being ignored.",
                art: .symbol("hand.tap")
            ),
        ]),
        WhatsNewRelease(version: "1.22.0", items: [
            WhatsNewItem(
                id: "1.22-express-pro",
                title: "Meet Express Pro",
                detail: "A larger Express model that makes fewer mistakes, just as fast. Choose it in Settings › Model › Speech.",
                art: .symbol("bolt.fill")
            ),
            WhatsNewItem(
                id: "1.22-languages",
                title: "Express in 25 languages",
                detail: "Express Pro also dictates French, German, Spanish and 21 more European languages. Pick yours in Settings › Dictation.",
                art: .symbol("globe")
            ),
            WhatsNewItem(
                id: "1.22-keep-words",
                title: "Your words always go in",
                detail: "If the dictionary or polish step fails, your dictation is inserted as you said it instead of being lost.",
                art: .symbol("checkmark.shield")
            ),
        ]),
        WhatsNewRelease(version: "1.21.0", items: [
            WhatsNewItem(
                id: "1.21-right-command",
                title: "Tap Right Command to edit",
                detail: "Tap Right Command, say how to change your text, and tap again. Turn it on in Settings › Text.",
                art: .symbol("command")
            ),
            WhatsNewItem(
                id: "1.21-instruction",
                title: "Edit with your dictation key",
                detail: "Select text, press your dictation shortcut and say \u{201C}make this shorter\u{201D}. Anything else still replaces it.",
                art: .symbol("text.cursor")
            ),
            WhatsNewItem(
                id: "1.21-last-dictation",
                title: "Fix what you just said",
                detail: "With nothing selected, the edit key changes your last dictation, like \u{201C}make that more formal\u{201D}.",
                art: .symbol("arrow.uturn.backward")
            ),
        ]),
        WhatsNewRelease(version: "1.20.0", items: [
            WhatsNewItem(
                id: "1.20-link",
                title: "Your PC and phone, linked",
                detail: "Link Orttaai on Windows or Linux and Orttakey on Android in Settings › Devices. They sync through this Mac, at home or over Tailscale.",
                art: .symbol("laptopcomputer.and.iphone")
            ),
            WhatsNewItem(
                id: "1.20-devices",
                title: "Where you said it",
                detail: "History labels each dictation with its device, and Devices shows each one's totals, so you see everything you said, everywhere.",
                art: .symbol("desktopcomputer")
            ),
            WhatsNewItem(
                id: "1.20-app-names",
                title: "One name per app",
                detail: "Chrome on Windows and Google Chrome on the Mac are one app in Analytics now, and so are Word, Visual Studio Code and the rest.",
                art: .symbol("square.grid.2x2")
            ),
        ]),
        WhatsNewRelease(version: "1.19.0", items: [
            WhatsNewItem(
                id: "1.19-polish-switch",
                title: "One switch for Polish",
                detail: "Apple Intelligence is now a Polish engine beside S1-mini and your local model, all under the one Polish switch.",
                art: .symbol("wand.and.stars")
            ),
            WhatsNewItem(
                id: "1.19-warm-polish",
                title: "Polish without the wait",
                detail: "Your polish model loads while you talk and stays ready, so the first dictation after a break isn't slower.",
                art: .symbol("bolt")
            ),
            WhatsNewItem(
                id: "1.19-sync",
                title: "Your settings on every Mac",
                detail: "Appearance and how Orttaai behaves follow you between Macs. Things tied to one Mac, like its models, stay put.",
                art: .symbol("macbook.and.iphone")
            ),
        ]),
        WhatsNewRelease(version: "1.18.1", items: [
            WhatsNewItem(
                id: "1.18.1-voice",
                title: "Hands-free that hears you",
                detail: "Auto-stop now listens for your voice, not loudness, so a soft voice or a quiet mic no longer cuts you off mid-sentence.",
                art: .symbol("waveform")
            ),
            WhatsNewItem(
                id: "1.18.1-bluetooth",
                title: "Headset mics that keep going",
                detail: "If a Bluetooth mic resets while you talk, Orttaai picks it back up and keeps what you said instead of dropping it.",
                art: .symbol("headphones")
            ),
        ]),
        WhatsNewRelease(version: "1.18.0", items: [
            WhatsNewItem(
                id: "1.18-right-option",
                title: "Tap Right Option to talk",
                detail: "Tap Right Option once to start talking and again to insert. Turn it on in Settings › Dictation.",
                art: .symbol("option")
            ),
            WhatsNewItem(
                id: "1.18-taps",
                title: "Every tap counts",
                detail: "A quick tap of your shortcut now always starts hands-free, and a soft sound tells you you can let go.",
                art: .symbol("hand.tap")
            ),
        ]),
        WhatsNewRelease(version: "1.17.0", items: [
            WhatsNewItem(
                id: "1.17-light",
                title: "Light and dark",
                detail: "Orttaai now has a light look. It follows your Mac, or pick Light or Dark in Settings › General › Appearance.",
                art: .symbol("circle.lefthalf.filled")
            ),
            WhatsNewItem(
                id: "1.17-rail",
                title: "A slim sidebar",
                detail: "Collapse the sidebar and a slim column of icons keeps every section one click away.",
                art: .symbol("sidebar.left")
            ),
            WhatsNewItem(
                id: "1.17-look",
                title: "A fresh look",
                detail: "Analytics, Settings, Coach and more have rounder cards and a calmer layout. Home stays just as it was.",
                art: .symbol("rectangle.on.rectangle")
            ),
        ]),
        WhatsNewRelease(version: "1.16.0", items: [
            WhatsNewItem(
                id: "1.16-coach",
                title: "Meet Coach, in beta",
                detail: "Coach reads how you already dictate, shows the shape of your voice, and gives you short reps to practise one habit at a time.",
                art: .symbol("scope")
            ),
            WhatsNewItem(
                id: "1.16-scenes",
                title: "Talk it through",
                detail: "Scenes are conversations: the other person answers out loud in a natural voice, and your turn ends when you pause.",
                art: .symbol("bubble.left.and.bubble.right.fill")
            ),
            WhatsNewItem(
                id: "1.16-proof",
                title: "Prove a habit stuck",
                detail: "Start a habit and keep dictating as usual. Coach compares before and after, and only calls it working when it beats the drift.",
                art: .symbol("chart.line.uptrend.xyaxis")
            ),
        ]),
        WhatsNewRelease(version: "1.15.3", items: [
            WhatsNewItem(
                id: "1.15.3-speed",
                title: "Text in a blink",
                detail: "Orttaai transcribes in the pause before you let go, and pastes faster, so most dictations land in well under half a second.",
                art: .symbol("bolt.fill")
            ),
            WhatsNewItem(
                id: "1.15.3-paste",
                title: "Pastes that wait for you",
                detail: "If an alert or another window takes the front, your dictation waits for its app to come back instead of staying on the clipboard.",
                art: .symbol("macwindow.on.rectangle")
            ),
            WhatsNewItem(
                id: "1.15.3-performance",
                title: "Speed you can read",
                detail: "Performance on Home shows typical times of your last 50 dictations, so a change shows the same day.",
                art: .symbol("gauge.with.dots.needle.67percent")
            ),
        ]),
        WhatsNewRelease(version: "1.15.2", items: [
            WhatsNewItem(
                id: "1.15.2-handsfree",
                title: "Hands-free keeps listening",
                detail: "On a quiet microphone, hands-free no longer stops while you're still talking. It now adjusts to how loud your mic is.",
                art: .symbol("waveform.and.mic")
            ),
            WhatsNewItem(
                id: "1.15.2-paste",
                title: "Quicker, steadier pasting",
                detail: "Dictations land in Codex about 0.4 s sooner, and something copied on your iPhone can no longer hold up a paste.",
                art: .symbol("doc.on.clipboard")
            ),
            WhatsNewItem(
                id: "1.15.2-lighter",
                title: "Lighter on your Mac",
                detail: "S1-mini uses about 220 MB less memory, the pill stops using the CPU once it hides, and Home and Analytics open without freezing.",
                art: .symbol("gauge.with.dots.needle.33percent")
            ),
        ]),
        WhatsNewRelease(version: "1.15.1", items: [
            WhatsNewItem(
                id: "1.15.1-devices",
                title: "Your devices, side by side",
                detail: "Analytics shows each device's words and dictations, and can show just your Mac, iPhone or iPad.",
                art: .symbol("chart.bar.xaxis")
            ),
            WhatsNewItem(
                id: "1.15.1-lists",
                title: "Numbered and lettered lists",
                detail: "Say \u{201C}letter a\u{201D} for lettered points, nested under a number. Lists end where your paragraph does, and Polish keeps them.",
                art: .symbol("list.bullet.indent")
            ),
            WhatsNewItem(
                id: "1.15.1-quit",
                title: "No crash on quit",
                detail: "Quitting or updating with Polish on no longer ends in a crash report.",
                art: .symbol("checkmark.seal")
            ),
        ]),
        WhatsNewRelease(version: "1.15.0", items: [
            WhatsNewItem(
                id: "1.15-iphone",
                title: "Your iPhone dictations here",
                detail: "With Orttakey on iPhone or iPad, what you dictate there shows up in History and counts in your stats, marked with its device.",
                art: .symbol("laptopcomputer.and.iphone")
            ),
            WhatsNewItem(
                id: "1.15-sync",
                title: "Faster, private sync",
                detail: "iCloud Sync now sends only what changed, encrypted, and updates your history in place instead of reloading all of it.",
                art: .symbol("lock.icloud")
            ),
            WhatsNewItem(
                id: "1.15-history",
                title: "Where you said it",
                detail: "History marks each dictation's device, filters by device, and shows what you actually said when it differs from the text.",
                art: .symbol("text.magnifyingglass")
            ),
        ]),
        WhatsNewRelease(version: "1.14.0", items: [
            WhatsNewItem(
                id: "1.14-formatting",
                title: "Lists and paragraphs",
                detail: "Say \u{201C}first, \u{2026} second, \u{2026}\u{201D} for a numbered list. Long dictations are split into paragraphs where you move on.",
                art: .symbol("list.number")
            ),
            WhatsNewItem(
                id: "1.14-polish",
                title: "Polish built in",
                detail: "S1-mini cleans up each dictation on your Mac, long ones included, with no server to run. Download it in Model settings.",
                art: .symbol("text.badge.checkmark")
            ),
            WhatsNewItem(
                id: "1.14-learning",
                title: "Learns in more apps",
                detail: "Learn from My Edits now reads your fixes in Claude, Slack, ChatGPT and other Electron and Chrome-based apps.",
                art: .learning
            ),
        ]),
        WhatsNewRelease(version: "1.13.0", items: [
            WhatsNewItem(
                id: "1.13-milestones",
                title: "Milestones",
                detail: "Earn 22 badges as you dictate, from your first words to a novel's worth. Share a card when you reach one.",
                art: .milestones
            ),
            WhatsNewItem(
                id: "1.13-learning",
                title: "Learns from your fixes",
                detail: "Fix a name after dictating and Orttaai suggests it for your dictionary. Memory shows each check it made.",
                art: .learning
            ),
            WhatsNewItem(
                id: "1.13-updates",
                title: "Updates you can see",
                detail: "A new version shows at the bottom left. One click downloads it, with its progress, and restarts.",
                art: .updates
            ),
        ]),
    ]

    static func release(for version: String) -> WhatsNewRelease? {
        releases.first { $0.version == version }
    }
}

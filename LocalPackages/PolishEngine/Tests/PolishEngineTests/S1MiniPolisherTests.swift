import Foundation
@testable import PolishEngine
import Testing

/// The paragraph-by-paragraph logic, with a stand-in for the model; and, when
/// S1-mini's file is on this Mac, the real model on a short dictation.
struct S1MiniPolisherTests {
    let later = ContinuousClock.now.advanced(by: .seconds(60))

    @Test("The prompt is S1-mini's trained format, thinking off")
    func promptFormat() {
        let prompt = S1MiniPrompt.prompt(for: "um send it tomorrow")
        #expect(prompt.hasPrefix("<|im_start|>system\n" + S1MiniPrompt.instructions))
        #expect(prompt.contains("<|im_start|>user\n[Styling: semi-formal] [Structure: lists] [Context: general]\num send it tomorrow<|im_end|>"))
        #expect(prompt.hasSuffix("<|im_start|>assistant\n<think>\n\n</think>\n\n"))
    }

    @Test("Each paragraph is polished on its own and joined back")
    func paragraphsSeparately() {
        var seen: [String] = []
        let outcome = ParagraphPolish.polish("um so the first part is done\n\nand uh the second part is next", deadline: later) { paragraph, _ in
            seen.append(paragraph)
            return paragraph == "um so the first part is done" ? "So the first part is done." : "And the second part is next."
        }
        #expect(seen.count == 2)
        #expect(outcome.text == "So the first part is done.\n\nAnd the second part is next.")
        #expect(outcome.polished == 2)
        #expect(outcome.applied)
    }

    @Test("A paragraph whose answer fails the check keeps its rules text; the others are still polished")
    func rejectedParagraphKept() {
        let outcome = ParagraphPolish.polish("we pay 4200 a month for it\n\nand that is fine for now", deadline: later) { paragraph, _ in
            paragraph.hasPrefix("we") ? "We pay a lot a month for it." : "And that is fine for now."
        }
        #expect(outcome.text == "we pay 4200 a month for it\n\nAnd that is fine for now.")
        #expect(outcome.polished == 1)
        #expect(outcome.notes == ["lost the number 4200"])
    }

    @Test("Out of time: the rest keeps its rules text")
    func outOfTime() {
        var calls = 0
        let outcome = ParagraphPolish.polish("the first paragraph is here\n\nthe second paragraph is here", deadline: later) { _, _ in
            calls += 1
            return calls == 1 ? "The first paragraph is here." : nil
        }
        #expect(outcome.text == "The first paragraph is here.\n\nthe second paragraph is here")
        #expect(outcome.notes == ["out of time"])
    }

    @Test("A deadline already passed polishes nothing")
    func pastDeadline() {
        let outcome = ParagraphPolish.polish("nothing will change in this text", deadline: .now) { _, _ in
            Issue.record("should not generate")
            return nil
        }
        #expect(outcome.text == "nothing will change in this text")
        #expect(!outcome.applied)
    }

    @Test("Short paragraphs are left alone and not counted")
    func shortParagraphs() {
        let outcome = ParagraphPolish.polish("Thanks.\n\nsee you soon then", deadline: later) { _, _ in "See you soon then." }
        #expect(outcome.text == "Thanks.\n\nSee you soon then.")
        #expect(outcome.paragraphs == 1)
    }

    @Test("Your words must come through unchanged")
    func protectsWords() {
        let outcome = ParagraphPolish.polish("tell temi that Meetumo is live now", protecting: ["Meetumo"], deadline: later) { _, _ in
            "Tell Temi that Metumo is live now."
        }
        #expect(!outcome.applied)
        #expect(outcome.notes == ["changed Meetumo, one of your words"])
    }

    @Test("The time budget grows with length and is capped")
    func budget() {
        #expect(S1MiniPolisher.timeBudget(forWords: 0) == .milliseconds(1_000))
        #expect(S1MiniPolisher.timeBudget(forWords: 200) == .milliseconds(2_200))
        #expect(S1MiniPolisher.timeBudget(forWords: 5_000) == .milliseconds(8_000))
    }

    /// The real model, when it's installed on this Mac.
    @Test("S1-mini on this Mac's GPU cleans up a short dictation in well under a second",
          .enabled(if: FileManager.default.fileExists(atPath: S1MiniPolisherTests.localModel)))
    func realModel() async throws {
        let polisher = S1MiniPolisher(modelPath: Self.localModel)
        try await polisher.load()
        let started = ContinuousClock.now
        let outcome = try await polisher.polish("um so I think we should uh move the meeting to friday", deadline: .now.advanced(by: .seconds(5)))
        let elapsed = started.duration(to: .now)
        #expect(outcome.applied)
        #expect(!outcome.text.lowercased().contains("um "))
        #expect(elapsed < .seconds(1))
    }

    /// A paragraph too long for the kept context gets one of its own, and its whole answer.
    @Test("A paragraph longer than the kept context is answered in full",
          .enabled(if: FileManager.default.fileExists(atPath: S1MiniPolisherTests.localModel)))
    func longParagraph() throws {
        let runner = try LlamaRunner(path: Self.localModel, contextLength: 256, maxContextLength: 2_048)
        let paragraph = """
            so um the plan for this week is pretty simple we want to get the new onboarding flow out to \
            everyone by thursday and then spend friday on the bugs that came in from the beta testers uh \
            the biggest one is the sync issue where notes created on the phone take a few minutes to show \
            up on the mac and I think that is because the push notification is not waking the app so we \
            should look at the background refresh settings first and then maybe the subscription itself \
            um the second thing is the pricing page which still says the old annual price and that needs \
            to change before the launch email goes out on monday
            """
        let prompt = S1MiniPrompt.prompt(for: paragraph)
        let maxTokens = S1MiniPrompt.maxTokens(for: paragraph)
        #expect(runner.tokenCount(prompt) + maxTokens > runner.contextLength)
        let output = try runner.generate(prompt: prompt, maxTokens: maxTokens)
        #expect(!output.hitLimit)
        #expect(output.generatedTokens > 100)
    }

    @Test("Copy-ahead draft finds matching n-grams monotonically in source tokens")
    func copyAheadDraftLookup() {
        let source: [Int32] = [10, 20, 30, 40, 50, 60, 70, 80]
        var cursor = 0
        let first = LlamaRunner.copyAheadDraft(after: [10, 20], in: source, cursor: &cursor, maxCount: 4)
        #expect(first == [30, 40, 50, 60])
        #expect(cursor == 2)
        let second = LlamaRunner.copyAheadDraft(after: [10, 20, 30, 40, 50], in: source, cursor: &cursor, maxCount: 4)
        #expect(second == [60, 70, 80])
    }

    @Test("Copy-ahead speculative decoding matches standard greedy output on the real S1-mini model",
          .enabled(if: FileManager.default.fileExists(atPath: S1MiniPolisherTests.localModel)))
    func copyAheadMatchesGreedyOnRealModel() throws {
        let runner = try LlamaRunner(path: Self.localModel)
        let paragraph = """
            so um the plan for this week is pretty simple we want to get the new onboarding flow out to \
            everyone by thursday and then spend friday on the bugs that came in from the beta testers uh \
            the biggest one is the sync issue where notes created on the phone take a few minutes to show \
            up on the mac and I think that is because the push notification is not waking the app
            """
        let prompt = S1MiniPrompt.prompt(for: paragraph)
        let maxTokens = S1MiniPrompt.maxTokens(for: paragraph)
        let baseline = try runner.generate(prompt: prompt, maxTokens: maxTokens)
        let speculative = try runner.generate(prompt: prompt, maxTokens: maxTokens, draftSource: paragraph)
        #expect(speculative.text == baseline.text)
        #expect(!speculative.hitLimit)
        #expect(speculative.generateSeconds < baseline.generateSeconds)
    }

    @Test("PolishPrompt v3 contract builds exact suffixes, style mapping, and bounded [Words:] hints")
    func v3PromptContract() {
        #expect(PolishPrompt.normalizedV3Style("semi-casual") == "semi-formal")
        #expect(PolishPrompt.polishInstructions(for: .v3, stylingRawValue: "semi-casual")
                == PolishPrompt.v3BaseInstructions + PolishPrompt.v3OrdinaryPolishSuffix)
        #expect(PolishPrompt.polishInstructions(for: .v3, stylingRawValue: "shorter")
                == PolishPrompt.v3BaseInstructions + PolishPrompt.v3ShorterSuffix)
        #expect(PolishPrompt.polishInstructions(for: .v3, stylingRawValue: "formal")
                == PolishPrompt.v3BaseInstructions + PolishPrompt.v3FormalSuffix)
        #expect(PolishPrompt.v3EditInstructions == PolishPrompt.v3BaseInstructions + PolishPrompt.v3EditSuffix)

        let control = PolishPrompt.polishControlLine(
            for: .v3,
            stylingRawValue: "semi-casual",
            wordHints: ["Orttaai", "Arhbit", "orttaai", "bad[bracket]"]
        )
        #expect(control == "[Task: polish] [Styling: semi-formal] [Structure: lists] [Context: general] [Words: Arhbit, Orttaai]")

        let editPrompt = PolishPrompt.v3EditChatPrompt(selection: "Hello world.", request: "Make it formal.", wordHints: ["Orttaai"])
        #expect(editPrompt.contains(PolishPrompt.v3EditSuffix))
        #expect(editPrompt.contains("[Task: edit] [Styling: as-is] [Structure: lists] [Context: general] [Words: Orttaai]\nHello world.\n\nRequest: Make it formal."))
    }

    @Test("OrttaKey Polish Pro v3 runs on GPU with v3 prompt and [Words:] hints",
          .enabled(if: FileManager.default.fileExists(atPath: S1MiniPolisherTests.localV3ProModel)))
    func realV3ProModel() async throws {
        let polisher = S1MiniPolisher(modelPath: Self.localV3ProModel, promptSchema: .v3)
        try await polisher.load()
        let started = ContinuousClock.now
        let outcome = try await polisher.polish(
            "um so we are testing this inside orbit right now and uh let's ship it friday",
            wordHints: ["Arhbit", "Meetumo"],
            deadline: .now.advanced(by: .seconds(5))
        )
        let elapsed = started.duration(to: .now)
        #expect(outcome.applied)
        #expect(!outcome.text.lowercased().contains("um "))
        #expect(outcome.text.contains("Arhbit"))
        #expect(elapsed < .seconds(1))

        let editText = try await polisher.edit(
            selection: "we ship on friday",
            request: "make it formal",
            deadline: .now.advanced(by: .seconds(5))
        )
        #expect(editText != nil && !editText!.isEmpty)
    }

    /// Where Orttaai's model folder keeps S1-mini on this Mac.
    static let localModel = "/Volumes/MyExtSSD/Huggingface/models/superwhisper/s1-mini-GGUF/s1-mini-q4_k_m.gguf"
    /// Local v3 Pro GGUF export on SSD for live GPU verification.
    static let localV3ProModel = "/Volumes/MyExtSSD/AI/Training/orttakey-s1-plus/v3_local_export/gguf/orttakey-polish-v3-pro-0.6b-28l-q4_k_m.gguf"

    @Test("Hint priority controls membership while rendering stays stable for both tasks")
    func selectsBeforeSorting() {
        let low = (1...18).map { "alpha\($0)" }
        let ranked = ["Zulu", "zULU", "Yarrow"] + low
        let chosen = PolishPrompt.boundedHints(from: ranked)
        #expect(chosen.count == 16)
        #expect(chosen.contains("Zulu") && chosen.contains("Yarrow"))
        #expect(!chosen.contains("alpha15"))
        let reordered = ["Yarrow", "Zulu"] + low
        #expect(PolishPrompt.polishControlLine(for: .v3, wordHints: ranked) == PolishPrompt.polishControlLine(for: .v3, wordHints: reordered))
        #expect(PolishPrompt.v3EditControlLine(wordHints: ranked) == PolishPrompt.v3EditControlLine(wordHints: reordered))
        #expect(PolishPrompt.v3EditControlLine(wordHints: ranked).hasSuffix("Yarrow, Zulu]"))
    }

    @Test("Hint budget includes separators and skips a term too long for the remaining room")
    func skipsOversizeHints() {
        let long = String(repeating: "z", count: 215)
        let chosen = PolishPrompt.boundedHints(from: [long + long, " \(long) ", "large", "bad\rword", "abc", "a"])
        #expect(chosen == ["abc", long])
        #expect(chosen.joined(separator: ", ").count == PolishPrompt.maxWordHintCharacters)
    }

    @Test("An English vocabulary failure only falls back for the affected paragraph")
    func validatorPerParagraph() {
        let outcome = ParagraphPolish.polish(
            "keep the line circling\n\nfinish this part now", isKnownWord: { _ in false }, deadline: later
        ) { paragraph, _ in
            paragraph.hasPrefix("keep") ? "Keep the line cirlining." : "Finish this part now."
        }
        #expect(outcome.text == "keep the line circling\n\nFinish this part now.")
        #expect(outcome.polished == 1)
    }
}

@testable import PolishEngine
import Testing

/// The checker decides whether S1-mini's text replaces the rules text. The
/// accepted cases are S1-mini's real output on an iPhone 17 Pro Max.
struct PolishCheckerTests {
    static let short = "So I was thinking we should move the team meeting to thursday no wait friday at 3 pm because sarah is out on thursday and I also need to finish the budget for the q4 review before then can you let everyone know and book the big room on the second floor"
    static let shortPolished = "So I was thinking we should move the team meeting to Friday at 3pm, because Sarah is out on Thursday. And I also need to finish the budget for the Q4 review before then. Can you let everyone know and book the big room on the second floor?"

    static let long = "Okay so a few things from today's call with the vendor first they confirmed the new pricing is 4,200 dollars a month starting in january which is about 15 percent more than what we pay now second they can't do the integration until the end of february because their engineering team is tied up with another launch and third they asked if we want the premium support tier which would add another 600 dollars a month I told them I'd get back to them by next wednesday so here's what I think we should do"
    static let longPolished = """
    Okay, so a few things from today's call with the vendor:

    1. They confirmed the new pricing is $4,200 a month starting in January, which is about 15% more than what we pay now.
    2. They can't do the integration until the end of February because their engineering team is tied up with another launch.
    3. They asked if we want the premium support tier, which would add another $600 a month.

    I told them I'd get back to them by next Wednesday, so here's what I think we should do.
    """

    @Test("S1-mini's clean-ups pass: punctuation, capitals, a list, digits and symbols")
    func acceptsRealPolish() {
        #expect(PolishChecker.check(Self.shortPolished, against: Self.short).text == Self.shortPolished)
        #expect(PolishChecker.check(Self.longPolished, against: Self.long).text != nil)
    }

    @Test("Spoken numbers written as digits are fine; a number that was said can't go missing")
    func numbersSurvive() {
        let input = "send them 4,200 dollars by the 15th and call 600 people"
        #expect(PolishChecker.check("Send them $4200 by the 15th and call 600 people.", against: input).text != nil)
        #expect(PolishChecker.check("Send them $4200 by the 15th and call people.", against: input) == .rejected(.lostNumber("600")))
    }

    @Test("Answering instead of cleaning up is rejected")
    func rejectsAnswers() {
        let verdict = PolishChecker.check("The capital of France is Paris.", against: "what's the capital of france")
        #expect(verdict == .rejected(.inventedWords(["paris"])))
    }

    @Test("Several added words are rejected, a written-out contraction isn't")
    func addedWords() {
        let input = "im gonna be late tell the team"
        #expect(PolishChecker.check("I am going to be late. Tell the team.", against: input).text != nil)
        let padded = "I'm going to be late, please inform the whole team."
        guard case .rejected(.inventedWords) = PolishChecker.check(padded, against: input) else {
            Issue.record("Expected added words to be rejected")
            return
        }
    }

    @Test("Empty, much shorter or much longer text falls back")
    func lengthBand() {
        let input = Self.short
        #expect(PolishChecker.check("   ", against: input) == .rejected(.empty))
        #expect(PolishChecker.check("Move the meeting to Friday.", against: input) == .rejected(.tooShort))
        #expect(PolishChecker.check(String(repeating: input + " ", count: 2), against: input) == .rejected(.tooLong))
    }

    @Test("A list or break from the rules can't be polished away")
    func keepsBreaks() {
        let input = "I have two things to share with you.\n1. This app is working.\n2. It's able to format things for me and I really like it."
        let flattened = "I have two things to share with you. This app is working, and it's able to format things for me, and I really like it."
        #expect(PolishChecker.check(flattened, against: input) == .rejected(.lostBreaks))
        let kept = "I have two things to share with you:\n1. This app is working.\n2. It's able to format things for me, and I really like it."
        #expect(PolishChecker.check(kept, against: input).text == kept)
    }

    @Test("Wrapping the model adds is removed")
    func cleansWrapping() {
        #expect(PolishChecker.cleaned("\"Hello there.\"", input: "hello there") == "Hello there.")
        #expect(PolishChecker.cleaned("```\nHello there.\n```", input: "hello there") == "Hello there.")
        #expect(PolishChecker.cleaned("It\u{2019}s fine.", input: "its fine") == "It's fine.")
    }

    @Test("Passed [Words:] hints are whitelisted while unhinted invented names stay rejected")
    func hintedWordsWhitelisted() {
        let input = "we are testing this inside auto ai and orbit right now"
        let resolved = "We are testing this inside Orttaai and Arhbit right now."
        guard case .rejected(.inventedWords) = PolishChecker.check(resolved, against: input) else {
            Issue.record("Without hints, new mid-sentence names must be rejected")
            return
        }
        #expect(
            PolishChecker.check(resolved, against: input, hintedWords: ["Orttaai", "Arhbit"]).text == resolved
        )
        let withUnhinted = "We are testing this inside Orttaai and AcmeCorp right now."
        guard case .rejected(.inventedWords) = PolishChecker.check(withUnhinted, against: input, hintedWords: ["Orttaai", "Arhbit"]) else {
            Issue.record("Unhinted invented names must still be rejected")
            return
        }
    }

    @Test("Malformed apostrophes cannot hide inside an allowed addition or an existing folded token")
    func rejectsBrokenApostrophes() {
        for token in ["I't", "he’t", "we'nt", "you'", "word''s", "I'", "'"] {
            let input = "Can \(token.filter { $0.isLetter }) go there now?"
            let output = "Can \(token) go there now?"
            guard case .rejected(.inventedWords) = PolishChecker.check(output, against: input) else {
                Issue.record("Accepted malformed token \(token)")
                continue
            }
        }
        #expect(PolishChecker.check("Can I't do that?", against: "can't I can't do that?").text == nil)
        #expect(PolishChecker.check("Write I'T today.", against: "write i’t today").text != nil)
        #expect(PolishChecker.check("Write I'T today.", against: "write it today", hintedWords: ["i't"]).text != nil)
    }

    @Test("New contractions, possessives, quoted words and multilingual elisions survive")
    func validApostrophes() {
        for token in ["can't", "isn't", "I'd've", "we're", "she’s", "won't", "dogs'", "O'Neil",
                      "l'", "d'", "qu'", "n'", "l’école", "c'est", "j'ai", "qu'il", "d'accord"] {
            let original = token.filter { $0.isLetter }
            #expect(PolishChecker.check("\(token) here now", against: "\(original) here now").text != nil)
        }
        #expect(PolishChecker.check("Say 'hello world' now.", against: "say hello world now").text != nil)
        #expect(PolishChecker.check("It's Zoë's turn.", against: "its Zoë turn", isKnownWord: { _ in false }).text != nil)
    }

    @Test("Only new, unlicensed words need lexicon validation even below the added-word budget")
    func validatesNewWords() {
        let input = "keep the line circling for now"
        let output = "Keep the line cirlining for now."
        #expect(PolishChecker.check(output, against: input).text == output)
        #expect(PolishChecker.check(output, against: input, isKnownWord: { _ in false }) == .rejected(.inventedWords(["cirlining"])))
        let known = "Keep the line moving for now."
        #expect(PolishChecker.check(known, against: input, isKnownWord: { $0 == "moving" }).text == known)
        let hinted = "Test Zorbin and QuokkaKit at three."
        #expect(PolishChecker.check(hinted, against: "test Zorbin at", hintedWords: ["QuokkaKit"], isKnownWord: { _ in false }).text == hinted)
        #expect(PolishChecker.check("We're leaving now.", against: "we are leaving now", isKnownWord: { $0 == "we're" }).text != nil)
    }

    @Test("Do not lose a complete opening clause or replace a versioned name with an article")
    func guardsAlignedLosses() {
        let question = "Do we need to push a new release, or have you already caught that release?"
        let opening = "Based on this now and the testing you have done, "
        #expect(PolishChecker.check(question, against: opening + question.lowercased()) == .rejected(.lostContent))
        let version = "Is the two mini model part of the model we evaluated?"
        #expect(PolishChecker.check(version, against: "Is inkling two mini model part of the model we evaluated?") == .rejected(.lostContent))
        #expect(PolishChecker.check("Use the three series now.", against: "Use Zephyr three series now.") == .rejected(.lostContent))
        let restart = "We should move the weekly department meeting tomorrow."
        #expect(PolishChecker.check(restart, against: restart + " " + restart).text == restart)
        let correction = "Send the final reports to the entire committee tomorrow."
        #expect(PolishChecker.check(correction, against: "Send the budget summary to finance, " + correction).text == correction)
        #expect(PolishChecker.check("Move the meeting to Friday.", against: "Move the meeting to Thursday, no wait, Friday.").text != nil)
    }

    @Test("Lowercase spelling hints cannot downgrade a name that was already capitalized")
    func hintCasing() {
        #expect(PolishChecker.check("Ask claude about this.", against: "Ask Claude about this.", hintedWords: ["claude"]) == .rejected(.changedYourWord("Claude")))
        #expect(PolishChecker.check("Opus 5.5 is ready. claude Opus 5.5.", against: "Opus 5.5 is ready. Claude Opus 5.5.", hintedWords: ["claude"]) == .rejected(.changedYourWord("Claude")))
        #expect(PolishChecker.check("Ask claude about this.", against: "Ask cloud about this.", hintedWords: ["claude"]).text != nil)
        #expect(PolishChecker.check("Art starts here.", against: "Art will start here", hintedWords: ["art"]).text != nil)
        // Sentence-start capitals moved mid-sentence by merging sentences are allowed.
        #expect(PolishChecker.check("Next week, arrow keys work.", against: "Next week. Arrow keys work.", hintedWords: ["arrow"]).text != nil)
    }

    @Test("Digit-attached tokens, short units, compound joins, and valid international apostrophes pass")
    func digitTokensCompoundsAndApostrophes() {
        let strictLexicon: (String) -> Bool = { ["meeting", "was", "at", "from", "the", "check", "my"].contains($0) }
        #expect(PolishChecker.check("Back in the 90s.", against: "Back in the nineties.", isKnownWord: strictLexicon).text != nil)
        #expect(PolishChecker.check("Back in the 1990s.", against: "Back in the nineteen nineties.", isKnownWord: strictLexicon).text != nil)
        #expect(PolishChecker.check("Back in the '90s.", against: "Back in the nineties.", isKnownWord: strictLexicon).text != nil)
        #expect(PolishChecker.check("He is 6'2\" tall.", against: "He is 6 foot 2 tall.", isKnownWord: strictLexicon).text != nil)
        #expect(PolishChecker.check("Needs 16GB RAM at 3 p.m.", against: "Needs 16 gigabytes RAM at 3 pm.", isKnownWord: strictLexicon).text != nil)
        #expect(PolishChecker.check("Check the endpoint with my coworker.", against: "Check the end point with my co worker.", isKnownWord: strictLexicon).text != nil)
        #expect(PolishChecker.check("Let's brainstorm together.", against: "Let's brain storm together.", isKnownWord: strictLexicon).text != nil)
        #expect(PolishChecker.check("Aspetta un po' adesso.", against: "Aspetta un po adesso.").text != nil)
        #expect(PolishChecker.check("'t is goed.", against: "het is goed.").text != nil)
    }

    @Test("Lost-content guard ignores determiners and restarts, and catches drops after short openers")
    func lostContentEdgeCases() {
        // Determiner substitution before a number word is not a dropped product name.
        #expect(PolishChecker.check("I think the three items work.", against: "I think these three items work.").text != nil)
        // Abandoned start with explicit restart cue is allowed.
        #expect(
            PolishChecker.check(
                "Let's just ship the release on Friday afternoon and notify the whole team.",
                against: "I was going to suggest we postpone the launch meeting, let's just ship the release on Friday afternoon and notify the whole team."
            ).text != nil
        )
        // Short leading opener ("So,") does not disable the dropped-clause guard.
        #expect(
            PolishChecker.check(
                "Do we need to push a new release, or have you already caught that release?",
                against: "So, based on this now and the testing you have done, do we need to push a new release or have you caught that release already?"
            ) == .rejected(.lostContent)
        )
    }

    @Test("Contractions of spoken words and sentence-start capitalization of lowercase protected words pass")
    func contractionsAndProtectedSentenceStart() {
        #expect(PolishChecker.check("I'm ready and it's done, don't wait.", against: "I am ready and it is done, do not wait.").text != nil)
        #expect(PolishChecker.check("Supabase is down today.", against: "supabase is down today", protecting: ["supabase"]).text != nil)
        #expect(PolishChecker.check("Open Slack today.", against: "open slack today", protecting: ["slack"]) == .rejected(.changedYourWord("slack")))
    }
}

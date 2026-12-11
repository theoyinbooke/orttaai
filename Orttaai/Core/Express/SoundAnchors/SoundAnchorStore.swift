// SoundAnchorStore.swift
// Orttaai
//
// Where the sound anchors live on the Mac (sound-anchors.json beside the
// database, never synced, no audio in it), and what a dictation is given:
// the anchors your fixes taught, starting anchors for your words that look
// like an everyday word with an ending (SoundAnchorGuesses), and anchors for
// dictionary pairs from one everyday word to another word ("email" ->
// Eimailar), which the sound now decides instead of a text rule that rewrote
// every "email" you ever said.

import Foundation
import os

nonisolated final class SoundAnchorStore: @unchecked Sendable {
    static let shared = SoundAnchorStore()

    private let lock = NSLock()
    private var loaded: SoundAnchorBook?
    private var revision: UInt64 = 0
    /// Express with Word Boost's model is decoding, so the sound can decide.
    private var soundIsListening = false

    var currentRevision: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return revision
    }

    private let fileURL: URL?

    /// - Parameter fileURL: where the anchors are kept; beside the database
    ///   unless given (tests).
    init(fileURL: URL? = try? AppStoragePaths.applicationSupportURL().appendingPathComponent("sound-anchors.json")) {
        self.fileURL = fileURL
    }

    /// The anchors your fixes taught.
    func book() -> SoundAnchorBook {
        lock.lock()
        defer { lock.unlock() }
        if let loaded { return loaded }
        let raw = SoundAnchorBook.load(from: fileURL)
        let cleaned = raw.pruningUntaughtKeptOnly()
        if cleaned != raw { cleaned.save(to: fileURL) }
        loaded = cleaned
        return cleaned
    }

    /// Changes the taught anchors and saves them.
    @discardableResult
    func update(_ change: (inout SoundAnchorBook) -> Void) -> SoundAnchorBook {
        lock.lock()
        defer { lock.unlock() }
        var book = loaded ?? SoundAnchorBook.load(from: fileURL).pruningUntaughtKeptOnly()
        change(&book)
        loaded = book
        revision &+= 1
        book.save(to: fileURL)
        return book
    }

    /// What a word taught goes when it leaves the dictionary.
    func forget(term: String) {
        update { $0.forget(term: term) }
    }

    /// Forgets one `(heard, term)` anchor when a single dictionary alias is
    /// disabled, edited, or deleted while other entries still target `term`.
    func forget(heard: String, term: String) {
        update { $0.forget(heard: heard, term: term) }
    }

    func setSoundIsListening(_ listening: Bool) {
        lock.lock()
        soundIsListening = listening
        lock.unlock()
    }

    /// A dictionary pair the sound decides rather than the text: only while
    /// the sound can (Express with Word Boost), and only from one or two
    /// everyday English words to another word ("email" -> Eimailar,
    /// "a bit" -> Arhbit, "Auto AI" -> Orttaai). Pairs from a misheard
    /// non-word ("Tematope" -> Temitope) or pure spacing/casing joins
    /// ("Ascent Task" -> AscentTask) stay text rules.
    func decidesBySound(source: String, target: String) -> Bool {
        lock.lock()
        let listening = soundIsListening
        lock.unlock()
        return listening && Self.isEverydayWordPair(source: source, target: target)
    }

    static func isEverydayWordPair(source: String, target: String) -> Bool {
        let words = SoundContrast.key(source)
        guard (1...2).contains(words.count), EnglishLexicon.isAvailable,
              words.allSatisfy(EnglishLexicon.isRealWord) else { return false }
        return SoundAnchorJudge.letters(target) != words.joined()
    }

    /// The anchors for a dictation with `terms` in the dictionary: the taught
    /// ones, starting guesses for terms with none, and anchors for terms an
    /// everyday word is mapped to. The guesses read the word list, so they
    /// are worked out off the caller's thread (and cached per term).
    func bookForDictation(terms: [WordBoostTerm]) async -> SoundAnchorBook {
        let activeTargets = Set(terms.map { $0.text.lowercased() })
        // Keep taught anchors for active dictionary terms, plus learned
        // lost-ending fixes for words not yet in the dictionary ("emailer").
        // Anchors whose dictionary word was disabled or deleted elsewhere stop
        // firing immediately.
        let taught = SoundAnchorBook(book().anchors.filter { anchor in
            activeTargets.contains(anchor.term.lowercased())
                || (!anchor.said.isEmpty && SoundAnchorJudge.isLongerForm(anchor.term, of: anchor.heard))
        })
        let texts = terms.map(\.text)
        let guesses = await Task.detached(priority: .utility) {
            SoundAnchorGuesses.anchors(for: texts)
        }.value
        var combined = taught.anchors
        for term in terms {
            for alias in term.aliases where Self.isEverydayWordPair(source: alias, target: term.text) {
                let key = SoundAnchorJudge.coreHeard(alias)
                guard !key.isEmpty,
                      !combined.contains(where: { $0.heard == key && $0.term.caseInsensitiveCompare(term.text) == .orderedSame }) else { continue }
                combined.append(SoundAnchor(heard: alias, term: term.text, sounds: SoundAnchorJudge.soundOptions(heard: alias, term: term.text)))
            }
        }
        return SoundAnchorBook(combined).adding(SoundAnchorBook(guesses))
    }
}

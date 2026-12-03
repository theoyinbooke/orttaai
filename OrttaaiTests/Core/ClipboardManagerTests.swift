// ClipboardManagerTests.swift
// OrttaaiTests

import XCTest
import AppKit
import os
@testable import Orttaai

final class ClipboardManagerTests: XCTestCase {
    /// A private pasteboard per test, so running them never touches the
    /// system clipboard.
    var pasteboard: NSPasteboard!
    var clipboard: ClipboardManager!

    override func setUp() {
        super.setUp()
        pasteboard = NSPasteboard(name: NSPasteboard.Name("com.orttaai.tests.\(UUID().uuidString)"))
        clipboard = ClipboardManager(pasteboard: pasteboard)
    }

    override func tearDown() {
        pasteboard.releaseGlobally()
        clipboard = nil
        pasteboard = nil
        super.tearDown()
    }

    func testRoundTripPlainText() {
        pasteboard.clearContents()
        pasteboard.setString("Test clipboard content", forType: .string)

        let saved = clipboard.save()
        XCTAssertFalse(saved.isEmpty, "Should save at least one item")

        // Clear and verify it's gone
        pasteboard.clearContents()
        XCTAssertNil(pasteboard.string(forType: .string))

        // Restore and verify
        clipboard.restore(saved)
        XCTAssertEqual(pasteboard.string(forType: .string), "Test clipboard content")
    }

    func testRoundTripMultipleTypes() {
        pasteboard.clearContents()

        let item = NSPasteboardItem()
        item.setString("Plain text", forType: .string)
        let rtfData = "RTF data".data(using: .utf8)!
        item.setData(rtfData, forType: .rtf)
        pasteboard.writeObjects([item])

        let saved = clipboard.save()
        XCTAssertFalse(saved.isEmpty)

        pasteboard.clearContents()
        clipboard.restore(saved)

        XCTAssertEqual(pasteboard.string(forType: .string), "Plain text")
        XCTAssertNotNil(pasteboard.data(forType: .rtf))
    }

    func testSaveEmptyPasteboard() {
        pasteboard.clearContents()

        let saved = clipboard.save()
        XCTAssertTrue(saved.isEmpty, "Should return empty for empty pasteboard")
    }

    func testRestoreEmptyArray() {
        // Should not crash
        clipboard.restore([])
    }

    func testFileURLPreservation() {
        pasteboard.clearContents()

        let tempURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("test-file.txt")
        try? "test".write(to: tempURL, atomically: true, encoding: .utf8)

        pasteboard.writeObjects([tempURL as NSURL])

        let saved = clipboard.save()
        pasteboard.clearContents()
        clipboard.restore(saved)

        // Verify some data was restored (URL types may vary)
        XCTAssertFalse(saved.isEmpty)

        // Cleanup
        try? FileManager.default.removeItem(at: tempURL)
    }

    func testStagedStringStaysOnItsOwnPasteboard() {
        clipboard.setString("Hello world")

        XCTAssertEqual(clipboard.getString(), "Hello world")
        XCTAssertEqual(pasteboard.string(forType: .string), "Hello world")
    }

    @MainActor
    func testSaveGivesUpWhenReadingTheClipboardIsSlow() async {
        // As when the clipboard holds an item copied on an iPhone that
        // doesn't answer: macOS waits 20 s before giving up on it.
        let slow = ClipboardManager(pasteboard: pasteboard, readItems: {
            Thread.sleep(forTimeInterval: 1.5)
            return []
        })
        let started = ContinuousClock.now

        let saved = await slow.save(giveUpAfterMs: 100)

        XCTAssertNil(saved)
        XCTAssertLessThan(started.duration(to: .now), .seconds(1), "the paste must not wait for the slow read")
    }

    @MainActor
    func testSaveReturnsTheClipboardWhenReadingIsQuick() async {
        pasteboard.clearContents()
        pasteboard.setString("kept", forType: .string)

        let saved = await clipboard.save(giveUpAfterMs: ClipboardManager.saveLimitMs)

        XCTAssertEqual(saved?.first?.dataByType[.string], Data("kept".utf8))
    }

    @MainActor
    func testPrepareSnapshotReusesPrefetchedClipboardWhenUnchanged() async {
        pasteboard.clearContents()
        pasteboard.setString("before recording", forType: .string)
        let readCount = OSAllocatedUnfairLock(initialState: 0)
        nonisolated(unsafe) let pb = pasteboard!
        let manager = ClipboardManager(pasteboard: pasteboard, readItems: {
            readCount.withLock { $0 += 1 }
            return ClipboardManager.readItems(from: pb)
        })

        manager.prepareSnapshot()
        let saved = await manager.save(giveUpAfterMs: ClipboardManager.saveLimitMs)

        XCTAssertEqual(saved?.first?.dataByType[.string], Data("before recording".utf8))
        XCTAssertEqual(readCount.withLock { $0 }, 1, "save() must reuse the prefetched snapshot without reading again")
    }

    @MainActor
    func testPrepareSnapshotInvalidatesWhenPasteboardChangesDuringRecording() async {
        pasteboard.clearContents()
        pasteboard.setString("old copy", forType: .string)
        clipboard.prepareSnapshot()
        try? await Task.sleep(for: .milliseconds(30))

        pasteboard.clearContents()
        pasteboard.setString("newer copy", forType: .string)
        let saved = await clipboard.save(giveUpAfterMs: ClipboardManager.saveLimitMs)

        XCTAssertEqual(saved?.first?.dataByType[.string], Data("newer copy".utf8))
    }

    @MainActor
    func testPrepareSnapshotAvoidsSecondTimeoutForUnreachableClipboard() async {
        let slow = ClipboardManager(pasteboard: pasteboard, readItems: {
            Thread.sleep(forTimeInterval: 1.5)
            return []
        })

        slow.prepareSnapshot(giveUpAfterMs: 80)
        // Wait for the background prefetch to finish timing out while "speaking".
        try? await Task.sleep(for: .milliseconds(150))

        let started = ContinuousClock.now
        let saved = await slow.save(giveUpAfterMs: 500)

        XCTAssertNil(saved)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(100), "paste must not pay a second timeout for the same changeCount")
    }

    func testContainsRemoteClipboardContentDetectsUniversalClipboardMarker() {
        XCTAssertTrue(
            ClipboardManager.containsRemoteClipboardContent(types: [
                .string,
                NSPasteboard.PasteboardType("com.apple.is-remote-clipboard")
            ])
        )
        XCTAssertFalse(
            ClipboardManager.containsRemoteClipboardContent(types: [.string, .rtf, .png])
        )
    }

    @MainActor
    func testSaveImmediatelySkipsRemoteUniversalClipboardWithoutBlocking() async {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString("from iphone", forType: .string)
        item.setData(Data([1]), forType: NSPasteboard.PasteboardType("com.apple.is-remote-clipboard"))
        pasteboard.writeObjects([item])

        let readCalled = OSAllocatedUnfairLock(initialState: false)
        let manager = ClipboardManager(pasteboard: pasteboard, readItems: {
            readCalled.withLock { $0 = true }
            Thread.sleep(forTimeInterval: 1.5)
            return []
        })

        let started = ContinuousClock.now
        let saved = await manager.save(giveUpAfterMs: 500)

        XCTAssertNil(saved, "Remote Universal Clipboard items must be skipped instead of triggering a Handoff fetch")
        XCTAssertFalse(readCalled.withLock { $0 }, "Remote clipboard fast-path must never invoke item data reads")
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(50))
    }

    @MainActor
    func testTimedOutChangeCountIsNotRetriedRepeatedly() async {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let slow = ClipboardManager(pasteboard: pasteboard, readItems: {
            calls.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 1.5)
            return []
        })

        let first = await slow.save(giveUpAfterMs: 60)
        XCTAssertNil(first)

        let started = ContinuousClock.now
        let second = await slow.save(giveUpAfterMs: 500)
        XCTAssertNil(second)
        XCTAssertLessThan(started.duration(to: .now), .milliseconds(50), "Same timed-out changeCount must return nil immediately")
        XCTAssertEqual(calls.withLock { $0 }, 1, "Must not launch a second stuck read on the same changeCount")
    }
}

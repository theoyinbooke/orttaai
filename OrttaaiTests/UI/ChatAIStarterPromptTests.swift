// ChatAIStarterPromptTests.swift
// OrttaaiTests

import AppKit
import Combine
import SwiftUI
import XCTest
@testable import Orttaai

final class ChatAIStarterPromptTests: XCTestCase {
    func testStarterPromptIDsAreStableAcrossEvaluations() {
        let first = ChatAIStarterPrompt.defaults(hasToneProfile: true)
        let second = ChatAIStarterPrompt.defaults(hasToneProfile: true)
        XCTAssertEqual(first.map(\.id), second.map(\.id))
        XCTAssertEqual(Set(first.map(\.id)).count, first.count)
        XCTAssertEqual(first.count, 4)

        // Interactive composer starters end with whitespace so typing continues naturally.
        for starter in first where !starter.sendsImmediately {
            XCTAssertTrue(starter.prompt.hasSuffix(" "), "Starter '\(starter.title)' should end with a space")
        }
        XCTAssertTrue(first.first { $0.id == "how-do-i-write" }?.sendsImmediately == true)
    }

    @MainActor
    func testHiddenScrollbarTextViewDisplaysProgrammaticDraftWithNonZeroHeight() {
        final class HostModel: ObservableObject {
            @Published var text = ""
            @Published var height: CGFloat = 0
            @Published var focusID = 0
        }

        struct Wrapper: View {
            @ObservedObject var model: HostModel
            var body: some View {
                HiddenScrollbarTextView(
                    text: $model.text,
                    contentHeight: $model.height,
                    focusRequestID: model.focusID
                )
                .frame(width: 600, height: 68)
            }
        }

        let model = HostModel()
        let hosting = NSHostingView(rootView: Wrapper(model: model))
        hosting.frame = NSRect(x: 0, y: 0, width: 600, height: 68)
        hosting.layoutSubtreeIfNeeded()

        let prompt = ChatAIStarterPrompt.defaults(hasToneProfile: false)[0].prompt
        model.text = prompt
        model.focusID += 1
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        func findTextView(in view: NSView) -> NSTextView? {
            if let tv = view as? NSTextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(in: sub) { return found }
            }
            return nil
        }

        let textView = findTextView(in: hosting)
        XCTAssertNotNil(textView)
        XCTAssertEqual(textView?.string, prompt)
        XCTAssertGreaterThan(textView?.frame.width ?? 0, 100)
        XCTAssertGreaterThan(textView?.frame.height ?? 0, 10)
        XCTAssertEqual(textView?.selectedRange().location, (prompt as NSString).length)
    }
}

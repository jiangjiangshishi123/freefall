import AppKit
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

private final class PreviewBoard: PasteboardWriting {
    var text: String?
    func write(_ text: String) -> Bool { self.text = text; return true }
}

private struct PreviewFixture: View {
    @ObservedObject var state: AppState
    var body: some View {
        if let answer = state.answer { PopoverView(state: state).answerCard(answer) }
    }
}

/// Only operate the preview and a test-backed Copy button. Never press
/// Insert. Even the fixture has no active session or real pasteboard.
@MainActor
@Test(arguments: ["condition", "spacing", "format", "emoji", "empty"])
func previewTheLinePreparedForInsert(example: String) async throws {
    _ = NSApplication.shared
    let suite = "ai.freefall.insert-preview.\(UUID())"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    store.set("Local", forKey: "provider")
    let memory = MemoryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
    let state = AppState(store: store, memory: memory)
    let board = PreviewBoard()
    state.pasteboard = board
    state.draft = "Unsent request"
    let text: String
    switch example {
    case "condition": text = String(repeating: "Review the project summary. ", count: 71) + "Share notes only after review."
    case "spacing": text = "At 3 pm.\n\nBring  slides.\tThanks"
    case "format": text = "Review\u{200B} the \u{202E}schedule"
    case "emoji": text = String(repeating: "👍🏽", count: 1010)
    default: text = "\u{200E}\u{200F}"
    }
    state.showAnswer(text)
    let width: CGFloat = example == "spacing" ? 240 : 332
    let view = PreviewFixture(state: state).frame(width: width, height: 2400, alignment: .top)
        .environment(\.accessibilityEnabled, true)
    let host = NSHostingView(rootView: view)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 2400),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    defer { window.orderOut(nil) }

    func settle() async throws {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    func elements(_ node: AnyObject) -> [AnyObject] {
        [node] + (node.accessibilityChildren?() ?? []).flatMap { elements($0 as AnyObject) }
    }
    func button(_ label: String) -> AnyObject? {
        elements(host).first { $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == label }
    }
    func values() -> [String] {
        elements(host).filter { $0.accessibilityRole?() == .staticText }.compactMap { $0.accessibilityValue?() }
    }

    try await settle()
    if let prepared = AnswerText.forInsert(text) {
        let preview = try #require(button("Preview Insert"))
        let closed: String? = preview.accessibilityValue?()
        #expect(closed == "Collapsed")
        let hint = preview.accessibilityHelp?() ?? ""
        #expect(hint.contains(prepared.unicodeScalars.count == CommandParser.maxTypeChars ? "limit" : "one line"))
        #expect(preview.accessibilityPerformPress?() == true)
        try await settle()
        #expect(values().contains { $0.utf8.elementsEqual(prepared.utf8) })
        let close = try #require(button("Hide Insert preview"))
        #expect(close.accessibilityPerformPress?() == true)
        try await settle()
        let again = try #require(button("Preview Insert"))
        #expect(again.accessibilityPerformPress?() == true)
        try await settle()
    } else {
        #expect(values().contains { $0.contains("nothing to insert") })
        #expect(button("Preview Insert") == nil)
    }
    #expect(board.text == nil && state.answer == text)
    let copy = try #require(button("Copy"))
    #expect(copy.accessibilityPerformPress?() == true)
    #expect(board.text == text)
    state.showAnswer("A new\nreply")
    try await settle()
    #expect(button("Preview Insert") != nil && button("Hide Insert preview") == nil)
    state.showAnswer("A short answer")
    try await settle()
    #expect(button("Preview Insert") == nil && button("Hide Insert preview") == nil)
    state.showProblem(text)
    try await settle()
    #expect(button("Preview Insert") == nil && button("Insert") == nil)
    #expect(button("Copy a report") != nil)
    #expect(!state.insertPending && state.session == nil && state.pendingText.isEmpty)
    #expect(state.draft == "Unsent request" && !window.isVisible)
}

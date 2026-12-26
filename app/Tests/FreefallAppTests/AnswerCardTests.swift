import AppKit
import FreefallClient
import SwiftUI
import Testing
@testable import FreefallApp

private final class AnswerBoard: PasteboardWriting {
    var text: String?
    func write(_ text: String) -> Bool { self.text = text; return true }
}

private struct AnswerFixture: View {
    @ObservedObject var state: AppState
    var body: some View {
        if let answer = state.answer { PopoverView(state: state).answerCard(answer) }
    }
}

@MainActor
@Test(arguments: ["lines", "wrapped", "narrow", "word", "CJK", "problem"])
func readTheEndOfAnAnswerInPlace(example: String) async throws {
    _ = NSApplication.shared
    let suite = "ai.freefall.answer-card.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("Local", forKey: "provider")
    let state = AppState(store: defaults)
    let board = AnswerBoard()
    state.pasteboard = board
    state.draft = "Unsent request"
    let width: CGFloat = example == "narrow" ? 240 : 332
    let text: String
    switch example {
    case "lines": text = String(repeating: "A short line\n", count: 6) + "Final note"
    case "word": text = String(repeating: "W", count: 250)
    case "CJK": text = String(repeating: "请先核对结果再继续", count: 30)
    case "problem": text = String(repeating: "Details\n", count: 7) + "Retry in Settings"
    default: text = String(repeating: "Read the report and check the figures. ", count: 15) + "Final note"
    }
    if example == "problem" { state.showProblem(text) } else { state.showAnswer(text) }
    let content = AnswerFixture(state: state).frame(width: width, height: 1000, alignment: .top)
        .environment(\.accessibilityEnabled, true)
    let host = NSHostingView(rootView: content)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 1000),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    defer { window.orderOut(nil) }

    func elements() -> [AnyObject] {
        host.layoutSubtreeIfNeeded()
        return host.accessibilityChildren() as? [AnyObject] ?? []
    }
    func button(_ title: String) -> AnyObject? {
        elements().first { $0.accessibilityRole?() == .button && $0.accessibilityLabel?() == title }
    }
    func waitFor(_ title: String) async throws -> AnyObject? {
        for _ in 0..<50 {
            if let control = button(title) { return control }
            try await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }
    func textHeight() -> CGFloat {
        elements().filter { $0.accessibilityRole?() == .staticText }
            .compactMap { $0.accessibilityFrame?().height }.max() ?? 0
    }

    let expand = try await waitFor("Show more")
    let more = try #require(expand, "Cannot read the end of the message in this card")
    let hint = more.accessibilityHelp?() ?? ""
    #expect(hint.contains(example == "problem" ? "error" : "answer"))
    let collapsed: String? = more.accessibilityValue?()
    #expect(collapsed == "Collapsed")
    #expect(elements().filter { $0.accessibilityRole?() == .staticText }.count == 2)
    let preview = textHeight()
    #expect(more.accessibilityPerformPress?() == true)
    let collapse = try await waitFor("Show less")
    let less = try #require(collapse)
    let expanded: String? = less.accessibilityValue?()
    #expect(expanded == "Expanded")
    let full = NSHostingController(rootView: Text(text).font(T.body).fixedSize(horizontal: false, vertical: true))
    let expected = full.sizeThatFits(in: CGSize(width: width - 20, height: 1000))
    #expect(textHeight() > preview)
    #expect(textHeight() >= expected.height - 2)
    #expect((button("Insert") == nil) == (example == "problem"))
    #expect((button("Copy a report") != nil) == (example == "problem"))
    #expect(board.text == nil)
    let copy = try #require(button("Copy"))
    #expect(copy.accessibilityPerformPress?() == true)
    #expect(board.text == text)

    #expect(less.accessibilityPerformPress?() == true)
    let again = try await waitFor("Show more")
    #expect(textHeight() == preview)
    #expect(again?.accessibilityPerformPress?() == true)
    let reopened = try await waitFor("Show less")
    #expect(reopened != nil)
    state.showAnswer("Short replacement")
    _ = try await waitFor("Insert")
    for _ in 0..<50 where textHeight() >= preview { try await Task.sleep(for: .milliseconds(10)) }
    #expect(textHeight() < preview && button("Show more") == nil && button("Show less") == nil)
    if example == "lines" {
        state.showAnswer((1...6).map { "Line \($0)" }.joined(separator: "\n"))
        for _ in 0..<50 where textHeight() < preview { try await Task.sleep(for: .milliseconds(10)) }
        #expect(textHeight() == preview && button("Show more") == nil)
    }
    #expect(state.draft == "Unsent request" && !state.insertPending && state.pendingText.isEmpty)
}

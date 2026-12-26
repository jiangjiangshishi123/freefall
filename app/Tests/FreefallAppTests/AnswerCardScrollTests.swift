import AppKit
import SwiftUI
import Testing
@testable import FreefallApp

/// Exercise the command box's own scroll view, including a replacement while
/// the reader is at the end of a long message. No events leave the test window.
@MainActor
@Test func aShortCommandBoxCanReachTheLastLineAndTheNextMessage() async throws {
    _ = NSApplication.shared
    let suite = "ai.freefall.short-answer-box.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("Local", forKey: "provider")
    let state = AppState(store: defaults)
    state.keyIsSaved = { _ in false }
    state.chatgptSignIn = .missing
    state.status = .connected
    state.draft = "Unsent request"
    state.showAnswer(String(repeating: "Review the sample report.\n", count: 30) + "Final note")
    let content = PopoverView(state: state, maximumHeight: 480).environment(\.accessibilityEnabled, true)
    let host = NSHostingController(rootView: content)
    host.sizingOptions = [.preferredContentSize]
    host.view.setFrameSize(host.preferredContentSize)
    let window = NSWindow(contentViewController: host)
    window.styleMask = .borderless
    defer { window.orderOut(nil) }

    func activity(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.frame.width == 360 { return scroll }
        for child in view.subviews {
            if let scroll = activity(in: child) { return scroll }
        }
        return nil
    }
    func element(_ doc: NSView, at point: CGPoint) -> AnyObject? {
        let location = window.convertPoint(toScreen: doc.convert(point, to: nil))
        return host.view.accessibilityHitTest(location) as AnyObject?
    }
    func waitForPreview(_ hint: String) async throws -> AnyObject? {
        for _ in 0..<100 {
            host.view.layoutSubtreeIfNeeded()
            if let scroll = activity(in: host.view), let doc = scroll.documentView,
               host.view.bounds.height == 480, scroll.contentSize.height > 0, scroll.documentVisibleRect.minY <= 1 {
                for x in stride(from: 190, through: 270, by: 10) {
                    if let hit = element(doc, at: CGPoint(x: x, y: 32)),
                       hit.accessibilityLabel?() == "Show more", hit.accessibilityHelp?()?.contains(hint) == true {
                        return hit
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }
    let first = try await waitForPreview("answer")
    let more = try #require(first)
    let scroll = try #require(activity(in: host.view))
    let doc = try #require(scroll.documentView)
    let compactHeight = doc.frame.height
    #expect(more.accessibilityPerformPress?() == true)
    // The accessibility tree can update one layout pass after the scroll document.
    var expanded: NSRect?
    for _ in 0..<100 {
        host.view.layoutSubtreeIfNeeded()
        if doc.frame.height > compactHeight, let message = element(doc, at: CGPoint(x: 35, y: 55)),
           message.accessibilityRole?() == .staticText, let frame = message.accessibilityFrame?(),
           frame.height > scroll.contentSize.height {
            expanded = doc.convert(window.convertFromScreen(frame), from: nil)
            break
        }
        try await Task.sleep(for: .milliseconds(10))
    }
    let body = try #require(expanded, "The full answer must extend below the viewport")
    let lastLine = CGRect(x: 36, y: body.maxY - 16, width: 12, height: 16)
    doc.scrollToVisible(lastLine.insetBy(dx: 0, dy: -4))
    #expect(scroll.documentVisibleRect.contains(lastLine))
    #expect(host.view.bounds.size == CGSize(width: 360, height: 480))

    state.showProblem(String(repeating: "Another line.\n", count: 10) + "Retry in Settings")
    let next = try await waitForPreview("error")
    #expect(next != nil, "The new message starts with its preview controls visible")
    #expect(state.draft == "Unsent request" && state.pendingText.isEmpty)
}

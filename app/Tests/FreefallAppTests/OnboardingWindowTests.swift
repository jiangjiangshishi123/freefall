import AppKit
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

@MainActor
@Test func setupWindowKeepsTheFooterVisibleWhenItsContentScrolls() async throws {
    _ = NSApplication.shared
    let suite = "ai.freefall.setup-window.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    store.set("Local", forKey: "provider")
    let state = AppState(store: store)
    OnboardingRender.reset(state)
    let setup = OnboardingView(state: state, flow: .walked(to: .practice),
                               previewGrants: [true, false, false], speechPreview: OnboardingRender.speech())
    // Host the actual step without starting the outer view's permission polling.
    let content = setup.stepPage.ignoresSafeArea().environment(\.accessibilityEnabled, true)
    let area = NSRect(x: 0, y: 46, width: 1152, height: 560)
    let window = AppWindows.onboardingWindow(AnyView(content), in: area)
    defer { window.orderOut(nil) }
    let host = try #require(window.contentView)

    func findScrollView(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = findScrollView(child) { return scroll }
        }
        return nil
    }

    func doneFrame() async throws -> NSRect {
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            for y in stride(from: 4, to: 100, by: 4) {
                let point = window.convertPoint(toScreen: NSPoint(x: 650, y: y))
                if let hit = host.accessibilityHitTest(point) as AnyObject?,
                   hit.accessibilityRole?() == .button, hit.accessibilityLabel?() == "Done",
                   let frame = hit.accessibilityFrame?() {
                    return window.convertFromScreen(frame)
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The Done button did not appear in the setup footer")
        return .zero
    }

    let button = try await doneFrame()
    #expect(window.frame.height <= area.height)
    #expect(!button.isEmpty && window.contentLayoutRect.contains(button))
    let scroll = try #require(findScrollView(host))
    let document = try #require(scroll.documentView)
    #expect(scroll.contentSize.height > 0 && document.frame.height > scroll.contentSize.height)
    let start = scroll.contentView.bounds.minY
    let end = document.bounds.maxY - scroll.contentSize.height
    scroll.contentView.scroll(to: NSPoint(x: 0, y: end))
    #expect(scroll.contentView.bounds.minY != start)
    #expect(abs(scroll.contentView.bounds.maxY - document.bounds.maxY) <= 1)
    let afterScroll = try await doneFrame()
    #expect(afterScroll == button)

    // A cached window on a larger desktop gets its normal height back.
    AppWindows.fitOnboarding(window, in: NSRect(x: 0, y: 0, width: 1440, height: 880))
    let expected = window.frameRect(forContentRect: NSRect(origin: .zero, size: OnboardingView.size))
    #expect(window.frame.size == expected.size)
    #expect(!state.onboarded && state.pendingText.isEmpty)
}

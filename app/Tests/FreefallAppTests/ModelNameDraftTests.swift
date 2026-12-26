import AppKit
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

@MainActor
@Test func modelDraftDoesNotReplaceAnotherWindowsChoiceOrApplyTwice() {
    let state = onboardingState()
    state.model = "catalog/vision:beta"
    state.providerPickedForMe = true
    var calls = 0
    state.applyBrainSettings = { calls += 1 }
    var first = ModelNameDraft()
    var second = ModelNameDraft()
    first.update("catalog/vision:beta", in: state)
    first.apply(to: state)
    #expect(state.providerPickedForMe && calls == 0)
    first.update("old-window", in: state)
    second.update("catalog/新版:4b", in: state)
    second.apply(to: state)  // Return
    second.apply(to: state)  // Continue
    first.apply(to: state)
    #expect(calls == 1)
    #expect(state.model == "catalog/新版:4b" && !state.providerPickedForMe)

    first.update("stale", in: state)
    state.provider = "Local"  // same model name, different provider
    first.apply(to: state)
    #expect(state.model == "catalog/新版:4b" && calls == 1)
}

@MainActor
@Test func modelDraftPreservesTheExistingEmptyNameFallback() {
    let state = onboardingState()
    state.provider = "Local"
    var calls = 0
    state.applyBrainSettings = { calls += 1 }
    var draft = ModelNameDraft()
    draft.update("   ", in: state)
    #expect(calls == 0 && draft.pending(in: state) == "   ")
    draft.apply(to: state)
    #expect(calls == 1 && draft.pending(in: state) == nil)
    #expect(state.providerSpec == "ollama:" + BrainLaunch.provider(named: "Local").defaultModel)
}

private struct ModelFieldFixture: View {
    let state: AppState
    let setup: Bool
    @ViewState var draft = ModelNameDraft()

    var body: some View {
        ModelNameField(state: state, draft: $draft, onboarding: setup)
            .frame(width: 260, height: 100)
            .environment(\.accessibilityEnabled, true)
    }
}

@MainActor
@Test(arguments: [true, false])
func modelDraftHasAccessibleApplyAndRevertButtons(setup: Bool) async throws {
    _ = NSApplication.shared
    let state = onboardingState()
    let original = state.model
    var calls = 0
    state.applyBrainSettings = { calls += 1 }
    let host = NSHostingView(rootView: ModelFieldFixture(state: state, setup: setup))
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    defer { window.orderOut(nil) }
    func settle() async throws {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(15))
        }
    }
    func control(_ title: String, _ node: AnyObject) -> AnyObject? {
        if node.accessibilityRole?() == .button, node.accessibilityLabel?() == title { return node }
        for child in node.accessibilityChildren?() ?? [] {
            if let button = control(title, child as AnyObject) { return button }
        }
        return nil
    }
    func field(in view: NSView) -> NSTextField? {
        if let text = view as? NSTextField, text.isEditable { return text }
        for child in view.subviews { if let text = field(in: child) { return text } }
        return nil
    }
    try await settle()
    let input = try #require(field(in: host))
    for title in ["Revert model name", "Apply model name"] {
        input.stringValue = "fixture-name"
        input.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: input))
        try await settle()
        let button = try #require(control(title, host))
        #expect(button.accessibilityHelp?()?.isEmpty == false)
        #expect(button.accessibilityPerformPress?() == true)
        try await settle()
        #expect(control(title, host) == nil)
        #expect(state.model == (title == "Revert model name" ? original : "fixture-name"))
        #expect(input.stringValue == state.model)
    }
    #expect(calls == 1)
}

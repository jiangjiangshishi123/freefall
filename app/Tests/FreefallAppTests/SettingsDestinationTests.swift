import AppKit
import SwiftUI
import Testing
@testable import FreefallApp

/// Inspect and press only the named button in this offscreen SwiftUI view.
@MainActor
func pressSettingsButton(_ title: String, in content: some View) throws -> String {
    let host = NSHostingView(rootView: content.frame(width: 332).environment(\.accessibilityEnabled, true))
    host.frame = CGRect(x: 0, y: 0, width: 332, height: 160)
    host.layoutSubtreeIfNeeded()
    func find(_ item: AnyObject) -> AnyObject? {
        if item.accessibilityRole?() == .button, item.accessibilityLabel?() == title { return item }
        for child in item.accessibilityChildren?() ?? [] {
            if let match = find(child as AnyObject) { return match }
        }
        return nil
    }
    let button = try #require(find(host))
    let hint = button.accessibilityHelp?() ?? ""
    #expect(button.accessibilityPerformPress?() == true)
    return hint
}

@MainActor
@Test func commandBoxButtonsIdentifyWhereToFixSetup() throws {
    _ = NSApplication.shared
    let state = onboardingState()
    state.chatgptSignIn = .missing
    state.keyIsSaved = { _ in false }
    state.draft = "Unsent request"
    var opened = 0
    let box = PopoverView(state: state, openSettings: { opened += 1 })
    let missing = try #require(state.modelOffer)
    try #require(missing.provider == nil)
    let pick = try pressSettingsButton("Pick a real model", in: box.modelOffer(missing))
    #expect(pick.contains("Models"))

    state.chatgptSignIn = .chatgpt
    let alternative = try #require(state.modelOffer)
    let other = try pressSettingsButton("Other models", in: box.modelOffer(alternative))
    #expect(other.contains("Models"))
    let change = try pressSettingsButton("Change", in: box.shortcutNotice("In use", dismissable: false))
    #expect(change.contains("Shortcuts"))
    #expect(opened == 3 && state.draft == "Unsent request")
    #expect(state.session == nil && state.provider == "OpenAI")
}

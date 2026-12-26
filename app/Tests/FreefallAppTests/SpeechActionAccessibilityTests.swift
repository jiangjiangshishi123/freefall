import AppKit
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

/// Read the same controls a user can reach by role, independently of nearby text.
/// Only this offscreen view has accessibility enabled. No system setting changes.
@MainActor
func speechControls(_ content: some View, role: NSAccessibility.Role = .button,
                    hints: Bool = false) -> [String: String] {
    let host = NSHostingView(rootView: content.environment(\.accessibilityEnabled, true))
    host.frame = CGRect(x: 0, y: 0, width: 650, height: 400)
    host.layoutSubtreeIfNeeded()
    var controls: [String: String] = [:]
    func read(_ node: AnyObject) {
        if node.accessibilityRole?() == role {
            let value: String = role == .button ? (node.accessibilityValue?() ?? "") : ""
            controls[node.accessibilityLabel?() ?? ""] = hints ? (node.accessibilityHelp?() ?? "") : value
        }
        for child in node.accessibilityChildren?() ?? [] { read(child as AnyObject) }
    }
    read(host)
    return controls
}

@MainActor
@Test func onboardingCancelIdentifiesTheSpeechModelAndProgress() {
    let voice = OnboardingView(state: onboardingState())
    for m in LocalSpeechModel.all {
        let cancel = voice.speechAction(m, .downloading(0.25), inUse: false)
        #expect(speechControls(cancel) == ["Cancel \(m.name) download": "25 percent"])
    }
}

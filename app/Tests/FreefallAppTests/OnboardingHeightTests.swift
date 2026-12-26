import AppKit
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

@MainActor
@Test func setupPagesFitShorterHeightProposals() throws {
    _ = NSApplication.shared
    let suite = "ai.freefall.onboarding-height.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    store.set("Local", forKey: "provider")
    let state = AppState(store: store)
    OnboardingRender.reset(state)
    state.agentAccounts = OnboardingRender.accounts([.codex])

    for step in OnboardingStep.allCases {
        let page = OnboardingView(state: state, flow: .walked(to: step), previewGrants: [true, false, false],
                                  speechPreview: OnboardingRender.speech())
        // Measure each real step without presenting a window or starting its onAppear work.
        let host = NSHostingController(rootView: page)
        for height in [560, 640, 700, 800] {
            let size = host.sizeThatFits(in: CGSize(width: 720, height: height))
            #expect(size == CGSize(width: 720, height: min(height, 700)), "\(step.name) at \(height) pt")
        }
    }
}

import Foundation
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

/// An app session can be offline while the process Freefall started is still
/// running (#2909). Use the same settings and vary just that process state.
@MainActor
@Test func reportSeparatesTheAppSessionFromItsBrainProcess() throws {
    let suite = "ai.freefall.session-report.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    store.set("Demo", forKey: "provider")
    let app = AppState(store: store)
    app.readPermissions = { .init(screenRecording: false, accessibility: false, microphone: .allowed) }
    app.status = .off
    app.brainIsRunning = { false }
    let stopped = app.reportFacts().brain
    app.brainIsRunning = { true }
    let running = app.reportFacts().brain
    #expect(stopped != running)
    #expect(stopped.contains("app-managed process not running"))
    #expect(running.contains("app-managed process running"))
    #expect(running.contains("session Not connected"))
}

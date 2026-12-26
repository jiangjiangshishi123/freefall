import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

/// Neither the planner string nor the decider is a trusted display name.
@MainActor
@Test func plannerComparisonFollowsOnlyTheCurrentSessionAndSelection() throws {
    let suite = "ai.freefall.planner-comparison.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    store.set("Local", forKey: "provider")
    store.set("qwen2.5vl:7b", forKey: "model")
    let state = AppState(store: store)
    state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: false)))
    state.scheduleReconnect = { _, _ in }
    state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    func session() -> ClientSession {
        let s = ClientSession(config: SessionConfig())
        state.session = s
        state.wire(s)
        return s
    }
    let first = session()
    let local = BrainLaunch.provider(named: "Local")
    let known = SessionCreated(session: "a", provider: "ollama:\(local.defaultModel)", decider: "local", stt: "off")
    #expect(state.sessionPlannerMatch == nil)
    first.events.connected(known)
    #expect(state.sessionPlannerMatch == .differs)
    #expect(state.sessionPlannerDefault == "Local / \(local.defaultModel)")
    #expect(state.model == "qwen2.5vl:7b")
    state.model = " \(local.defaultModel) "
    #expect(state.sessionPlannerMatch == .matches)
    #expect(state.sessionPlannerDefault == nil)
    state.firstLook = true
    #expect(state.sessionPlannerMatch == nil)
    state.firstLook = false

    let second = session()
    let hidden = "private-marker"
    second.events.connected(SessionCreated(session: "b", provider: "ollama:\(hidden)\nmore", stt: "off"))
    #expect(state.sessionPlannerMatch == .differs)
    #expect(state.sessionPlannerDefault == nil)
    // The same report can contain both a mismatched planner and a remote
    // brain address. Its address keeps the upstream URL filtering.
    var facts = state.reportFacts()
    facts.brain = "connected at wss://fixture-user:fixture-pass" + "@"
        + "brain.example.invalid:9443/v1/session?q=fixture-query#fixture-fragment"
    let report = DiagnosticReport.text(facts, logs: [], secrets: [])
    #expect(report.contains("Session planner ID: Differs from Settings"))
    #expect(report.contains("Brain: connected at wss://brain.example.invalid:9443/v1/session"))
    #expect(!report.contains(hidden) && !report.contains("fixture-"))
    first.events.connected(known)
    #expect(state.sessionPlannerMatch == .differs)
    second.events.connected(SessionCreated(session: "c", provider: " ", decider: "local", stt: "off"))
    #expect(state.sessionPlannerMatch == .notReported)
    second.events.disconnected("Fixture stopped")
    #expect(state.sessionPlannerMatch == nil)
    #expect(!DiagnosticReport.text(state.reportFacts(), logs: [], secrets: []).contains("Session planner ID"))
}

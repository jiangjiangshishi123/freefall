import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

/// #800: a model from config.toml can win on the same service. The app's
/// selection stays put, but its report must distinguish the two sessions.
@MainActor
@Test func reportDistinguishesTheSessionPlannerFromTheSelectedModel() throws {
    let suite = "ai.freefall.session-planner.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    store.set("Local", forKey: "provider")
    store.set("qwen3-vl:4b-instruct", forKey: "model")
    let state = AppState(store: store)
    state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .allowed) }
    state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: false)))
    func report(_ planner: String?) -> String {
        let client = ClientSession(config: SessionConfig())
        state.session = client
        state.wire(client)
        client.events.connected(SessionCreated(session: "example", provider: planner, decider: "local",
                                               stt: "off", voice_local: false))
        #expect(state.status == .connected)
        return DiagnosticReport.text(state.reportFacts(), logs: [], secrets: [])
    }

    let matching = report("ollama:qwen3-vl:4b-instruct")
    let different = report("ollama:qwen2.5vl:7b")
    #expect(matching.contains("Session planner ID: Matches Settings"))
    #expect(different.contains("Session planner ID: Differs from Settings"))
    #expect(!different.contains("qwen2.5vl:7b"))
    #expect(state.model == "qwen3-vl:4b-instruct")
    #expect(report(nil).contains("Session planner ID: Not reported"))
}

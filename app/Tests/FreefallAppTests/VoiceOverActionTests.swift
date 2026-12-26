import Foundation
import FreefallCore
import Testing
@testable import FreefallApp
@testable import FreefallClient

/// Synthetic outcomes on a session that never starts. Collect the strings
/// before AppKit so no sound, focus change or VoiceOver permission is needed.
@MainActor
@Test func voiceOverRequestsOnlyNewActionsOnTheActiveTask() throws {
    let suite = "ai.freefall.announcements.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("Demo", forKey: "provider")
    let state = AppState(store: defaults)
    let session = ClientSession(config: SessionConfig())
    state.session = session
    state.wire(session)
    state.brainSession = "one"
    var requests: [String] = []
    state.postActionResult = { requests.append($0) }
    let click = WireCommand(cmdID: "c", line: "click 10 20")
    let preview = ExecOutcome(ok: true, via: "dry-run")

    #expect(!state.announceActionResults)
    session.events.task(TaskUpdated(taskID: "a", state: "active", title: "Example"))
    session.events.commandDone(click, preview)
    #expect(requests.isEmpty && state.current?.steps.count == 1)
    state.announceActionResults = true
    #expect(AppState(store: defaults).announceActionResults)
    session.events.task(TaskUpdated(taskID: "a", state: "done", title: "Example"))
    session.events.commandDone(click, preview)  // no active task
    #expect(requests.isEmpty)

    session.events.task(TaskUpdated(taskID: "b", state: "active", title: "Example"))
    session.events.commandDone(click, preview)
    session.events.commandDone(click, preview)
    let type = WireCommand(cmdID: "t", line: "type #3 \"sample words\"")
    session.events.commandDone(type, ExecOutcome(ok: true, via: "ax-insert"))
    session.events.commandDone(WireCommand(cmdID: "k", line: "press cmd+l"),
                               ExecOutcome(ok: false, error: "private reason", via: "none"))
    #expect(requests == ["Freefall. Dry run. Click planned", "Freefall. Text entry sent", "Freefall. Key press failed"])
    #expect(state.current?.steps.count == 3)

    state.overlay.model.confirm = .init(id: "q", summary: "Example", total: 5, start: 0)
    session.events.commandDone(WireCommand(cmdID: "d", line: "click 10 20"), preview)
    #expect(state.overlay.model.confirm?.id == "q")
    state.overlay.model.confirm = nil
    state.session = ClientSession(config: SessionConfig())
    session.events.commandDone(WireCommand(cmdID: "e", line: "click 10 20"), preview)
    #expect(requests.count == 3)
    #expect(state.current?.steps.map(\.id) == ["c", "t", "k", "d"])
}

@Test func voiceOverResultsNeverReadTheCommandPayload() {
    func result(_ line: String, via: String = "pid-events") -> String? {
        Step(id: "demo", line: line, text: "private caption", status: .done, via: via).voiceOverResult
    }
    #expect(result("type \"private sentence\"") == "Text entry sent")
    #expect(result("press a") == "Key press sent")
    #expect(result("open \"Private App\"", via: "workspace") == "Open request sent")
    #expect(result("focus #2", via: "ax-focus") == "Focus request sent")
    #expect(result("copy 10 20 30 40", via: "clipboard") == "Copy request sent")
    #expect(result("type \"private sentence\"", via: "dry-run") == "Dry run. Text entry planned")
    for via in ["", "none", "noop", "virtual", "unknown"] {
        #expect(result("click 10 20", via: via) == nil)
    }
    for line in ["unparsed text", "note \"private note\"", "say \"model reply\"", "done \"summary\"",
                 "answer \"written answer\"", "wait 250", "point 10 20 \"button\""] {
        #expect(result(line) == nil)
    }
}

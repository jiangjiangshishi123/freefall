import Foundation
import Testing
@testable import FreefallApp

@MainActor
@Test func replayRechecksTheSelectionAndSessionAtActivation() throws {
    let suite = "ai.freefall.history-replay-guard.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    store.set("Local", forKey: "provider")
    let state = AppState(store: store)
    state.mode = .background
    state.brainSession = "current"
    state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .denied) }
    state.recordReadiness = { _ in }
    state.ensureBrain = { _, _ in Issue.record("Unexpected launch") }
    let history = HistoryView(state: state)
    let previous = TaskRecord(id: "old", title: "Read notes", state: "done", started: Date(), mode: "background")
    let stale = TaskRecord(id: "s", run: "current-old/1", title: "Other session", state: "active",
                           started: Date(), mode: "background")
    state.tasks = [previous, stale]
    #expect(history.replayNotice(for: previous) == nil)

    // A task starts just after the user sees an enabled Replay button.
    state.tasks.insert(TaskRecord(id: "n", run: "current/2", title: "New request", state: "active",
                                  started: Date(), mode: "background"), at: 0)
    history.replay(previous)
    #expect(state.mode == .background && state.pendingText.isEmpty)
    state.tasks.removeFirst()

    state.status = .connecting
    history.replay(previous)
    #expect(state.mode == .background && state.pendingText.isEmpty)
    state.status = .off
    state.pendingText = ["Already waiting"]
    history.replay(previous)
    #expect(state.mode == .background && state.pendingText == ["Already waiting"])
    state.stop()
    #expect(history.replayNotice(for: previous) == nil)
    #expect(state.pendingText.isEmpty)

    state.tasks = [previous]
    state.tasks[0].title = "Changed title"
    history.replay(previous)
    #expect(state.mode == .background && state.pendingText.isEmpty)

    var redacted = previous
    redacted.title = "type [typed 5 chars]"
    state.tasks = [redacted]
    #expect(history.replayNotice(for: redacted) != nil)
    history.replay(redacted)
    state.tasks = []
    history.replay(previous)
    #expect(state.mode == .background && state.pendingText.isEmpty)
}

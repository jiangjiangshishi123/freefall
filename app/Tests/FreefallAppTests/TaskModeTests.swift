import AppKit
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

/// A new model is selected while the previous brain is still stopping. Its
/// last task updates belong to the session that was actually created.
@MainActor
@Test func tasksKeepTheirSessionModeDuringAModelChange() throws {
    for (provider, requested, expected, next) in [
        ("Demo", InputMode.background, InputMode.dryRun, "OpenAI"),
        ("Demo", .drive, .dryRun, "OpenAI"),
        ("OpenAI", .background, .background, "Demo"),
        ("OpenAI", .drive, .drive, "Demo"),
    ] {
        let state = onboardingState()
        state.onboarded = true
        state.provider = provider
        state.driveConsent = true
        state.mode = requested
        var config = state.sessionConfig(at: SessionConfig().brainURL)
        config.captureEnabled = false
        config.inputTap = false
        #expect(config.mode == expected)
        let session = ClientSession(config: config)  // never started
        state.session = session
        state.brainSession = "test"
        state.wire(session)
        state.brainIsRunning = { true }
        var stopping = false
        state.stopOwnBrain = { _ in stopping = true }
        state.chooseModel(next)
        try #require(stopping && state.session === session && state.effectiveMode != expected)
        session.events.task(TaskUpdated(taskID: "1", state: "active", title: "Open notes"))
        #expect(state.current?.mode == expected.rawValue)
        session.events.task(TaskUpdated(taskID: "1", state: "done", title: "Open notes"))
        let data = try #require(HistoryStore.encoded(state.tasks, session: state.brainSession))
        let saved = try JSONDecoder().decode([TaskRecord].self, from: data)
        #expect(saved.first?.mode == expected.rawValue)
    }
}

/// Browse a replay next to its original without opening either detail pane.
@MainActor
@Test func recentAndHistoryIdentifyTheRecordedModeAlongsideStatus() throws {
    _ = NSApplication.shared
    let state = onboardingState()
    let history = HistoryView(state: state)
    let box = PopoverView(state: state)
    let date = Date(timeIntervalSinceReferenceDate: 0)
    var task = TaskRecord(id: "1", title: "Open notes", state: "done", started: date, ended: date, mode: "dry-run")

    func values(_ node: AnyObject) -> [String] {
        let value: String? = node.accessibilityValue?()
        return [value].compactMap { $0 } + (node.accessibilityChildren?() ?? []).flatMap { values($0 as AnyObject) }
    }

    func check(_ status: String, _ mode: String) {
        state.tasks = [task]
        for (view, width) in [(AnyView(box.recent), 332.0), (AnyView(history.row(task)), 194.0)] {
            let host = NSHostingView(rootView: view.environment(\.accessibilityEnabled, true))
            host.frame = CGRect(x: 0, y: 0, width: width, height: 70)
            host.layoutSubtreeIfNeeded()
            let labels = values(host)
            #expect(labels.contains { $0.contains(status) && $0.contains(mode) }, "\(width) points, \(labels)")
        }
    }

    check("Completed", "Dry-run")
    task.mode = "guide"
    check("Completed", "Guide")
    task.mode = "background"
    check("Completed", "Background")
    task.mode = "drive"
    check("Completed", "Drive")
    task.steps = [Step(id: "1", line: "click 10 10", text: "Clicked", status: .done, via: "dry-run")]
    check("Completed", "dry-run steps")
    task.steps = []
    task.mode = "dryRun"
    task.state = "queued"
    check("Queued", "Dry-run")
    task.state = "stopped"
    check("Stopped", "Dry-run")
    task.state = "interrupted"
    task.mode = "future"
    check("Interrupted", "Unknown mode")
}

@MainActor
@Test func oldHistoryUsesKnownModeNamesWithoutGuessing() throws {
    let data = Data("""
    [{"id":"1","title":"Open notes","state":"done","started":700000000,"mode":"dryRun","notes":[],"steps":[]},
     {"id":"2","title":"Open notes","state":"done","started":700000000,"mode":"other-value","notes":[],"steps":[]}]
    """.utf8)
    let tasks = try JSONDecoder().decode([TaskRecord].self, from: data)
    let view = HistoryView(state: onboardingState())
    #expect(view.meta(tasks[0], waited: 0).contains("Dry-run"))
    let unknown = view.meta(tasks[1], waited: 0)
    #expect(unknown.contains("Unknown mode"))
    #expect(!unknown.localizedCaseInsensitiveContains("other-value"))
}

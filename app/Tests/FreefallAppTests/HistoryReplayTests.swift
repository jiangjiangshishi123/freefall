import AppKit
import SwiftUI
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

/// The real History action on a session that never starts. All permissions
/// and the connection callback are fixtures. No system input is posted.
@MainActor
@Test func historyReplayKeepsAnActiveTaskAndQueueUntilAnExplicitRetry() async throws {
    _ = NSApplication.shared
    let suite = "ai.freefall.history-replay.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("Local", forKey: "provider")
    let state = AppState(store: defaults)
    state.mode = .background
    state.autoStartBrain = true
    state.readPermissions = { .init(screenRecording: true, accessibility: true, microphone: .denied) }
    state.recordReadiness = { _ in }
    state.consent = Disclosure.Consent(accepted: Set(state.recipients(includeLive: false)))
    var launches = 0
    state.ensureBrain = { _, _ in launches += 1 }
    var config = SessionConfig()
    config.inputTap = false
    config.captureEnabled = false
    config.mode = .background
    let session = ClientSession(config: config)
    state.session = session
    state.wire(session)
    state.brainSession = "fixture"
    state.status = .connected
    func task(_ id: String, _ status: String) -> TaskRecord {
        TaskRecord(id: id, run: "fixture/" + id, title: "Request \(id)", state: status, started: Date(), mode: "background")
    }
    let done = task("1", "done")
    state.tasks = [done, task("2", "active"), task("3", "queued")]

    struct Detail: View {
        @ObservedObject var state: AppState
        let task: TaskRecord
        var body: some View { HistoryView(state: state).detail(task) }
    }
    let row = Detail(state: state, task: done).environment(\.accessibilityEnabled, true)
    let host = NSHostingView(rootView: row.frame(width: 540, height: 410))
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 540, height: 410),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    defer { window.orderOut(nil) }

    // SwiftUI hosts the controls in a scroll view. Ask only this test's
    // hosting view for the button, without depending on a private view class.
    func replayButton(enabled: Bool) async throws -> AnyObject {
        var last: AnyObject?
        for _ in 0..<40 {
            host.layoutSubtreeIfNeeded()
            for y in stride(from: 8, to: 410, by: 8) {
                let point = window.convertPoint(toScreen: NSPoint(x: 60, y: y))
                if let hit = host.accessibilityHitTest(point) as AnyObject?,
                   hit.accessibilityRole?() == .button, hit.accessibilityLabel?() == "Replay in Dry-run" {
                    if hit.isAccessibilityEnabled?() == enabled { return hit }
                    last = hit
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try #require(last, "Replay button missing from History detail")
    }

    let busy = try await replayButton(enabled: false)
    #expect(busy.isAccessibilityEnabled?() == false)
    _ = busy.accessibilityPerformPress?()
    #expect(state.mode == .background)
    let sameSession = state.session === session
    #expect(sameSession)
    #expect(state.tasks.map(\.state) == ["done", "active", "queued"])
    #expect(launches == 0 && state.pendingText.isEmpty)

    state.tasks = [done, task("2", "done"), task("3", "queued")]
    let queued = try await replayButton(enabled: false)
    #expect(queued.isAccessibilityEnabled?() == false)
    state.tasks = [done, task("2", "done"), task("3", "stopped")]
    let ready = try await replayButton(enabled: true)
    #expect(ready.isAccessibilityEnabled?() == true)
    #expect(launches == 0 && state.pendingText.isEmpty)
    #expect(ready.accessibilityPerformPress?() == true)
    #expect(state.mode == .dryRun && launches == 1)
    #expect(state.pendingText == [PendingText(text: done.title, replay: true)])
}

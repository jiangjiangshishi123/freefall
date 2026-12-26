import AppKit
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

private final class ConnectionClipboard: PasteboardWriting {
    var writes: [String] = []
    var succeeds = true
    func write(_ text: String) -> Bool {
        writes.append(text)
        return succeeds
    }
}

/// Press the SwiftUI button in an offscreen view. The clipboard is in memory.
/// The short copy must never invoke the full report, even when offline.
@MainActor
@Test func connectionCopyReadsOnlyStatusAndShowsClipboardFailure() throws {
    let suite = "ai.freefall.connection-copy.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    store.set("Demo", forKey: "provider")
    let app = AppState(store: store)
    let board = ConnectionClipboard()
    app.pasteboard = board
    app.readPermissions = {
        Issue.record("checked permissions")
        return .init(screenRecording: false, accessibility: false, microphone: .allowed)
    }
    app.savedKeyAccounts = { Issue.record("listed keys"); return [] }
    app.keyIsSaved = { _ in Issue.record("checked a key"); return false }
    app.brainKeys = { _ in Issue.record("read keys"); return [:] }
    app.brainIsRunning = { true }
    app.brainURL = "wss://example.invalid/private-path"
    app.model = "private model"
    app.draft = "private task"
    app.answer = "private response"
    app.answerIsProblem = true
    app.status = .unreachable("private details")
    app.mode = .background
    let view = ConnectionStatusCopy(state: app).environment(\.accessibilityEnabled, true)
    let host = NSHostingView(rootView: view)
    host.frame = CGRect(x: 0, y: 0, width: 440, height: 116)
    func button() throws -> AnyObject {
        host.layoutSubtreeIfNeeded()
        func find(_ node: AnyObject) -> AnyObject? {
            if node.accessibilityRole?() == .button, node.accessibilityLabel?() == "Copy connection status" { return node }
            for child in node.accessibilityChildren?() ?? [] {
                if let found = find(child as AnyObject) { return found }
            }
            return nil
        }
        return try #require(find(host))
    }
    let os = ProcessInfo.processInfo.operatingSystemVersion
    let first = try button()
    #expect(board.writes.isEmpty)
    #expect(first.accessibilityPerformPress?() == true)
    #expect(board.writes == ["""
        Freefall \(Freefall.version) on macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)
        Selected mode: background
        App session: Not reachable
        App-managed brain process: running
        Automatic start: on
        Sharing approval pending: no
        Reconnect attempt: none
        """])
    let next = try button()
    #expect(next.accessibilityValue?() == "Copied")

    // A second press takes a fresh snapshot, even if copying it fails.
    app.status = .connected
    app.mode = .dryRun
    app.brainIsRunning = { false }
    app.autoStartBrain = false
    board.succeeds = false
    #expect(next.accessibilityPerformPress?() == true)
    #expect(board.writes.count == 2)
    let changed = try #require(board.writes.last)
    #expect(changed.contains("Selected mode: dry-run\nApp session: Connected"))
    #expect(changed.contains("App-managed brain process: not running\nAutomatic start: off"))
    let failed = try button()
    #expect(failed.accessibilityValue?() == "Could not copy")
}

import AppKit
import SwiftUI
import Testing
@testable import FreefallApp
@testable import FreefallClient

/// The callback takes a snapshot before a window could be created or raised.
/// Ordinary Settings and History entry points must not change the selection.
@MainActor
@Test(arguments: [false, true])
func commandBoxRoutesOnlyTheRequestedSettingsWindow(reusing: Bool) async throws {
    _ = NSApplication.shared
    let state = onboardingState()
    state.chatgptSignIn = .missing
    state.keyIsSaved = { _ in false }
    state.draft = "Unsent request"
    let requests = SettingsView.PaneRequests(nil)
    let other = SettingsView.PaneRequests(.voice)
    let prior: SettingsView.Pane = reusing ? .about : .general
    var opened: [SettingsView.Pane] = []
    var history = 0
    let box = PopoverView(state: state, openSettings: {
        opened.append(requests.value ?? prior)
        requests.send(nil)
    }, openHistory: { history += 1 }, settingsRequests: requests, maximumHeight: 700)
    let window = NSWindow(contentViewController: box.makeController())
    defer { window.orderOut(nil) }
    for _ in 0..<100 {
        if CommandBoxFocus.focus(window) { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    let host = try #require(window.contentView)
    let ask = try #require(CommandBoxFocus.askField(in: host))
    let editor = try #require(ask.currentEditor())
    func checkDraft() {
        #expect(window.firstResponder === editor && ask.currentEditor() === editor)
        #expect(state.draft == "Unsent request" && state.session == nil)
    }

    #expect(requests.value == nil)
    let missing = try #require(state.modelOffer)
    try #require(missing.provider == nil)
    _ = try pressSettingsButton("Pick a real model", in: box.modelOffer(missing))
    checkDraft()
    state.chatgptSignIn = .chatgpt
    let ready = try #require(state.modelOffer)
    _ = try pressSettingsButton("Other models", in: box.modelOffer(ready))
    checkDraft()
    _ = try pressSettingsButton("Change", in: box.shortcutNotice("In use", dismissable: false))
    checkDraft()
    _ = try pressSettingsButton("Settings", in: box.header)
    _ = try pressSettingsButton("Settings", in: box.footer)
    _ = try pressSettingsButton("History", in: box.footer)
    state.talkMovedNote = "Shortcut moved"
    _ = try pressSettingsButton("OK", in: box.shortcutNotice("Shortcut moved", dismissable: true))
    checkDraft()
    #expect(opened == [.models, .models, .shortcuts, prior, prior])
    #expect(history == 1 && state.talkMovedNote == nil)
    #expect(requests.value == nil && other.value == .voice)
}

/// The same Settings sidebar should update in place when a conflict occurs.
/// Only About and Shortcuts are mounted. No recorder or login item is started.
@MainActor
@Test func shortcutWarningUpdatesTheExistingSettingsSidebar() async throws {
    _ = NSApplication.shared
    let state = onboardingState()
    state.chatgptSignIn = .missing
    state.shortcutsChanged = { Issue.record("No shortcut should be registered") }
    let requests = SettingsView.PaneRequests(nil)
    let mic = MicrophonePermission(readStatus: { .denied }, request: { Issue.record("No prompt"); return false })
    let view = SettingsView(state: state, pane: .about, mic: mic, paneRequests: requests)
    let host = NSHostingController(rootView: view)
    let settings = NSWindow(contentViewController: host)
    defer { settings.orderOut(nil) }
    func list(in root: NSView) -> NSTableView? {
        if let table = root as? NSTableView { return table }
        for child in root.subviews {
            if let table = list(in: child) { return table }
        }
        return nil
    }
    func sidebar(on pane: SettingsView.Pane) async throws -> NSTableView? {
        let expected = SettingsView.Pane.allCases.firstIndex(of: pane)
        for _ in 0..<100 {
            host.view.layoutSubtreeIfNeeded()
            if let table = list(in: host.view), table.selectedRow == expected { return table }
            try await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }
    let initial = try await sidebar(on: .about)
    let table = try #require(initial)
    let box = PopoverView(state: state, settingsRequests: requests)
    _ = try pressSettingsButton("Change", in: box.shortcutNotice("In use", dismissable: false))
    let updated = try await sidebar(on: .shortcuts)
    #expect(updated === table && requests.value == nil)
    let about = try #require(SettingsView.Pane.allCases.firstIndex(of: .about))
    table.selectRowIndexes(IndexSet(integer: about), byExtendingSelection: false)
    _ = try await sidebar(on: .about)
    _ = try pressSettingsButton("Settings", in: box.header)
    let kept = try await sidebar(on: .about)
    #expect(kept === table && requests.value == nil)
    _ = try pressSettingsButton("Change", in: box.shortcutNotice("In use", dismissable: false))
    let again = try await sidebar(on: .shortcuts)
    #expect(again === table && requests.value == nil)
    #expect(!settings.isVisible)
}

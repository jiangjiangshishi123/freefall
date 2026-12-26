import AppKit
import SwiftUI
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

private final class InertLogin: LoginItemService {
    var state: LoginItemState { .off }
    func register() throws { Issue.record("No login item changes") }
    func unregister() throws { Issue.record("No login item changes") }
}

/// A hidden General pane, with a synthetic address and no service running.
@MainActor
private final class ModelEditingFixture {
    let suite = "ai.freefall.model-edits.\(UUID())"
    let defaults: UserDefaults
    let state: AppState
    let original = "fixture-vision:4b"
    let address = "ws://127.0.0.1:48123/v1/session"
    var applies = 0
    var windows: [NSWindow] = []

    init() {
        _ = NSApplication.shared
        defaults = UserDefaults(suiteName: suite)!
        defaults.set("Local", forKey: "provider")
        defaults.set(original, forKey: "model")
        defaults.set(address, forKey: "brainURL")
        defaults.set(true, forKey: "providerPickedForMe")
        let memory = MemoryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
        state = AppState(store: defaults, memory: memory, loginItem: LaunchAtLogin(service: InertLogin()))
        state.chatgptSignIn = .missing
        state.keyIsSaved = { _ in false }
        state.brainIsRunning = { true }
        state.stopOwnBrain = { [weak self] _ in self?.applies += 1 }
        state.ensureBrain = { _, _ in Issue.record("No connection") }
    }

    func open() async throws -> NSWindow {
        let mic = MicrophonePermission(readStatus: { .denied }, request: { Issue.record("No prompt"); return false })
        let settings = SettingsView(state: state, pane: .general, mic: mic)
        let host = NSHostingView(rootView: settings.environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.isReleasedWhenClosed = false
        windows.append(window)
        try await settle()
        return window
    }

    func close() {
        windows.forEach { $0.close() }
        defaults.removePersistentDomain(forName: suite)
    }

    func settle() async throws {
        for _ in 0..<5 {
            windows.forEach { $0.contentView?.layoutSubtreeIfNeeded() }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    func field(_ window: NSWindow) throws -> NSTextField {
        func match(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable && field.stringValue == original { return field }
            for child in view.subviews { if let found = match(child) { return found } }
            return nil
        }
        return try #require(window.contentView.flatMap(match))
    }

    func edit(_ field: NSTextField, _ name: String) async throws {
        field.stringValue = name
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
        try await settle()
    }
}

@MainActor
@Test func closingAModelEditKeepsTheSavedNameAndAutomaticSelection() async throws {
    let f = ModelEditingFixture()
    defer { f.close() }
    let window = try await f.open()
    let field = try f.field(window)
    try await f.edit(field, "fixture-v")
    #expect(field.stringValue == "fixture-v")
    #expect(f.state.model == f.original && f.state.providerPickedForMe)
    window.close()
    try await f.settle()
    let reopened = AppState(store: f.defaults, memory: f.state.memory)
    #expect(reopened.model == f.original && reopened.providerPickedForMe)
    #expect(reopened.brainURL == f.address && f.applies == 0)
}

@MainActor
@Test func submittingAModelEditUpdatesOtherWindowsOnlyAfterReturn() async throws {
    let f = ModelEditingFixture()
    defer { f.close() }
    let first = try await f.open()
    let second = try await f.open()
    let a = try f.field(first)
    let b = try f.field(second)
    try await f.edit(a, "partial")
    #expect(b.stringValue == f.original)
    try await f.edit(b, "catalog/fixture-vision:latest")
    #expect(a.stringValue == "partial" && f.state.model == f.original)
    #expect(b.sendAction(b.action, to: b.target))
    try await f.settle()
    #expect(f.applies == 1 && !f.state.providerPickedForMe)
    #expect(f.state.providerSpec == "ollama:catalog/fixture-vision:latest")
    #expect(a.stringValue == f.state.model)
    _ = a.sendAction(a.action, to: a.target)
    try await f.settle()
    #expect(f.applies == 1 && f.state.brainURL == f.address)
}

@MainActor
@Test func switchingProvidersInvalidatesAWindowDraft() async throws {
    let f = ModelEditingFixture()
    defer { f.close() }
    let window = try await f.open()
    let field = try f.field(window)
    try await f.edit(field, "uncommitted")
    f.state.chooseModel("Demo")
    try await f.settle()
    #expect(field.stringValue == f.state.model && f.state.provider == "Demo")
    f.state.chooseModel("Local")
    f.state.model = f.original
    try await f.settle()
    #expect(field.stringValue == f.original && f.applies == 2)
    _ = field.sendAction(field.action, to: field.target)
    try await f.settle()
    #expect(f.state.model == f.original && f.applies == 2 && f.state.brainURL == f.address)
}

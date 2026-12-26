import AppKit
import SwiftUI
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

/// Only a temporary store and an unstarted session. Observe the outgoing
/// memory.set envelope without opening a socket or starting the app.
@MainActor
@Test func memorySyncOmitsAWholeEntryAndRespectsTheMemorySwitch() throws {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("memory-summary-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let memory = MemoryStore(directory: root)
    let preference = "I prefer using dark mode on the calendar and planning pages only when presenting at night."
    memory.record(task: preference)
    for i in 1...7 {
        let prefix = "I prefer the notes on page \(i) to include "
        memory.record(task: prefix + String(repeating: "a", count: MemoryStore.maxEntryChars - prefix.count))
    }
    let reloaded = MemoryStore(directory: root)
    let original = try Data(contentsOf: reloaded.url)
    #expect(reloaded.contents.preferences.last?.text == preference)
    let suite = "ai.freefall.memory-summary.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("Local", forKey: "provider")
    let state = AppState(store: defaults, memory: reloaded)
    var config = SessionConfig()
    config.captureEnabled = false
    config.inputTap = false
    let client = ClientSession(config: config)
    var sent: [String] = []
    client.connection.sentTap = { event in
        if event.type == EventType.memorySet, let text = event.data["text"]?.string { sent.append(text) }
    }
    state.session = client
    state.status = .connected
    func notices() -> [String] {
        let section = SettingsView(state: state).memorySection
        let host = NSHostingView(rootView: VStack { section }.frame(width: 480)
            .toggleStyle(CanopySwitch()).environment(\.accessibilityEnabled, true))
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        return (host.accessibilityChildren() ?? []).compactMap { child in
            let node = child as AnyObject
            guard node.accessibilityRole?() == .staticText, let text: String = node.accessibilityValue?(),
                  text.contains("fit in this summary") else { return nil }
            return text
        }
    }
    state.sendMemory()
    let first = try #require(sent.first)
    #expect(!first.contains("dark mode"))
    #expect(first.contains("notes on page 1") && first.contains("notes on page 7"))
    #expect(first.unicodeScalars.count <= MemoryStore.maxContextChars)
    // Seven complete preferences fit. One preference and eight tasks stay out.
    #expect(notices() == ["9 saved entries do not fit in this summary. They stay in Memory."])
    state.companion.memoryEnabled = false
    #expect(notices().isEmpty)
    state.companion.memoryEnabled = true
    #expect(sent == [first, "", first])
    #expect(try Data(contentsOf: reloaded.url) == original)
    #expect(client.connection.task == nil && client.connection.sentFrames == 0)
}

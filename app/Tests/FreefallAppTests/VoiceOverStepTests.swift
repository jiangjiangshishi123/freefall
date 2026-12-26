import AppKit
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

/// Read only the native accessibility information for a synthetic Now row.
/// Never enable VoiceOver on the test Mac or change its input focus.
@MainActor
@Test func voiceOverDistinguishesPlannedAndSentClicks() throws {
    let suite = "ai.freefall.step-results.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("Demo", forKey: "provider")
    defaults.set(true, forKey: "announceActionResults")
    let state = AppState(store: defaults)
    let box = PopoverView(state: state)
    func labels(_ via: String, ok: Bool = true) -> [String] {
        let step = Step(id: "a", line: "click 50 60", text: "Clicked",
                        status: ok ? .done : .failed, ok: ok, via: via)
        let row = box.stepRow(step, time: 0).environment(\.accessibilityEnabled, true)
        let host = NSHostingView(rootView: row)
        host.frame = CGRect(x: 0, y: 0, width: 320, height: 24)
        host.layoutSubtreeIfNeeded()
        var result: [String] = []
        func visit(_ node: AnyObject) {
            if let label = node.accessibilityLabel?(), !label.isEmpty { result.append(label) }
            for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
        }
        visit(host)
        return result
    }
    #expect(labels("dry-run") == ["Dry run. Click planned"])
    #expect(labels("pid-events") == ["Click sent"])
    #expect(labels("none", ok: false) == ["Click failed"])
}

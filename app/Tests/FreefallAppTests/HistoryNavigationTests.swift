import AppKit
import SwiftUI
import Testing
@testable import FreefallApp

/// The window stays hidden. Only the test table gets navigation events.
@MainActor
private final class HistoryFixture {
    let state = onboardingState()
    var window: NSWindow?
    var opens = 0
    private var hosts: [NSView] = []
    lazy var box = PopoverView(state: state, openHistory: { [weak self] in
        guard let self else { return }
        opens += 1
        if window == nil { window = AppWindows.make("history", state: state) }
    })

    init() {
        _ = NSApplication.shared
        let start = Date()
        state.tasks = ["Read notes", "Read notes", "Open calendar"].enumerated().map { i, title in
            TaskRecord(id: "row\(i)", run: "fixture/\(i)", title: title, state: "done",
                       started: start, ended: start.addingTimeInterval(2), mode: "background")
        }
        state.draft = "Unsent request"
        state.ensureBrain = { _, _ in Issue.record("History navigation must never start a request") }
    }

    func buttons(_ view: some View, width: CGFloat = 332) -> [AnyObject] {
        let host = NSHostingView(rootView: view.frame(width: width).environment(\.accessibilityEnabled, true))
        host.frame = CGRect(x: 0, y: 0, width: width, height: 150)
        host.layoutSubtreeIfNeeded()
        hosts.append(host)
        return (host.accessibilityChildren() ?? []).map { $0 as AnyObject }.filter { $0.accessibilityRole?() == .button }
    }

    func find<T: NSView>(_ type: T.Type) throws -> T {
        func match(_ view: NSView) -> T? {
            if let hit = view as? T { return hit }
            for child in view.subviews { if let hit = match(child) { return hit } }
            return nil
        }
        return try #require(window?.contentView.flatMap(match))
    }

    func settle(until ready: () -> Bool) async throws {
        for _ in 0..<100 {
            window?.layoutIfNeeded()
            window?.contentView?.layoutSubtreeIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("History did not reach the expected selection and search")
    }

    func checkNoRequest() {
        #expect(window?.isVisible == false)
        #expect(state.draft == "Unsent request")
        #expect(state.session == nil && state.pendingText.isEmpty)
        #expect(state.mode == .background)
    }
}

@MainActor
@Test func seeAllClearsTheHistorySearchAndTheFooterKeepsIt() async throws {
    let f = HistoryFixture()
    defer { f.window?.orderOut(nil) }
    let history = try #require(f.buttons(f.box.footer).first { $0.accessibilityLabel?() == "History" })
    #expect(history.accessibilityPerformPress?() == true)
    try await f.settle { (try? f.find(NSTableView.self).numberOfRows) == 4 }  // one section, three tasks
    let table = try f.find(NSTableView.self)
    let search = try f.find(NSSearchField.self)
    search.stringValue = "no such task"
    search.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: search))
    _ = search.sendAction(search.action, to: search.target)
    try await f.settle { table.numberOfRows == 0 }
    #expect(f.window?.makeFirstResponder(search) == true)

    #expect(history.accessibilityPerformPress?() == true)
    #expect(search.stringValue == "no such task" && table.numberOfRows == 0)
    let all = try #require(f.buttons(f.box.recent).first { $0.accessibilityLabel?() == "See all" })
    #expect(all.accessibilityPerformPress?() == true)
    try await f.settle { search.stringValue.isEmpty && table.numberOfRows == 4 }
    #expect(search.stringValue.isEmpty && table.numberOfRows == 4)
    #expect(f.opens == 3 && table.selectedRow == 1)
    f.checkNoRequest()
}

@MainActor
@Test func recentOpensTheExactRunAndIgnoresAnExpiredButton() async throws {
    let f = HistoryFixture()
    defer { f.window?.orderOut(nil) }
    let buttons = f.buttons(f.box.recent, width: 254).filter { $0.accessibilityLabel?()?.contains("Read notes") == true }
    try #require(buttons.count == 2)
    #expect(buttons[1].accessibilityPerformPress?() == true)
    try await f.settle { (try? f.find(NSTableView.self).selectedRow) == 2 }
    let table = try f.find(NSTableView.self)
    // The requested row must not trap the user's subsequent selection.
    let window = try #require(f.window)
    try #require(window.makeFirstResponder(table))
    for (key, code, index) in [(NSUpArrowFunctionKey, UInt16(126), 1), (NSDownArrowFunctionKey, 125, 2)] {
        let text = String(try #require(UnicodeScalar(key)))
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.function, .numericPad],
                                                  timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                  characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        table.keyDown(with: event)
        try await f.settle { table.selectedRow == index }
    }
    #expect(buttons[0].accessibilityPerformPress?() == true)
    try await f.settle { table.selectedRow == 1 }
    #expect(f.opens == 2)

    var replaced = f.state.tasks.removeFirst()
    try await f.settle { table.numberOfRows == 3 && table.selectedRow == -1 }
    _ = buttons[0].accessibilityPerformPress?()
    #expect(f.opens == 2)
    replaced.run = "other/0"
    f.state.tasks.append(replaced)
    try await f.settle { table.numberOfRows == 4 }
    _ = buttons[0].accessibilityPerformPress?()
    #expect(f.opens == 2 && table.selectedRow == -1)
    f.checkNoRequest()
}

import AppKit
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

/// A real History detail containing a round-tripped Guide answer. The only
/// events are acknowledgements for synthetic records in a disposable store.
@MainActor
@Test func readACompletedGuideAnswerInHistoryWithoutReplayingIt() async throws {
    _ = NSApplication.shared
    let suite = "ai.freefall.guide-history.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("Local", forKey: "provider")
    let memory = MemoryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
    let state = AppState(store: defaults, memory: memory)
    state.companion.memoryEnabled = false
    state.draft = "Still editing"
    state.ensureBrain = { _, _ in Issue.record("Reading a saved answer must not start a request") }
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let title = "How do I sort my notes?"
    func record(_ run: String, _ ending: String) throws -> TaskRecord {
        var tasks: [TaskRecord] = []
        TaskBook.update(TaskUpdated(taskID: "1", state: "active", title: title),
                        session: run, mode: "guide", in: &tasks, now: start)
        let text = String(repeating: "Read the next heading.\\n", count: 36) + ending
        let line = "answer \"\(text)\""
        TaskBook.record(Step(id: "1", line: line, text: Step.words(for: line), status: .done, via: "overlay"),
                        session: run, in: &tasks)
        TaskBook.update(TaskUpdated(taskID: "1", state: "done", title: title),
                        session: run, mode: "guide", in: &tasks, now: start.addingTimeInterval(2))
        let data = try #require(HistoryStore.encoded(tasks, session: run))
        return try JSONDecoder().decode([TaskRecord].self, from: data)[0]
    }
    let first = try record("one", "Keep the first column.")
    let second = try record("two", "Keep the last column.")
    state.tasks = [first, second]
    let original = state.tasks

    struct Detail: View {
        let state: AppState
        let task: TaskRecord
        var body: some View { HistoryView(state: state).detail(task) }
    }

    func content(_ task: TaskRecord) -> some View {
        Detail(state: state, task: task).frame(width: 560, height: 312).environment(\.accessibilityEnabled, true)
    }
    let host = NSHostingView(rootView: content(second))
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 560, height: 312),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    defer { window.orderOut(nil) }
    func scrollView(_ v: NSView) -> NSScrollView? {
        if let scroll = v as? NSScrollView { return scroll }
        for child in v.subviews { if let scroll = scrollView(child) { return scroll } }
        return nil
    }
    func settle() async throws {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    try await settle()
    let scroll = try #require(scrollView(host))
    let doc = try #require(scroll.documentView)
    func button(_ label: String) -> AnyObject? {
        for y in stride(from: 32, through: 168, by: 6) {
            let point = window.convertPoint(toScreen: doc.convert(CGPoint(x: 74, y: y), to: nil))
            if let item = host.accessibilityHitTest(point) as AnyObject?,
               item.accessibilityRole?() == .button, item.accessibilityLabel?() == label { return item }
        }
        return nil
    }
    #expect(button("Read Guide answer") == nil)  // history off in the injected store
    state.persistsHistory = true  // model an existing file after loading the fixture
    defer { state.persistsHistory = false }
    host.rootView = content(first)
    try await settle()
    let read = try #require(button("Read Guide answer"))
    let closed: String? = read.accessibilityValue?()
    #expect(closed == "Collapsed")
    #expect(read.accessibilityHelp?()?.isEmpty == false)
    #expect(read.accessibilityPerformPress?() == true)
    try await settle()
    let hide = try #require(button("Hide Guide answer"))
    let open: String? = hide.accessibilityValue?()
    #expect(open == "Expanded")
    #expect(doc.frame.height > 2 * scroll.contentSize.height)
    doc.scrollToVisible(CGRect(x: 0, y: doc.frame.maxY - 1, width: 1, height: 1))
    #expect(scroll.documentVisibleRect.maxY >= doc.frame.maxY - 1)
    var hasEnding = false
    for y in stride(from: scroll.documentVisibleRect.minY, through: scroll.documentVisibleRect.maxY, by: 6) {
        let point = window.convertPoint(toScreen: doc.convert(CGPoint(x: 74, y: y), to: nil))
        if let text = host.accessibilityHitTest(point) as AnyObject?, text.accessibilityRole?() == .staticText,
           let value: String = text.accessibilityValue?(), value.hasSuffix("Keep the first column.") {
            hasEnding = true
            break
        }
    }
    #expect(hasEnding)

    host.rootView = content(second)
    try await settle()
    #expect(button("Read Guide answer") != nil && button("Hide Guide answer") == nil)
    #expect(state.tasks == original)
    #expect(state.draft == "Still editing" && state.mode == .background)
    #expect(state.session == nil && state.pendingText.isEmpty && state.memoryContext.isEmpty)
}

import Foundation
import Testing
@testable import FreefallCore

@Suite struct MemoryContextTests {
    private func entry(_ text: String) -> MemoryStore.Entry {
        MemoryStore.Entry(text: text, at: Date(timeIntervalSince1970: 0))
    }

    private var fullEntries: [MemoryStore.Entry] {
        (1...7).map { entry("\($0) " + String(repeating: "a", count: 198)) }
    }

    @Test func keepTheQualifierOrOmitTheEntirePreference() {
        var saved = MemoryStore.Contents()
        saved.preferences = fullEntries
        let expected = MemoryStore.context(saved)
        saved.preferences.append(entry("I prefer using dark mode on the calendar and planning pages only when presenting at night."))
        saved.preferences.append(entry("Older preference"))
        saved.tasks = [entry("Short task")]
        let context = MemoryStore.context(saved)
        #expect(context == expected)
        #expect(!context.contains("dark mode"))
        #expect(!context.contains("Older preference") && !context.contains("Short task"))
    }

    @Test func countScalarsIncludingHeadingsAndSeparators() {
        var saved = MemoryStore.Contents()
        saved.tasks = fullEntries
        let before = MemoryStore.context(saved)
        let prefix = before + " | "
        // A separator inside one entry, a newline, combining marks, an emoji
        // sequence and right-to-left text are all part of the same entry.
        let suffix = " | Line\nCafe\u{301} 👩🏽‍💻 \u{2067}مرحبا\u{2069}"
        let room = MemoryStore.maxContextChars - prefix.unicodeScalars.count - suffix.unicodeScalars.count
        let exact = String(repeating: "x", count: room) + suffix
        saved.tasks.append(entry(exact))
        let whole = MemoryStore.context(saved)
        #expect(whole.unicodeScalars.count == MemoryStore.maxContextChars)
        #expect(whole.utf8.elementsEqual((prefix + exact).utf8))
        saved.tasks[saved.tasks.count - 1] = entry(exact + "!")
        #expect(MemoryStore.context(saved) == before)
    }

    @Test func aSectionStartsOnlyWhenItsFirstEntryFits() {
        var saved = MemoryStore.Contents()
        #expect(MemoryStore.context(saved).isEmpty)
        saved.preferences = fullEntries
        let before = MemoryStore.context(saved)
        saved.tasks = [entry(String(repeating: "z", count: 90)), entry("older")]
        #expect(MemoryStore.context(saved) == before)
        saved.tasks = [entry("Open the notes")]
        #expect(MemoryStore.context(saved) == before + "\nRecent tasks (newest first): Open the notes")
    }

    @Test func oversizedFirstEntryKeepsMemoryOnWithoutSendingAnOlderEntry() {
        var saved = MemoryStore.Contents()
        let cluster = "e" + String(repeating: "\u{301}", count: 8)
        let oversized = String(repeating: cluster, count: MemoryStore.maxEntryChars)
        #expect(oversized.count == MemoryStore.maxEntryChars)
        saved.tasks = [entry(oversized), entry("older")]
        let context = MemoryStore.context(saved)
        #expect(!context.isEmpty)
        #expect(!context.unicodeScalars.contains("\u{301}") && !context.contains("older"))
        #expect(context == "[No complete memory entry fits.]")
    }
}

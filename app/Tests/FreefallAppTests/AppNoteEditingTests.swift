import AppKit
import Foundation
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

@Test func individualNoteCommandsNeverBecomeWholeAppRemoval() throws {
    let old = "--old-示例"
    let replacement = "Try \"the other option\" first"
    let edit = try AppNotes.LineChange.replace(replacement).request(app: "-Mail", original: old)
    let remove = try AppNotes.LineChange.remove.request(app: "-Mail", original: old)
    #expect(edit.arguments == AppNotes.module + ["edit", "--from-env", "--", "-Mail"])
    #expect(remove.arguments == AppNotes.module + ["remove-line", "--from-env", "--", "-Mail"])
    #expect(AppNotes.removeArguments(app: "-Mail") == AppNotes.module + ["remove", "--", "-Mail"])
    let decode = { (body: String) throws in try JSONDecoder().decode([String: String].self, from: Data(body.utf8)) }
    #expect(try decode(edit.payload) == ["old": old, "new": replacement])
    #expect(try decode(remove.payload) == ["old": old])
}

@Test func aNoteEditComparesTheExactOriginalAndCountsUnicodeScalars() {
    let note = SavedAppNote(app: "Mail", number: 3, text: "Café")
    #expect(!note.canSave(" Café "))
    #expect(!note.canSave("  "))
    #expect(!note.canSave("first\nsecond"))
    #expect(!note.canSave("nul\u{0}inside"))
    #expect(note.canSave("Cafe\u{301}"))
    #expect(note.canSave(String(repeating: "日", count: 200)))
    #expect(!note.canSave(String(repeating: "日", count: 201)))
    #expect(!note.canSave(String(repeating: "e\u{301}", count: 101)))
}

@MainActor @Test func theSecondEditButtonSelectsOnlyTheOriginalSecondNote() async throws {
    _ = NSApplication.shared
    let notes = ["Leave the title", "Only this one", "Keep the date", "Keep the greeting", "Keep the signature"]
    var selected: SavedAppNote?
    var removed = 0
    let list = SavedAppNotes(app: "Mail", lines: notes, edit: { selected = $0 }, removeAll: { removed += 1 })
    let host = NSHostingView(rootView: list.frame(width: 430).environment(\.accessibilityEnabled, true))
    host.frame = CGRect(x: 0, y: 0, width: 430, height: 300)
    host.layoutSubtreeIfNeeded()
    #expect(host.window == nil)

    func buttons(_ node: AnyObject) -> [AnyObject] {
        if node.accessibilityRole?() == .button { return [node] }
        return (node.accessibilityChildren?() ?? []).flatMap { buttons($0 as AnyObject) }
    }
    let actions = buttons(host)
    let labels = actions.compactMap { $0.accessibilityLabel?() }
    #expect(labels.count == 6)
    #expect(labels.contains("Remove all notes for Mail"))
    let second = try #require(actions.first { $0.accessibilityLabel?() == "Edit note 2 for Mail" })
    #expect(second.accessibilityPerformPress?() == true)
    for _ in 0..<50 where selected == nil { try await Task.sleep(nanoseconds: 10_000_000) }
    #expect(selected?.app == "Mail" && selected?.number == 2 && selected?.text == notes[1])
    #expect(removed == 0)
}

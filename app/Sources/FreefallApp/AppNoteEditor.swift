import FreefallCore
import SwiftUI

/// The editor keeps a snapshot, not an index into a list that another writer can change.
struct SavedAppNote: Identifiable {
    let id = UUID()
    let app: String
    let number: Int
    let text: String

    func canSave(_ draft: String) -> Bool {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.unicodeScalars.count <= 200
            && value.rangeOfCharacter(from: .controlCharacters) == nil
            && !value.utf8.elementsEqual(text.utf8)
    }
}

struct SavedAppNotes: View {
    let app: String
    let lines: [String]
    let edit: (SavedAppNote) -> Void
    let removeAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(app).font(T.body).fontWeight(.medium)
                Spacer()
                Button("Remove all…", action: removeAll)
                    .accessibilityLabel("Remove all notes for \(app)")
            }
            // Never key a row by its text: SwiftUI diagnostics can quote duplicate IDs.
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                HStack(alignment: .firstTextBaseline) {
                    Text(line).font(T.callout).lineLimit(2).textSelection(.enabled)
                    Spacer(minLength: 8)
                    Button("Edit…") {
                        edit(SavedAppNote(app: app, number: index + 1, text: line))
                    }
                    .accessibilityLabel("Edit note \(index + 1) for \(app)")
                    .accessibilityHint("Change or remove this note.")
                }
            }
        }
        .buttonStyle(LinkButton())
    }
}

struct AppNoteEditor: View {
    let note: SavedAppNote
    let submit: (AppNotes.LineChange, @escaping (String?) -> Void) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var draft: String
    @ViewState private var saving = false
    @ViewState private var confirming = false
    @ViewState private var problem: String?

    init(note: SavedAppNote, submit: @escaping (AppNotes.LineChange, @escaping (String?) -> Void) -> Void) {
        self.note = note
        self.submit = submit
        _draft = ViewState(initialValue: note.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit note for \(note.app)").font(T.title).lineLimit(2)
            TextField("Note", text: $draft, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(2...6).disabled(saving)
            Text("One line, up to 200 characters. Other notes will keep their order.")
                .font(T.callout).foregroundStyle(P.ink2)
            if let problem {
                Text(problem).font(T.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Remove note…", role: .destructive) { confirming = true }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { change(.replace(draft)) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!note.canSave(draft))
            }
            .disabled(saving)
        }
        .padding(24)
        .frame(width: 440)
        .interactiveDismissDisabled(saving)
        .confirmationDialog("Remove this note from \(note.app)?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Remove note", role: .destructive) { change(.remove) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only this saved note will be deleted. This cannot be undone.\n\n\(note.text)")
        }
    }

    private func change(_ action: AppNotes.LineChange) {
        guard !saving else { return }
        saving = true
        problem = nil
        submit(action) { error in
            saving = false
            if let error { problem = error } else { dismiss() }
        }
    }
}

import FreefallCore
import SwiftUI

/// Read-only view of the line the Mac prepares. Keep the field, pasteboard
/// and session out of this view, including while the preview is expanded.
struct InsertPreview: View {
    private let line: String?
    private let notice: String
    @ViewState private var expanded = false

    init?(_ answer: String) {
        line = AnswerText.forInsert(answer)
        if let line {
            guard !line.utf8.elementsEqual(answer.utf8) else { return nil }
            if line.unicodeScalars.count == CommandParser.maxTypeChars {
                notice = "Insert reaches its length limit. Check the ending. Copy keeps the full answer."
            } else {
                notice = "Insert prepares one line and may change spacing or formatting. Copy keeps the original."
            }
        } else {
            notice = "After formatting is removed there is nothing to insert."
        }
    }

    var body: some View {
        if let line {
            Button {
                expanded.toggle()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(notice).font(T.callout).foregroundStyle(P.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    Label(expanded ? "Hide Insert preview" : "Preview Insert",
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(T.label).foregroundStyle(P.ink)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "Hide Insert preview" : "Preview Insert")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(notice + " Previewing types nothing.")
            if expanded {
                Text(verbatim: line).font(T.body).foregroundStyle(P.ink)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.openURL, OpenURLAction { _ in .discarded })
            }
        } else {
            Text(notice).font(T.callout).foregroundStyle(P.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

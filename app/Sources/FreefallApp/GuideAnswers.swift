import FreefallCore
import SwiftUI

/// Only the answer card the Mac acknowledged. Never derive an answer from
/// task notes, a typing command or the short description in the action row.
struct GuideAnswer: Identifiable {
    struct ID: Hashable {
        let task: String
        let run: String?
        let started: Date
        let command: String
    }

    let id: ID
    let text: String

    static func saved(for task: TaskRecord, in records: [TaskRecord]) -> [GuideAnswer] {
        guard task.mode == InputMode.guide.rawValue, task.state == "done",
              let end = task.ended, end >= task.started, !task.id.isEmpty,
              !task.titleIsRedacted, !hidden(task.title) else { return [] }
        let matching = records.filter { $0.id == task.id }
        guard matching.count == 1, matching.first == task else { return [] }
        guard Set(task.steps.map(\.id)).count == task.steps.count else { return [] }
        return task.steps.compactMap { step in
            guard step.status == .done, step.ok, step.via == "overlay", !step.id.isEmpty,
                  step.line.hasPrefix("answer "),
                  !step.line.contains(where: \.isNewline), !hidden(step.line),
                  case .draw(let spec)? = CommandParser.parse(step.line)?.command, spec.shape == .answer,
                  step.text == DrawWords.done(spec), let text = spec.text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !hidden(text), BrainLaunch.redact(text, secrets: []) == text else { return nil }
            return GuideAnswer(id: ID(task: task.id, run: task.run, started: task.started, command: step.id), text: text)
        }
    }

    private static func hidden(_ value: String) -> Bool {
        ["[typed ", "[redacted]", "[hidden]"].contains { value.localizedCaseInsensitiveContains($0) }
    }
}

struct GuideAnswers: View {
    let task: TaskRecord
    let records: [TaskRecord]

    var body: some View {
        let answers = GuideAnswer.saved(for: task, in: records)
        ForEach(Array(answers.enumerated()), id: \.element.id) { index, answer in
            AnswerRow(answer: answer, position: answers.count > 1 ? " \(index + 1) of \(answers.count)" : "")
        }
    }

    private struct AnswerRow: View {
        let answer: GuideAnswer
        let position: String
        @ViewState private var expanded = false

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    expanded.toggle()
                } label: {
                    Label((expanded ? "Hide Guide answer" : "Read Guide answer") + position,
                          systemImage: expanded ? "chevron.down" : "chevron.right")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(SecondaryButton())
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityHint(expanded ? "Hides this saved answer." : "Shows the saved text without replaying the task.")
                if expanded {
                    Text(verbatim: answer.text)
                        .font(T.body).foregroundStyle(P.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .environment(\.openURL, OpenURLAction { _ in .discarded })
                }
            }
            .onChange(of: answer.text) { _, _ in expanded = false }
        }
    }
}

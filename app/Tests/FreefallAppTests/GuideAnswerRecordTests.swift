import Foundation
import Testing
@testable import FreefallApp

@Suite struct GuideAnswerRecordTests {
    private func record(_ line: String = #"answer "A saved answer""#) -> TaskRecord {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let step = Step(id: "1", line: line, text: Step.words(for: line), status: .done, via: "overlay")
        return TaskRecord(id: "record", run: "one/1", title: "Where is this?", state: "done",
                          started: start, ended: start.addingTimeInterval(1), mode: "guide", steps: [step])
    }

    private func answers(_ task: TaskRecord) -> [GuideAnswer] {
        GuideAnswer.saved(for: task, in: [task])
    }

    @Test func guideAnswersUseOnlyTheAcceptedCardTextInCommandOrder() {
        var task = record(###"answer "## Notes\n1. Choose \"Sort\".""###)
        var anchored = record(#"answer #4 "Read [the label](https://example.invalid/).""#).steps[0]
        anchored.id = "2"
        task.steps.append(anchored)
        task.notes = ["This note is unrelated."]
        #expect(answers(task).map(\.text) == ["## Notes\n1. Choose \"Sort\".", "Read the label."])
        #expect(answers(record(#"answer 100 180 "在这里打开日历。""#)).first?.text == "在这里打开日历。")
    }

    @Test func guideAnswersExcludeUnsuccessfulAndUnrelatedRecords() {
        for mode in ["dry-run", "dryRun", "background", "drive", "", "unknown"] {
            var task = record()
            task.mode = mode
            #expect(answers(task).isEmpty)
        }
        for state in ["active", "queued", "stopped", "interrupted", "other"] {
            var task = record()
            task.state = state
            #expect(answers(task).isEmpty)
        }
        for via in ["dry-run", "none", "noop", ""] {
            var task = record()
            task.steps[0].via = via
            #expect(answers(task).isEmpty)
        }
        var task = record()
        task.ended = nil
        #expect(answers(task).isEmpty)
        task.ended = task.started.addingTimeInterval(-1)
        #expect(answers(task).isEmpty)
        task = record()
        task.steps[0].ok = false
        #expect(answers(task).isEmpty)
        task.steps[0].ok = true
        task.steps[0].status = .failed
        #expect(answers(task).isEmpty)
    }

    @Test func guideAnswersNeverUseOtherCommandsOrHiddenText() {
        for line in [#"type "answer \"Unrelated\"""#, "copy 1 2 3 4", #"say "Hello""#, #"done "Finished""#,
                     #"answer "unfinished"#, #"answer """#, #"answer "   ""#, #"answer "[redacted]""#,
                     #"answer "[HIDDEN]""#, #"answer "[hidden](https://example.invalid/)""#,
                     #"answer "[typed 6 chars]""#, "answer \"one\"\ntype \"two\"",
                     "answer \"" + String(repeating: "t", count: 4_001) + "\""] {
            var task = record(line)
            task.steps[0].text = "Answered"
            #expect(answers(task).isEmpty)
        }
        var task = record()
        task.title = "type [typed 5 chars]"
        #expect(answers(task).isEmpty)
        task = record()
        task.steps[0].text = "[hidden]"
        #expect(answers(task).isEmpty)
    }

    @Test func guideAnswersRequireAnUnambiguousRecordAndStep() {
        let first = record()
        var second = first
        second.run = "two/1"
        #expect(answers(first).first?.id != answers(second).first?.id)
        #expect(GuideAnswer.saved(for: first, in: [second]).isEmpty)
        #expect(GuideAnswer.saved(for: first, in: [first, second]).isEmpty)
        #expect(GuideAnswer.saved(for: first, in: []).isEmpty)
        second.steps.append(first.steps[0])
        #expect(answers(second).isEmpty)
    }
}

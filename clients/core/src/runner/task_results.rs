//! Opt-in export of terminal task notes already present on the v1 wire.
//! The runner decides when to stop waiting. This observer never changes it.

use std::fmt::Write;

use crate::protocol::{Mode, TaskUpdated};
use serde::Serialize;
use serde_json::{Value, json};

#[derive(Default)]
pub(super) struct TaskResults(Vec<Task>);

#[derive(Serialize)]
struct Task {
    task_id: Value,
    state: &'static str,
    last_note: Option<String>,
}

impl TaskResults {
    pub(super) fn observe(&mut self, update: &TaskUpdated) {
        // No fallback to a title or an earlier note. Titles may repeat and
        // older brains do not distinguish user tasks from the planner's.
        if update.origin.as_deref() != Some("user") {
            return;
        }
        let id = &update.task_id;
        let known = self.0.iter_mut().find(|t| t.task_id == *id);
        match (known, update.state.as_str()) {
            (None, "active" | "queued") => {
                // The brain admits at most 20 items (tasks/queue.py).
                let valid =
                    id.is_i64() || id.is_u64() || id.as_str().is_some_and(|s| !s.trim().is_empty() && s.len() <= 128);
                if valid && self.0.len() < 20 {
                    self.0.push(Task {
                        task_id: id.clone(),
                        state: "pending",
                        last_note: None,
                    });
                }
            }
            (Some(t), "done" | "stopped") if t.state == "pending" => {
                t.state = if update.state == "done" { "done" } else { "stopped" };
                let note = match &update.notes {
                    Value::String(s) => Some(s.as_str()),
                    Value::Array(a) => a.last().and_then(Value::as_str),
                    _ => None,
                };
                // The instant-command log can echo the entire value of type.
                // An oversized note is omitted whole, never a truncated answer.
                t.last_note = note
                    .filter(|s| !s.trim().is_empty() && !s.starts_with("instant:") && s.len() <= 64 * 1024)
                    .map(crate::typed::without_typed_text);
            }
            _ => {}
        }
    }

    pub(super) fn json(mut self, mode: Mode, simulated: bool) -> String {
        let seen = self.0.len();
        self.0.retain(|t| t.state != "pending");
        let pending = seen - self.0.len();
        let doc = json!({"mode": mode.as_str(), "simulated": simulated, "pending": pending, "tasks": self.0});
        // serde_json quotes ASCII controls. Also keep Unicode line separators
        // and terminal controls inside a single, printable record.
        let mut line = String::new();
        for c in doc.to_string().chars() {
            if c.is_control() || matches!(c, '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}') {
                write!(line, "\\u{:04x}", u32::from(c)).unwrap();
            } else {
                line.push(c);
            }
        }
        line
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn event(id: Value, state: &str, origin: &str, notes: Value) -> TaskUpdated {
        TaskUpdated {
            task_id: id,
            state: state.into(),
            origin: Some(origin.into()),
            title: "private".into(),
            notes,
        }
    }

    #[test]
    fn terminal_notes_are_matched_by_id_once_in_request_order() {
        let mut results = TaskResults::default();
        for e in [
            event(json!(1), "active", "user", json!("old")),
            event(json!("2"), "queued", "user", json!("old")),
            event(json!(3), "active", "model", json!("other")),
            event(json!("1"), "done", "user", json!("mismatched")),
            event(json!(1), "done", "model", json!("model")),
            event(json!(3), "done", "user", json!("wrong origin")),
            event(json!("2"), "done", "user", json!("Which folder?")),
            event(json!(1), "stopped", "user", json!([])),
            event(json!("2"), "done", "user", json!("another note")),
        ] {
            results.observe(&e);
        }
        let doc: Value = serde_json::from_str(&results.json(Mode::Guide, false)).unwrap();
        assert_eq!(
            doc,
            json!({"mode":"guide","simulated":false,"pending":0,"tasks":[
                {"task_id":1,"state":"stopped","last_note":null},
                {"task_id":"2","state":"done","last_note":"Which folder?"}
            ]})
        );
    }

    #[test]
    fn report_pending_tasks_without_exporting_their_notes() {
        let mut results = TaskResults::default();
        for id in [
            json!(null),
            json!({}),
            json!([]),
            json!(false),
            json!(""),
            json!("a".repeat(129)),
        ] {
            results.observe(&event(id, "active", "user", json!("private")));
        }
        for id in 1..=21 {
            results.observe(&event(json!(id), "queued", "user", json!("private")));
        }
        results.observe(&event(json!(1), "done", "user", json!("final")));
        results.observe(&event(json!(21), "done", "user", json!("private")));
        let line = results.json(Mode::DryRun, true);
        assert!(!line.contains("private"));
        let doc: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(doc["pending"], 19);
        assert_eq!(doc["tasks"], json!([{"task_id":1,"state":"done","last_note":"final"}]));
    }

    #[test]
    fn no_fallback_to_older_notes_or_echo_of_instant_commands() {
        for notes in [
            Value::Null,
            json!(["old", ""]),
            json!(["old", 1]),
            json!("instant: type private"),
            json!("x".repeat(65537)),
        ] {
            let mut results = TaskResults::default();
            results.observe(&event(json!("a"), "active", "user", json!("old")));
            results.observe(&event(json!("a"), "done", "user", notes));
            let doc: Value = serde_json::from_str(&results.json(Mode::DryRun, true)).unwrap();
            assert_eq!(doc["tasks"][0]["last_note"], Value::Null);
        }
    }

    #[test]
    fn a_note_echoing_a_type_command_uses_the_clients_existing_redaction() {
        let mut results = TaskResults::default();
        results.observe(&event(json!(7), "active", "user", json!([])));
        results.observe(&event(json!(7), "stopped", "user", json!("refused: type \"sample\"")));
        let doc: Value = serde_json::from_str(&results.json(Mode::DryRun, false)).unwrap();
        assert_eq!(doc["tasks"][0]["last_note"], "refused: type [typed 6 chars]");
    }

    #[test]
    fn a_single_json_line_round_trips_unicode_and_terminal_controls() {
        let note = "你好\u{0085}\u{009b}\u{2028}\u{2029}\u{202e}\r\n";
        let mut results = TaskResults::default();
        results.observe(&event(json!("a"), "active", "user", json!([])));
        results.observe(&event(json!("a"), "done", "user", json!(note)));
        let line = results.json(Mode::DryRun, false);
        assert!(line.chars().all(|c| c.is_ascii() || "你好".contains(c)));
        let doc: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(doc["tasks"][0]["last_note"], note);
    }
}

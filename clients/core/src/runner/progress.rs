//! Last reports for an interrupted list. Nothing here decides when a run ends.

use crate::protocol::TaskUpdated;
use serde_json::Value;

const MAX_TASKS: usize = 20;

#[derive(Default)]
pub(super) struct TaskProgress {
    // Never retain a title or note. IDs are only for matching, never for printing.
    users: Vec<(Value, &'static str)>,
    others: Vec<Value>,
    ambiguous: bool,
}

impl TaskProgress {
    pub(super) fn observe(&mut self, update: &TaskUpdated) {
        if self.ambiguous {
            return;
        }
        let id = &update.task_id;
        let usable =
            id.as_u64().is_some_and(|n| n > 0) || id.as_str().is_some_and(|s| s.len() <= 128 && !s.trim().is_empty());
        if !usable {
            self.ambiguous = true;
            return;
        }
        let has_room = self.users.len() < MAX_TASKS;
        let prior = self.users.iter_mut().find(|(key, _)| key == id);
        if update.origin.as_deref() == Some("model") {
            // A later update must not turn a model task into a user task.
            if prior.is_some() {
                self.ambiguous = true;
            } else if !self.others.contains(id) {
                if self.others.len() == MAX_TASKS {
                    self.ambiguous = true;
                } else {
                    self.others.push(id.clone());
                }
            }
            return;
        }
        if update.origin.as_deref() != Some("user") || self.others.contains(id) {
            self.ambiguous = true; // includes older brains that do not report origin
            return;
        }
        let state = match update.state.as_str() {
            "active" => "active",
            "queued" => "queued",
            "done" => "done",
            "stopped" => "stopped",
            _ => {
                self.ambiguous = true;
                return;
            }
        };
        match prior {
            Some((_, last)) if matches!(*last, "active" | "queued") || *last == state => *last = state,
            None if matches!(state, "active" | "queued") && has_room => {
                self.users.push((id.clone(), state));
            }
            // A terminal record can repeat as a note arrives. A different
            // state after a terminal update could be a new attempt.
            _ => self.ambiguous = true,
        }
    }

    pub(super) fn summary(&self) -> Option<String> {
        if self.ambiguous
            || self.users.len() < 2
            || self.users.iter().filter(|(_, s)| *s == "active").count() > 1
            || !self.users.iter().any(|(_, s)| matches!(*s, "active" | "queued"))
        {
            return None;
        }
        let states = self
            .users
            .iter()
            .enumerate()
            .map(|(i, (_, state))| format!("{}={state}", i + 1))
            .collect::<Vec<_>>()
            .join(", ");
        Some(format!(
            "Last user task states (order first seen) {states}. Later changes are unknown. Check before retrying."
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn event(id: Value, state: &str, origin: &str) -> TaskUpdated {
        serde_json::from_value(json!({
            "task_id": id, "state": state, "origin": origin,
            "title": "private-title", "notes": ["private-note"]
        }))
        .unwrap()
    }

    fn list() -> TaskProgress {
        let mut seen = TaskProgress::default();
        for (id, state) in [
            (json!(1), "active"),
            (json!("1"), "queued"),
            (json!("private-id"), "queued"),
        ] {
            seen.observe(&event(id, state, "user"));
        }
        seen
    }

    #[test]
    fn repeated_terminal_notes_keep_one_position_and_exclude_other_origins() {
        let mut seen = list();
        for state in ["active", "done", "done"] {
            seen.observe(&event(json!(1), state, "user"));
            seen.observe(&event(json!(77), state, "model"));
        }
        seen.observe(&event(json!("1"), "stopped", "user"));
        let report = seen.summary().unwrap();
        assert!(report.contains("1=done, 2=stopped, 3=queued"));
        assert!(!report.contains("private-") && !report.contains("77") && !report.contains("4="));
        seen.observe(&event(json!("private-id"), "done", "user"));
        assert!(seen.summary().is_none());
    }

    #[test]
    fn conflicting_origins_and_reused_ids_never_reassign_states() {
        for (id, state, origin) in [
            (json!(1), "active", "model"),
            (json!(1), "queued", "user"),
            (json!(1), "stopped", "user"),
            (json!(1), "active", "user"),
            (json!(8), "done", "user"),
            (json!(8), "active", "unknown"),
            (json!(8), "private-state", "user"),
            (json!(null), "active", "user"),
            (json!(false), "active", "user"),
            (json!(" "), "active", "user"),
            (json!("x".repeat(129)), "active", "user"),
        ] {
            let mut seen = list();
            seen.observe(&event(json!(1), "done", "user"));
            seen.observe(&event(id, state, origin));
            assert!(seen.summary().is_none());
        }
        let mut seen = list();
        seen.observe(&event(json!(8), "active", "model"));
        seen.observe(&event(json!(8), "queued", "user"));
        assert!(seen.summary().is_none());
    }

    #[test]
    fn dual_active_and_oversized_lists_cannot_produce_a_partial_report() {
        let mut seen = list();
        seen.observe(&event(json!("1"), "active", "user"));
        assert!(seen.summary().is_none());
        seen.observe(&event(json!(1), "queued", "user"));
        for id in 4..=MAX_TASKS {
            seen.observe(&event(json!(id), "queued", "user"));
        }
        assert!(seen.summary().unwrap().contains("20=queued"));
        seen.observe(&event(json!(21), "queued", "user"));
        assert!(seen.summary().is_none());
    }
}

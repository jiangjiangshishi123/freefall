//! Feed only task records through the real wait loop. No sockets, screens or OS input.

use super::*;
use crate::protocol::{encode, ev};
use crate::safety::{UserEvent, UserEventKind};
use crate::transport::mem_pair;
use serde_json::{Value, json};

fn task(id: Value, state: &str) -> Value {
    json!({
        "task_id": id, "state": state, "origin": "user", "title": "same private-title",
        "notes": ["private-note"]
    })
}

enum End {
    Disconnect,
    Timeout,
    Stop,
}

fn run(client: &str, events: &[Value], end: End) -> (Result<(), String>, Vec<String>) {
    let (transport, mut peer) = mem_pair();
    let (backend, handle) = fakes::backends(None);
    let mut c = Client::new(ClientConfig::new(client), transport, backend);
    for (i, record) in events.iter().enumerate() {
        peer.send_text(encode(ev::TASK_UPDATED, Some("fixture"), 0.0, i as u64 + 1, record))
            .unwrap();
    }
    let mut ticks = 0;
    if matches!(end, End::Stop) {
        let mut polls = events.len();
        c.set_user_monitor(Box::new(move || {
            if polls > 0 {
                polls -= 1;
                return vec![];
            }
            let escape = |t| UserEvent {
                kind: UserEventKind::KeyDown { escape: true },
                tag: 0,
                t,
            };
            vec![escape(1.0), escape(1.1)]
        }));
    }
    if matches!(end, End::Disconnect) {
        drop(peer);
    }
    let budget = Duration::from_millis(50);
    let outcome = wait_for_task(&mut c, budget, || {
        ticks += 1;
        if matches!(end, End::Timeout) && ticks > 2 * events.len() || ticks > 2 * events.len() + 4 {
            budget
        } else {
            Duration::ZERO
        }
    });
    assert_eq!(*handle.grabs.borrow(), 0);
    assert!(handle.posted.borrow().is_empty() && c.results.is_empty() && c.said.is_empty());
    let lines = log_lines("log", c.log.drain(..));
    assert!(!lines.join("").contains("private-"));
    (outcome, lines)
}

#[test]
fn a_disconnect_preserves_which_of_two_identical_tasks_was_active() {
    for client in ["freefall-windows/0.3", "freefall-linux/0.3"] {
        let mut events = vec![
            task(json!(41), "active"),
            task(json!("private-id"), "queued"),
            json!({"task_id":94, "state":"active", "title":"same private-title", "origin":"model"}),
        ];
        for expected in ["1=active, 2=queued", "1=queued, 2=active"] {
            let (result, lines) = run(client, &events, End::Disconnect);
            assert_eq!(result, Err("brain closed the session".into()));
            assert_eq!(lines.len(), 1);
            assert!(lines[0].contains(expected) && lines[0].contains("Later changes are unknown"));
            assert!(!lines[0].contains("41") && !lines[0].contains("94"));
            events.extend([task(json!(41), "queued"), task(json!("private-id"), "active")]);
        }
    }
}

#[test]
fn a_deadline_and_a_local_stop_report_the_same_states_and_keep_their_exit_behavior() {
    let events = [task(json!(3), "active"), task(json!(8), "queued")];
    let (timed, lines) = run("freefall-linux/0.3", &events, End::Timeout);
    assert_eq!(timed, Err(TASK_TIMEOUT.into()));
    assert!(lines.iter().any(|s| s.contains("1=active, 2=queued")));
    let (stopped, lines) = run("freefall-windows/0.3", &events, End::Stop);
    assert_eq!(stopped, Ok(()));
    assert!(lines.iter().any(|s| s.contains("1=active, 2=queued")));
}

#[test]
fn a_finished_single_task_and_an_older_peer_do_not_get_a_list_report() {
    let client = "freefall-windows/0.3";
    let (result, lines) = run(
        client,
        &[task(json!(1), "active"), task(json!(1), "done")],
        End::Disconnect,
    );
    assert_eq!(result, Ok(()));
    assert!(lines.is_empty());
    for uncertain in [
        json!({"task_id":2,"state":"queued","title":"private-title"}),
        task(json!(null), "queued"),
        task(json!(1), "active"),
        task(json!(2), "private-state"),
    ] {
        let (result, lines) = run(client, &[task(json!(1), "active"), uncertain], End::Disconnect);
        assert_eq!(result, Err("brain closed the session".into()));
        assert!(lines.is_empty());
    }
}

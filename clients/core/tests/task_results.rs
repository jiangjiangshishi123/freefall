//! A loopback peer sends the answer only in task.updated, without any say.
//! Exercise the shared runner on both platforms with simulated desktops.

use std::net::TcpListener;
use std::time::Duration;

use freefall_client_core::fakes;
use freefall_client_core::protocol::{encode, ev};
use freefall_client_core::runner::{RunHooks, parse_args, run_with_output};
use serde_json::{Value, json};
use tungstenite::Message;

fn run(name: &str, flag: bool, updates: Vec<Value>) -> (Result<(), String>, Vec<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("ws://{}/v1/session", listener.local_addr().unwrap());
    let mut args = ["--fake", "--brain", &url, "--text", "private request"]
        .map(String::from)
        .to_vec();
    if flag {
        args.push("--result-json".into());
    }
    let a = parse_args(&args).unwrap();
    let brain = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let mut ws = tungstenite::accept(stream).unwrap();
        loop {
            let Message::Text(text) = ws.read().unwrap() else {
                continue;
            };
            let message: Value = serde_json::from_str(&text).unwrap();
            match message["type"].as_str().unwrap() {
                ev::SESSION_CREATE => {
                    let created = json!({"session":"s", "brain":"fixture"});
                    ws.send(Message::text(encode(ev::SESSION_CREATED, Some("s"), 0.0, 1, &created)))
                        .unwrap();
                }
                ev::INPUT_TEXT_APPEND => {
                    for (i, update) in updates.iter().enumerate() {
                        ws.send(Message::text(encode(
                            ev::TASK_UPDATED,
                            Some("s"),
                            0.1,
                            i as u64 + 2,
                            update,
                        )))
                        .unwrap();
                    }
                    return;
                }
                _ => {}
            }
        }
    });
    let (backends, h) = fakes::backends(None);
    let mut lines = Vec::new();
    let result = run_with_output(name, &a, backends, RunHooks::fake(), |l| lines.push(l));
    brain.join().unwrap();
    assert!(h.posted.borrow().is_empty());
    (result, lines)
}

fn update(state: &str, notes: Value) -> Value {
    json!({"task_id": 7, "origin": "user", "title": "private title", "state": state, "notes": notes})
}

#[test]
fn only_the_last_note_goes_to_stdout_when_requested() {
    let note = "Two invoices need review\n\"三\"\u{1b}[2J";
    let updates = vec![
        update("active", json!(["private history"])),
        update("done", json!(["private history", note])),
    ];
    for platform in ["freefall-linux/0.3", "freefall-windows/0.3"] {
        let (status, output) = run(platform, false, updates.clone());
        status.unwrap();
        assert!(output[0].starts_with("session "));
        assert!(!output.join("").contains("invoices"));
        let (status, output) = run(platform, true, updates.clone());
        status.unwrap();
        assert_eq!(output.len(), 1);
        assert!(!output[0].contains(['\n', '\r', '\u{1b}']));
        assert_eq!(
            serde_json::from_str::<Value>(&output[0]).unwrap(),
            json!({
                "mode":"dry-run", "simulated":true, "pending":0,
                "tasks":[{"task_id":7, "state":"done", "last_note":note}]
            })
        );
        println!("{platform} {}", output[0]);
    }
}

#[test]
fn stopped_tasks_keep_their_exit_status_and_their_last_note() {
    let (status, output) = run(
        "freefall-linux/0.3",
        true,
        vec![update("active", json!([])), update("stopped", json!("Which folder?"))],
    );
    assert!(status.is_err());
    let data: Value = serde_json::from_str(&output.join("")).unwrap();
    assert_eq!(
        data["tasks"],
        json!([{"task_id":7, "state":"stopped", "last_note":"Which folder?"}])
    );
}

#[test]
fn missing_user_identity_does_not_export_notes() {
    for terminal in [
        json!({"task_id":"7", "title":"private title", "state":"done", "notes":["unattributed"]}),
        update("done", json!("no matching active task")),
    ] {
        let (status, output) = run("freefall-windows/0.3", true, vec![terminal]);
        status.unwrap();
        let data: Value = serde_json::from_str(&output.join("")).unwrap();
        assert_eq!(data["tasks"], json!([]));
    }
}

#[test]
fn a_dropped_connection_exports_no_pending_notes() {
    let (status, output) = run("freefall-linux/0.3", true, vec![update("active", json!(["draft"]))]);
    assert!(status.is_err());
    let data: Value = serde_json::from_str(&output.join("")).unwrap();
    assert_eq!(data["tasks"], json!([]));
    assert_eq!(data["pending"], 1);
}

#[test]
fn the_flag_requires_a_request_and_is_literal_in_text() {
    assert_eq!(
        parse_args(&["--result-json".into()]).unwrap_err(),
        "--result-json needs a request"
    );
    let a = parse_args(&["--text".into(), "--result-json".into()]).unwrap();
    assert_eq!(a.text.as_deref(), Some("--result-json"));
}

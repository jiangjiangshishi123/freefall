//! What a person sees when the connection ends after a command result.
//! Loopback only, with a fake input backend even when testing the real-run message.

use std::net::TcpListener;
use std::time::Duration;

use freefall_client_core::fakes;
use freefall_client_core::plan::PlannedEvent;
use freefall_client_core::protocol::{encode, ev};
use freefall_client_core::runner::{FAKE_TARGET, RunHooks, parse_args, run_with_output};
use serde_json::{Value, json};
use tungstenite::Message;

// The last result is always a no-op. It says nothing about the first command.
fn run(line: &'static str, cut: Option<usize>, finished: bool) -> (Vec<String>, usize, Value) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("ws://{}/v1/session", listener.local_addr().unwrap());
    let brain = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let mut ws = tungstenite::accept(stream).unwrap();
        loop {
            let Message::Text(text) = ws.read().unwrap() else {
                continue;
            };
            let message: Value = serde_json::from_str(&text).unwrap();
            let (kind, id, data) = match message["type"].as_str().unwrap() {
                ev::SESSION_CREATE => (ev::SESSION_CREATED, 1, json!({"session":"s", "brain":"fixture"})),
                ev::INPUT_TEXT_APPEND => (
                    ev::COMMANDS,
                    2,
                    json!({"cmds":[
                        {"cmd_id":"one","line":line,"frame_seq":1,"mode":"background"},
                        {"cmd_id":"two","line":"wait 0","frame_seq":1,"mode":"background"}
                    ]}),
                ),
                ev::COMMAND_RESULTS => {
                    if finished {
                        let done = json!({"task_id":1, "state":"done", "title":"fixture"});
                        ws.send(Message::text(encode(ev::TASK_UPDATED, Some("s"), 0.0, 3, &done)))
                            .unwrap();
                    } else {
                        ws.close(None).unwrap();
                    }
                    return message["data"]["results"][0].clone();
                }
                _ => continue,
            };
            ws.send(Message::text(encode(kind, Some("s"), 0.0, id, &data))).unwrap();
        }
    });
    let args = [
        "--brain",
        &url,
        "--mode",
        "background",
        "--private",
        "Fixture",
        "--text",
        "request",
    ]
    .map(String::from);
    let a = parse_args(&args).unwrap();
    let (backends, h) = fakes::backends(Some(FAKE_TARGET));
    *h.fail_after.borrow_mut() = cut;
    let mut lines = Vec::new();
    let outcome = run_with_output("freefall-windows/0.3", &a, backends, RunHooks::fake(), |l| {
        lines.push(l)
    });
    let first = brain.join().unwrap();
    assert_eq!(outcome.is_ok(), finished, "{outcome:?}");
    let clicks = h
        .posted
        .borrow()
        .iter()
        .filter(|(_, event)| matches!(event, PlannedEvent::MouseUp { .. }))
        .count();
    (lines, clicks, first)
}

#[test]
fn a_failed_command_may_already_have_completed_one_click() {
    // The same failure reaches the brain before any event and after the
    // first of two clicks. A failed post supplies no observed.via field.
    let partial = run("double 20 12", Some(3), false);
    let none = run("double 20 12", Some(0), false);
    assert_eq!((partial.1, none.1), (1, 0));
    assert_eq!(partial.2["error"], none.2["error"]);
    for (lines, clicks, first) in [partial, none] {
        assert_eq!(first["ok"], false);
        assert!(first.get("observed").is_none());
        let warning = lines
            .iter()
            .find(|l| l.contains("Check the app before retrying"))
            .unwrap_or_else(|| panic!("Recorded clicks={clicks} before a failed command, no retry warning: {lines:?}"));
        assert!(warning.contains("failed or unknown commands=1"), "{warning}");
        println!(
            "Fake backend recorded clicks={clicks}, ok={}, no observed field.\n{warning}",
            first["ok"]
        );
    }
}

#[test]
fn a_later_wait_does_not_hide_an_acknowledged_action() {
    let (lines, clicks, first) = run("click 20 12", None, false);
    assert_eq!(clicks, 1);
    assert_eq!(first["observed"]["via"], "pid-events");
    assert!(
        lines.iter().any(|l| l.contains("Check the app before retrying")),
        "{lines:?}"
    );
    for (line, finished) in [("wait 0", false), ("click 20 12", true)] {
        let (lines, _, _) = run(line, None, finished);
        assert!(
            !lines.iter().any(|l| l.contains("Check the app before retrying")),
            "{lines:?}"
        );
    }
}

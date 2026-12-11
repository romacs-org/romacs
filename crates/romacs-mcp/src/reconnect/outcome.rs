//! A tool call the server took and then went away with is asked of the
//! next server: `romacs_call_outcome` under its wire id, which the
//! session's call log keys by this relay's incarnation
//! (lisp/agents/romacs-agent-tools.el). The log has a call `running` before
//! it runs, so `not executed` means it never started: the call is held and
//! sent again as written, its fence (`instance`) and all. `done` and
//! `unknown` are the call's answer, said so; anything else, or no answer
//! within `LOOKUP_LIMIT`, `HOLD` with no restart under way, or the reply
//! timeout, is the plain `outcome unknown`. A call is never sent again on a
//! guess.
use super::calls::{Call, Place};
use super::id::Id;
use super::{HOLD, Relay, State, internal_id, raw, refusal, tool_answer};
use serde_json::{Value as Json, json};
use std::time::{Duration, Instant};

/// How long the next server has to answer the question.
const LOOKUP_LIMIT: Duration = Duration::from_secs(10);
/// The tool the question calls.
const TOOL: &str = "romacs_call_outcome";
/// Why a call lost with its server has no outcome.
pub(super) const STOPPED: &str = "Romacs stopped while this call ran";

pub(super) fn unknown(id: &Id, why: &str) -> String {
    format!("outcome unknown: {why} (request id {id}). Call romacs_identity, then romacs_call_outcome with this id, \
             and read the state again before repeating it.")
}

/// What the next server says of a lost call.
#[derive(Debug, PartialEq)]
enum Outcome {
    NotExecuted,
    Unknown(String),
    Done { failed: bool, result: String },
}

/// The relay's id for the question about the call admitted ADMISSION.
fn question_id(admission: u64) -> Id { internal_id("outcome", admission) }

/// The question about CALL, under ID: its own line with its id, tool and
/// arguments replaced, so the protocol metadata a stateless client sends
/// in each request goes along. None when it cannot be asked.
fn question(call: &Call, id: &Id) -> Option<String> {
    if call.method != "tools/call" { return None; }
    let arguments = format!(r#"{{"id":{}}}"#, call.wire);
    let text = raw::put(&call.text, &["id"], id.as_str())?;
    let text = match raw::field(&text, "params") {
        Some(_) => raw::put(&raw::put(&text, &["params", "name"], &json!(TOOL).to_string())?, &["params", "arguments"],
                            &arguments)?,
        None => raw::put(&text, &["params"], &format!(r#"{{"name":"{TOOL}","arguments":{arguments}}}"#))?,
    };
    (text.len() <= super::handshake::FRAME_LIMIT).then_some(text)
}

/// The server's MESSAGE answering the question: None when it says nothing
/// the relay can act on.
fn read(message: &Json) -> Option<Outcome> {
    let result = message.get("result")?;
    if result.get("isError") != Some(&Json::Bool(false)) { return None; }
    let text = result.pointer("/content/0/text")?.as_str()?;
    let said: Json = serde_json::from_str(text).ok()?;
    let reason = |key: &str| said.get(key).map(|v| v.as_str().map_or_else(|| v.to_string(), str::to_owned));
    match said.get("outcome")?.as_str()? {
        "not executed" => Some(Outcome::NotExecuted),
        "unknown" => Some(Outcome::Unknown(reason("reason").unwrap_or_default())),
        "done" => Some(Outcome::Done { failed: said.get("failed") == Some(&Json::Bool(true)),
                                       result: reason("result").unwrap_or_default() }),
        _ => None,
    }
}

/// The harness's answer, and whether it is an error, to the lost call
/// WIRE whose OUTCOME the next server gave; None for `not executed`.
fn answer(wire: &Id, outcome: &Outcome) -> Option<(String, bool)> {
    let restarted = "Romacs restarted: call romacs_identity for its instance";
    Some(match outcome {
        Outcome::NotExecuted => return None,
        Outcome::Unknown(reason) => {
            let reason = if reason.is_empty() { String::new() } else { format!(": {reason}") };
            (format!("outcome unknown: {STOPPED} (request id {wire}), and the restarted Romacs does not know \
                      whether it ran{reason}. {restarted}, and read the state again before repeating it."), true)
        }
        Outcome::Done { failed, result } => {
            let how = if *failed { "ran and failed" } else { "ran" };
            (format!("outcome looked up: the call {how} before Romacs stopped (request id {wire}); its reply was \
                      lost, so do not repeat it. {restarted}. Its recorded result, cut to 1024 characters: {result}"),
             *failed)
        }
    })
}

impl Relay {
    /// CALL, written to a server that went away, waits to be asked of the
    /// next: placed so, under a new token, when it can be asked at all.
    pub(super) fn ask_later(state: &mut State, call: &mut Call, now: Instant) -> bool {
        let since = match call.place {
            Place::Lost { since, .. } => since,
            Place::Written if question(call, &question_id(call.admission)).is_some() => now,
            _ => return false,
        };
        state.tokens += 1;
        (call.token, call.place) = (state.tokens, Place::Lost { since, asked: None });
        true
    }

    /// Ask the server now listening about the lost call WIRE, unless it
    /// was asked already; false when its queue is full.
    pub(super) fn ask(state: &mut State, wire: &Id) -> bool {
        let Some(call) = state.calls.get(wire) else { return true };
        let (Place::Lost { since, asked: None }, Some(text)) = (call.place, question(call, &question_id(call.admission)))
        else { return true };
        if !Self::send(state, text, None) { return false; }
        if let Some(call) = state.calls.get_mut(wire) { call.place = Place::Lost { since, asked: Some(Instant::now()) }; }
        true
    }

    /// The server's MESSAGE answering the relay's request ID, if ID is a
    /// question: Some, with the harness's answer if the call has one now.
    /// A call not executed is held, and sent.
    pub(super) fn looked_up(state: &mut State, id: &Id, message: Option<&Json>) -> Option<Option<String>> {
        let asked = |call: &Call| matches!(call.place, Place::Lost { asked: Some(_), .. });
        let wire = state.calls.select(|call| asked(call) && question_id(call.admission) == *id).pop()?;
        let outcome = message.and_then(read);
        if outcome == Some(Outcome::NotExecuted) {
            if let Some(call) = state.calls.get_mut(&wire) { call.place = Place::Held; }
            Self::send_held(state);
            return Some(None);
        }
        let call = state.calls.remove(&wire)?;
        let (text, failed) = outcome.as_ref().and_then(|outcome| answer(&wire, outcome))
            .unwrap_or_else(|| (unknown(&wire, STOPPED), true));
        Some(Some(if failed { refusal(&call.id, &call.method, &text) } else { tool_answer(&call.id, &text, false) }))
    }

    /// Answer, to ANSWERS, the lost calls left without an outcome: asked
    /// and unanswered past `LOOKUP_LIMIT`, or never asked past `HOLD` with
    /// no restart under way (RESTARTING), or past the reply timeout.
    pub(super) fn settle_lost(&self, state: &mut State, now: Instant, restarting: bool, answers: &mut Vec<String>) {
        let restart_seen = state.restart_seen;
        let late = state.calls.select(|call| {
            let Place::Lost { since, asked } = call.place else { return false };
            let waited = now.duration_since(restart_seen.map_or(since, |seen| seen.max(since)));
            asked.map_or(!restarting && waited >= HOLD, |at| now.duration_since(at) >= LOOKUP_LIMIT)
                || now.duration_since(call.sent) >= self.config.reply_timeout
        });
        for wire in late {
            let Some(call) = state.calls.remove(&wire) else { continue };
            answers.push(refusal(&call.id, &call.method, &unknown(&call.wire, STOPPED)));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn said(outcome: &str) -> Json {
        json!({"jsonrpc": "2.0", "id": "romacs-relay-outcome-3",
               "result": {"content": [{"type": "text", "text": outcome}], "isError": false}})
    }

    fn call(line: &str, wire: &str) -> Call {
        let message: Json = serde_json::from_str(line).unwrap();
        Call { wire: Id::name(wire), ..Call::new(Id::token("7"), message["method"].as_str().unwrap().to_owned(), line,
                                                 Some(&message)) }
    }

    #[test]
    fn the_question_is_the_call_s_own_line_asking_after_its_wire_id() {
        let line = r#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"romacs_eval","arguments":{"code":"(x)"},"_meta":{"m":1}}}"#;
        let asked: Json = serde_json::from_str(&question(&call(line, "romacs-relay-u-2"), &question_id(3)).unwrap()).unwrap();
        assert_eq!(asked, json!({"jsonrpc": "2.0", "id": "romacs-relay-outcome-3", "method": "tools/call",
                                 "params": {"name": TOOL, "arguments": {"id": "romacs-relay-u-2"}, "_meta": {"m": 1}}}));
        let bare = question(&call(r#"{"jsonrpc":"2.0","id":7,"method":"tools/call"}"#, "w"), &question_id(3)).unwrap();
        assert!(bare.contains(r#""params":{"name":"romacs_call_outcome","arguments":{"id":"w"}}"#), "{bare}");
        assert!(question(&call(r#"{"jsonrpc":"2.0","id":7,"method":"ping"}"#, "w"), &question_id(3)).is_none());
    }

    #[test]
    fn only_a_plain_not_executed_is_sent_again() {
        assert_eq!(read(&said(r#"{"outcome":"not executed"}"#)), Some(Outcome::NotExecuted));
        assert_eq!(read(&said(r#"{"outcome":"unknown","reason":"r"}"#)), Some(Outcome::Unknown("r".to_owned())));
        assert_eq!(read(&said(r#"{"outcome":"done","failed":true,"result":"x"}"#)),
                   Some(Outcome::Done { failed: true, result: "x".to_owned() }));
        let mut error = said(r#"{"outcome":"not executed"}"#);
        error["result"]["isError"] = json!(true);
        for wrong in [error, said("not executed"), said(r#"{"outcome":"maybe"}"#),
                      json!({"jsonrpc": "2.0", "id": 1, "error": {"code": -32000, "message": "not executed"}})] {
            assert_eq!(read(&wrong), None, "{wrong}");
        }
    }

    #[test]
    fn an_outcome_looked_up_says_what_became_of_the_call() {
        let wire = Id::token("7");
        assert_eq!(answer(&wire, &Outcome::NotExecuted), None);
        let (text, failed) = answer(&wire, &Outcome::Unknown("it was running".to_owned())).unwrap();
        assert!(failed && text.starts_with("outcome unknown:") && text.contains("request id 7") && text.contains("it was running"));
        let (text, failed) = answer(&wire, &Outcome::Done { failed: false, result: "42".to_owned() }).unwrap();
        assert!(!failed && text.contains("do not repeat it") && text.ends_with("42"), "{text}");
        assert!(answer(&wire, &Outcome::Done { failed: true, result: "e".to_owned() }).unwrap().1);
    }
}

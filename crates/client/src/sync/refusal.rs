//! Which failed requests end the connection. One classifier for the sync
//! lanes (`downlink::Control`) and the direct calls (`runtime::effects`), so a
//! refusal stops the connection wherever it first comes back.
//!
//! A refusal is an answer no retry with this Store, this credential and this
//! build can change:
//!
//! - an admission refusal: any status the host marked `axton-admission:
//!   refused`, its body as `refusal`; its code is the body's `code`, else
//!   [`CONNECTION_REFUSED`];
//! - a 403 `store.binding` (the Store is bound to another principal or
//!   Stream) or `stream.forbidden` (the Stream is not this principal's);
//! - a 426 `protocol.unsupported` (the engine does not speak this client's
//!   protocol: the application must be updated).
//!
//! The classifier reads the failure's `status` and its structured `code`
//! (`EffectError::code`, the `code` of the answer's JSON body as the host
//! read it), never the message text, so a custom transport refuses the same
//! way as the built-in ones. Every other failure is retried: an
//! application's own 403 (an owner check in a handler), a proxy's 403
//! without a code, 401, 404, 409, 410, 5xx. A credential refresh's failure is
//! the application's, never a refusal; callers do not classify it.
use crate::runtime::EffectError;
use serde_json::{Value, json};

/// The code of an admission refusal whose body names none.
pub const CONNECTION_REFUSED: &str = "connection.refused";
/// The engine does not support this client's protocol: update the
/// application.
pub const PROTOCOL_UNSUPPORTED: &str = "protocol.unsupported";
/// The server's refusals that are not marked as admission refusals but end
/// the connection all the same: `(status, code)`.
const TERMINAL: [(u16, &str); 3] = [
    (403, "store.binding"),
    (403, "stream.forbidden"),
    (426, PROTOCOL_UNSUPPORTED),
];

/// A refusal that stops the connection.
#[derive(Clone, Debug, PartialEq)]
pub struct Refusal {
    /// What `bootstrap()` fails with until the next `connect`.
    pub code: String,
    pub status: u16,
    /// The reported body: the admission refusal's own, else `{"code"}`.
    pub body: Value,
}

/// The refusal `error` is, or `None` for a failure that is retried.
pub fn classify(error: &EffectError) -> Option<Refusal> {
    let status = error.status?;
    if let Some(text) = &error.refusal {
        let body = serde_json::from_str(text).unwrap_or_else(|_| Value::String(text.clone()));
        let code = body
            .get("code")
            .and_then(Value::as_str)
            .unwrap_or(CONNECTION_REFUSED)
            .to_string();
        return Some(Refusal { code, status, body });
    }
    let code = error.code.as_deref()?;
    TERMINAL.contains(&(status, code)).then(|| Refusal {
        code: code.to_string(),
        status,
        body: json!({ "code": code }),
    })
}

/// The `code` of a JSON answer body, for hosts and adapters that hold the
/// body: `None` unless it is an object with a string `code`.
pub fn body_code(text: &str) -> Option<String> {
    serde_json::from_str::<Value>(text)
        .ok()?
        .get("code")?
        .as_str()
        .map(str::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn error(status: Option<u16>, code: Option<&str>, refusal: Option<&str>) -> EffectError {
        EffectError {
            message: "anything at all: 403 {\"code\":\"store.binding\"}".into(),
            status,
            refusal: refusal.map(str::to_string),
            code: code.map(str::to_string),
            retry: false,
        }
    }

    #[test]
    fn classifies_by_status_and_code_never_by_message() {
        let terminal =
            |status, code: &str| classify(&error(Some(status), Some(code), None)).map(|r| r.code);
        assert_eq!(
            terminal(403, "store.binding").as_deref(),
            Some("store.binding")
        );
        assert_eq!(
            terminal(403, "stream.forbidden").as_deref(),
            Some("stream.forbidden")
        );
        assert_eq!(
            terminal(426, "protocol.unsupported").as_deref(),
            Some("protocol.unsupported")
        );
        // The same codes with another status, or another code with 403, retry.
        assert_eq!(terminal(409, "store.binding"), None);
        assert_eq!(terminal(403, "protocol.unsupported"), None);
        assert_eq!(terminal(403, "client.owner_mismatch"), None);
        // The message says 403 store.binding; without a code it is retried.
        assert_eq!(classify(&error(Some(403), None, None)), None);
        assert_eq!(classify(&error(None, Some("store.binding"), None)), None);
        // An admission refusal needs a status; its code is its body's.
        let admission = classify(&error(
            Some(426),
            None,
            Some("{\"code\":\"build.outdated\"}"),
        ))
        .unwrap();
        assert_eq!(admission.code, "build.outdated");
        assert_eq!(admission.body, json!({"code":"build.outdated"}));
        let bare = classify(&error(Some(503), None, Some("<html>"))).unwrap();
        assert_eq!(
            (bare.code.as_str(), bare.body),
            (CONNECTION_REFUSED, json!("<html>"))
        );
        assert_eq!(classify(&error(None, None, Some("{}"))), None);
    }

    #[test]
    fn body_code_reads_only_a_string_code_of_an_object() {
        assert_eq!(
            body_code("{\"code\":\"store.binding\"}").as_deref(),
            Some("store.binding")
        );
        for text in [
            "",
            "<html>403</html>",
            "{\"code\":7}",
            "[\"code\"]",
            "\"code\"",
        ] {
            assert_eq!(body_code(text), None, "{text}");
        }
    }
}

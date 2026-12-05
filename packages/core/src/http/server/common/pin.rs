use crate::http::server::common::error::AppError;
use crate::http::server::PeerIp;
use hyper::StatusCode;
use lru::LruCache;
use std::collections::HashMap;
use std::time::{Duration, Instant};

/// Maximum failed PIN attempts per peer before requests are blocked with 429.
const MAX_PIN_ATTEMPTS: u32 = 3;

/// How long a failed attempt keeps its peer blocked.
///
/// Without an expiry, one peer's three mistakes would deny the PIN to every
/// peer that shares its address until 200 further peers were seen.
const PIN_ATTEMPT_WINDOW: Duration = Duration::from_secs(60);

/// The number of failed attempts and when the last one happened.
pub(crate) type PinAttempts = LruCache<PeerIp, (u32, Instant)>;

/// Checks the `pin` query parameter against the required PIN (if any).
///
/// The attempts are tracked per [`PeerIp`], not per bare address: the server
/// keeps the IPv6 scope of a connection, and two link-local peers on different
/// interfaces are different peers even though their addresses look alike.
///
/// Returns whether a PIN was required and presented correctly. `false` means
/// that no PIN was configured, so the request carried no credential at all.
pub(crate) async fn check_pin(
    required_pin: Option<&str>,
    pin_attempts: &tokio::sync::Mutex<PinAttempts>,
    query: &HashMap<String, String>,
    ip: PeerIp,
) -> Result<bool, AppError> {
    let Some(required_pin) = required_pin else {
        return Ok(false);
    };

    let mut attempts = pin_attempts.lock().await;
    let count = match attempts.peek(&ip) {
        Some((count, last_failure)) if last_failure.elapsed() < PIN_ATTEMPT_WINDOW => *count,
        _ => 0,
    };
    if count >= MAX_PIN_ATTEMPTS {
        return Err(AppError::Message(
            StatusCode::TOO_MANY_REQUESTS,
            "Too many requests".to_string(),
        ));
    }

    match query.get("pin") {
        Some(pin) if pin == required_pin => {
            attempts.pop(&ip);
            Ok(true)
        }
        Some(_) => {
            attempts.put(ip, (count + 1, Instant::now()));
            Err(AppError::Message(
                StatusCode::UNAUTHORIZED,
                "Invalid PIN".to_string(),
            ))
        }
        None => Err(AppError::Message(
            StatusCode::UNAUTHORIZED,
            "PIN required".to_string(),
        )),
    }
}

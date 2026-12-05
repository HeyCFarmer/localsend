use crate::http::server::common::error::AppError;
use http_body_util::BodyExt;
use hyper::body::Incoming;
use hyper::StatusCode;
use serde::de::DeserializeOwned;

/// Maximum number of bytes a JSON request body may contain.
///
/// The body is buffered in memory before it is parsed, so an unbounded body
/// lets an unauthenticated peer make the device allocate as much memory as it
/// sends. The limit is generous for the protocol's payloads (a directory
/// listing) and small enough to keep the buffer bounded.
pub(crate) const MAX_JSON_BODY_BYTES: usize = 1024 * 1024;

pub(crate) trait CollectToJson {
    async fn collect_to_json<T: DeserializeOwned>(self) -> Result<T, AppError>;
}

impl CollectToJson for Incoming {
    async fn collect_to_json<T: DeserializeOwned>(self) -> Result<T, AppError> {
        let mut body = self;
        let mut bytes: Vec<u8> = Vec::new();
        while let Some(frame) = body.frame().await {
            let frame = frame?;
            if let Some(data) = frame.data_ref() {
                if bytes.len() + data.len() > MAX_JSON_BODY_BYTES {
                    return Err(AppError::Message(
                        StatusCode::PAYLOAD_TOO_LARGE,
                        "Request body too large".to_string(),
                    ));
                }
                bytes.extend_from_slice(data);
            }
        }

        serde_json::from_slice::<T>(&bytes).map_err(|err| {
            tracing::warn!("Failed to parse JSON body: {err:#}");
            AppError::BadRequest("Invalid JSON body".to_string())
        })
    }
}

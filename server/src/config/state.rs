use localsend::webrtc::signaling::{ClientInfoWithoutId, WsServerMessage};
use std::collections::HashMap;
use std::sync::Arc;
use tokio::sync::{mpsc, Mutex};
use uuid::Uuid;

/// IP -> Peer ID -> PeerInfo + WebSocket message sender.
pub type TxMap = Arc<Mutex<HashMap<String, HashMap<Uuid, ClientState>>>>;

pub struct ClientState {
    pub client: ClientInfoWithoutId,
    pub tx: mpsc::Sender<WsServerMessage>,
}

pub type IpRequestCountMap = Arc<Mutex<HashMap<String, u32>>>;

/// (offerer, offeree) -> the session id of the offer that was relayed.
///
/// The server only relays an answer that answers an offer it relayed itself,
/// so that a peer cannot inject an answer into a negotiation it is not part of.
pub type OfferMap = Arc<Mutex<HashMap<(Uuid, Uuid), String>>>;

#[derive(Clone)]
pub struct AppState {
    /// Map of peer IDs to WebSocket message senders.
    pub tx_map: TxMap,

    /// Map of IP addresses to the number of requests.
    pub request_count_map: IpRequestCountMap,

    /// The offers the server relayed, so that only the peer that received an
    /// offer can answer it.
    pub offers: OfferMap,
}

impl AppState {
    pub fn new() -> Self {
        Self {
            tx_map: Arc::new(Mutex::new(HashMap::new())),
            request_count_map: Arc::new(Mutex::new(HashMap::new())),
            offers: Arc::new(Mutex::new(HashMap::new())),
        }
    }
}

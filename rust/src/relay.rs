//! The signaling relay: one phone (sender), any number of viewers (this window's preview, OBS).
//! Same protocol as the Python server, so the phone page works unchanged.
//! Only signaling passes through here; the video goes phone -> viewer directly over WebRTC.

use axum::extract::ws::{Message, WebSocket};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use tokio::sync::mpsc::{unbounded_channel, UnboundedSender};

pub enum Event {
    Phone(bool),
    Meta(Value),
}

enum Out {
    Json(Value),
    Close,
}
type Tx = UnboundedSender<Out>;

#[derive(Default)]
struct Room {
    sender: Option<(u64, Tx)>,
    viewers: BTreeMap<u64, Tx>,
    next_id: u64,
}

pub struct Relay {
    pub key: String,
    room: Mutex<Room>,
    on_event: Box<dyn Fn(Event) + Send + Sync>,
}

#[derive(Clone, Copy, PartialEq)]
enum Role {
    None,
    Sender(u64),
    Viewer(u64),
}

const PING_EVERY: Duration = Duration::from_secs(10);
const DEAD_AFTER: Duration = Duration::from_secs(30);
/// To say hello, and to take a message: whoever is slower than this is gone or up to something.
const PATIENCE: Duration = Duration::from_secs(10);

async fn send(ws: &mut WebSocket, m: Message) -> bool {
    matches!(tokio::time::timeout(PATIENCE, ws.send(m)).await, Ok(Ok(())))
}

impl Relay {
    pub fn new(key: String, on_event: impl Fn(Event) + Send + Sync + 'static) -> Arc<Self> {
        Arc::new(Self { key, room: Mutex::default(), on_event: Box::new(on_event) })
    }

    /// Runs one WebSocket until it closes. `local` = a viewer on this very PC (needs no key).
    pub async fn serve(self: Arc<Self>, mut ws: WebSocket, peer: SocketAddr, local: bool) {
        let (tx, mut rx) = unbounded_channel::<Out>();
        let mut role = Role::None;
        let mut seen = Instant::now();
        let hello_by = tokio::time::sleep(PATIENCE);
        tokio::pin!(hello_by);
        let mut ping = tokio::time::interval(PING_EVERY);
        loop {
            tokio::select! {
                out = rx.recv() => match out {
                    Some(Out::Json(v)) => {
                        if !send(&mut ws, Message::Text(v.to_string().into())).await { break; }
                    }
                    Some(Out::Close) | None => {
                        send(&mut ws, Message::Close(None)).await;
                        break;
                    }
                },
                msg = ws.recv() => {
                    let Some(Ok(msg)) = msg else { break };
                    seen = Instant::now();
                    match msg {
                        Message::Text(t) => {
                            let Ok(v) = serde_json::from_str::<Value>(t.as_str()) else { continue };
                            if !self.handle(v, &mut role, &tx, peer, local) {
                                send(&mut ws, Message::Text(json!({"type":"denied"}).to_string().into())).await;
                                send(&mut ws, Message::Close(None)).await;
                                break;
                            }
                        }
                        Message::Close(_) => break,
                        _ => {}
                    }
                },
                _ = ping.tick() => {
                    if seen.elapsed() > DEAD_AFTER || !send(&mut ws, Message::Ping(Vec::new().into())).await {
                        break;
                    }
                }
                _ = &mut hello_by, if role == Role::None => break,
            }
        }
        self.leave(role, peer);
    }

    /// Returns false when the client must be turned away.
    fn handle(&self, mut v: Value, role: &mut Role, tx: &Tx, peer: SocketAddr, local: bool) -> bool {
        let kind = v["type"].as_str().unwrap_or("").to_owned();
        match kind.as_str() {
            "hello" if *role == Role::None => {
                let key_ok = self.key.is_empty() || v["key"].as_str() == Some(self.key.as_str());
                match v["role"].as_str() {
                    Some("sender") => {
                        if !key_ok {
                            crate::log(&format!("phone turned away: wrong or missing key ({peer})"));
                            return false;
                        }
                        let mut room = self.room.lock().unwrap();
                        room.next_id += 1;
                        let id = room.next_id;
                        // the new phone is in place BEFORE the old one is told to go, so the old
                        // connection's clean-up can't tell the viewers that the phone left
                        let old = room.sender.replace((id, tx.clone()));
                        if let Some((_, old)) = old {
                            let _ = old.send(Out::Json(json!({"type":"superseded"})));
                            let _ = old.send(Out::Close);
                        }
                        for vid in room.viewers.keys() {
                            let _ = tx.send(Out::Json(json!({"type":"viewer-join","id":vid})));
                        }
                        *role = Role::Sender(id);
                        drop(room);
                        crate::log(&format!("phone connected ({peer})"));
                        (self.on_event)(Event::Phone(true));
                    }
                    Some("viewer") => {
                        if !key_ok && !local {
                            crate::log(&format!("viewer turned away: wrong or missing key ({peer})"));
                            return false;
                        }
                        let mut room = self.room.lock().unwrap();
                        room.next_id += 1;
                        let id = room.next_id;
                        room.viewers.insert(id, tx.clone());
                        if let Some((_, s)) = &room.sender {
                            let _ = s.send(Out::Json(json!({"type":"viewer-join","id":id})));
                        }
                        *role = Role::Viewer(id);
                        crate::log(&format!("viewer #{id} connected ({peer})"));
                    }
                    _ => {}
                }
            }
            "offer" | "answer" | "ice" => {
                let room = self.room.lock().unwrap();
                match *role {
                    Role::Sender(id) if room.sender.as_ref().is_some_and(|s| s.0 == id) => {
                        if let Some(viewer) = v["to"].as_u64().and_then(|to| room.viewers.get(&to)) {
                            let _ = viewer.send(Out::Json(v));
                        }
                    }
                    Role::Viewer(id) => {
                        if let Some((_, s)) = &room.sender {
                            v["from"] = json!(id);
                            let _ = s.send(Out::Json(v));
                        }
                    }
                    _ => {}
                }
            }
            "meta" => {
                if let Role::Sender(_) = *role {
                    (self.on_event)(Event::Meta(v));
                }
            }
            _ => {}
        }
        true
    }

    fn leave(&self, role: Role, peer: SocketAddr) {
        match role {
            Role::Sender(id) => {
                let mut room = self.room.lock().unwrap();
                if room.sender.as_ref().is_some_and(|s| s.0 == id) {
                    room.sender = None;
                    for v in room.viewers.values() {
                        let _ = v.send(Out::Json(json!({"type":"peer-gone"})));
                    }
                    drop(room);
                    crate::log(&format!("phone left ({peer})"));
                    (self.on_event)(Event::Phone(false));
                }
            }
            Role::Viewer(id) => {
                let mut room = self.room.lock().unwrap();
                room.viewers.remove(&id);
                if let Some((_, s)) = &room.sender {
                    let _ = s.send(Out::Json(json!({"type":"viewer-leave","id":id})));
                }
                crate::log(&format!("viewer #{id} left"));
            }
            Role::None => {}
        }
    }
}

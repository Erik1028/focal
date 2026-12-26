//! The two web servers the phone and the viewers talk to:
//!   HTTPS :8443  the camera page (Safari only gives the camera to a secure page) + relay
//!   HTTP  :8080  certificate installer, viewer page (OBS) + relay
//! They live in their own tokio runtime, so stopping is instant: the runtime is dropped with
//! every connection in it.

use crate::{certs, relay::Relay};
use axum::{
    extract::{
        connect_info::Connected, ws::WebSocketUpgrade, ConnectInfo, Query, State,
    },
    http::{header, HeaderMap, StatusCode},
    response::{Html, IntoResponse, Response},
    routing::get,
    serve::{IncomingStream, Listener},
    Json, Router,
};
use serde_json::json;
use std::{
    collections::HashMap,
    io,
    net::{Ipv4Addr, SocketAddr, ToSocketAddrs, UdpSocket},
    path::Path,
    sync::Arc,
    time::Duration,
};
use tokio::{
    net::{TcpListener, TcpStream},
    runtime::Runtime,
    sync::{mpsc, Semaphore},
};
use tokio_rustls::{server::TlsStream, TlsAcceptor};

pub const HTTPS_PORT: u16 = 8443;
pub const HTTP_PORT: u16 = 8080;

const PHONE_PAGE: &str = include_str!("../../web/index.html");
const VIEWER_PAGE: &str = include_str!("../../web/viewer.html");
const CERT_PAGE: &str = include_str!("../assets/cert.html");
const NO_STORE: (header::HeaderName, &str) = (header::CACHE_CONTROL, "no-store, must-revalidate");

pub enum StartError {
    PortBusy,
    Other(String),
}

#[derive(Clone)]
struct Ctx {
    relay: Arc<Relay>,
    ca_der: Arc<Vec<u8>>,
    /// How many devices on the network may hold a relay connection at once.
    guests: Arc<Semaphore>,
}

/// Every IPv4 address of this PC (Wi-Fi, cable, VPN...).
pub fn all_ips() -> Vec<Ipv4Addr> {
    let name = std::env::var("COMPUTERNAME").unwrap_or_default();
    let found = (name.as_str(), 0).to_socket_addrs().map(|a| a.collect::<Vec<_>>()).unwrap_or_default();
    found
        .into_iter()
        .filter_map(|a| if let SocketAddr::V4(a) = a { Some(*a.ip()) } else { None })
        .collect()
}

/// Does this PC still have that address?
pub fn still_ours(ip: Ipv4Addr) -> bool {
    UdpSocket::bind((ip, 0)).is_ok()
}

/// The address the phone reaches this PC at (the interface that has the default route).
pub fn lan_ip() -> Option<Ipv4Addr> {
    let s = UdpSocket::bind("0.0.0.0:0").ok()?;
    s.connect("8.8.8.8:80").ok()?;
    match s.local_addr().ok()? {
        SocketAddr::V4(a) if !a.ip().is_unspecified() => Some(*a.ip()),
        _ => None,
    }
}

pub fn start(cert_dir: &Path, ip: Ipv4Addr, relay: Arc<Relay>) -> Result<Runtime, StartError> {
    let certs = certs::prepare(cert_dir, ip).map_err(StartError::Other)?;
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("focal-server")
        .enable_all()
        .build()
        .map_err(|e| StartError::Other(e.to_string()))?;

    let ctx = Ctx { relay, ca_der: Arc::new(certs.ca_der), guests: Arc::new(Semaphore::new(64)) };
    let acceptor = TlsAcceptor::from(certs.tls);
    let started = rt.block_on(async move {
        let https = TcpListener::bind((Ipv4Addr::UNSPECIFIED, HTTPS_PORT)).await?;
        let http = TcpListener::bind((Ipv4Addr::UNSPECIFIED, HTTP_PORT)).await?;

        let secure = Router::new()
            .route("/", get(phone_page))
            .route("/viewer", get(viewer_page))
            .route("/health", get(|| async { Json(json!({"ok": true})) }))
            .route("/ice", get(ice))
            .route("/manifest.webmanifest", get(manifest))
            .route("/relay", get(relay_ws))
            .with_state(ctx.clone());
        let plain = Router::new()
            .route("/", get(cert_page))
            .route("/phonecam-ca.cer", get(ca_file))
            .route("/viewer", get(viewer_page))
            .route("/ice", get(ice))
            .route("/relay", get(relay_ws))
            .with_state(ctx);

        let tls = TlsListener::new(https, acceptor)?;
        tokio::spawn(async move {
            let _ = axum::serve(tls, secure.into_make_service_with_connect_info::<Peer>()).await;
        });
        tokio::spawn(async move {
            let _ = axum::serve(http, plain.into_make_service_with_connect_info::<Peer>()).await;
        });
        Ok::<_, io::Error>(())
    });
    match started {
        Ok(()) => Ok(rt),
        Err(e) => {
            rt.shutdown_background();
            Err(match e.kind() {
                io::ErrorKind::AddrInUse | io::ErrorKind::PermissionDenied => StartError::PortBusy,
                _ => StartError::Other(e.to_string()),
            })
        }
    }
}

// ---- pages -----------------------------------------------------------------------------------

type Params = Query<HashMap<String, String>>;

/// The key is only ever handed back to someone who already has it. (The Python server printed it into
/// the certificate page and the manifest for anybody on the Wi-Fi.)
fn known_key<'a>(ctx: &'a Ctx, q: &HashMap<String, String>) -> &'a str {
    match q.get("k") {
        Some(k) if *k == ctx.relay.key => &ctx.relay.key,
        _ => "",
    }
}

async fn phone_page(State(ctx): State<Ctx>, q: Params) -> impl IntoResponse {
    let key = known_key(&ctx, &q);
    let page = if key.is_empty() {
        PHONE_PAGE.to_owned()
    } else {
        // the home-screen icon must open with the key too
        PHONE_PAGE.replace("/manifest.webmanifest", &format!("/manifest.webmanifest?k={key}"))
    };
    ([NO_STORE], Html(page))
}

async fn viewer_page() -> impl IntoResponse {
    ([NO_STORE], Html(VIEWER_PAGE))
}

/// Plain HTTP, so the key never passes through here: the page finds it in its own address, after the #.
async fn cert_page() -> impl IntoResponse {
    let page = CERT_PAGE.replace("__HTTPS__", &HTTPS_PORT.to_string());
    ([NO_STORE], Html(page))
}

async fn ca_file(State(ctx): State<Ctx>) -> impl IntoResponse {
    (
        [
            (header::CONTENT_TYPE, "application/x-x509-ca-cert"),
            (header::CONTENT_DISPOSITION, "attachment; filename=phonecam-ca.cer"),
        ],
        ctx.ca_der.as_ref().clone(),
    )
}

async fn ice() -> impl IntoResponse {
    ([NO_STORE], Json(json!({"iceServers": [{"urls": "stun:stun.l.google.com:19302"}]})))
}

async fn manifest(State(ctx): State<Ctx>, q: Params) -> impl IntoResponse {
    let key = known_key(&ctx, &q);
    let start = if key.is_empty() { "/".to_owned() } else { format!("/?k={key}") };
    let body = json!({
        "name": "Focal", "short_name": "Focal", "display": "standalone", "orientation": "any",
        "background_color": "#0e1116", "theme_color": "#0e1116", "scope": "/", "start_url": start,
    });
    ([NO_STORE, (header::CONTENT_TYPE, "application/manifest+json")], body.to_string())
}

// ---- the relay's WebSocket ---------------------------------------------------------------------

async fn relay_ws(
    State(ctx): State<Ctx>,
    ConnectInfo(Peer(peer)): ConnectInfo<Peer>,
    headers: HeaderMap,
    up: WebSocketUpgrade,
) -> Response {
    let loopback = peer.ip().to_canonical().is_loopback();
    if !origin_ok(&headers, loopback) {
        crate::log(&format!("relay: cross-origin connection refused ({peer})"));
        return StatusCode::FORBIDDEN.into_response();
    }
    let local = loopback && !via_proxy(&headers) && local_host(&headers);
    let place = match ctx.guests.clone().try_acquire_owned() {
        Ok(p) => Some(p),
        Err(_) if loopback => None, // this PC's own window always gets in
        Err(_) => return StatusCode::SERVICE_UNAVAILABLE.into_response(),
    };
    // the messages are a few KB; a frame's size is announced, and memory set aside, before any key is checked
    up.max_message_size(1 << 18)
        .max_frame_size(1 << 18)
        .max_write_buffer_size(1 << 20)
        .on_upgrade(move |ws| async move {
            ctx.relay.serve(ws, peer, local).await;
            drop(place);
        })
}

/// Was this PC addressed as itself? A website that points its own name at 127.0.0.1 also arrives over
/// loopback, but its name is in the Host header, which a page can't change.
fn local_host(h: &HeaderMap) -> bool {
    let host = h.get(header::HOST).and_then(|v| v.to_str().ok()).unwrap_or("");
    matches!(host_only(host), "127.0.0.1" | "localhost" | "::1")
}

/// A web page elsewhere must not be able to open the relay from someone's browser. Browsers always
/// send Origin and scripts can't fake it; clients without one are held to the key instead.
fn origin_ok(h: &HeaderMap, loopback: bool) -> bool {
    let Some(origin) = h.get(header::ORIGIN) else { return true };
    let Ok(origin) = origin.to_str() else { return false };
    if loopback && origin == "http://tauri.localhost" {
        return true; // this app's own window
    }
    let from = host_only(origin.split_once("://").map_or(origin, |x| x.1));
    let to = host_only(h.get(header::HOST).and_then(|v| v.to_str().ok()).unwrap_or(""));
    let local = |x: &str| matches!(x, "127.0.0.1" | "localhost" | "::1");
    !from.is_empty() && (from.eq_ignore_ascii_case(to) || (local(from) && local(to)))
}

fn host_only(s: &str) -> &str {
    let s = s.split('/').next().unwrap_or("");
    if let Some(v6) = s.strip_prefix('[') {
        return v6.split(']').next().unwrap_or("");
    }
    s.rsplit_once(':').map_or(s, |x| x.0)
}

/// A tunnel forwards from loopback, so its visitors look local; these headers give it away.
fn via_proxy(h: &HeaderMap) -> bool {
    ["x-forwarded-for", "forwarded", "x-real-ip", "cf-connecting-ip"]
        .iter()
        .any(|n| h.contains_key(*n))
}

// ---- TLS listener --------------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Peer(SocketAddr);

impl Connected<IncomingStream<'_, TcpListener>> for Peer {
    fn connect_info(s: IncomingStream<'_, TcpListener>) -> Self {
        Peer(*s.remote_addr())
    }
}
impl Connected<IncomingStream<'_, TlsListener>> for Peer {
    fn connect_info(s: IncomingStream<'_, TlsListener>) -> Self {
        Peer(*s.remote_addr())
    }
}

/// Handshakes run in their own tasks, so one slow or silent client can't hold up the others.
struct TlsListener {
    ready: mpsc::Receiver<(TlsStream<TcpStream>, SocketAddr)>,
    addr: SocketAddr,
}

impl TlsListener {
    fn new(tcp: TcpListener, acceptor: TlsAcceptor) -> io::Result<Self> {
        let addr = tcp.local_addr()?;
        let (tx, ready) = mpsc::channel(32);
        tokio::spawn(async move {
            loop {
                let Ok((stream, peer)) = tcp.accept().await else {
                    tokio::time::sleep(Duration::from_millis(200)).await;
                    continue;
                };
                let _ = stream.set_nodelay(true);
                let (acceptor, tx) = (acceptor.clone(), tx.clone());
                tokio::spawn(async move {
                    let shake = tokio::time::timeout(Duration::from_secs(10), acceptor.accept(stream));
                    if let Ok(Ok(tls)) = shake.await {
                        let _ = tx.send((tls, peer)).await;
                    }
                });
            }
        });
        Ok(Self { ready, addr })
    }
}

impl Listener for TlsListener {
    type Io = TlsStream<TcpStream>;
    type Addr = SocketAddr;

    async fn accept(&mut self) -> (Self::Io, Self::Addr) {
        match self.ready.recv().await {
            Some(x) => x,
            None => std::future::pending().await,
        }
    }

    fn local_addr(&self) -> io::Result<SocketAddr> {
        Ok(self.addr)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn h(pairs: &[(&str, &str)]) -> HeaderMap {
        let mut m = HeaderMap::new();
        for (k, v) in pairs {
            m.insert(
                header::HeaderName::from_bytes(k.as_bytes()).unwrap(),
                v.parse().unwrap(),
            );
        }
        m
    }

    #[test]
    fn origins() {
        let host = ("host", "192.168.1.20:8443");
        assert!(origin_ok(&h(&[host]), false)); // not a browser: held to the key instead
        assert!(origin_ok(&h(&[host, ("origin", "https://192.168.1.20:8443")]), false));
        assert!(!origin_ok(&h(&[host, ("origin", "https://evil.example")]), false));
        assert!(!origin_ok(&h(&[host, ("origin", "null")]), false));
        let own = [("host", "127.0.0.1:8080"), ("origin", "http://tauri.localhost")];
        assert!(origin_ok(&h(&own), true));
        assert!(!origin_ok(&h(&own), false));
        assert!(origin_ok(&h(&[("host", "127.0.0.1:8080"), ("origin", "http://localhost:3000")]), true));
    }

    #[test]
    fn only_this_pc_by_its_own_name_skips_the_key() {
        assert!(local_host(&h(&[("host", "127.0.0.1:8080")])));
        assert!(local_host(&h(&[("host", "localhost:8080")])));
        // a website whose name points at 127.0.0.1 passes the origin check, so it has to stop here
        let rebound = h(&[("host", "evil.example:8080"), ("origin", "http://evil.example")]);
        assert!(origin_ok(&rebound, true) && !local_host(&rebound));
        assert!(!local_host(&h(&[])));
    }

    #[test]
    fn hosts() {
        assert_eq!(host_only("[::1]:8080"), "::1");
        assert_eq!(host_only("a.b:1/x"), "a.b");
        assert_eq!(host_only("a.b"), "a.b");
    }
}

#![windows_subsystem = "windows"]
//! Focal, the PC side, in Rust: server, pairing, live preview.
//! The window is one web page (ui/): the preview is a plain <video> in it, decoded by WebView2.

mod certs;
mod relay;
mod server;

use relay::{Event, Relay};
use serde::Serialize;
use std::{
    fs,
    io::Write,
    net::{Ipv4Addr, TcpListener},
    path::PathBuf,
    sync::{Mutex, OnceLock},
    time::Duration,
};
use tauri::{AppHandle, Emitter, Manager};
use tokio::runtime::Runtime;
use winreg::{enums::HKEY_CURRENT_USER, RegKey};

/// The Python app holds this port too, so the two never fight over the camera ports.
const SINGLETON_PORT: u16 = 8442;

fn data_dir() -> PathBuf {
    let base = std::env::var_os("LOCALAPPDATA").map_or_else(std::env::temp_dir, PathBuf::from);
    base.join("Focal")
}

pub fn log(line: &str) {
    if cfg!(test) {
        return;
    }
    static FILE: OnceLock<Mutex<Option<fs::File>>> = OnceLock::new();
    let file = FILE.get_or_init(|| {
        let _ = fs::create_dir_all(data_dir());
        Mutex::new(fs::File::create(data_dir().join("focal.log")).ok())
    });
    if let Some(f) = file.lock().unwrap().as_mut() {
        let t = time::OffsetDateTime::now_utc();
        let _ = writeln!(f, "{:02}:{:02}:{:02}Z  {line}", t.hour(), t.minute(), t.second());
    }
}

#[derive(Clone, Serialize, Default)]
struct View {
    /// starting | running | stopped | busy | error
    server: &'static str,
    error: String,
    ip: String,
    /// Full links (with the key) for Copy; the page shows them without it.
    cam_url: String,
    cert_url: String,
    qr: String,
    phone: bool,
}

#[derive(Default)]
struct Core {
    view: Mutex<View>,
    /// The running server and the address it was started for. Also serialises start/stop.
    running: Mutex<Option<(Runtime, Ipv4Addr)>>,
}

fn publish(app: &AppHandle, change: impl FnOnce(&mut View)) {
    let core = app.state::<Core>();
    let mut view = core.view.lock().unwrap();
    change(&mut view);
    let _ = app.emit("state", view.clone());
}

/// The pairing key, shared with the Python app (its settings live in the registry), so links and
/// home-screen icons already saved on the phone keep working.
fn relay_key() -> String {
    if let Ok(k) = std::env::var("PHONECAM_KEY") {
        return k.trim().to_owned();
    }
    let Ok((reg, _)) = RegKey::predef(HKEY_CURRENT_USER).create_subkey("Software\\PhoneCam\\PhoneCam")
    else {
        return new_key();
    };
    match reg.get_value::<String, _>("relay_key") {
        Ok(k) if !k.trim().is_empty() => k,
        _ => {
            let k = new_key();
            let _ = reg.set_value("relay_key", &k);
            k
        }
    }
}

fn new_key() -> String {
    use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
    let mut raw = [0u8; 8];
    getrandom::fill(&mut raw).expect("no system randomness");
    URL_SAFE_NO_PAD.encode(raw)
}

fn qr_svg(text: &str) -> String {
    qrcode::QrCode::new(text).map_or_else(
        |_| String::new(),
        |q| {
            q.render::<qrcode::render::svg::Color>()
                .quiet_zone(false)
                .dark_color(qrcode::render::svg::Color("#0d0f15"))
                .light_color(qrcode::render::svg::Color("#ffffff"))
                .build()
        },
    )
}

fn start(app: &AppHandle) {
    let core = app.state::<Core>();
    let mut running = core.running.lock().unwrap();
    if running.is_some() {
        return;
    }
    // without a network it runs on this PC alone, and shows no address or code until there is one
    let ip = server::lan_ip().unwrap_or(Ipv4Addr::LOCALHOST);
    let key = relay_key();
    let handle = app.clone();
    let relay = Relay::new(key.clone(), move |ev| match ev {
        Event::Phone(on) => publish(&handle, |v| v.phone = on),
        Event::Meta(m) => {
            let _ = handle.emit("meta", m);
        }
    });
    match server::start(&data_dir().join("certs"), ip, relay) {
        Ok(rt) => {
            *running = Some((rt, ip));
            log(&format!("server running on {ip}"));
            let q = if key.is_empty() { String::new() } else { format!("?k={key}") };
            let cam_url = format!("https://{ip}:{}/{q}", server::HTTPS_PORT);
            // after a #, so the browser keeps the key to itself: this page comes over plain HTTP
            let cert_url = format!("http://{ip}:{}/{}", server::HTTP_PORT, q.replace('?', "#"));
            publish(app, |v| {
                *v = if ip.is_loopback() {
                    View { server: "running", ..Default::default() }
                } else {
                    View { server: "running", ip: ip.to_string(), qr: qr_svg(&cam_url), cert_url, cam_url, ..Default::default() }
                }
            });
        }
        Err(server::StartError::PortBusy) => {
            log("ports 8443/8080 are in use");
            publish(app, |v| *v = View { server: "busy", ..Default::default() });
        }
        Err(server::StartError::Other(e)) => {
            log(&format!("start failed: {e}"));
            publish(app, |v| *v = View { server: "error", error: e, ..Default::default() });
        }
    }
}

fn stop(app: &AppHandle) {
    let core = app.state::<Core>();
    let mut running = core.running.lock().unwrap();
    if let Some((rt, _)) = running.take() {
        rt.shutdown_timeout(Duration::from_millis(500));
        log("server stopped");
    }
    publish(app, |v| *v = View { server: "stopped", ..Default::default() });
}

/// The router hands this PC a new address now and then. Without this the QR code and the certificate
/// would silently point at the old one.
fn watch_address(app: AppHandle) {
    std::thread::spawn(move || loop {
        std::thread::sleep(Duration::from_secs(10));
        let Some(now) = server::lan_ip() else { continue };
        let old = app.state::<Core>().running.lock().unwrap().as_ref().map(|r| r.1);
        // a VPN or a cable moves the default route while the phone's address still works: leave it be
        if old.is_some_and(|old| old != now && (old.is_loopback() || !server::still_ours(old))) {
            log(&format!("this PC's address changed to {now}"));
            stop(&app);
            start(&app);
        }
    });
}

#[tauri::command]
fn state(core: tauri::State<Core>) -> View {
    core.view.lock().unwrap().clone()
}

// On threads of their own: starting and stopping block, and a tokio runtime (the server's) must not be
// taken down from inside another one, which is where Tauri runs its commands.
#[tauri::command]
fn start_server(app: AppHandle) {
    std::thread::spawn(move || start(&app));
}

#[tauri::command]
fn stop_server(app: AppHandle) {
    std::thread::spawn(move || stop(&app));
}

fn main() {
    let Ok(_only_one) = TcpListener::bind(("127.0.0.1", SINGLETON_PORT)) else {
        already_running();
        return;
    };
    tauri::Builder::default()
        .manage(Core::default())
        .invoke_handler(tauri::generate_handler![state, start_server, stop_server])
        .setup(|app| {
            let handle = app.handle().clone();
            publish(&handle, |v| v.server = "starting");
            std::thread::spawn(move || {
                start(&handle);
                watch_address(handle);
            });
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("Focal could not start");
}

fn already_running() {
    #[link(name = "user32")]
    extern "system" {
        fn MessageBoxW(hwnd: *mut (), text: *const u16, title: *const u16, kind: u32) -> i32;
    }
    let wide = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<u16>>();
    let text = wide("Focal is already running (this version or an older one).\n\nClose that one first. No window? End Focal.exe or pythonw.exe in Task Manager.");
    let title = wide("Focal");
    // information icon, topmost
    unsafe { MessageBoxW(std::ptr::null_mut(), text.as_ptr(), title.as_ptr(), 0x40 | 0x4_0000) };
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_are_random_and_url_safe() {
        let (a, b) = (new_key(), new_key());
        assert_ne!(a, b);
        assert!(a.len() == 11 && a.chars().all(|c| c.is_ascii_alphanumeric() || "-_".contains(c)));
    }

    #[test]
    fn certificate_is_reissued_only_when_the_address_changes() {
        let dir = std::env::temp_dir().join(format!("focal-cert-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let leaf = |ip: [u8; 4]| {
            certs::prepare(&dir, Ipv4Addr::from(ip)).unwrap_or_else(|e| panic!("{e}"));
            fs::read(dir.join("leaf.pem")).unwrap()
        };
        let a = leaf([192, 168, 1, 5]);
        assert_eq!(a, leaf([192, 168, 1, 5]));
        assert_ne!(a, leaf([192, 168, 1, 6]));
        let _ = fs::remove_dir_all(&dir);
    }
}

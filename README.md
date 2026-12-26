<div align="center">

<img src="rust/icons/icon.png" width="96" height="96" alt="">

# Focal

**Your iPhone as a wireless webcam for your Windows PC, over Wi‑Fi.**

The phone just opens a page in Safari: no phone app, no cable, no account.

[Download](https://github.com/Erik1028/focal/releases/latest) · [Website](https://erik1028.github.io/focal/)

</div>

---

## Why

Your phone has a far better camera than most webcams. Focal streams it to your PC over your home network
and shows the live picture in a window you can share in a call, or pass on to other apps through OBS.

- **Nothing to install on the phone.** It opens a web page and streams with WebRTC.
- **One small file on the PC.** `Focal.exe` is about 9 MB and needs no installation. It is written in Rust and
  uses the browser engine Windows already has (WebView2).
- **Runs on your own network.** No account, no cloud, no telemetry.

## Quick start

1. Download **`Focal.exe`** from the [latest release](https://github.com/Erik1028/focal/releases/latest) and run it.
   If Windows shows *"Windows protected your PC"*: **More info → Run anyway** (it isn't signed).
2. When Windows Firewall asks, allow it on **Private networks**.
3. **First time only: trust the certificate on the iPhone.** Safari gives a page the camera only over a trusted
   HTTPS connection, and on your own network that means a certificate your PC makes for itself.
   - In Safari, open the **Install certificate** address from Focal's window (like `http://192.168.x.x:8080/`) and
     download the profile.
   - *Settings → Profile Downloaded → Install.*
   - *Settings → General → About → Certificate Trust Settings*: turn on **PhoneCam Local CA**.
4. **Scan the QR code** in Focal's window with the iPhone camera, press **Start** and allow the camera.

Phone and PC must be on the same network.

**Coming from Focal 2.1 or older?** Close it first. The single-file edition's certificate is taken over, so the phone
needs nothing new. With the portable folder, put the new `Focal.exe` in place of the old one in that folder and start
it there once; or simply repeat step 3.

## Use it in Discord, Zoom or Teams

- **Share the window.** Pick Focal's window as the screen share. The QR code, which holds the pairing
  key, is hidden while a phone is connected.
- **As a webcam, through [OBS Studio](https://obsproject.com/).** Add a *Browser* source with the address
  `http://127.0.0.1:8080/viewer` (1280 × 720), press **Start Virtual Camera**, then pick **OBS Virtual Camera** in
  your call.

**Want a virtual camera without OBS?** Focal 3.0 doesn't have that yet.
[Focal 2.1](https://github.com/Erik1028/focal/releases/tag/v2.1) does (through Unity Capture) and stays available.
Run only one of the two at a time.

Focal sends **video only**: keep using your usual microphone.

## On the phone

- **Lenses and zoom:** 0.5× / 1× / 2× / Front, a zoom slider or pinch. Zooming switches to the right lens.
- **Quality:** 480p to 1080p, 24 / 30 / 60 fps, 2 to 40 Mbps or Auto, and *Optimize for Discord* in one tap.
- **Picture:** brightness, contrast, saturation, warmth, 180° rotate, mirror, framing grid and level.
- **On a stand:** lock the controls against stray taps, or black out the screen to save battery.
- It reconnects by itself when you come back from another app.

## How it works

```
iPhone, Safari (camera + WebRTC)
      │  your own network
      ▼
Focal.exe (Rust) ── passes the WebRTC handshake on; the video goes straight from the phone to each viewer
      ├─►  Focal's window (WebView2)
      └─►  http://127.0.0.1:8080/viewer  →  OBS  →  Discord / Zoom / Teams
```

| Path | What it is |
|---|---|
| `rust/src/main.rs` | The window and the app's state |
| `rust/src/server.rs` | HTTPS `:8443` (camera page) and HTTP `:8080` (certificate, viewer page) |
| `rust/src/relay.rs` | Pairs the phone with its viewers (WebRTC signaling) |
| `rust/src/certs.rs` | The local certificate authority and the server's certificate |
| `rust/ui/` | What the window shows |
| `web/` | The phone's camera page and the viewer page, compiled into the exe |

The Python version is in the [`v2.1`](https://github.com/Erik1028/focal/tree/v2.1) tag.

### Build it yourself

With [Rust](https://rustup.rs/) on Windows 10 or 11:

```powershell
cd rust
cargo test --release
cargo build --release   # target\release\focal.exe
```

[GitHub Actions](.github/workflows/windows.yml) builds every version too, and tries it end to end with the real phone
page before it can be released.

## Troubleshooting

| Problem | Fix |
|---|---|
| The phone can't open the page | Check that both are on the same network, and that Windows has your Wi‑Fi as a **Private** network (*Settings → Network & internet → Wi‑Fi → your network*). Then look for Focal under *Allow an app through Windows Firewall* and tick **Private**; [`allow_firewall.ps1`](allow_firewall.ps1) opens the two ports instead. |
| Safari won't turn the camera on | The *Certificate Trust Settings* switch (step 3) is still off. |
| "Port already in use" | Another program uses port 8443 or 8080. Close it, then press **Start**. |
| "Focal is already running" | Another Focal is still open; close that one first. No window? End `Focal.exe` or `pythonw.exe` (Focal 2.1) in Task Manager. |
| The phone says "access denied" | It was opened without the key: scan the QR code in Focal's window. |
| Nothing opens on Windows 10 | Install Microsoft's [WebView2 Runtime](https://developer.microsoft.com/microsoft-edge/webview2/). |

Focal keeps its certificate and a small log in `%LOCALAPPDATA%\Focal`.

## Security

- The certificate authority is made on your PC. Its private key never leaves it, and is never in this repository.
- The QR code carries a random key: without it, nobody on your network can take over the camera or watch it, and
  connections from other websites are refused.
- Want a new key? Focal keeps the one it had in 2.1. Close Focal, run
  `reg delete HKCU\Software\PhoneCam\PhoneCam /v relay_key /f`, start it again and scan the new QR code.
- The phone asks a public STUN server (Google's) for its network address, like any WebRTC app. The picture never goes
  there.

## License

[MIT](LICENSE)

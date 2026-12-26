"use strict";
const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;
const win = window.__TAURI__.window.getCurrentWindow();
const $ = (id) => document.getElementById(id);

let view = { server: "starting", phone: false };   // what the Rust side last told us
let lostAt = -Infinity;                            // when the phone dropped off
let minimised = false;
const HOLD_MS = 4000;                              // keep the last picture this long after a drop

// ---- drawing ------------------------------------------------------------------------------------

const EMPTY = {
  starting: ["Starting…", "", ""],
  stopped: ["Server stopped", "Press Start to bring Focal back.", ""],
  busy: ["Port already in use", "Another program is using port 8443 or 8080.", "Close it, then press Start."],
  running: ["Scan with your iPhone", "Point the iPhone's Camera app at the code.",
            "First time in Safari? Step 1 on the left installs the certificate."],
  offline: ["No network", "Connect this PC to the same Wi-Fi as the iPhone.", "The code appears here by itself."],
};
const LINE = { starting: "Starting the server…", stopped: "Server stopped", busy: "Port 8443 or 8080 is in use",
               error: "The server could not start" };

function dot(id, kind) { $(id).className = "dot " + kind; }
function value(id, text, kind = "") { $(id).textContent = text; $(id).className = kind; }
// on screen without the key: this window gets screen-shared
function shown(url) { return url ? url.split(/[?#]/)[0] : "—"; }

function draw() {
  const up = view.server === "running", live = up && view.phone, offline = up && !view.cam_url;
  dot("dot-server", { running: "ok", starting: "warn", busy: "bad", error: "bad" }[view.server] || "");
  value("val-server", up ? view.ip || "no network" : { starting: "starting…", stopped: "stopped", busy: "port in use", error: "error" }[view.server],
        view.server === "busy" || view.server === "error" ? "bad" : "");
  dot("dot-phone", live ? "ok" : up ? "warn" : "");
  value("val-phone", live ? "connected" : up ? "waiting…" : "—", live ? "ok" : "");

  for (const [n, name, url] of [[1, "cert", view.cert_url], [2, "cam", view.cam_url]]) {
    $("url-" + name).textContent = shown(url);
    $("copy-" + name).disabled = !url;
    $("num-" + name).textContent = live ? "✓" : n;
    $("num-" + name).classList.toggle("done", live);
  }

  $("line").textContent = live ? "Live" : offline ? "Waiting for a network" : up ? "Waiting for the iPhone" : LINE[view.server];
  $("btn-start").hidden = !["stopped", "busy", "error"].includes(view.server);
  $("btn-stop").hidden = !up;

  dot("dot-chip", live ? "ok" : up || view.server === "starting" ? "warn" : view.server === "stopped" ? "" : "bad");
  $("chip-text").textContent = live ? "LIVE" : offline ? "NO NETWORK" : up ? "WAITING FOR THE IPHONE"
    : { starting: "STARTING", stopped: "SERVER STOPPED", busy: "PORT IN USE", error: "ERROR" }[view.server];

  const holding = up && !live && performance.now() - lostAt < HOLD_MS;
  $("empty").hidden = live || holding;
  const [title, sub, faint] = view.server === "error" ? ["The server could not start", view.error, ""] : EMPTY[offline ? "offline" : view.server];
  $("empty-title").textContent = title;
  $("empty-sub").textContent = sub;
  $("empty-faint").textContent = faint;
  $("qr").hidden = !(up && view.qr);
  if ($("qr").dataset.for !== view.cam_url) {
    $("qr").innerHTML = view.qr || "";
    $("qr").dataset.for = view.cam_url;
  }
}

function update(next) {
  if (view.phone && !next.phone && next.server === "running") {
    lostAt = performance.now();
    setTimeout(draw, HOLD_MS + 50);
  }
  const wasUp = view.server === "running";
  view = next;
  draw();
  if (!wasUp && view.server === "running") viewer.connect();
}

// ---- the preview: a WebRTC viewer of our own relay ------------------------------------------------

const viewer = {
  ws: null, pc: null, retry: 0, heal: 0,

  note(text) { $("note").textContent = text; $("note").hidden = !text; },

  wanted() { return view.server === "running" && !minimised; },

  connect() {
    clearTimeout(this.retry);
    if (!this.wanted() || (this.ws && this.ws.readyState <= 1)) return;
    const ws = this.ws = new WebSocket("ws://127.0.0.1:8080/relay");
    ws.onopen = () => ws.send(JSON.stringify({ type: "hello", role: "viewer" }));
    ws.onmessage = (e) => { if (ws === this.ws) this.message(JSON.parse(e.data)).catch(console.error); };
    ws.onclose = () => {
      if (ws !== this.ws) return;
      this.ws = null;
      this.retry = setTimeout(() => this.connect(), 1000);
    };
  },

  close() {
    clearTimeout(this.retry);
    const ws = this.ws;
    this.ws = null;
    if (ws) ws.close();
    this.drop();
  },

  drop() {
    clearTimeout(this.heal);
    if (this.pc) this.pc.close();
    this.pc = null;
  },

  send(m) { if (this.ws && this.ws.readyState === 1) this.ws.send(JSON.stringify(m)); },

  async message(m) {
    if (m.type === "offer") {
      this.drop();
      const pc = this.pc = new RTCPeerConnection({ iceServers: [{ urls: "stun:stun.l.google.com:19302" }] });
      pc.onicecandidate = (e) => { if (e.candidate && pc === this.pc) this.send({ type: "ice", candidate: e.candidate }); };
      pc.ontrack = (e) => {
        if (e.receiver.jitterBufferTarget !== undefined) e.receiver.jitterBufferTarget = 0;   // lowest delay
        $("video").srcObject = e.streams[0] || new MediaStream([e.track]);
      };
      pc.onconnectionstatechange = () => { if (pc === this.pc) this.health(pc.connectionState); };
      await pc.setRemoteDescription({ type: "offer", sdp: m.sdp });
      await pc.setLocalDescription(await pc.createAnswer());
      if (pc === this.pc) this.send({ type: "answer", sdp: pc.localDescription.sdp });
    } else if (m.type === "ice" && m.candidate && this.pc) {
      try { await this.pc.addIceCandidate(m.candidate); } catch { /* a candidate we can't use */ }
    } else if (m.type === "peer-gone") {
      this.drop();                       // the <video> keeps its last picture until the QR comes back
      this.note(view.phone ? "" : "Reconnecting…");
      setTimeout(() => this.note(""), HOLD_MS);
    }
  },

  health(state) {
    clearTimeout(this.heal);
    if (state === "connected") this.note("");
    if (state !== "failed" && state !== "disconnected") return;
    this.note("Reconnecting…");
    // the phone only makes a new offer for a viewer that joins, so join again
    this.heal = setTimeout(() => { this.close(); this.connect(); }, state === "failed" ? 0 : 4000);
  },
};

// Minimised = nobody is looking, so stop asking the phone for a video stream. Merely being covered by
// another window does NOT count: the window may be screen-shared from behind.
// (WebView2 is not told about minimising, so document.hidden stays false; ask the window itself.)
win.onResized(async () => {
  const now = await win.isMinimized();
  if (now === minimised) return;
  minimised = now;
  if (minimised) viewer.close(); else viewer.connect();
});

// ---- buttons ----------------------------------------------------------------------------------------

function copy(button, url) {
  button.onclick = async () => {
    await navigator.clipboard.writeText(view[url]);
    button.textContent = "Copied ✓";
    button.classList.add("done");
    setTimeout(() => { button.textContent = "Copy"; button.classList.remove("done"); }, 1400);
  };
}
copy($("copy-cert"), "cert_url");
copy($("copy-cam"), "cam_url");
$("btn-start").onclick = () => { update({ server: "starting", phone: false }); invoke("start_server"); };
$("btn-stop").onclick = () => invoke("stop_server");
$("win-min").onclick = () => win.minimize();
$("win-max").onclick = () => win.toggleMaximize();
$("win-close").onclick = () => win.close();

async function fullscreen(on) { await win.setFullscreen(on ?? !(await win.isFullscreen())); }
$("btn-full").onclick = () => fullscreen();
document.addEventListener("keydown", (e) => {
  if (e.key === "F11") { e.preventDefault(); fullscreen(); }
  else if (e.key === "Escape") fullscreen(false);
  else if (e.key === "F5" || (e.ctrlKey && ["r", "p", "f"].includes(e.key.toLowerCase()))) e.preventDefault();
});
document.addEventListener("contextmenu", (e) => e.preventDefault());

draw();
listen("state", (e) => update(e.payload)).then(() => invoke("state")).then(update);

"""Focal end to end: the real exe, the real phone page (in Edge, with a demo picture as its camera), and a look
inside Focal's window. Also takes the website's pictures.

    python e2e.py path/to/Focal.exe pictures-folder

Needs aiohttp, cryptography and qrcode. Nothing of yours is touched: the exe gets a data folder and a pairing key of its own.
"""
import asyncio, base64, ctypes, datetime, json, os, socket, ssl, subprocess, sys, tempfile, time
from ctypes import wintypes
import aiohttp, qrcode
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa

sys.stdout.reconfigure(encoding="utf-8")
EXE, OUT = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = tempfile.mkdtemp(prefix="focal-e2e-")
KEY = "demo"
u32 = ctypes.windll.user32
fails = []


def check(name, ok, extra=""):
    print(("ok    " if ok else "FAIL  ") + name + (f"   {extra}" if extra != "" else ""), flush=True)
    if not ok: fails.append(name)


async def hung_up(ws, wait, send=None):
    """Did Focal end this connection? Depending on timing that shows as a close message, or as an error while
    aiohttp answers one last ping on a line that is already closed."""
    try:
        if send: await ws.send_str(send)
        return (await ws.receive(timeout=wait)).type in (aiohttp.WSMsgType.CLOSE, aiohttp.WSMsgType.CLOSING, aiohttp.WSMsgType.CLOSED, aiohttp.WSMsgType.ERROR)
    except ConnectionError: return True      # aiohttp.ClientConnectionResetError is one too
    except asyncio.TimeoutError: return False


def lan_ip():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.connect(("8.8.8.8", 80))
        return s.getsockname()[0]


def old_install():
    """What Focal 2.1's single-file edition leaves behind: its CA (RSA, PKCS#1), which the phone trusts already."""
    d = os.path.join(DATA, "Focal", "app", "server"); os.makedirs(d)
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "PhoneCam Local CA")])
    now = datetime.datetime.now(datetime.timezone.utc)
    ca = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
          .serial_number(x509.random_serial_number()).not_valid_before(now - datetime.timedelta(days=1))
          .not_valid_after(now + datetime.timedelta(days=3650))
          .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
          .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), critical=False)
          .sign(key, hashes.SHA256()))
    open(os.path.join(d, "ca.pem"), "wb").write(ca.public_bytes(serialization.Encoding.PEM))
    open(os.path.join(d, "ca.key"), "wb").write(key.private_bytes(
        serialization.Encoding.PEM, serialization.PrivateFormat.TraditionalOpenSSL, serialization.NoEncryption()))
    return os.path.join(d, "ca.pem")


class Page:
    """One browser tab, over the DevTools protocol."""
    def __init__(self, ws): self.ws, self.n = ws, 0

    @classmethod
    async def attach(cls, http, port, wait=30):
        end = time.monotonic() + wait
        while True:
            try:
                tabs = [t for t in await (await http.get(f"http://127.0.0.1:{port}/json")).json() if t["type"] == "page"]
                if tabs: return cls(await http.ws_connect(tabs[0]["webSocketDebuggerUrl"], max_msg_size=0))
            except aiohttp.ClientError: pass
            if time.monotonic() > end:
                r = subprocess.run(["powershell", "-NoProfile", "-Command", "Get-CimInstance Win32_Process | ? Name -match 'webview2|focal' | % { $_.Name + '  ' + $_.CommandLine }"], capture_output=True, text=True)
                print(r.stdout[:3000])
                raise SystemExit(f"FAIL  no page on DevTools port {port}")
            await asyncio.sleep(.2)

    @classmethod
    async def new(cls, http, port):
        t = await (await http.put(f"http://127.0.0.1:{port}/json/new?about:blank")).json()
        return cls(await http.ws_connect(t["webSocketDebuggerUrl"], max_msg_size=0))

    async def call(self, method, **p):
        self.n += 1; me = self.n
        await self.ws.send_json({"id": me, "method": method, "params": p})
        while True:
            d = json.loads((await self.ws.receive()).data)
            if d.get("id") == me: return d.get("result", d)

    async def js(self, e):
        r = await self.call("Runtime.evaluate", expression=e, awaitPromise=True, returnByValue=True, userGesture=True)
        if "exceptionDetails" in r:
            self.error = r["exceptionDetails"].get("exception", {}).get("description", "?")
            return None
        return r["result"].get("value")

    async def until(self, e, s=10):
        t = time.monotonic()
        while time.monotonic() - t < s:
            if await self.js(e): return round(time.monotonic() - t, 1)
            await asyncio.sleep(.05)
        return None

    async def size(self, w, h, scale=1, mobile=False):
        await self.call("Emulation.setDeviceMetricsOverride", width=w, height=h, deviceScaleFactor=scale, mobile=mobile)

    async def shot(self, name):
        r = await self.call("Page.captureScreenshot", format="png")
        open(os.path.join(OUT, name), "wb").write(base64.b64decode(r["data"]))


def qr_svg(text):
    """The app's own code holds the real address of the PC that takes the pictures; this one is for the demo address."""
    q = qrcode.QRCode(border=0); q.add_data(text); m = q.get_matrix()
    dots = "".join(f"M{x} {y}h1v1h-1z" for y, row in enumerate(m) for x, on in enumerate(row) if on)
    return f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {len(m)} {len(m)}"><path fill="#0d0f15" d="{dots}"/></svg>'


def window_of(pid):
    out = []
    @ctypes.WINFUNCTYPE(ctypes.c_bool, wintypes.HWND, wintypes.LPARAM)
    def each(h, _):
        p = wintypes.DWORD(); u32.GetWindowThreadProcessId(h, ctypes.byref(p))
        if p.value == pid and u32.IsWindowVisible(h) and u32.GetWindowTextLengthW(h): out.append(h)
        return True
    u32.EnumWindows(each, 0)
    return out[0]


FRAMES = """new Promise(done => { let n = 0; const v = document.querySelector('video');
  const f = () => { n++; v.requestVideoFrameCallback(f) }; v.requestVideoFrameCallback(f); setTimeout(() => done(n / 2), 2000) })"""
PLAYS = "(v => v.videoWidth > 0 && v.currentTime > 0.2)(document.querySelector('video'))"

# An iPhone's cameras, all showing the demo picture, with the grain a real camera has.
CAMERA = """(() => {
  const img = new Image(); img.src = 'data:image/jpeg;base64,%s';
  const labels = ['Back Camera', 'Back Ultra Wide Camera', 'Back Telephoto Camera', 'Front Camera'];
  navigator.mediaDevices.enumerateDevices = async () => labels.map((label, i) => ({ kind: 'videoinput', label, deviceId: 'cam' + i, groupId: '' }));
  navigator.mediaDevices.getUserMedia = async () => {
    const c = document.createElement('canvas'); c.width = 1280; c.height = 720;
    const g = c.getContext('2d'); let n = 0;
    const grain = [0, 1, 2, 3].map(() => {
      const x = document.createElement('canvas'); x.width = 1280; x.height = 720;
      const d = new ImageData(1280, 720);
      for (let i = 0; i < d.data.length; i += 4) { d.data[i] = d.data[i + 1] = d.data[i + 2] = Math.random() * 255; d.data[i + 3] = 10 }
      x.getContext('2d').putImageData(d, 0, 0); return x;
    });
    const draw = () => { g.drawImage(img, 0, 0, 1280, 720); g.drawImage(grain[n++ %% 4], 0, 0) };
    await img.decode(); draw(); setInterval(draw, 33);
    const stream = c.captureStream(30), track = stream.getVideoTracks()[0], real = track.getSettings.bind(track);
    track.getSettings = () => ({ ...real(), deviceId: 'cam0', facingMode: 'environment' });
    return stream;
  };
})()"""


async def main():
    os.makedirs(OUT, exist_ok=True)
    ip, old_ca = lan_ip(), old_install()
    env = dict(os.environ, LOCALAPPDATA=DATA, PHONECAM_KEY=KEY, WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS="--remote-debugging-port=9333")
    t0 = time.monotonic(); focal = subprocess.Popen([EXE], env=env)
    edge = None
    try:
        async with aiohttp.ClientSession() as http:
            win = await Page.attach(http, 9333)
            up = await win.until(f"document.getElementById('val-server').textContent === '{ip}'", 30)
            check("starts and shows this PC's address", up is not None, f"{time.monotonic() - t0:.1f} s after launch")
            check("QR code on screen, the key is not", await win.js("!!document.querySelector('#qr svg') && !document.getElementById('qr').hidden")
                  and f"k={KEY}" not in await win.js("document.body.innerText"))

            # ---- certificate and key
            ca = ssl.create_default_context(cafile=old_ca)
            r = await http.get(f"https://{ip}:8443/health", ssl=ca)
            check("a phone set up with Focal 2.1 trusts it without a new certificate", r.status == 200)
            async def get(u): return await (await http.get(u, ssl=ca)).text()
            check("camera page served", "getUserMedia" in await get(f"https://{ip}:8443/"))
            leaks = [u for u in (f"https://{ip}:8443/", f"https://{ip}:8443/manifest.webmanifest") if f"k={KEY}" in await get(u)]
            leaks += [u for u in (f"http://{ip}:8080/", f"http://{ip}:8080/?k={KEY}") if KEY in await get(u)]   # plain HTTP: never
            check("the key is not handed to strangers", not leaks, leaks or "")
            async def hello(url, headers=None, **msg):
                ws = await http.ws_connect(url, ssl=ca if url.startswith("wss") else True, headers=headers)
                await ws.send_json({"type": "hello", **msg})
                return ws, json.loads((await ws.receive(timeout=5)).data)["type"]
            check("wrong key refused", (await hello(f"wss://{ip}:8443/relay", role="sender", key="wrong"))[1] == "denied")
            check("viewer from the network refused without the key", (await hello(f"ws://{ip}:8080/relay", role="viewer"))[1] == "denied")
            try:
                await http.ws_connect("ws://127.0.0.1:8080/relay", origin="https://evil.example"); check("other websites refused", False)
            except aiohttp.WSServerHandshakeError as e: check("other websites refused", e.status == 403)
            rebound = {"Host": "evil.example:8080", "Origin": "http://evil.example"}
            check("...also one whose name points at this PC", (await hello("ws://127.0.0.1:8080/relay", rebound, role="viewer"))[1] == "denied")
            silent = await http.ws_connect(f"ws://{ip}:8080/relay")
            fat = await http.ws_connect(f"ws://{ip}:8080/relay")
            check("oversized message ends the connection", await hung_up(fat, 5, "x" * 300_000))

            await win.size(1320, 780, 1.5); await asyncio.sleep(.5)
            demo = "view.ip='192.168.1.20'; view.cam_url='https://192.168.1.20:8443/?k=demo'; view.cert_url='http://192.168.1.20:8080/#k=demo'; view.qr=" + json.dumps(qr_svg("https://192.168.1.20:8443/?k=demo")) + ";"
            await win.js(demo + "draw()"); await asyncio.sleep(.3)
            await win.shot("pc-pairing.png")

            # ---- the phone
            edge = subprocess.Popen([next(p for p in (os.path.join(os.environ[v], r"Microsoft\Edge\Application\msedge.exe")
                                     for v in ("ProgramFiles(x86)", "ProgramFiles")) if os.path.exists(p)),
                                     "--headless=new", "--remote-debugging-port=9334", f"--user-data-dir={DATA}\\edge", "--no-first-run",
                                     "--ignore-certificate-errors", "--autoplay-policy=no-user-gesture-required",
                                     "--disable-features=WebRtcHideLocalIpsWithMdns,CalculateNativeWinOcclusion",
                                     "--disable-background-timer-throttling", "--disable-renderer-backgrounding", "about:blank"])
            phone = await Page.attach(http, 9334)
            await phone.size(844, 390, 2, mobile=True)
            await phone.call("Page.enable")
            await phone.call("Page.addScriptToEvaluateOnNewDocument", source=CAMERA % base64.b64encode(open(os.path.join(HERE, "demo.jpg"), "rb").read()).decode())
            await phone.call("Page.navigate", url=f"https://{ip}:8443/?k={KEY}")
            await phone.until("document.readyState === 'complete' && !!document.getElementById('toggle')", 15)
            await phone.js("document.getElementById('toggle').click()")
            t = await win.until(PLAYS, 30)
            check("live picture in Focal's window", t is not None, f"{t} s, {await win.js('video.videoWidth + `x` + video.videoHeight')}")
            if t is None: print("info  phone says: " + str(await phone.js("document.body.innerText"))[:600])
            check("LIVE shown, QR code gone", await win.js("document.getElementById('chip-text').textContent === 'LIVE' && document.getElementById('empty').hidden"))
            fps = await win.js(FRAMES); check("frames keep coming", (fps or 0) > 10, f"{fps} fps")

            cert = await Page.new(http, 9334)
            await cert.call("Page.navigate", url=f"http://{ip}:8080/")
            t = await cert.until("document.getElementById('st').className === 'status ok'", 10)
            check("certificate page typed in by hand: points to the QR code, offers no dead button", t is not None and await cert.js(
                "document.getElementById('go').offsetParent === null && document.getElementById('hint').textContent.includes('QR code')"))
            await cert.call("Page.navigate", url="about:blank"); await cert.call("Page.navigate", url=f"http://{ip}:8080/#k={KEY}")
            t = await cert.until(f"document.getElementById('go') && document.getElementById('go').className === 'btn go ready' && document.getElementById('go').href === 'https://{ip}:8443/?k={KEY}'", 10)
            check("certificate page from the copied link: opens the camera with the key", t is not None)
            await cert.call("Page.close")

            obs = await Page.new(http, 9334)
            await obs.call("Page.navigate", url="http://127.0.0.1:8080/viewer")
            t = await obs.until(PLAYS, 20); check("OBS browser source page plays too", t is not None, f"{t} s")
            await obs.call("Page.close")

            await win.size(1320, 780, 1.5); await asyncio.sleep(6)          # let the picture sharpen up
            await phone.until("['hint', 'log'].every(id => { const e = document.getElementById(id); return e.hidden || getComputedStyle(e).opacity === '0' })", 8)
            await win.js(demo + "draw()"); await asyncio.sleep(.3)
            await win.shot("pc-window.png"); await phone.shot("phone-live.png")
            await phone.js("document.getElementById('moreBtn').click()"); await asyncio.sleep(1.2); await phone.shot("phone-settings.png")
            await phone.js("document.getElementById('sheetClose').click()")
            await win.call("Emulation.clearDeviceMetricsOverride")

            check("a connection that never says hello is dropped", await hung_up(silent, 12))

            # ---- window
            h = window_of(focal.pid)
            u32.ShowWindow(h, 6); await asyncio.sleep(1.5)
            check("minimised: stops asking for video", await win.js("!viewer.pc && !viewer.ws"))
            u32.ShowWindow(h, 9); t = await win.until("viewer.pc && viewer.pc.connectionState === 'connected' && " + PLAYS, 15)
            check("restored: the picture is back", t is not None, f"{t} s")

            await win.js("document.getElementById('btn-stop').click()")
            t = await win.until("document.getElementById('chip-text').textContent === 'SERVER STOPPED'"); check("Stop", t is not None, f"{t} s")
            await win.js("document.getElementById('btn-start').click()")
            t = await win.until("view.phone && " + PLAYS, 30); check("Start: the phone comes back by itself", t is not None, f"{t} s")
            await win.call("Runtime.evaluate", expression="document.getElementById('win-close').click()")
            try: focal.wait(8); check("closes cleanly", True)
            except subprocess.TimeoutExpired: check("closes cleanly", False)
    finally:
        for p in (focal, edge):
            if p and p.poll() is None: subprocess.run(["taskkill", "/F", "/T", "/PID", str(p.pid)], capture_output=True)
        log = os.path.join(DATA, "Focal", "focal.log")
        if os.path.exists(log): print("---- focal.log\n" + open(log, encoding="utf-8").read())


asyncio.run(asyncio.wait_for(main(), 240))
print("ALL OK" if not fails else f"FAILED: {fails}")
sys.exit(bool(fails))

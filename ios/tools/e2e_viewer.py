"""End-to-end check for the iPhone app, run in CI next to the real Focal server (server/server.py).

Joins the relay as a viewer — exactly like the PC preview / virtual-camera bridge — lets the app
(running in the iOS Simulator with -focalTest) stream to it, and asserts that real, decoded video
arrives: frame rate, size and the negotiated codec. Prints FIRST_FRAME as soon as video flows (the
workflow waits for it to take a screenshot of the app in its LIVE state).
"""
import asyncio
import json
import sys
import time

import aiohttp
from aiortc import RTCConfiguration, RTCPeerConnection, RTCSessionDescription
from aiortc.sdp import candidate_from_sdp

RELAY = "http://127.0.0.1:8080/relay"


def negotiated_codec(sdp):
    order, names = [], {}
    for line in sdp.splitlines():
        if line.startswith("m=video"):
            order = line.split()[3:]
        elif line.startswith("a=rtpmap:"):
            pt, rest = line[len("a=rtpmap:"):].split(" ", 1)
            names[pt] = rest.split("/")[0]
    return names.get(order[0]) if order else None


async def run(timeout=120.0, collect=10.0):
    first = asyncio.Event()
    st = {"frames": 0, "w": 0, "h": 0, "t0": None, "codec": None, "meta": 0}
    pc = None

    async def consume(track):
        while True:
            try:
                f = await track.recv()
            except Exception:
                return
            if st["t0"] is None:
                st["t0"] = time.monotonic()
                print("FIRST_FRAME", f.width, f.height, flush=True)
                first.set()
            st["frames"] += 1
            st["w"], st["h"] = f.width, f.height

    async with aiohttp.ClientSession() as session:
        async with session.ws_connect(RELAY, heartbeat=20) as ws:
            await ws.send_json({"type": "hello", "role": "viewer"})
            print("viewer joined the relay", flush=True)

            async def reader():
                nonlocal pc
                async for msg in ws:
                    if msg.type != aiohttp.WSMsgType.TEXT:
                        continue
                    d = json.loads(msg.data)
                    t = d.get("type")
                    if t == "offer":
                        print("offer from the phone", flush=True)
                        if pc is not None:
                            await pc.close()
                        pc = RTCPeerConnection(RTCConfiguration(iceServers=[]))

                        @pc.on("track")
                        def on_track(track):
                            if track.kind == "video":
                                asyncio.ensure_future(consume(track))

                        await pc.setRemoteDescription(RTCSessionDescription(sdp=d["sdp"], type="offer"))
                        await pc.setLocalDescription(await pc.createAnswer())
                        st["codec"] = negotiated_codec(pc.localDescription.sdp)
                        print("answer sent, codec:", st["codec"], flush=True)
                        await ws.send_json({"type": "answer", "sdp": pc.localDescription.sdp})
                    elif t == "ice" and pc is not None:
                        c = d.get("candidate") or {}
                        s = c.get("candidate")
                        if s:
                            try:
                                cand = candidate_from_sdp(s.split(":", 1)[1] if s.startswith("candidate:") else s)
                                cand.sdpMid = c.get("sdpMid")
                                cand.sdpMLineIndex = c.get("sdpMLineIndex")
                                await pc.addIceCandidate(cand)
                            except Exception as e:
                                print("ice skipped:", e, flush=True)
                    elif t == "peer-gone":
                        print("the phone left", flush=True)

            task = asyncio.ensure_future(reader())
            try:
                await asyncio.wait_for(first.wait(), timeout)
            except asyncio.TimeoutError:
                print(f"FAIL: no video within {timeout:.0f} s", flush=True)
                task.cancel()
                return 1
            await asyncio.sleep(collect)
            dur = max(0.001, time.monotonic() - st["t0"])
            fps = st["frames"] / dur
            print(f"RESULT frames={st['frames']} fps={fps:.1f} size={st['w']}x{st['h']} codec={st['codec']}",
                  flush=True)
            task.cancel()
            if pc is not None:
                await pc.close()
            ok = fps >= 12 and st["w"] >= 640 and st["h"] >= 360
            print("PASS" if ok else "FAIL", flush=True)
            return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(asyncio.run(run()))

"""End-to-end check for the iPhone app, run in CI next to the real Focal server (server/server.py).

Joins the relay as a viewer — exactly like the PC preview / virtual-camera bridge — lets the app
(running in the iOS Simulator with -focalTest) stream to it, and asserts that real, decoded video
arrives. It installs the server's high-REMB estimator, so it ramps up the way the real bridge does. Prints FIRST_FRAME as soon as video
flows (the workflow waits for it to take a screenshot of the app in its LIVE state).

Pass = H.264 video at a usable frame rate, and exactly ONE offer (the app did not drop and re-open its
connection mid-stream). Resolution is reported, not enforced: the simulator encodes in software on a
shared CI machine, so it is no measure of the phone's hardware encoder.
"""
import asyncio
import collections
import json
import os
import sys
import time

import aiohttp
import aiortc.rtcrtpreceiver as _aiortc_recv
from aiortc import RTCConfiguration, RTCPeerConnection, RTCSessionDescription
from aiortc.rate import RemoteBitrateEstimator as _RealBitrateEstimator
from aiortc.sdp import candidate_from_sdp


# The same high-REMB estimator server.py installs for its own vcam bridge, so this viewer lets the
# phone ramp up the way the real PC side does. (server.py's other patch, a 16 MB UDP receive buffer,
# is NOT copied: macOS caps socket buffers at 6 MB on CI and then refuses to bind the interface.)
class _HighRembEstimator(_RealBitrateEstimator):
    def add(self, *args, **kwargs):
        result = super().add(*args, **kwargs)
        if result is not None:
            _, ssrcs = result
            return (40_000_000, ssrcs)
        return result


_aiortc_recv.RemoteBitrateEstimator = _HighRembEstimator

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


async def run(timeout=120.0, collect=12.0):
    first = asyncio.Event()
    sizes = collections.Counter()
    st = {"frames": 0, "t0": None, "codec": None, "offers": 0, "left": 0}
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
            sizes[(f.width, f.height)] += 1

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
                        st["offers"] += 1
                        print("offer from the phone #%d" % st["offers"], flush=True)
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
                        st["left"] += 1
                        print("the phone left", flush=True)

            task = asyncio.ensure_future(reader())
            try:
                await asyncio.wait_for(first.wait(), timeout)
            except asyncio.TimeoutError:
                print(f"FAIL: no video within {timeout:.0f} s", flush=True)
                task.cancel()
                return 1
            await asyncio.sleep(collect)
            # snapshot BEFORE closing: frames still arrive while the connection shuts down
            dur = max(0.001, time.monotonic() - st["t0"])
            frames, fps = st["frames"], st["frames"] / dur
            seen = dict(sizes)
            task.cancel()
            if pc is not None:
                await pc.close()

    top = max(seen, key=lambda s: s[0] * s[1]) if seen else (0, 0)
    common = max(seen, key=seen.get) if seen else (0, 0)
    print(f"RESULT frames={frames} fps={fps:.1f} codec={st['codec']} offers={st['offers']} "
          f"phone_left={st['left']}", flush=True)
    print(f"QUALITY largest={top[0]}x{top[1]} most_frames={common[0]}x{common[1]} sizes={seen}", flush=True)
    problems = []
    if fps < 12:
        problems.append(f"frame rate {fps:.1f} < 12")
    if st["codec"] != "H264":
        problems.append(f"codec {st['codec']} is not H264 (no hardware encoder on the phone)")
    if st["offers"] != 1 or st["left"]:
        problems.append(f"the app re-connected mid-stream (offers={st['offers']}, left={st['left']})")
    print("PASS" if not problems else "FAIL: " + "; ".join(problems), flush=True)
    return 0 if not problems else 1


if __name__ == "__main__":
    sys.exit(asyncio.run(run()))

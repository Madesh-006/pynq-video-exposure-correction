#!/usr/bin/env python3
"""
ec_client.py - laptop side of the ethernet video path: frames -> pynq (fpga exposure correction) -> back

  video/.venv/bin/python video/host/ec_client.py --camera 0
  video/.venv/bin/python video/host/ec_client.py --video clip.mp4
  video/.venv/bin/python video/host/ec_client.py --synthetic --bench 600              # headless numbers
  video/.venv/bin/python video/host/ec_client.py --synthetic --bench 120 --verify 60  # + bit-exact check
  video/.venv/bin/python video/host/ec_client.py --hdmi       # hdmi bitstream: live preview + controls

needs the server running on the board (video/board/deploy.sh up). frames are sent as yuyv (2 B/px,
default) or xrgb; up to --inflight frames are on the way at once, so laptop, network, arm and fpga all
work on different frames. latency = time from handing a frame to the socket until the corrected frame
is back (glass-to-glass minus camera and display).

window keys:  s split screen   l split line   [ / ] strength -/+   m smoothing (0..4)
              b bypass   f freeze table   r record   q quit
--verify N: the first N frames (input + output beats) are kept and checked bit for bit against
video/model/ec_model.py afterwards (sync mode is switched on so frame n+1 always uses frame n's table;
run it right after 'deploy.sh up' so the fpga starts from a fresh state).
"""
import argparse
import json
import os
import socket
import struct
import sys
import threading
import time
from collections import deque

import cv2
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "model"))
import ec_model  # noqa: E402

HDR = struct.Struct("<4sBBHHHIIQ")
STAT = struct.Struct("<16I")
MAGIC = b"ECV1"


def now_us():
    return int(time.perf_counter() * 1e6)


def recv_exact(sock, n):
    buf = bytearray(n)
    mv, got = memoryview(buf), 0
    while got < n:
        k = sock.recv_into(mv[got:], n - got)
        if k == 0:
            raise ConnectionError("board closed the connection")
        got += k
    return buf


# ---------------------------------------------------------------------------------------- formats
def bgr_to_payload(bgr, fmt):
    if fmt == 0:
        return cv2.cvtColor(bgr, cv2.COLOR_BGR2BGRA).tobytes()          # bytes b g r a = xrgb word
    ycc = cv2.cvtColor(bgr, cv2.COLOR_BGR2YCrCb)                         # full range bt.601 (jpeg)
    y, cr, cb = ycc[..., 0], ycc[..., 1].astype(np.uint16), ycc[..., 2].astype(np.uint16)
    h, w = y.shape
    out = np.empty((h, w // 2, 4), np.uint8)
    out[..., 0] = y[:, 0::2]
    out[..., 1] = (cb[:, 0::2] + cb[:, 1::2] + 1) >> 1
    out[..., 2] = y[:, 1::2]
    out[..., 3] = (cr[:, 0::2] + cr[:, 1::2] + 1) >> 1
    return out.tobytes()


def payload_to_bgr(buf, w, h, fmt):
    a = np.frombuffer(buf, np.uint8)
    if fmt == 0:
        return cv2.cvtColor(a.reshape(h, w, 4), cv2.COLOR_BGRA2BGR)
    a = a.reshape(h, w // 2, 4)
    ycc = np.empty((h, w, 3), np.uint8)
    ycc[:, 0::2, 0], ycc[:, 1::2, 0] = a[..., 0], a[..., 2]
    ycc[..., 1] = np.repeat(a[..., 3], 2, axis=1)
    ycc[..., 2] = np.repeat(a[..., 1], 2, axis=1)
    return cv2.cvtColor(ycc, cv2.COLOR_YCrCb2BGR)


# ---------------------------------------------------------------------------------------- sources
class Synthetic:
    """moving scene whose exposure swings from very dark to bright, so the correction has work"""

    def __init__(self, w, h):
        yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
        self.base = np.dstack([0.55 + 0.45 * np.sin(xx / 90.0), 0.5 + 0.5 * np.cos(yy / 70.0),
                               0.5 + 0.5 * np.sin((xx + yy) / 150.0)]).astype(np.float32) * 255
        self.w, self.h, self.n = w, h, 0

    def read(self):
        t = self.n / 30.0
        self.n += 1
        img = self.base.copy()
        cx, cy = int(self.w * (0.5 + 0.35 * np.sin(t))), int(self.h * (0.5 + 0.3 * np.cos(1.3 * t)))
        cv2.circle(img, (cx, cy), self.h // 6, (240, 230, 220), -1)
        cv2.rectangle(img, (int(self.w * 0.1), int(self.h * 0.7)), (int(self.w * 0.3), int(self.h * 0.9)),
                      (40, 160, 60), -1)
        exposure = 0.12 + 0.5 * (0.5 + 0.5 * np.sin(t / 3.0))
        return True, np.clip(img * exposure, 0, 255).astype(np.uint8)


def open_source(a, w, h):
    if a.synthetic:
        return Synthetic(w, h)
    cap = cv2.VideoCapture(a.camera if a.video is None else a.video)
    if a.video is None:
        cap.set(cv2.CAP_PROP_FRAME_WIDTH, w)
        cap.set(cv2.CAP_PROP_FRAME_HEIGHT, h)
        cap.set(cv2.CAP_PROP_FPS, 60)
    if not cap.isOpened():
        sys.exit("cannot open the video source")
    return cap


# ---------------------------------------------------------------------------------------- client
class Client:
    def __init__(self, a):
        self.a = a
        self.w, self.h = (int(v) for v in a.size.split("x"))
        self.fmt = 0 if a.fmt == "xrgb" else 1
        self.sock = socket.create_connection((a.host, a.port), timeout=10)
        self.sock.settimeout(None)          # connected: block (a busy laptop must not end the stream)
        self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 << 20)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
        self.send_lock = threading.Lock()
        self.window = threading.Semaphore(a.inflight)
        self.sent = {}                  # id -> (t_us, input bgr, payload if verifying)
        self.lat = deque(maxlen=300)
        self.done_t = deque(maxlen=120)
        self.latest = None
        self.stat = [0] * 16
        self.verify_pairs = []
        self.stop = threading.Event()
        self.cfg = dict(alpha=a.alpha, smooth=a.smooth, split=0, line=False, enable=True, freeze=False,
                        sync=bool(a.verify))
        self.send_cfg(reset=bool(a.verify))      # verify: start the core from a known state

    def send_cfg(self, reset=False):
        body = json.dumps(dict(self.cfg, reset=reset)).encode()
        with self.send_lock:
            self.sock.sendall(HDR.pack(MAGIC, ord("C"), self.fmt, self.w, self.h, 0, 0, len(body), 0) + body)

    def sender(self, src, nframes):
        fid = 0
        cache = []
        if self.a.bench and isinstance(src, Synthetic):
            # benchmark the link + board + fpga, not numpy on the laptop: 60 frames made up front
            cache = [bgr_to_payload(src.read()[1], self.fmt) for _ in range(60)]
        while not self.stop.is_set() and (nframes == 0 or fid < nframes):
            bgr = None
            if cache:
                payload = cache[fid % len(cache)]
            else:
                ok, bgr = src.read()
                if not ok:
                    if self.a.video:
                        src.set(cv2.CAP_PROP_POS_FRAMES, 0)
                        continue
                    break
                if bgr.shape[1] != self.w or bgr.shape[0] != self.h:
                    bgr = cv2.resize(bgr, (self.w, self.h), interpolation=cv2.INTER_AREA)
                payload = bgr_to_payload(bgr, self.fmt)
            self.window.acquire()
            t = now_us()
            keep = payload if fid < self.a.verify else None
            self.sent[fid] = (t, bgr if not self.a.bench else None, keep)
            with self.send_lock:
                self.sock.sendall(HDR.pack(MAGIC, ord("F"), self.fmt, self.w, self.h, self.a.slices, fid,
                                           len(payload), t))
                self.sock.sendall(payload)
            fid += 1
        self.n_sent = fid

    def receiver_hdmi(self):
        """hdmi bitstream: the board streams the 640x360 preview of the corrected hdmi video"""
        try:
            while not self.stop.is_set():
                magic, kind, fmt, w, h, flags, fid, length, t_us = HDR.unpack(recv_exact(self.sock, HDR.size))
                buf = recv_exact(self.sock, length) if length else None
                self.stat = STAT.unpack(recv_exact(self.sock, STAT.size))
                if kind == ord("N"):
                    self.latest = ("no hdmi input", None)
                    continue
                self.done_t.append(time.perf_counter())
                self.latest = (None, payload_to_bgr(buf, w, h, fmt))
        except Exception as e:
            if not self.stop.is_set():
                print("receiver:", e)
        self.stop.set()

    def hdmi_lines(self):
        s = self.stat
        period, lat = s[5], s[6] & 0xFFFF
        fps_in = 74.25e6 / period if period else 0.0
        locked = bool(s[13] >> 31)
        return ["hdmi in %s %dx%d @ %.2f Hz | fpga pixel latency %d clk = %.0f ns"
                % ("locked" if locked else "NOT LOCKED", s[4] & 0xFFF, s[4] >> 16, fps_in, lat + 3,
                   (lat + 3) * 1e9 / 74.25e6),
                "stats %.0f us/frame (in vblank)  tables %d  overruns %d  preview %.1f fps, %d dropped beats"
                % ((s[3] & 0xFFFF) / 74.25, s[1], s[2], self.fps(), s[13] & 0x7FFFFFFF)]

    def receiver(self, nframes):
        n = 0
        try:
            while not self.stop.is_set() and (nframes == 0 or n < nframes):
                magic, kind, fmt, w, h, flags, fid, length, t_us = HDR.unpack(recv_exact(self.sock, HDR.size))
                if magic != MAGIC or kind != ord("R"):
                    raise ValueError("bad reply")
                buf = recv_exact(self.sock, length)
                self.stat = STAT.unpack(recv_exact(self.sock, STAT.size))
                t_back = now_us()
                self.window.release()
                t0, bgr_in, keep = self.sent.pop(fid)
                self.lat.append((t_back - t0) / 1000.0)
                self.done_t.append(time.perf_counter())
                if keep is not None:
                    self.verify_pairs.append((keep, bytes(buf)))
                if not self.a.bench:
                    self.latest = (bgr_in, payload_to_bgr(buf, w, h, fmt))
                n += 1
        except Exception as e:
            if not self.stop.is_set():
                print("receiver:", e)
        self.stop.set()

    def fps(self):
        if len(self.done_t) < 2:
            return 0.0
        return (len(self.done_t) - 1) / (self.done_t[-1] - self.done_t[0])

    def summary(self):
        lat = np.array(self.lat) if self.lat else np.zeros(1)
        s = self.stat
        return ("%.1f fps | latency mean %.1f ms, p95 %.1f ms | board per frame: rx %.1f ms, dma %.1f ms | "
                "fpga tables %d overruns %d stats %d cyc (%.0f us)" %
                (self.fps(), lat.mean(), np.percentile(lat, 95), s[8] / 1e3, s[9] / 1e3,
                 s[1], s[2], s[3] & 0xFFFF, (s[3] & 0xFFFF) / 100.0))


def verify(pairs, w, h, fmt, alpha, smooth):
    m = ec_model.CoreModel(alpha=alpha, smooth=smooth)
    bad_frames = 0
    for i, (pin, pout) in enumerate(pairs):
        if fmt:
            beats_in = np.frombuffer(pin, np.uint32)
            ref = ec_model.rgb_to_yuyv(m.frame(ec_model.yuyv_to_rgb(beats_in, w, h)))
        else:
            beats_in = np.frombuffer(pin, np.uint32)
            ref = ec_model.rgb_to_xrgb(m.frame(ec_model.xrgb_to_rgb(beats_in, w, h)))
        got = np.frombuffer(pout, np.uint32)
        if fmt == 0:
            got = got & 0x00FFFFFF
        bad = int(np.count_nonzero(got != ref))
        if bad:
            bad_frames += 1
            idx = np.flatnonzero(got != ref)
            bpl = w // (2 if fmt else 1)
            print("  frame %d: %d of %d words differ, first at line %s word %s (got %s, model %s)"
                  % (i, bad, ref.size, list(idx[:4] // bpl), list(idx[:4] % bpl),
                     ["%08x" % v for v in got[idx[:4]]], ["%08x" % v for v in ref[idx[:4]]]))
    print("VERIFY %s: %d frames, %d with differences (fpga vs bit-accurate model)" %
          ("PASS" if bad_frames == 0 else "FAIL", len(pairs), bad_frames))
    return bad_frames == 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    src = ap.add_mutually_exclusive_group()
    src.add_argument("--camera", type=int, default=0)
    src.add_argument("--video")
    src.add_argument("--synthetic", action="store_true")
    ap.add_argument("--host", default="192.168.2.99")
    ap.add_argument("--port", type=int, default=6100)
    ap.add_argument("--size", default="1280x720")
    ap.add_argument("--fmt", choices=("yuyv", "xrgb"), default="yuyv")
    ap.add_argument("--inflight", type=int, default=2)
    ap.add_argument("--slices", type=int, default=8, help="frame cut into N slices on the board (1 = whole frames)")
    ap.add_argument("--alpha", type=int, default=256)
    ap.add_argument("--smooth", type=int, default=2)
    ap.add_argument("--bench", type=int, default=0, help="headless: send N frames, print numbers")
    ap.add_argument("--verify", type=int, default=0, help="check the first N frames bit for bit")
    ap.add_argument("--record")
    ap.add_argument("--dump", help="save the --verify frames (input + fpga output) to this .npz")
    ap.add_argument("--hdmi", action="store_true", help="hdmi bitstream on the board: show its preview")
    a = ap.parse_args()
    c = Client(a)
    n = a.bench
    if a.hdmi:
        tr = threading.Thread(target=c.receiver_hdmi, daemon=True)
    else:
        source = open_source(a, c.w, c.h)
        ts = threading.Thread(target=c.sender, args=(source, n), daemon=True)
        ts.start()
        tr = threading.Thread(target=c.receiver, args=(n,), daemon=True)
    tr.start()

    if a.bench:
        t0 = time.time()
        while tr.is_alive():
            tr.join(2.0)
            print("  " + c.summary(), flush=True)
        print("BENCH %d frames %s %dx%d in %.1f s: %s" % (n, a.fmt, c.w, c.h, time.time() - t0, c.summary()))
        if a.dump:
            np.savez(a.dump, inp=np.array([np.frombuffer(p, np.uint32) for p, _ in c.verify_pairs]),
                     out=np.array([np.frombuffer(q, np.uint32) for _, q in c.verify_pairs]),
                     w=c.w, h=c.h, fmt=c.fmt, alpha=a.alpha, smooth=a.smooth)
        ok = verify(c.verify_pairs, c.w, c.h, c.fmt, a.alpha, a.smooth) if a.verify else True
        return 0 if ok else 1

    rec = None
    while not c.stop.is_set():
        if c.latest is None:
            time.sleep(0.005)
            continue
        bgr_in, bgr_out = c.latest
        if a.hdmi:
            view = np.zeros((720, 1280, 3), np.uint8) if bgr_out is None else \
                cv2.resize(bgr_out, (1280, 720), interpolation=cv2.INTER_LINEAR)
            lines = c.hdmi_lines() + (["NO HDMI INPUT (laptop hdmi out -> pynq hdmi in, 720p)"] if bgr_out is None else [])
        else:
            view = np.concatenate([bgr_in, bgr_out], axis=1)
            view = cv2.resize(view, (1280, 360), interpolation=cv2.INTER_AREA)
        lat = np.array(c.lat) if c.lat else np.zeros(1)
        lines = (lines if a.hdmi else []) + [
                 "%.1f fps   latency %.1f ms (p95 %.1f)" % (c.fps(), lat.mean(), np.percentile(lat, 95)),
                 "strength %d/256  smooth %d  %s%s%s" % (c.cfg["alpha"], c.cfg["smooth"],
                                                       "" if c.cfg["enable"] else "BYPASS  ",
                                                       "FROZEN  " if c.cfg["freeze"] else "",
                                                       "split" if c.cfg["split"] else ""),
                 "fpga: stats %.0f us/frame, tables %d" % ((c.stat[3] & 0xFFFF) / 100.0, c.stat[1])]
        for i, t in enumerate(lines):
            cv2.putText(view, t, (10, 22 + 20 * i), cv2.FONT_HERSHEY_SIMPLEX, 0.55, (0, 255, 255), 1, cv2.LINE_AA)
        if not a.hdmi:
            cv2.putText(view, "input", (10, 350), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (255, 255, 255), 1)
            cv2.putText(view, "fpga output", (650, 350), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (255, 255, 255), 1)
        cv2.imshow("exposure correction - pynq fpga", view)
        if rec is not None:
            rec.write(view)
        k = cv2.waitKey(1) & 0xFF
        changed = True
        if k == ord("q"):
            break
        elif k == ord("s"):
            c.cfg["split"] = 0 if c.cfg["split"] else c.w // 2
        elif k == ord("l"):
            c.cfg["line"] = not c.cfg["line"]
        elif k == ord("["):
            c.cfg["alpha"] = max(0, c.cfg["alpha"] - 32)
        elif k == ord("]"):
            c.cfg["alpha"] = min(256, c.cfg["alpha"] + 32)
        elif k == ord("m"):
            c.cfg["smooth"] = (c.cfg["smooth"] + 1) % 5
        elif k == ord("b"):
            c.cfg["enable"] = not c.cfg["enable"]
        elif k == ord("f"):
            c.cfg["freeze"] = not c.cfg["freeze"]
        elif k == ord("r"):
            if rec is None:
                path = a.record or "ec_demo_%s.mp4" % time.strftime("%H%M%S")
                rec = cv2.VideoWriter(path, cv2.VideoWriter_fourcc(*"mp4v"), 30, (view.shape[1], view.shape[0]))
                print("recording", path)
            else:
                rec.release()
                rec = None
            changed = False
        else:
            changed = False
        if changed:
            c.send_cfg()
    c.stop.set()
    if rec is not None:
        rec.release()
    print(c.summary())
    return 0


if __name__ == "__main__":
    sys.exit(main())

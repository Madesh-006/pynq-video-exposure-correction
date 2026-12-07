#!/usr/bin/env python3
"""
ec_server.py - exposure correction video server. Runs ON THE PYNQ (stock v2.4 image, python 3.6),
as root, from /home/xilinx/exposure_video (started by video/board/deploy.sh from the laptop):

    sudo python3 ec_server.py --bit ec_dma.bit [--port 6100]

one tcp client (the laptop, video/host/ec_client.py). messages, both ways, start with HDR:
    magic b"ECV1" | kind (1) | fmt (1) | width (2) | height (2) | flags (2) | frame id (4) | length (4) | t_us (8)
  laptop -> board  kind F  frame, length bytes of xrgb (4 B/px) or yuyv (2 B/px) follow    (dma design)
                   kind C  config, length bytes of json follow: alpha smooth split line enable freeze sync
                           (+ "reset": true = reset the core: tables back to 1.0, counters 0)
  board -> laptop  kind R  corrected frame (same id / t_us echoed), then STAT (16 x u32) after the pixels
                   kind N  (hdmi design) no hdmi input right now, STAT follows, no pixels
STAT = FRAMES TABLES OVERRUNS STATS SIZE PERIOD LATENCY NPIX | rx_us dma_us inv_us fps*100 | AUX0 AUX1 0 0

two bitstreams, the server looks at what is loaded:
  ec_dma   laptop frames in over tcp -> dma -> fpga -> dma -> back (the pipeline below)
  ec_hdmi  hdmi in -> fpga -> hdmi out on the board; the 640x360 preview of the corrected video
           streams to the laptop (one frame per PREVIEW request, double buffered)

pipeline, 3 threads so receiving, the fpga and sending overlap, per slice of a frame
(header flags = number of slices, 1 = whole frames):
  rx   recv_into a dma buffer (zero copy)        -> dma queue
  dma  mm2s + s2mm through the fpga, cache flush / invalidate (one cma buffer per slice)
  tx   send header + pixels straight out of the dma buffer + status after the last slice
the RIS project never runs at the same time: this server refuses to start if ris_server.py is running.
"""
import argparse
import json
import os
import queue
import socket
import struct
import subprocess
import sys
import threading
import time

import numpy as np

HDR = struct.Struct("<4sBBHHHIIQ")
STAT = struct.Struct("<16I")
MAGIC = b"ECV1"
NSLOTS = 3

REG = dict(ID=0x000, CTRL=0x004, ALPHA=0x008, SMOOTH=0x00C, SPLIT=0x010, GEOM=0x014, SLICE=0x018,
           PREVIEW=0x01C, FRAMES=0x020, TABLES=0x024, OVERRUNS=0x028, STATS=0x02C, SIZE=0x030, PERIOD=0x034,
           LATENCY=0x038, NPIX=0x03C, AUX0=0x040, AUX1=0x044, RESET=0x048, LUT=0x400)


def log(*a):
    print(time.strftime("%H:%M:%S"), *a, flush=True)


def recv_exact(sock, mv):
    got, n = 0, len(mv)
    while got < n:
        k = sock.recv_into(mv[got:], n - got)
        if k == 0:
            raise ConnectionError("client closed")
        got += k


def hwh_base(bit, instance):
    """base address of an axi-lite slave from the .hwh next to the bitstream. pynq 2.4 lists vivado
    module references as hierarchies instead of ip, so the ec block is not in ip_dict"""
    import re
    hwh = open(os.path.splitext(bit)[0] + ".hwh").read()
    m = re.search(r'<MEMRANGE [^>]*BASEVALUE="(0x[0-9A-Fa-f]+)"[^>]*HIGHVALUE="(0x[0-9A-Fa-f]+)"[^>]*'
                  r'INSTANCE="%s"[^>]*MEMTYPE="REGISTER"' % instance, hwh)
    if not m:
        raise RuntimeError("no register range for %s in the .hwh" % instance)
    return int(m.group(1), 16), int(m.group(2), 16) - int(m.group(1), 16) + 1


class Fpga:
    def __init__(self, bit):
        from pynq import MMIO, Overlay, Xlnk
        # the pynq 2.4 xlnk driver does not give cma back when a process ends: reclaim what earlier
        # (stopped) server runs left behind. only this server allocates cma on the board (the RIS
        # server uses axi gpio only, and this server refuses to run while it is up)
        Xlnk().xlnk_reset()
        self.ol = Overlay(bit)
        base, size = hwh_base(bit, "ec")
        self.ec = MMIO(base, size)
        self.dma = self.ol.dma
        self.xlnk = Xlnk()
        if self.ec.read(REG["ID"]) != 0xEC0D0100:
            raise RuntimeError("ec block id is 0x%08x, wrong bitstream?" % self.ec.read(REG["ID"]))
        # hdmi design: its dma only has the s2mm (preview) channel
        self.hdmi = str(self.ol.ip_dict["dma"]["parameters"].get("C_INCLUDE_MM2S", "1")) == "0"
        self.lock = threading.Lock()
        self.cfg = dict(alpha=256, smooth=0, split=0, line=False, enable=True, freeze=False, sync=False)
        self.fmt = None
        self.geom = None

    def apply(self, cfg=None, fmt=None, geom=None):
        with self.lock:
            if cfg:
                self.cfg.update({k: v for k, v in cfg.items() if k in self.cfg})
                if cfg.get("reset"):
                    self.ec.write(REG["RESET"], 1)
            if fmt is not None:
                self.fmt = fmt
            if geom is not None:
                self.geom = geom
                self.ec.write(REG["GEOM"], (geom[1] << 16) | geom[0])
            c = self.cfg
            self.ec.write(REG["ALPHA"], int(c["alpha"]))
            self.ec.write(REG["SMOOTH"], int(c["smooth"]))
            self.ec.write(REG["SPLIT"], int(c["split"]))
            self.ec.write(REG["CTRL"], (int(c["enable"]) | (int(c["freeze"]) << 1) | (1 << 2) |
                                        (int(c["line"]) << 3) | (int(c["sync"]) << 8) |
                                        (int(self.fmt or 0) << 9)))

    def status(self):
        r = self.ec.read
        return [r(REG[k]) for k in ("FRAMES", "TABLES", "OVERRUNS", "STATS", "SIZE", "PERIOD",
                                    "LATENCY", "NPIX")]

    def aux(self):
        return [self.ec.read(REG["AUX0"]), self.ec.read(REG["AUX1"])]

    def lut(self):
        return [self.ec.read(REG["LUT"] + 4 * k) for k in range(256)]


class Slot:
    """one frame in flight: every slice has its own input and output cma buffer. pynq 2.4's
    cma_flush_cache / cma_invalidate_cache look the buffer up by its base pointer and ignore an
    offset into it, so cache maintenance must always cover whole buffers (offset flushes left the
    last written lines of a slice in the cache and the dma read stale memory there)"""

    def __init__(self, xlnk, nbytes, ns):
        sb = nbytes // ns
        self.nbytes = nbytes
        self.inb = [xlnk.cma_array(shape=(sb,), dtype=np.uint8, cacheable=1) for _ in range(ns)]
        self.outb = [xlnk.cma_array(shape=(sb,), dtype=np.uint8, cacheable=1) for _ in range(ns)]
        self.hdr = None
        self.t = {}

    def free(self):
        for b in self.inb + self.outb:
            b.freebuffer()


class Pool:
    """dma buffers live as long as the server: allocated for a stream geometry, reused by every later
    connection with the same geometry, freed only when the geometry changes. (pynq 2.4 does not hand
    freed cma memory back reliably, so per-connection allocation ran out of cma after a few runs)"""

    def __init__(self):
        self.key, self.slots = None, []

    def get(self, xlnk, key, make):
        if key != self.key:
            for s in self.slots:
                (s.free if hasattr(s, "free") else s.freebuffer)()
            self.slots = [make() for _ in range(NSLOTS)]
            self.key = key
        return self.slots


POOL = Pool()
HDMI_ARMED = [None]      # preview buffer an s2mm transfer is still pending into (survives connections)


class SliceDma:
    """one slice through the fpga: axi dma registers driven directly (s2mm armed first, then mm2s)"""

    def __init__(self, dma):
        self.mm = dma.mmio
        dma.sendchannel.start()
        dma.recvchannel.start()

    def run(self, src, dst):
        src.flush()                                      # (dst is never written by the cpu: nothing to flush)
        self.mm.write(0x48, dst.physical_address)        # s2mm first, so the fpga output has a home
        self.mm.write(0x58, dst.nbytes)
        self.mm.write(0x18, src.physical_address)
        self.mm.write(0x28, src.nbytes)
        while not (self.mm.read(0x04) & 2 and self.mm.read(0x34) & 2):
            time.sleep(0.0001)
        dst.invalidate()


def serve(fpga, conn):
    """dma design. a frame may be cut into slices (header flags = slices, lines must divide): the
    fpga ends an output packet every SLICE lines, so receiving slice k+1, the fpga on slice k and
    sending slice k-1 all overlap and the latency drops to about one network transfer"""
    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    conn.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
    conn.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 << 20)
    free_q, dma_q, tx_q = queue.Queue(), queue.Queue(), queue.Queue()
    slots = []
    stop = threading.Event()
    errors = []
    sdma = SliceDma(fpga.dma)
    geo = {"key": None}

    def rx():
        hb = bytearray(HDR.size)
        hmv = memoryview(hb)
        try:
            while not stop.is_set():
                recv_exact(conn, hmv)
                magic, kind, fmt, w, h, flags, fid, length, t_us = HDR.unpack(hb)
                if magic != MAGIC:
                    raise ValueError("bad magic %r" % magic)
                if kind == ord("C"):
                    buf = bytearray(length)
                    recv_exact(conn, memoryview(buf))
                    fpga.apply(cfg=json.loads(buf.decode()))
                    log("config", fpga.cfg)
                    continue
                if kind != ord("F"):
                    raise ValueError("unknown message kind %r" % kind)
                if length != w * h * (2 if fmt else 4):
                    raise ValueError("frame length %d does not match %dx%d fmt %d" % (length, w, h, fmt))
                ns = max(1, flags)
                if h % ns:
                    raise ValueError("%d slices do not divide %d lines" % (ns, h))
                key = (w, h, fmt, ns)
                if geo["key"] != key:
                    # new stream geometry: drain the pipeline, take (or make) the buffers, reprogram
                    while len(slots) and free_q.qsize() < len(slots):
                        time.sleep(0.001)
                    while not free_q.empty():
                        free_q.get()
                    slots[:] = POOL.get(fpga.xlnk, ("dma",) + key, lambda: Slot(fpga.xlnk, length, ns))
                    for sl in slots:
                        free_q.put(sl)
                    fpga.apply(fmt=fmt, geom=(w, h))
                    fpga.ec.write(REG["SLICE"], 0 if ns == 1 else h // ns)
                    geo["key"] = key
                    log("stream %dx%d %s, %d slice(s), %d buffers of %.2f MB"
                        % (w, h, "yuyv" if fmt else "xrgb", ns, 2 * NSLOTS, length / 1e6))
                s = free_q.get()
                s.hdr = (fmt, w, h, flags, fid, length, t_us)
                s.t = {"rx": 0.0, "dma": 0.0}
                sb = length // ns
                for k in range(ns):
                    t0 = time.perf_counter()
                    recv_exact(conn, memoryview(s.inb[k]))
                    s.t["rx"] += time.perf_counter() - t0
                    dma_q.put((s, k, ns, sb))
        except Exception as e:
            errors.append(e)
            stop.set()
            dma_q.put(None)

    def dma():
        while True:
            item = dma_q.get()
            if item is None:
                tx_q.put(None)
                return
            s, k, ns, sb = item
            t0 = time.perf_counter()
            sdma.run(s.inb[k], s.outb[k])
            s.t["dma"] += time.perf_counter() - t0
            tx_q.put(item)

    def tx():
        n, t_last, fps = 0, time.perf_counter(), 0.0
        try:
            while True:
                item = tx_q.get()
                if item is None:
                    return
                s, k, ns, sb = item
                fmt, w, h, flags, fid, length, t_us = s.hdr
                if k == 0:
                    conn.sendall(HDR.pack(MAGIC, ord("R"), fmt, w, h, flags, fid, length, t_us))
                conn.sendall(memoryview(s.outb[k]))
                if k < ns - 1:
                    continue
                st = fpga.status()
                us = [int(s.t["rx"] * 1e6), int(s.t["dma"] * 1e6), 0]
                conn.sendall(STAT.pack(*(st + us + [int(fps * 100)] + fpga.aux() + [0, 0])))
                free_q.put(s)
                n += 1
                if n % 60 == 0:
                    now = time.perf_counter()
                    fps = 60 / (now - t_last)
                    t_last = now
                    log("%d frames, %.1f fps | rx %.1f dma %.1f ms (per frame, %d slices) | tables %d overruns %d"
                        % (n, fps, s.t["rx"] * 1e3, s.t["dma"] * 1e3, ns, st[1], st[2]))
        except Exception as e:
            errors.append(e)
            stop.set()

    threads = [threading.Thread(target=f, daemon=True) for f in (rx, dma, tx)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    if errors and not isinstance(errors[0], ConnectionError):
        log("connection ended with error: %r" % errors[0])
    else:
        log("client disconnected")


def serve_hdmi(fpga, conn, w=640, h=360):
    """hdmi design: stream the preview of the corrected hdmi video, apply config messages"""
    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    conn.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 << 20)
    nbytes = w * h * 2
    bufs = POOL.get(fpga.xlnk, ("hdmi", w, h),
                    lambda: fpga.xlnk.cma_array(shape=(nbytes,), dtype=np.uint8, cacheable=1))[:2]
    free_q, tx_q = queue.Queue(), queue.Queue()
    for b in bufs:
        free_q.put(b)
    stop = threading.Event()
    ch = fpga.dma.recvchannel
    fpga.apply(geom=(1280, 720))

    def rx():
        hb = bytearray(HDR.size)
        try:
            while not stop.is_set():
                recv_exact(conn, memoryview(hb))
                magic, kind, fmt, mw, mh, flags, fid, length, t_us = HDR.unpack(hb)
                body = bytearray(length)
                recv_exact(conn, memoryview(body))
                if kind == ord("C"):
                    fpga.apply(cfg=json.loads(body.decode()))
                    log("config", fpga.cfg)
        except Exception:
            pass
        stop.set()

    def capture():
        try:
            capture_loop()
        except Exception as e:
            log("capture stopped: %r" % e)
            stop.set()
        tx_q.put(None)

    def capture_loop():
        fid, t_fps, n = 0, time.perf_counter(), 0
        armed = HDMI_ARMED[0]
        if armed is not None:                 # still pending from the last connection: not free
            with free_q.mutex:
                for i, q in enumerate(free_q.queue):
                    if q is armed:
                        del free_q.queue[i]
                        break
        fps = 0.0
        while not stop.is_set():
            b = armed if armed is not None else free_q.get()
            if armed is None:
                b.flush()                     # no dirty lines over the dma data later
                ch.transfer(b)
            fpga.ec.write(REG["PREVIEW"], 1)
            t0 = time.perf_counter()
            while not ch.idle and time.perf_counter() - t0 < 0.25:
                time.sleep(0.0005)
            if not ch.idle:                   # no hdmi input: keep the buffer armed, tell the laptop
                armed = HDMI_ARMED[0] = b
                tx_q.put(("N", None, fpga.status() + [0, 0, 0, 0] + fpga.aux() + [0, 0]))
                continue
            armed = HDMI_ARMED[0] = None
            t1 = time.perf_counter()
            b.invalidate()
            n += 1
            if n % 30 == 0:
                fps = 30 / (time.perf_counter() - t_fps)
                t_fps = time.perf_counter()
            st = fpga.status() + [0, int((t1 - t0) * 1e6), int((time.perf_counter() - t1) * 1e6),
                                  int(fps * 100)] + fpga.aux() + [0, 0]
            tx_q.put(("R", b, st, fid))
            fid += 1

    def tx():
        try:
            while True:
                item = tx_q.get()
                if item is None:
                    return
                if item[0] == "N":
                    conn.sendall(HDR.pack(MAGIC, ord("N"), 1, w, h, 0, 0, 0, 0) + STAT.pack(*item[2]))
                    continue
                _, b, st, fid = item
                conn.sendall(HDR.pack(MAGIC, ord("R"), 1, w, h, 0, fid, nbytes, 0))
                conn.sendall(memoryview(b))
                conn.sendall(STAT.pack(*st))
                free_q.put(b)
        except Exception as e:
            log("tx stopped: %r" % e)
            stop.set()
            free_q.put(bufs[0])               # unblock capture

    threads = [threading.Thread(target=f, daemon=True) for f in (rx, capture, tx)]
    for t in threads:
        t.start()
    threads[0].join()
    stop.set()
    threads[1].join(2.0)
    log("client disconnected")
    # an armed s2mm transfer may still be pending into one of the pool buffers; the next connection
    # finds the channel busy with it and simply waits for that frame first


def ris_running():
    r = subprocess.run(["pgrep", "-f", "^[^ ]*python[^ ]* .*ris_server[.]py"], stdout=subprocess.DEVNULL)
    return r.returncode == 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--bit", default="ec_dma.bit")
    ap.add_argument("--port", type=int, default=6100)
    ap.add_argument("--release-cma", action="store_true", help="only free the cma this server used, then exit")
    a = ap.parse_args()
    if a.release_cma:
        from pynq import Xlnk
        Xlnk().xlnk_reset()
        print("cma released")
        return
    if a.port == 5005:
        sys.exit("ERROR: port 5005 belongs to the RIS server")
    if ris_running():
        sys.exit("ERROR: ris_server.py is running; the RIS project has the board. Not loading anything.")
    t = time.perf_counter()
    try:
        fpga = Fpga(os.path.abspath(a.bit))
    except Exception as e:
        print("ERROR: could not load {}: {}: {}".format(a.bit, type(e).__name__, e), flush=True)
        sys.exit(2)
    fpga.apply(fmt=1, geom=(1280, 720))
    mode = "hdmi (preview 640x360)" if fpga.hdmi else "dma"
    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("0.0.0.0", a.port))
    ls.listen(1)
    print("READY ec_server {} ({}) loaded in {:.2f} s, tcp {}".format(os.path.basename(a.bit), mode,
                                                                      time.perf_counter() - t, a.port), flush=True)
    while True:
        conn, addr = ls.accept()
        log("client", addr[0])
        try:
            (serve_hdmi if fpga.hdmi else serve)(fpga, conn)
        finally:
            conn.close()


if __name__ == "__main__":
    main()

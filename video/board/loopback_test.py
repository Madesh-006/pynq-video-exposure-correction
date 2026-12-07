#!/usr/bin/env python3
"""
loopback_test.py - runs ON THE PYNQ (v2.4 image, python 3.6), as root:
    sudo python3 loopback_test.py loopback.bit [--net PORT]

1. loads the loopback overlay (ps7 + axi dma + axis fifo)
2. dma round trip of a 720p frame (xrgb 3.7 MB and yuyv 1.8 MB), checks the data, times it
3. --net PORT: tcp throughput straight into / out of the dma buffers (recv_into, zero copy),
   laptop side: nettest src 192.168.2.99 PORT MB  /  nettest sink PORT
"""
import argparse
import socket
import time

import numpy as np
from pynq import Overlay, Xlnk


def dma_roundtrip(dma, xlnk, nbytes, reps=20):
    n = nbytes // 4
    src = xlnk.cma_array(shape=(n,), dtype=np.uint32, cacheable=1)
    dst = xlnk.cma_array(shape=(n,), dtype=np.uint32, cacheable=1)
    src[:] = np.random.randint(0, 2 ** 32 - 1, n, dtype=np.uint32)
    best, total = 1e9, 0.0
    for i in range(reps):
        dst[:] = 0
        dst.flush()           # the recv channel only invalidates after the dma: dirty zero lines would be
        t = time.perf_counter()   # written back over the dma data later
        dma.recvchannel.transfer(dst)
        dma.sendchannel.transfer(src)
        dma.sendchannel.wait()
        dma.recvchannel.wait()
        dt = time.perf_counter() - t
        best, total = min(best, dt), total + dt
        if not np.array_equal(src, dst):
            print("  MISMATCH in repetition %d: %d of %d words differ, first at %d"
                  % (i, np.count_nonzero(src != dst), n, int(np.argmax(src != dst))))
            return False
    print("  %5.2f MB: best %.2f ms, mean %.2f ms  -> %.0f MB/s each way, data ok"
          % (nbytes / 1e6, best * 1e3, total / reps * 1e3, nbytes / best / 1e6))
    src.freebuffer()
    dst.freebuffer()
    return True


def cache_costs(dma, xlnk, nbytes, reps=10):
    """raw dma time with non-cacheable buffers, and what flush / invalidate cost on cacheable ones"""
    n = nbytes // 4
    a = xlnk.cma_array(shape=(n,), dtype=np.uint32, cacheable=0)
    b = xlnk.cma_array(shape=(n,), dtype=np.uint32, cacheable=0)
    best = 1e9
    for _ in range(reps):
        t = time.perf_counter()
        dma.recvchannel.transfer(b)
        dma.sendchannel.transfer(a)
        dma.sendchannel.wait()
        dma.recvchannel.wait()
        best = min(best, time.perf_counter() - t)
    print("  %5.2f MB non-cacheable: dma round trip %.2f ms -> %.0f MB/s each way"
          % (nbytes / 1e6, best * 1e3, nbytes / best / 1e6))
    c = xlnk.cma_array(shape=(n,), dtype=np.uint32, cacheable=1)
    t = time.perf_counter()
    for _ in range(reps):
        c.flush()
    tf = (time.perf_counter() - t) / reps
    t = time.perf_counter()
    for _ in range(reps):
        c.invalidate()
    ti = (time.perf_counter() - t) / reps
    print("  %5.2f MB cacheable: flush %.2f ms, invalidate %.2f ms" % (nbytes / 1e6, tf * 1e3, ti * 1e3))
    for x in (a, b, c):
        x.freebuffer()


def net_test(xlnk, port, nbytes, cacheable):
    buf = xlnk.cma_array(shape=(nbytes,), dtype=np.uint8, cacheable=cacheable)
    mv = memoryview(buf)
    print("  -- %s buffer" % ("cacheable" if cacheable else "non-cacheable"))
    ls = socket.socket()
    ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("0.0.0.0", port))
    ls.listen(1)
    print("  waiting for the laptop on tcp %d (send, then receive)" % port)
    s, _ = ls.accept()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
    tot, t0 = 0, None
    while True:
        got = s.recv_into(mv[tot % nbytes:], nbytes - tot % nbytes)
        if got == 0:
            break
        if t0 is None:
            t0 = time.perf_counter()
        tot += got
    dt = time.perf_counter() - t0
    print("  laptop -> board, recv_into dma buffer: %.0f MB in %.2f s = %.0f Mbit/s" % (tot / 1e6, dt, tot * 8 / dt / 1e6))
    s.close()
    s, _ = ls.accept()
    t0, tot = time.perf_counter(), 0
    for _ in range(100):
        s.sendall(mv)
        tot += nbytes
    s.close()
    dt = time.perf_counter() - t0
    print("  board -> laptop, send from dma buffer: %.0f MB in %.2f s = %.0f Mbit/s" % (tot / 1e6, dt, tot * 8 / dt / 1e6))
    ls.close()
    buf.freebuffer()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("bit")
    ap.add_argument("--net", type=int, default=0)
    a = ap.parse_args()
    t = time.perf_counter()
    ol = Overlay(a.bit)
    print("overlay loaded in %.2f s, ip: %s" % (time.perf_counter() - t, sorted(ol.ip_dict)))
    xlnk = Xlnk()
    ok = dma_roundtrip(ol.dma, xlnk, 1280 * 720 * 4) and dma_roundtrip(ol.dma, xlnk, 1280 * 720 * 2)
    cache_costs(ol.dma, xlnk, 1280 * 720 * 2)
    if a.net:
        net_test(xlnk, a.net, 1280 * 720 * 2, 1)
        net_test(xlnk, a.net, 1280 * 720 * 2, 0)
    print("LOOPBACK OK" if ok else "LOOPBACK FAIL")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""
run_hdmi_sim.py - regression for ec_hdmi_top (video timing in -> core -> video timing out + preview)

  python3 video/sim/run_hdmi_sim.py [names]

checks: output sync/de edges are the input edges delayed by one constant (no jitter, no drift), every
active output pixel vs the model, the preview frame (2x2 average, yuyv, tlast) vs the model, registers.
"""
import argparse
import os
import subprocess
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
VIDEO = os.path.dirname(HERE)
sys.path.insert(0, os.path.join(VIDEO, "model"))
sys.path.insert(0, HERE)
import ec_model  # noqa: E402
from run_core_sim import RTL, VIVADO_SETTINGS, make_frames, read_hex  # noqa: E402

RTL_HDMI = RTL + [os.path.join(VIDEO, "rtl", f) for f in
                  ("ec_regs.v", "ec_color.v", "ec_hdmi_io.v", "ec_preview.v", "ec_hdmi_top.v")]
TB = os.path.join(VIDEO, "tb", "tb_ec_hdmi.sv")

SCENARIOS = {
    "basic":    dict(w=64, h=48, exp=[1.0, 0.5, 1.4], tb=["vbp=40", "preview=2"], preview=2),
    "features": dict(w=64, h=48, exp=[1.0, 0.3, 0.3, 1.2], tb=["vbp=40", "alpha=200", "smooth=1", "split=20", "line"],
                     model=dict(alpha=200, smooth=1, split=20, line=True)),
    "pv_bp":    dict(w=64, h=48, exp=[0.8, 0.6], tb=["vbp=40", "preview=1", "bp"], preview=1),
    "hd720":    dict(w=1280, h=720, exp=[1.0, 0.45], tb=["preview=1"], preview=1),
}


def run(name, sc):
    outdir = os.path.join(VIDEO, "sim", "out", "hdmi_" + name)
    os.makedirs(outdir, exist_ok=True)
    w, h = sc["w"], sc["h"]
    frames = make_frames(sc)
    with open(os.path.join(outdir, "in_pixels.mem"), "w") as f:
        for fr in frames:
            px = fr.reshape(-1, 3).astype(np.uint32)
            f.write("\n".join("%06x" % v for v in (px[:, 0] << 16) | (px[:, 1] << 8) | px[:, 2]) + "\n")
    plus = ["w=%d" % w, "h=%d" % h, "frames=%d" % len(frames)] + sc.get("tb", [])
    for p in ("preview.mem", "preview_last.txt"):
        if os.path.exists(os.path.join(outdir, p)):
            os.remove(os.path.join(outdir, p))
    cmd = ("source {s} >/dev/null && xvlog -sv {files} >xvlog.log 2>&1 && "
           "xelab tb_ec_hdmi -s snap -timescale 1ns/1ps >xelab.log 2>&1 && xsim snap -R {plus} >xsim.log 2>&1").format(
        s=VIVADO_SETTINGS, files=" ".join('"%s"' % f for f in RTL_HDMI + [TB]),
        plus=" ".join("-testplusarg %s" % p for p in plus))
    if subprocess.run(["bash", "-c", cmd], cwd=outdir).returncode != 0:
        for n in ("xvlog.log", "xelab.log", "xsim.log"):
            p = os.path.join(outdir, n)
            if os.path.exists(p):
                print("\n".join(l for l in open(p).read().splitlines() if "ERROR" in l)[:2000])
        print("%-9s FAIL (simulation did not run)" % name)
        return False
    log = open(os.path.join(outdir, "xsim.log")).read()
    done = [l for l in log.splitlines() if l.startswith("TB DONE")]
    terr = int(done[0].split("timing errors ")[1]) if done else -1
    lat = int(done[0].split("latency ")[1].split()[0]) if done else -1

    raw = read_hex(os.path.join(outdir, "out_pixels.mem"))
    hw = np.stack([(raw >> 16) & 255, (raw >> 8) & 255, raw & 255], axis=1).astype(np.uint8)
    m = ec_model.CoreModel(**sc.get("model", {}))
    ref = [m.frame(fr) for fr in frames]
    ok = hw.shape[0] == len(frames) * w * h and terr == 0
    bad = [int(np.count_nonzero(np.any(hw.reshape(len(frames), h, w, 3)[i] != ref[i], axis=2)))
           for i in range(len(frames))] if ok else []
    ok = ok and sum(bad) == 0
    pv_txt = "-"
    if "preview" in sc:
        pv = read_hex(os.path.join(outdir, "preview.mem")) if os.path.exists(os.path.join(outdir, "preview.mem")) else np.zeros(0)
        exp = ec_model.preview_yuyv(ref[sc["preview"]])
        lasts = [int(x) for x in open(os.path.join(outdir, "preview_last.txt")).read().split()]
        regs = dict(l.split() for l in open(os.path.join(outdir, "regs.txt")))
        drops = int(regs["044"], 16) & 0x7FFFFFFF
        if "bp" in sc.get("tb", []):
            pv_ok = lasts == [pv.size - 1]          # under heavy backpressure: framing only
            pv_txt = "%d beats, %d dropped, tlast %s" % (pv.size, drops, "ok" if pv_ok else "WRONG")
        else:
            pv_ok = pv.size == exp.size and np.array_equal(pv.astype(np.uint32), exp) and lasts == [exp.size - 1]
            pv_txt = "%s (%d beats)" % ("exact" if pv_ok else "MISMATCH", pv.size)
        ok = ok and pv_ok
    print("%-9s %s  pixel mismatches %s, sync latency %d clk (timing errors %d), preview %s"
          % (name, "PASS" if ok else "FAIL", bad, lat, terr, pv_txt))
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("names", nargs="*")
    a = ap.parse_args()
    names = a.names or list(SCENARIOS)
    res = [run(n, SCENARIOS[n]) for n in names]
    print("%d/%d passed" % (sum(res), len(res)))
    return 0 if all(res) else 1


if __name__ == "__main__":
    sys.exit(main())

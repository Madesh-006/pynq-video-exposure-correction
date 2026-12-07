#!/usr/bin/env python3
"""
run_core_sim.py - regression for ec_core: xsim (vivado) vs the bit accurate model, pixel for pixel

  python3 video/sim/run_core_sim.py              # all scenarios
  python3 video/sim/run_core_sim.py basic split  # some of them
  python3 video/sim/run_core_sim.py --list

each scenario: makes test frames (sample_dark.png at different exposures, so every frame gets a new
table), runs tb_ec_core in xsim, then compares every output pixel and the final lut readback with
video/model/ec_model.py. output in video/sim/out/<scenario>/ (side_by_side.png per scenario).
needs vivado 2026.1 (xvlog/xelab/xsim), numpy, pillow.
"""
import argparse
import os
import subprocess
import sys

import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
VIDEO = os.path.dirname(HERE)
REPO = os.path.dirname(VIDEO)
sys.path.insert(0, os.path.join(VIDEO, "model"))
import ec_model  # noqa: E402

VIVADO_SETTINGS = os.environ.get("XILINX_VIVADO_SETTINGS",
                                 os.path.expanduser("~/Xilinx/2026.1/Vivado/settings64.sh"))
RTL = [os.path.join(VIDEO, "rtl", f) for f in
       ("ec_core.v", "ec_hist.v", "ec_stats.v", "udiv_seq.v", "ram_2c.v")]
RTL += [os.path.join(REPO, "exposure_folded", "rtl", f) for f in
        ("sram_1r1w.v", "minmax_scan.v", "pdf_w_l_v2.v", "seq_div.v", "final_transformation.v",
         "log_16.v", "lod_4.v", "lod_8.v", "antilog_calc.v")]
TB = os.path.join(VIDEO, "tb", "tb_ec_core.sv")

# name: geometry, frames, exposure per frame, tb plusargs, model settings, compare pixels?
SCENARIOS = {
    "basic":    dict(w=64, h=48, exp=[1.0, 0.5, 1.6, 0.3]),
    "noeof":    dict(w=64, h=48, exp=[1.0, 0.5, 1.6, 0.3], eof=False, model=dict(lag=2)),
    "gaps":     dict(w=64, h=48, exp=[1.0, 0.4, 1.2], tb=["gaps"]),
    "strength": dict(w=64, h=48, exp=[1.0, 0.5, 1.0], tb=["alpha=128"], model=dict(alpha=128)),
    "smooth":   dict(w=64, h=48, exp=[1.0, 0.3, 0.3, 0.3, 1.5], tb=["smooth=2"], model=dict(smooth=2)),
    "split":    dict(w=64, h=48, exp=[1.0, 0.5, 0.8], tb=["split=24", "line"], model=dict(split=24, line=True)),
    "bypass":   dict(w=64, h=48, exp=[1.0, 0.5], tb=["bypass"], model=dict(enable=False)),
    "shift":    dict(w=64, h=48, exp=[1.0, 0.6, 1.1], tb=["shift=3"], model=dict(auto=False, shift=3)),
    "flat":     dict(w=32, h=16, exp=[0.0, 1.0, 0.0], flat=True),
    "overrun":  dict(w=32, h=16, exp=[1.0, 0.5, 0.8, 1.2, 0.6], tb=["blank=50"], compare=False),
    "hd720":    dict(w=1280, h=720, exp=[1.0, 0.45], tb=["gaps"]),
}

SAMPLE = os.path.join(REPO, "exposure_folded", "sample_dark.png")


def make_frames(sc):
    w, h = sc["w"], sc["h"]
    if sc.get("flat"):
        # whole frame one value (histogram = one bin), checks saturation + the max == min path
        return [np.full((h, w, 3), int(80 * e), dtype=np.uint8) for e in sc["exp"]]
    base = np.asarray(Image.open(SAMPLE).convert("RGB").resize((w, h), Image.BILINEAR), dtype=np.float64)
    return [np.clip(base * e, 0, 255).astype(np.uint8) for e in sc["exp"]]


def run_xsim(outdir, frames, sc):
    with open(os.path.join(outdir, "in_pixels.mem"), "w") as f:
        for fr in frames:
            px = fr.reshape(-1, 3).astype(np.uint32)
            vals = (px[:, 0] << 16) | (px[:, 1] << 8) | px[:, 2]
            f.write("\n".join("%06x" % v for v in vals) + "\n")
    plus = ["w=%d" % sc["w"], "h=%d" % sc["h"], "frames=%d" % len(frames)] + sc.get("tb", [])
    if sc.get("eof", True):
        plus.append("eof")
    plus_args = " ".join("-testplusarg %s" % p for p in plus)
    cmd = ("source {s} >/dev/null && "
           "xvlog -sv {files} >xvlog.log 2>&1 && "
           "xelab tb_ec_core -s snap -timescale 1ns/1ps >xelab.log 2>&1 && "
           "xsim snap -R {plus} >xsim.log 2>&1").format(
        s=VIVADO_SETTINGS, files=" ".join('"%s"' % f for f in RTL + [TB]), plus=plus_args)
    r = subprocess.run(["bash", "-c", cmd], cwd=outdir)
    log = open(os.path.join(outdir, "xsim.log")).read() if os.path.exists(os.path.join(outdir, "xsim.log")) else ""
    if r.returncode != 0:
        for name in ("xvlog.log", "xelab.log", "xsim.log"):
            p = os.path.join(outdir, name)
            if os.path.exists(p):
                txt = open(p).read()
                if "ERROR" in txt:
                    print("\n".join(l for l in txt.splitlines() if "ERROR" in l)[:3000])
        return None, log
    return log, log


def read_hex(path, n=None):
    with open(path) as f:
        vals = [int(l, 16) for l in f if l.strip() and l[0] not in "/@"]
    return np.array(vals, dtype=np.int64)


def run(name, sc):
    outdir = os.path.join(VIDEO, "sim", "out", name)
    os.makedirs(outdir, exist_ok=True)
    frames = make_frames(sc)
    log, txt = run_xsim(outdir, frames, sc)
    if log is None:
        print("%-9s FAIL (simulation did not run, see %s)" % (name, outdir))
        return False
    status = [l for l in txt.splitlines() if l.startswith("status:")]
    framing_ok = "TB DONE, framing ok" in txt
    w, h = sc["w"], sc["h"]

    raw = read_hex(os.path.join(outdir, "out_pixels.mem"))
    hw = np.stack([(raw >> 16) & 255, (raw >> 8) & 255, raw & 255], axis=1).astype(np.uint8)
    ok = framing_ok and raw.size == len(frames) * w * h
    detail = ""
    if sc.get("compare", True) and ok:
        m = ec_model.CoreModel(**sc.get("model", {}))
        ref = [m.frame(fr) for fr in frames]
        hw_frames = hw.reshape(len(frames), h, w, 3)
        bad = [int(np.count_nonzero(np.any(hw_frames[i] != ref[i], axis=2))) for i in range(len(frames))]
        lut_hw = read_hex(os.path.join(outdir, "lut_out.mem"))
        # the last table the hardware made: the last frame only gets one if it was ended (eof)
        tables = int(status[0].split("tables ")[1].split()[0]) if status else len(frames)
        lut_bad = int(np.count_nonzero(lut_hw != np.array(m.luts[tables - 1])))
        ok = ok and sum(bad) == 0 and lut_bad == 0
        detail = "pixel mismatches per frame %s, lut mismatches %d" % (bad, lut_bad)
        # picture: input | model | hardware, last frame
        strip = np.concatenate([frames[-1], ref[-1], hw_frames[-1]], axis=1)
        Image.fromarray(strip).resize((strip.shape[1] * max(1, 384 // w), strip.shape[0] * max(1, 384 // w)),
                                      Image.NEAREST).save(os.path.join(outdir, "side_by_side.png"))
    elif ok:
        detail = "framing only"
    print("%-9s %s  %s" % (name, "PASS" if ok else "FAIL", detail))
    for l in status:
        print("          " + l)
    return ok


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("names", nargs="*")
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    if a.list:
        print("\n".join(SCENARIOS))
        return 0
    names = a.names or list(SCENARIOS)
    results = [run(n, SCENARIOS[n]) for n in names]
    print("%d/%d passed" % (sum(results), len(results)))
    return 0 if all(results) else 1


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""
run_dma_sim.py - regression for ec_dma_top (axi-lite + axi-stream + yuyv/xrgb + core) in xsim

  python3 video/sim/run_dma_sim.py            # all scenarios
  python3 video/sim/run_dma_sim.py yuyv_bp    # one

checks: every output beat vs the model (yuyv -> rgb -> core model -> yuyv), tlast positions
(slices), status registers and the lut readback over axi-lite. output in video/sim/out/dma_<name>/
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

RTL_DMA = RTL + [os.path.join(VIDEO, "rtl", f) for f in ("ec_regs.v", "ec_color.v", "ec_axis.v", "ec_dma_top.v")]
TB = os.path.join(VIDEO, "tb", "tb_ec_dma.sv")

SCENARIOS = {
    "xrgb":      dict(w=64, h=48, fmt=0, exp=[1.0, 0.5, 1.4], tb=["sync"]),
    "yuyv":      dict(w=64, h=48, fmt=1, exp=[1.0, 0.5, 1.4], tb=["sync"]),
    "yuyv_bp":   dict(w=64, h=48, fmt=1, exp=[1.0, 0.4, 1.2, 0.7], tb=["sync", "gaps", "bp", "slice=16"], slice=16),
    "features":  dict(w=64, h=48, fmt=1, exp=[1.0, 0.3, 0.3, 1.3],
                      tb=["sync", "alpha=180", "smooth=1", "split=30", "line", "bp"],
                      model=dict(alpha=180, smooth=1, split=30, line=True)),
    "xrgb_slice": dict(w=80, h=40, fmt=0, exp=[0.6, 1.0], tb=["sync", "slice=7", "bp"], slice=7),
}


def run(name, sc):
    outdir = os.path.join(VIDEO, "sim", "out", "dma_" + name)
    os.makedirs(outdir, exist_ok=True)
    w, h, fmt = sc["w"], sc["h"], sc["fmt"]
    frames = make_frames(sc)
    if fmt:
        beats = [ec_model.rgb_to_yuyv(f) for f in frames]
        rgb_in = [ec_model.yuyv_to_rgb(b, w, h) for b in beats]      # what the core really sees
    else:
        beats = [ec_model.rgb_to_xrgb(f) | np.uint32(0xFF000000) for f in frames]
        rgb_in = frames
    with open(os.path.join(outdir, "in_beats.mem"), "w") as f:
        for b in beats:
            f.write("\n".join("%08x" % int(v) for v in b) + "\n")

    plus = ["w=%d" % w, "h=%d" % h, "frames=%d" % len(frames), "fmt=%d" % fmt] + sc.get("tb", [])
    if os.environ.get("EC_DEBUG"):
        plus.append("debug")
    cmd = ("source {s} >/dev/null && xvlog -sv {files} >xvlog.log 2>&1 && "
           "xelab tb_ec_dma -s snap -timescale 1ns/1ps >xelab.log 2>&1 && xsim snap -R {plus} >xsim.log 2>&1").format(
        s=VIVADO_SETTINGS, files=" ".join('"%s"' % f for f in RTL_DMA + [TB]),
        plus=" ".join("-testplusarg %s" % p for p in plus))
    if subprocess.run(["bash", "-c", cmd], cwd=outdir).returncode != 0:
        for n in ("xvlog.log", "xelab.log", "xsim.log"):
            p = os.path.join(outdir, n)
            if os.path.exists(p):
                print("\n".join(l for l in open(p).read().splitlines() if "ERROR" in l)[:2000])
        print("%-10s FAIL (simulation did not run)" % name)
        return False

    out = read_hex(os.path.join(outdir, "out_beats.mem")).astype(np.uint32)
    m = ec_model.CoreModel(**sc.get("model", {}))
    ref_rgb = [m.frame(f) for f in rgb_in]
    if fmt:
        ref = np.concatenate([ec_model.rgb_to_yuyv(f) for f in ref_rgb])
    else:
        ref = np.concatenate([ec_model.rgb_to_xrgb(f) for f in ref_rgb])
    ok = out.size == ref.size
    bad = int(np.count_nonzero(out != ref)) if ok else -1

    # tlast every slice lines and at the end of each frame
    bpl = w // (2 if fmt else 1)
    sl = sc.get("slice", 0)
    exp_last = []
    for fi in range(len(frames)):
        for y in range(h):
            if y == h - 1 or (sl and (y % sl) == sl - 1 and True):
                exp_last.append(fi * h * bpl + (y + 1) * bpl - 1)
    exp_last = sorted(set(exp_last))
    got_last = [int(l) for l in open(os.path.join(outdir, "out_last.txt")).read().split()]
    last_ok = got_last == exp_last

    regs = dict(l.split() for l in open(os.path.join(outdir, "regs.txt")))
    lut_hw = read_hex(os.path.join(outdir, "lut_out.mem"))
    lut_ok = np.array_equal(lut_hw, np.array(m.luts[-1]))
    frames_reg = int(regs["020"], 16)
    size = int(regs["030"], 16)
    ok = ok and bad == 0 and last_ok and lut_ok and frames_reg == len(frames) \
        and (size & 0xFFF) == w and (size >> 16) == h
    print("%-10s %s  beat mismatches %d/%d, tlast %s, lut %s, regs: frames %d tables %d overruns %d size %dx%d stats %d cyc"
          % (name, "PASS" if ok else "FAIL", bad, ref.size, "ok" if last_ok else "WRONG", "ok" if lut_ok else "WRONG",
             frames_reg, int(regs["024"], 16), int(regs["028"], 16), size & 0xFFF, size >> 16,
             int(regs["02c"], 16) & 0xFFFF))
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

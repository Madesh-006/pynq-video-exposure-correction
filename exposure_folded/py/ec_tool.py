#!/usr/bin/env python3
"""
ec_tool.py  -  helper for the exposure correction RTL

  python ec_tool.py to_mem  photo.jpg                 -> v_values.mem  (+ lut_golden.mem)
  python ec_tool.py compare photo.jpg lut_out.mem     -> images + error numbers, sw vs hw

to_mem  : takes the image, resizes it (default 256x256, hw handles max 65536 pixels per frame), takes
          the V channel (HSV value = max(r,g,b)) and writes it one pixel per line (hex) for $readmemh.
          also writes lut_golden.mem = what the hardware SHOULD output (bit accurate model below),
          the testbench uses it for a pass/fail check if the file is there.
compare : reads the lut the testbench wrote (lut_out.mem), applies it to the V channel, puts H and S back,
          saves the corrected image, and compares with 2 software versions:
            1) bit accurate model of the rtl (same mitchell logs, same shifts)  -> should be 0 mismatches
            2) plain float math (exact log/exp/sqrt)                            -> shows the error of the
               mitchell approximation = the real "hardware vs software" error
"""
import argparse
import os
import sys
import numpy as np
from PIL import Image

NBINS = 256


# ----------------------------------------------------------------------------------------------
# bit accurate model of the rtl  (every line here mirrors a verilog module)
# ----------------------------------------------------------------------------------------------
def log16(x):
    """log_16.v : returns (log_val 32 bit, valid)"""
    if x == 0:
        return 0, False
    p = x.bit_length() - 1
    frac = (x << (16 - p)) & 0xFFFF
    return (p << 16) | frac, True


def antilog(l):
    """antilog_calc.v"""
    return (((0x10000 + (l & 0xFFFF)) << (l >> 16)) & 0xFFFFFFFF) if (l >> 16) < 32 else 0


def hw_model(hist):
    """histogram (256 ints) -> lut (256 ints, q16.16) exactly like exposure_top does"""
    pdf = [min(int(h), 0xFFFF) for h in hist]          # hist_unit saturates at 65535
    pmax, pmin = max(pdf), min(pdf)

    # pdf_w_l_v2
    pdf_w = []
    for l in pdf:
        d_maxmin = pmax - pmin if pmax > pmin else 0
        d_lmin = l - pmin if l > pmin else 0
        lg_maxmin, v1 = log16(d_maxmin)
        lg_lmin, v2 = log16(d_lmin)
        lg_max, v3 = log16(pmax)
        res = (lg_max + (lg_lmin >> 1) - (lg_maxmin >> 1)) & 0xFFFFFFFF
        pdf_w.append((antilog(res) >> 4) if (v1 and v2 and v3) else 0)

    # running sum (cum ram)
    cum, s = [], 0
    for w in pdf_w:
        s = (s + w) & 0xFFFFFFFF
        cum.append(s)
    total = cum[-1]
    den = total if total != 0 else 1                   # seq_div guard

    lut = []
    for k in range(NBINS):
        cdf = (cum[k] << 16) // den                    # seq_div: floor(num*65536/den), 17 bit
        # final_transformation
        lt, _ = log16(k)
        one_minus = 0x10000 - cdf
        inter = ((one_minus * lt) >> 16) & 0xFFFFFFFF
        a_k = antilog((cdf << 3) & 0xFFFFFFFF)
        a_i = antilog(inter)
        out = ((a_k * a_i) >> 16) & 0xFFFFFFFF
        lut.append(0 if k == 0 else out)
    return lut


# ----------------------------------------------------------------------------------------------
# float model: same algorithm, exact math
# ----------------------------------------------------------------------------------------------
def float_model(hist):
    """returns lut as floats in pixel units (0..256)"""
    pdf = np.minimum(np.asarray(hist, dtype=np.float64), 65535.0)
    pmax, pmin = pdf.max(), pdf.min()
    if pmax > pmin:
        pdf_w = pmax * np.sqrt((pdf - pmin) / (pmax - pmin))
    else:
        pdf_w = np.zeros(NBINS)
    total = pdf_w.sum()
    cdf = np.cumsum(pdf_w) / total if total > 0 else np.zeros(NBINS)
    k = np.arange(NBINS, dtype=np.float64)
    with np.errstate(divide="ignore", invalid="ignore"):
        T = 256.0 * (k / 256.0) ** (1.0 - cdf)
    T[0] = 0.0
    return T


# ----------------------------------------------------------------------------------------------
# image helpers
# ----------------------------------------------------------------------------------------------
def load_image(path, size):
    img = Image.open(path).convert("RGB")
    if size and img.size != (size, size):
        img = img.resize((size, size), Image.LANCZOS)
    if img.size[0] * img.size[1] > 65536:
        sys.exit("image has more than 65536 pixels, use --size 256 (hw frame limit)")
    return img


def split_hsv(img):
    h, s, v = img.convert("HSV").split()
    return h, s, np.array(v, dtype=np.uint8)


def rebuild(h, s, v_arr):
    v = Image.fromarray(v_arr.astype(np.uint8), "L")
    return Image.merge("HSV", (h, s, v)).convert("RGB")


def apply_lut_hw(v, lut_hw):
    lut8 = np.minimum(np.array(lut_hw, dtype=np.uint64) >> 16, 255).astype(np.uint8)   # >>16 then clip
    return lut8[v]


def apply_lut_float(v, lut_f):
    lut8 = np.minimum(np.floor(lut_f), 255).astype(np.uint8)
    return lut8[v]


def read_mem(path):
    vals = []
    with open(path) as f:
        for line in f:
            line = line.split("//")[0].strip()
            if not line or line.startswith("@"):
                continue
            if "x" in line.lower() or "z" in line.lower():
                sys.exit("%s has x/z in it -> the hardware output is not clean, check the sim" % path)
            vals.append(int(line, 16))
    return vals


def write_mem(path, vals, digits, binary=False):
    with open(path, "w") as f:
        for v in vals:
            f.write((format(int(v), "0%db" % (digits * 4)) if binary else format(int(v), "0%dx" % digits)) + "\n")


def metrics(a, b, name):
    a = a.astype(np.float64)
    b = b.astype(np.float64)
    d = np.abs(a - b)
    mse = np.mean((a - b) ** 2)
    psnr = float("inf") if mse == 0 else 10 * np.log10(255.0 ** 2 / mse)
    print("  %-14s MAE %.4f   RMSE %.4f   max %.0f   PSNR %s dB" %
          (name, d.mean(), np.sqrt(mse), d.max(), "inf" if psnr == float("inf") else "%.2f" % psnr))


# ----------------------------------------------------------------------------------------------
# commands
# ----------------------------------------------------------------------------------------------
def cmd_to_mem(a):
    img = load_image(a.image, a.size)
    _, _, v = split_hsv(img)
    n = v.size
    os.makedirs(a.outdir, exist_ok=True)
    p_v = os.path.join(a.outdir, "v_values.mem")
    write_mem(p_v, v.flatten(), 2, binary=a.bin)
    hist = np.bincount(v.flatten(), minlength=NBINS)
    p_g = os.path.join(a.outdir, "lut_golden.mem")
    write_mem(p_g, hw_model(hist), 8)
    img.save(os.path.join(a.outdir, "input_resized.png"))
    print("wrote %s  (%d pixels, %s)" % (p_v, n, "binary" if a.bin else "hex"))
    print("wrote %s  (bit accurate expected lut)" % p_g)
    print("V range %d..%d, mean %.1f" % (v.min(), v.max(), v.mean()))
    print("\nrun the sim with:  vvp sim.vvp +npix=%d%s" % (n, " +bin" if a.bin else ""))


def cmd_compare(a):
    img = load_image(a.image, a.size)
    h, s, v = split_hsv(img)
    hist = np.bincount(v.flatten(), minlength=NBINS)

    lut_hw = read_mem(a.lut)
    if len(lut_hw) != NBINS:
        sys.exit("expected 256 lut entries, found %d" % len(lut_hw))
    lut_bit = hw_model(hist)
    lut_flt = float_model(hist)

    os.makedirs(a.outdir, exist_ok=True)

    # 1) rtl vs bit accurate model
    mism = [k for k in range(NBINS) if lut_hw[k] != lut_bit[k]]
    print("\n[1] RTL vs bit-accurate python model of the same hardware")
    if not mism:
        print("  PASS - all 256 lut entries identical")
    else:
        print("  FAIL - %d / 256 entries differ, first few (bin, rtl, model):" % len(mism))
        for k in mism[:8]:
            print("    %3d  %08x  %08x" % (k, lut_hw[k], lut_bit[k]))

    # 2) lut error vs float
    hw_f = np.array(lut_hw, dtype=np.float64) / 65536.0
    err = np.abs(hw_f - lut_flt)
    used = hist > 0
    print("\n[2] LUT error, hardware vs float software (pixel levels, 0..256 scale)")
    print("  all bins  : mean %.3f   max %.3f  (at bin %d)" % (err.mean(), err.max(), int(err.argmax())))
    print("  used bins : mean %.3f   max %.3f   <- only intensities that really occur in the image" %
          (err[used].mean(), err[used].max()))
    rel = err[1:] / np.maximum(lut_flt[1:], 1.0)
    print("  relative  : mean %.2f %%   max %.2f %%  (mitchell log/antilog approximation, expected ~10-15 % worst case%)" %
          (100 * rel.mean(), 100 * rel.max()))

    # 3) image level
    v_hw = apply_lut_hw(v, lut_hw)
    v_sw = apply_lut_float(v, lut_flt)
    v_bit = apply_lut_hw(v, lut_bit)
    print("\n[3] corrected image (V channel, 8 bit) : hardware vs software")
    metrics(v_hw, v_sw, "hw vs float")
    metrics(v_hw, v_bit, "hw vs bit-model")
    metrics(v, v_hw, "input vs hw")
    rgb_hw = rebuild(h, s, v_hw)
    rgb_sw = rebuild(h, s, v_sw)
    print("  RGB (all channels):")
    metrics(np.array(rgb_hw), np.array(rgb_sw), "hw vs float")

    # save stuff
    img.save(os.path.join(a.outdir, "in.png"))
    rgb_hw.save(os.path.join(a.outdir, "out_hw.png"))
    rgb_sw.save(os.path.join(a.outdir, "out_sw.png"))
    diff = np.abs(np.array(rgb_hw, dtype=np.int16) - np.array(rgb_sw, dtype=np.int16)).max(axis=2)
    Image.fromarray(np.clip(diff * 8, 0, 255).astype(np.uint8)).save(os.path.join(a.outdir, "out_diff_x8.png"))
    w, hh = img.size
    sheet = Image.new("RGB", (3 * w, hh))
    for i, im in enumerate([img, rgb_sw, rgb_hw]):
        sheet.paste(im, (i * w, 0))
    sheet.save(os.path.join(a.outdir, "side_by_side.png"))
    print("\nsaved in %s/ : in.png out_sw.png out_hw.png out_diff_x8.png side_by_side.png (input | software | hardware)" % a.outdir)

    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        k = np.arange(NBINS)
        fig, ax = plt.subplots(1, 2, figsize=(10, 4))
        ax[0].plot(k, lut_flt, label="software (float)")
        ax[0].plot(k, hw_f, "--", label="hardware")
        ax[0].plot(k, k, ":", label="identity")
        ax[0].set_title("transformation LUT"); ax[0].set_xlabel("input V"); ax[0].legend()
        ax[1].plot(k, hw_f - lut_flt); ax[1].set_title("hw - sw (pixel levels)"); ax[1].set_xlabel("input V")
        fig.tight_layout(); fig.savefig(os.path.join(a.outdir, "lut_plot.png"), dpi=110)
    except Exception:
        pass   # plot is optional


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = ap.add_subparsers(dest="cmd", required=True)

    p = sp.add_parser("to_mem", help="image -> v_values.mem (+ lut_golden.mem)")
    p.add_argument("image")
    p.add_argument("--size", type=int, default=256, help="resize to size x size (default 256)")
    p.add_argument("--outdir", default=".")
    p.add_argument("--bin", action="store_true", help="write binary (for $readmemb) instead of hex")
    p.set_defaults(fn=cmd_to_mem)

    p = sp.add_parser("compare", help="hardware lut -> images + errors vs software")
    p.add_argument("image", help="same image + --size you gave to to_mem")
    p.add_argument("lut", help="lut_out.mem written by the testbench")
    p.add_argument("--size", type=int, default=256)
    p.add_argument("--outdir", default="results")
    p.set_defaults(fn=cmd_compare)

    a = ap.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()

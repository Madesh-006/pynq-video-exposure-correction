"""
ec_model.py - bit accurate model of video/rtl/ec_core.v (and float reference)

every step mirrors one piece of rtl:
  histogram      ec_hist.v       counts of V = max(r,g,b), saturating at 2^22-1
  scaling        ec_stats.v      bins = min(count >> shift, 65535), auto shift = max(0, bitlen(npix)-16)
  lut            exposure_folded hw_model (pdf_w_l_v2, seq_div, final_transformation), q16.16
  gain           ec_stats.v      lut[k] // (k << 6) -> q8.10, gain[0] = 1.0
  strength       ec_stats.v      (g*alpha + 1024*(256-alpha)) >> 8
  smoothing      ec_stats.v      s = g << 8 ; s += (target - s) >> k  (k = 0 or first table: s = target)
  remap          ec_core.v       c' = min((c*gain[V] + 512) >> 10, 255), split screen / line / bypass

frame timing: the table computed from frame n is used from frame n+lag on (identity before that).
lag = 1 when the end of a frame is signalled (in_eof) and the stats finish in the blanking,
lag = 2 when the frame only ends with the next sof (the stats then run during frame n+1).
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "exposure_folded", "py"))
from ec_tool import hw_model  # noqa: E402  (the folded core's lut model, unchanged)

HIST_MAX = (1 << 22) - 1
G_ONE = 1024
G_MAX = (1 << 19) - 1


def auto_shift(npix):
    return max(0, int(npix).bit_length() - 16)


def v_channel(rgb):
    return rgb.max(axis=2)


def histogram(v):
    return np.minimum(np.bincount(v.ravel(), minlength=256), HIST_MAX)


def lut_from_hist(hist, shift):
    h16 = np.minimum(np.asarray(hist, dtype=np.int64) >> shift, 0xFFFF)
    return hw_model([int(x) for x in h16])


def gain_from_lut(lut):
    g = [G_ONE] + [min(int(lut[k]) // (k << 6), G_MAX) for k in range(1, 256)]
    return np.array(g, dtype=np.int64)


def blend(g, alpha):
    alpha = min(int(alpha), 256)
    return (g * alpha + G_ONE * (256 - alpha)) >> 8


def remap(rgb, gain, enable=True, split=0, line=False):
    rgb = np.asarray(rgb, dtype=np.uint8)
    if not enable:
        out = rgb.copy()
    else:
        g = gain[v_channel(rgb)]
        out = np.minimum((rgb.astype(np.int64) * g[..., None] + 512) >> 10, 255).astype(np.uint8)
        if split:
            out[:, :split] = rgb[:, :split]
    if line and split:
        for x in (split - 1, split):
            if 0 <= x < rgb.shape[1]:
                out[:, x] = 255
    return out


class CoreModel:
    """feed frames in order, get the corrected frames the rtl produces"""

    def __init__(self, alpha=256, smooth=0, auto=True, shift=0, enable=True, split=0, line=False, lag=1):
        self.alpha, self.smooth, self.auto, self.shift = alpha, smooth, auto, shift
        self.enable, self.split, self.line = enable, split, line
        self.gain = np.full(256, G_ONE, dtype=np.int64)     # active table (identity after reset)
        self.pending = []                                    # tables computed, not active yet
        self.lag = lag
        self.state = None                                    # smoothing state, gain << 8
        self.lut = None
        self.luts = []
        self.tables = 0

    def frame(self, rgb):
        out = remap(rgb, self.gain, self.enable, self.split, self.line)
        hist = histogram(v_channel(rgb))
        shift = auto_shift(rgb.shape[0] * rgb.shape[1]) if self.auto else self.shift
        self.lut = lut_from_hist(hist, shift)
        self.luts.append(self.lut)
        tgt = blend(gain_from_lut(self.lut), self.alpha) << 8
        if self.state is None or self.smooth == 0:
            self.state = tgt
        else:
            self.state = self.state + ((tgt - self.state) >> self.smooth)
        self.pending.append(self.state >> 8)
        if len(self.pending) >= self.lag:
            self.gain = self.pending.pop(0)
        self.tables += 1
        return out


def float_reference(rgb, alpha=1.0):
    """same algorithm in float (exact log/exp/sqrt, exact division), for the hw vs sw error"""
    v = v_channel(rgb)
    hist = np.bincount(v.ravel(), minlength=256).astype(np.float64)
    pmax, pmin = hist.max(), hist.min()
    w = pmax * np.sqrt((hist - pmin) / (pmax - pmin)) if pmax > pmin else np.zeros(256)
    cdf = np.cumsum(w) / w.sum() if w.sum() > 0 else np.zeros(256)
    k = np.arange(256, dtype=np.float64)
    with np.errstate(divide="ignore", invalid="ignore"):
        lut = 256.0 * (k / 256.0) ** (1.0 - cdf)
        gain = np.where(k > 0, lut / np.maximum(k, 1), 1.0)
    gain = alpha * gain + (1.0 - alpha)
    return np.clip(rgb.astype(np.float64) * gain[v][..., None], 0, 255)


# ----------------------------------------------------------------------------------------------
# dma path pixel formats (ec_axis.v / ec_color.v), same integer math as the rtl
# ----------------------------------------------------------------------------------------------
def yuv_to_rgb(y, u, v):
    y, du, dv = (np.asarray(a, dtype=np.int64) for a in (y, u, v))
    du, dv = du - 128, dv - 128
    r = y + ((22970 * dv + 8192) >> 14)
    g = y - ((5638 * du + 11700 * dv + 8192) >> 14)
    b = y + ((29032 * du + 8192) >> 14)
    return np.clip(np.stack([r, g, b], axis=-1), 0, 255).astype(np.uint8)


def rgb_to_yuv(rgb):
    r, g, b = (rgb[..., i].astype(np.int64) for i in range(3))
    y = (4899 * r + 9617 * g + 1868 * b + 8192) >> 14
    u = ((-2765 * r - 5427 * g + 8192 * b + 8192) >> 14) + 128
    v = ((8192 * r - 6860 * g - 1332 * b + 8192) >> 14) + 128
    return np.clip(np.stack([y, u, v], axis=-1), 0, 255).astype(np.int64)


def yuyv_to_rgb(beats, w, h):
    """beats: uint32 per pixel pair, bytes y0 u y1 v (little endian) -> rgb frame"""
    b = np.asarray(beats, dtype=np.uint32).reshape(h, w // 2)
    y0, u, y1, v = b & 255, (b >> 8) & 255, (b >> 16) & 255, (b >> 24) & 255
    y = np.stack([y0, y1], axis=-1).reshape(h, w)
    return yuv_to_rgb(y, np.repeat(u, 2, axis=1), np.repeat(v, 2, axis=1))


def rgb_to_yuyv(rgb):
    """rgb frame -> beats, u/v = rounded mean of the pair (ec_axis.v)"""
    yuv = rgb_to_yuv(rgb)
    a, c = yuv[:, 0::2], yuv[:, 1::2]
    u = (a[..., 1] + c[..., 1] + 1) >> 1
    v = (a[..., 2] + c[..., 2] + 1) >> 1
    return ((v << 24) | (c[..., 0] << 16) | (u << 8) | a[..., 0]).astype(np.uint32).ravel()


def bgr_to_yuyv(bgr):
    """for the laptop: opencv bgr frame -> yuyv beats with the same math the fpga uses"""
    return rgb_to_yuyv(bgr[..., ::-1])


def xrgb_to_rgb(beats, w, h):
    b = np.asarray(beats, dtype=np.uint32).reshape(h, w)
    return np.stack([(b >> 16) & 255, (b >> 8) & 255, b & 255], axis=-1).astype(np.uint8)


def rgb_to_xrgb(rgb):
    r, g, b = (rgb[..., i].astype(np.uint32) for i in range(3))
    return ((r << 16) | (g << 8) | b).ravel()


def preview_yuyv(rgb):
    """ec_preview.v: 2x2 box average ((sum + 2) >> 2) of the corrected frame, then yuyv beats"""
    s = rgb.astype(np.int64)
    s = s[0::2, 0::2] + s[0::2, 1::2] + s[1::2, 0::2] + s[1::2, 1::2]
    return rgb_to_yuyv(((s + 2) >> 2).astype(np.uint8))

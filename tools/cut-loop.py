#!/usr/bin/env python3
"""Cut a seamless, bar-aligned loop out of a longer song (0.7.0 audio, docs/AI_ASSETS.md).

    python3 tools/cut-loop.py SONG.(wav|mp3|ogg) OUT.ogg [--bars 8] [--beats-per-bar 4] [--bpm 112] [--xfade 0.05] [--json OUT.json]

Needs ffmpeg and numpy. Steps: decode to mono, estimate the tempo (or take --bpm), find the beat grid from the onset
envelope, then try every beat-aligned start in the first two thirds of the song and keep the one whose loop seam is smoothest
(the audio just before the loop end continues into the loop start). The tail is cross-faded with the audio that precedes the
start, so the wrap point has no click. Writes Ogg Vorbis plus a small JSON ({bpm, bars, seconds, start}) in the shape of
godot/audio/music/music.json. This is a starting point: listen to the result.

EXPERIMENTAL. First try (2026-12-05) on the Flow Music menu theme: the tempo estimate (73 BPM) did not match the prompt (112 BPM), and a
scan from 100 to 146 BPM found no seam error below 0.6 (1.0 = no similarity), so the song does not repeat sample-accurately and no
automatic cut could be trusted. Use it to propose cut points, then check by ear."""
import argparse, json, subprocess, sys
import numpy as np

SR = 22050

def decode(path, sr):
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-f", "f32le", "-ac", "1", "-ar", str(sr), "-"], check=True, capture_output=True).stdout
    return np.frombuffer(raw, dtype=np.float32)

def onset_env(y, hop=512, win=1024):
    n = (len(y) - win) // hop
    frames = np.lib.stride_tricks.as_strided(y, shape=(n, win), strides=(y.strides[0] * hop, y.strides[0]))
    spec = np.abs(np.fft.rfft(frames * np.hanning(win), axis=1))
    flux = np.maximum(0, np.diff(np.log1p(spec * 10), axis=0)).sum(axis=1)
    return flux - flux.mean(), hop

def tempo(env, hop, sr, lo=70, hi=170):
    ac = np.correlate(env, env, "full")[len(env) - 1:]
    best, bv = None, -1
    for bpm in np.arange(lo, hi, 0.25):
        lag = 60.0 / bpm * sr / hop
        i = int(round(lag))
        if i + 1 >= len(ac): continue
        v = ac[i] + 0.5 * ac[min(len(ac) - 1, 2 * i)]            # a beat and the bar-ish multiple both count
        if v > bv: best, bv = bpm, v
    return float(best)

def beat_phase(env, hop, sr, bpm):
    period = 60.0 / bpm * sr / hop
    best, bv = 0.0, -1
    for ph in np.arange(0, period, 0.5):
        idx = (np.arange(ph, len(env), period)).astype(int)
        v = env[idx[idx < len(env)]].sum()
        if v > bv: best, bv = ph, v
    return best * hop / sr, period * hop / sr                    # first beat time (s), beat length (s)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("song"); ap.add_argument("out")
    ap.add_argument("--bars", type=int, default=8); ap.add_argument("--beats-per-bar", type=int, default=4)
    ap.add_argument("--bpm", type=float, default=0); ap.add_argument("--xfade", type=float, default=0.05)
    ap.add_argument("--json", default="")
    a = ap.parse_args()
    y = decode(a.song, SR)
    env, hop = onset_env(y)
    bpm = a.bpm or tempo(env, hop, SR)
    t0, beat = beat_phase(env, hop, SR, bpm)
    bar = beat * a.beats_per_bar
    length = bar * a.bars
    xf = int(a.xfade * SR)
    best = None
    k = 0
    while True:
        s = t0 + k * bar
        k += 1
        if s < 1.0: continue
        if s + length + 1.0 > len(y) / SR * 0.67 + length: break
        si, li = int(s * SR), int(length * SR)
        if si + li + xf > len(y): break
        a_end = y[si + li - 2048: si + li]                       # what plays just before the wrap
        b_start = y[si: si + 2048]                               # what plays just after it
        pre = y[si - 2048: si]                                   # what actually preceded the start in the song
        # smooth seam: the end of the loop should look like the audio that preceded the start
        err = float(np.mean((a_end - pre) ** 2) / (np.mean(pre ** 2) + 1e-9))
        score = err
        if best is None or score < best[0]: best = (score, si, li)
    if best is None: sys.exit("song too short for this many bars")
    _, si, li = best
    seg = y[si: si + li].copy()
    fade = np.linspace(0, 1, xf)
    pre = y[si - xf: si]
    seg[-xf:] = seg[-xf:] * np.cos(fade * np.pi / 2) + pre * np.sin(fade * np.pi / 2)
    peak = float(np.max(np.abs(seg))) or 1.0
    seg = seg / peak * 0.89
    # write via ffmpeg at the song's own rate for quality: re-decode stereo at 44.1k and apply the same cut
    st = subprocess.run(["ffmpeg", "-v", "error", "-i", a.song, "-f", "f32le", "-ac", "2", "-ar", "44100", "-"], check=True, capture_output=True).stdout
    y2 = np.frombuffer(st, dtype=np.float32).reshape(-1, 2)
    k = 44100 / SR
    s2, l2, x2 = int(si * k), int(li * k), int(xf * k)
    seg2 = y2[s2: s2 + l2].copy()
    f2 = np.linspace(0, 1, x2)[:, None]
    seg2[-x2:] = seg2[-x2:] * np.cos(f2 * np.pi / 2) + y2[s2 - x2: s2] * np.sin(f2 * np.pi / 2)
    seg2 = seg2 / (float(np.max(np.abs(seg2))) or 1.0) * 0.89
    subprocess.run(["ffmpeg", "-y", "-v", "error", "-f", "f32le", "-ac", "2", "-ar", "44100", "-i", "-", "-c:a", "libvorbis", "-q:a", "5", a.out],
                   input=seg2.astype(np.float32).tobytes(), check=True)
    info = {"bpm": round(bpm, 3), "bars": a.bars, "seconds": round(l2 / 44100, 4), "start": round(s2 / 44100, 3), "seam_error": round(best[0], 4)}
    print(json.dumps(info))
    if a.json: json.dump(info, open(a.json, "w"), indent=2)

if __name__ == "__main__":
    main()

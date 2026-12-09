#!/usr/bin/env python3
"""Join a Notes session's kept chunks into mic.wav (and mac.wav if present).

Usage: notes-kept-audio-join.py <session folder> <out dir>

Reads <session>/kept-audio/NNNNN.wav (mic) and NNNNN.mac.wav (Mac) in numeric
order. The output is for `lsbench speakers` / `lsbench speaker-engines`.
"""
import re
import sys
import wave
from pathlib import Path


def join(files, out):
    params = None
    with wave.open(str(out), "wb") as dst:
        for f in files:
            with wave.open(str(f), "rb") as src:
                p = src.getparams()[:3]
                if params is None:
                    params = p
                    dst.setparams(src.getparams())
                elif p != params:
                    sys.exit(f"{f.name}: format {p} differs from {params}")
                dst.writeframes(src.readframes(src.getnframes()))


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    kept = Path(sys.argv[1]) / "kept-audio"
    out = Path(sys.argv[2])
    if not kept.is_dir():
        sys.exit(f"no kept-audio folder in {sys.argv[1]}")
    out.mkdir(parents=True, exist_ok=True)
    mic, mac = {}, {}
    for f in kept.iterdir():
        m = re.fullmatch(r"(\d+)(\.mac)?\.wav", f.name)
        if m:
            (mac if m.group(2) else mic)[int(m.group(1))] = f
    for name, tracks in (("mic.wav", mic), ("mac.wav", mac)):
        if tracks:
            join([tracks[k] for k in sorted(tracks)], out / name)
            print(f"{out / name}: {len(tracks)} chunks")
    if not mic and not mac:
        sys.exit("no chunks found")


if __name__ == "__main__":
    main()

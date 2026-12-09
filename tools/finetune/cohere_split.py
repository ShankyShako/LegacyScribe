"""Split the read-aloud calibration lines into train / held-out fixture folders for the Cohere LoRA spike.

Writes <data root>/finetune/cohere/sets/{train,heldout}/ as symlinks to calibration/<id>.wav + .txt
(an lsbench fixture folder each) and split.json. Fixed seed, so reruns give the same split.
fixtures/me (the natural-speech eval set) is never touched.
"""
import argparse, json, random
from pathlib import Path

ROOT = Path.home() / "Library/Application Support/LegacyScribe"

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--heldout", type=int, default=18)
    a = ap.parse_args()
    cal = ROOT / "calibration"
    ids = sorted(p.stem for p in cal.glob("*.wav") if (cal / f"{p.stem}.txt").exists())
    rng = random.Random(a.seed)
    shuffled = ids[:]
    rng.shuffle(shuffled)
    held, train = sorted(shuffled[: a.heldout]), sorted(shuffled[a.heldout :])
    out = ROOT / "finetune/cohere/sets"
    for name, group in (("train", train), ("heldout", held)):
        d = out / name
        d.mkdir(parents=True, exist_ok=True)
        for old in d.iterdir():
            old.unlink()
        for i in group:
            for ext in ("wav", "txt"):
                (d / f"{i}.{ext}").symlink_to(cal / f"{i}.{ext}")
    # Train order for the learning curve: 25/50/100% take a prefix of this shuffled list.
    order = [i for i in shuffled[a.heldout :]]
    (out / "split.json").write_text(json.dumps({"seed": a.seed, "train": train, "heldout": held, "train_order": order}, indent=1))
    print(f"{len(train)} train, {len(held)} held out -> {out}")

if __name__ == "__main__":
    main()

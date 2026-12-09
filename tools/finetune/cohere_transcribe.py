"""Transcribe an lsbench fixture folder with the Python (mlx-audio 0.5.9) Cohere model and compare with an
lsbench --json run: per clip, whether the text is identical, and the corpus WER (lsbench's normalization).

  python -I cohere_transcribe.py --model <dir> --fixtures <dir> [--lsbench run.json] [--limit N] [--json out.json]
"""
import argparse, json, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cohere_common as C


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", type=Path, default=C.BASE)
    ap.add_argument("--fixtures", type=Path, required=True)
    ap.add_argument("--lsbench", type=Path)
    ap.add_argument("--limit", type=int)
    ap.add_argument("--json", type=Path)
    a = ap.parse_args()
    model, tok, _ = C.load_model(a.model)
    swift = {}
    if a.lsbench:
        swift = {f["fixture"]: f["hypothesis"] for f in json.loads(a.lsbench.read_text())["fixtures"]}
    errs = words = same = 0
    rows = []
    items = C.clips(a.fixtures)[: a.limit]
    for name, wav, ref in items:
        t = time.time()
        hyp = C.transcribe(model, tok, C.read_wav(wav))
        dt = time.time() - t
        e, n = C.edit_errors(ref, hyp) if ref else (0, 0)
        errs += e; words += n
        match = swift.get(name) == hyp if swift else None
        same += bool(match)
        rows.append({"fixture": name, "hypothesis": hyp, "reference": ref, "errors": e, "words": n, "swift_identical": match})
        print(f"{name:14s} {dt*1000:6.0f} ms  err {e}/{n}  {'same as Swift' if match else ('DIFFERS: ' + str(swift.get(name)) if swift else '')}\n    {hyp}")
    print(f"\ncorpus WER {100*errs/max(words,1):.2f}%  ({errs}/{words})" + (f"  identical to Swift {same}/{len(items)}" if swift else ""))
    if a.json:
        a.json.write_text(json.dumps({"wer": errs / max(words, 1), "fixtures": rows}, indent=1))


if __name__ == "__main__":
    main()

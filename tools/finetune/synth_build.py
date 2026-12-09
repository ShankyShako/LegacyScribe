"""Flatten generated dictations, drop near-duplicates and anything overlapping the eval or valid sets, split.

usage: synth_build.py raw.jsonl pool.jsonl eval.jsonl OUT_DIR [--seed 21]

A dictation is dropped when over 10% of its 8-word runs already appear in kept dictations (dedup; a
single shared stock phrase is fine), when it shares any 8-word run with the 40 eval or 30 valid
transcripts (contamination), or when it narrates the speech engine ("the engine heard X as Y")
outside the speech-recognition topic (the generator describing a trait instead of acting it out). The rest is shuffled with the seed and split:
100 synth-eval (never trained on), 1,000 DPO pool, the rest SFT. Writes OUT_DIR/items.jsonl (id, text,
split, spec, questions, points) and OUT_DIR/samples.jsonl (lsbench "clean" samples, same order).
"""
import json, os, random, re, sys

args = sys.argv[1:]
seed = 21
if "--seed" in args:
    i = args.index("--seed"); seed = int(args[i + 1]); del args[i:i + 2]
raw_path, pool_path, eval_path, out = args

def grams(text, n=8):
    w = re.findall(r"[\w']+", text.lower())
    return {" ".join(w[i:i + n]) for i in range(len(w) - n + 1)}

pool = [json.loads(l) for l in open(pool_path)]
valid = random.Random(16).sample(pool, 30)  # build_dataset.py's valid split
held = [json.loads(l)["transcript"] for l in open(eval_path)] + [p["transcript"] for p in valid]
held_grams = set().union(*(grams(t) for t in held))

NARRATED = re.compile(r"\b(misheard|mis-heard|the engine|speech engine|speech-to-text|transcri\w*|speech recognition)\b", re.I)
items, seen, counts = [], set(), {"generated": 0, "empty": 0, "duplicate": 0, "contaminated": 0, "narrated": 0}
for line in open(raw_path):
    r = json.loads(line)
    for k, (spec, d) in enumerate(zip(r["specs"], r["dictations"])):
        counts["generated"] += 1
        text = str(d.get("text", "")).strip().strip('"“”').strip()
        if len(text.split()) < 3:
            counts["empty"] += 1; continue
        g = grams(text)
        if g & held_grams:
            counts["contaminated"] += 1; continue
        if "speech recognition" not in spec["topic"] and NARRATED.search(text):
            counts["narrated"] += 1; continue
        if len(g & seen) > 0.10 * len(g):
            counts["duplicate"] += 1; continue
        seen |= g
        items.append({"id": f"{r['id']}-{k}", "text": text, "spec": spec,
                      "questions": int(d.get("questions") or 0), "points": int(d.get("points") or 1)})

random.Random(seed).shuffle(items)
for i, it in enumerate(items):
    it["split"] = "synth-eval" if i < 100 else "dpo" if i < 1100 else "sft"
os.makedirs(out, exist_ok=True)
with open(os.path.join(out, "items.jsonl"), "w") as f, open(os.path.join(out, "samples.jsonl"), "w") as s:
    for it in items:
        f.write(json.dumps(it) + "\n")
        s.write(json.dumps({"mode": "clean", "transcript": it["text"], "reference": ""}) + "\n")
counts["kept"] = len(items)
counts.update({sp: sum(it["split"] == sp for it in items) for sp in ("sft", "dpo", "synth-eval")})
print(counts)

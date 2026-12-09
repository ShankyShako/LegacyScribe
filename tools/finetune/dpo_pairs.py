"""Build the DPO preference pairs from the screened candidates and the judge's verdicts (synth-dpo-plan.md §4).

usage: dpo_pairs.py SCREENED.jsonl JUDGED.jsonl OUT_DIR [--valid 0.1] [--seed 16]

One pair per dictation. rejected = a student candidate with a verified fault (one the code checks also flagged
first, then the one with most faults); chosen = a fault-free, code-clean student candidate the judge answered
for (no verified or unverified fault: on-policy), the one closest in length to the rejected one, else the
teacher's label. A candidate whose judged text hash doesn't match the screened one is ignored.
The mean chosen/rejected word-count ratio is logged; when it is more than 15% off 1, pairs are dropped from
the side that pulls it away (largest ratios first) until it is within 15%, since DPO would otherwise just
learn "longer" or "shorter". Then 10% (seed 16) are held out. OUT_DIR/{train,valid}.jsonl hold
{"system", "prompt", "chosen", "rejected"}: system and prompt are exactly the SFT data's system line and user
turn (the transcript), chosen/rejected the plain answer text with no think block.
"""
import json, os, random, sys
from collections import Counter

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from dpo_judge import text_hash
from textstats import words

SYSTEM = "Rewrite this dictation as clean written text."


def main():
    args = sys.argv[1:]

    def option(name, default, cast):
        if name in args:
            i = args.index(name); v = cast(args[i + 1]); del args[i:i + 2]; return v
        return default

    valid_frac = option("--valid", 0.1, float)
    seed = option("--seed", 16, int)
    screened_path, judged_path, out_dir = args

    entries = [json.loads(l) for l in open(screened_path)]
    judged = {}
    for line in open(judged_path):
        if line.strip():
            j = json.loads(line)
            judged[j["id"]] = j  # a later line wins
    stats = Counter()
    pairs = []
    for e in entries:
        j = judged.get(e["id"])
        if not j:
            stats["not judged"] += 1
            continue
        stats["judged by " + j["backend"]] += 1
        verdict = {}
        for c in j["candidates"]:
            cand = e["candidates"][c["i"]] if c["i"] < len(e["candidates"]) else None
            if cand is None or text_hash(cand["text"]) != c.get("sha"):
                stats["verdict ignored (candidate changed)"] += 1
                continue
            verdict[c["i"]] = c
        faulty = [(c, e["candidates"][i]) for i, c in verdict.items() if c["judged"] and c["faults"] and e["candidates"][i]["text"]]
        for c, _ in faulty:
            for f in c["faults"]:
                stats["fault " + f["type"]] += 1
        clean = [e["candidates"][i] for i, c in verdict.items()
                 if c["judged"] and not c["faults"] and not c["unverified"] and not e["candidates"][i]["flags"] and e["candidates"][i]["text"]]
        stats["unverified claims dropped"] += sum(len(c["unverified"]) for c in verdict.values())
        if not faulty:
            stats["no verified fault"] += 1
            continue
        faulty.sort(key=lambda cc: (not cc[1]["flags"], -len(cc[0]["faults"]), cc[1]["i"]))
        bad = faulty[0][1]
        if bad["flags"]:
            stats["rejected also code-flagged"] += 1
        if clean:
            good = min(clean, key=lambda g: (abs(len(words(g["text"])) - len(words(bad["text"]))), "greedy" not in g["sources"], g["i"]))
            source = "student"
        else:
            good = {"text": e["teacher"].strip(), "sources": ["teacher"]}
            source = "teacher"
            if not good["text"] or " ".join(good["text"].split()) == " ".join(bad["text"].split()):
                stats["teacher label unusable"] += 1
                continue
        stats["chosen from " + source] += 1
        pairs.append({"id": e["id"], "system": SYSTEM, "prompt": e["text"], "chosen": good["text"].strip(), "rejected": bad["text"].strip(),
                      "source": source})

    def ratio(p):
        return len(words(p["chosen"])) / max(len(words(p["rejected"])), 1)

    def mean_ratio(ps):
        return sum(ratio(p) for p in ps) / len(ps)

    print(dict(sorted(stats.items())))
    print(f"{len(entries)} dictations, {len(pairs)} pairs; chosen is the teacher's label in "
          f"{sum(p['source'] == 'teacher' for p in pairs)} ({100 * sum(p['source'] == 'teacher' for p in pairs) / max(len(pairs), 1):.0f}%)")
    if not pairs:
        sys.exit("no pairs: nothing to train on")
    print(f"mean chosen/rejected word ratio {mean_ratio(pairs):.3f}")
    before = len(pairs)
    while len(pairs) > 2 and abs(mean_ratio(pairs) - 1) > 0.15:
        pairs.remove(max(pairs, key=ratio) if mean_ratio(pairs) > 1 else min(pairs, key=ratio))
    if len(pairs) != before:
        print(f"ratio off by more than 15%: dropped {before - len(pairs)} extreme pairs, mean now {mean_ratio(pairs):.3f}")
    if before and len(pairs) < 0.5 * before:
        print("WARNING: dropped over half the pairs to balance lengths")

    rng = random.Random(seed)
    order = list(range(len(pairs)))
    rng.shuffle(order)
    n_valid = max(1, round(valid_frac * len(pairs))) if len(pairs) > 1 else 0
    valid_idx = set(order[:n_valid])
    os.makedirs(out_dir, exist_ok=True)
    counts = {}
    for name, keep in (("train", [p for k, p in enumerate(pairs) if k not in valid_idx]), ("valid", [p for k, p in enumerate(pairs) if k in valid_idx])):
        with open(os.path.join(out_dir, name + ".jsonl"), "w") as f:
            for p in keep:
                f.write(json.dumps({"system": p["system"], "prompt": p["prompt"], "chosen": p["chosen"], "rejected": p["rejected"]}) + "\n")
        counts[name] = len(keep)
    print(counts, "-> " + out_dir)
    if not 150 <= len(pairs) <= 400:
        print(f"note: the plan expected 150-400 pairs, got {len(pairs)}")


if __name__ == "__main__":
    main()

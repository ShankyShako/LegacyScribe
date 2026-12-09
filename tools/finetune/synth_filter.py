"""Keep the teacher labels that pass the spec's checks (synth-dpo-plan.md §2) and build the SFT dataset.

usage: synth_filter.py items.jsonl labels.jsonl DATA_PARA OUT_DIR [--kept kept.jsonl] [--seed 21]

A label is dropped when: the answer was cut off or is empty; the input has 10+ words and the answer's
word count is outside 0.35–1.25× of it; more than 10% of the answer's content words (at least 1)
appear nowhere in the input; it has fewer "?" than the questions the dictation asks; or the input is
fluent and the answer is over 15% WER from it. Drop counts are printed per reason (a label can fail
several) and by first failing reason.

OUT_DIR/train.jsonl = DATA_PARA/train.jsonl twice + every kept SFT label, shuffled with the seed, in
build_dataset.py's chat format; OUT_DIR/valid.jsonl = DATA_PARA/valid.jsonl unchanged. --kept writes
every kept label of any split ({"id", "split", "text", "output"}), for the DPO step's teacher fallback.

excluded.json beside DATA_PARA (if present) is honoured: its "synth_items" are skipped, and real lines whose
dictation is in its "dictations" (matched by transcript through pool.jsonl) are left out of train.jsonl.
"""
import json, os, random, shutil, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from textstats import content, new_content, words

SYSTEM = "Rewrite this dictation as clean written text."

args = sys.argv[1:]
kept_path, seed = None, 21
if "--kept" in args:
    i = args.index("--kept"); kept_path = args[i + 1]; del args[i:i + 2]
if "--seed" in args:
    i = args.index("--seed"); seed = int(args[i + 1]); del args[i:i + 2]
items_path, labels_path, para, out = args

def distance(a, b):
    prev = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        cur = [i]
        for j, y in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x != y)))
        prev = cur
    return prev[-1]

def faults(item, label):
    text, answer = item["text"], (label.get("output") or "").strip()
    if label.get("finish") != "stop" or not answer:
        return ["cut off or empty"]
    found = []
    n_in, n_out = len(words(text)), len(words(answer))
    if n_in >= 10 and not 0.35 <= n_out / n_in <= 1.25:
        found.append("length ratio")
    if len(new_content(answer, text)) > max(1, 0.10 * len(content(answer))):
        found.append("new content words")
    if answer.count("?") < item.get("questions", 0):
        found.append("questions lost")
    if item["spec"]["messiness"] == "fluent" and distance(words(answer), words(text)) > 0.15 * max(n_in, 1):
        found.append("fluent rewritten")
    return found

root = os.path.dirname(os.path.abspath(para))
excluded = {"dictations": [], "synth_items": []}
if os.path.exists(os.path.join(root, "excluded.json")):
    excluded = json.load(open(os.path.join(root, "excluded.json")))
skip_items = set(excluded.get("synth_items", []))
skip_ids = set(excluded.get("dictations", []))
skip_text = {p["transcript"] for p in map(json.loads, open(os.path.join(root, "pool.jsonl"))) if p["id"] in skip_ids} \
    if skip_ids else set()

items = {it["id"]: it for it in map(json.loads, open(items_path)) if it["id"] not in skip_items}
if skip_items:
    print(f"excluded: {len(skip_items)} synthetic items (excluded.json)")
labels = {l["id"]: l for l in map(json.loads, open(labels_path))}
missing = [i for i in items if i not in labels]
if missing:
    print(f"warning: {len(missing)} items have no label yet")

any_reason, first_reason, kept = {}, {}, []
fluent_total = fluent_dropped = 0
for iid, item in items.items():
    if iid not in labels:
        continue
    found = faults(item, labels[iid])
    fluent = item["spec"]["messiness"] == "fluent"
    fluent_total += fluent
    if found:
        fluent_dropped += fluent
        first_reason[found[0]] = first_reason.get(found[0], 0) + 1
        for r in found:
            any_reason[r] = any_reason.get(r, 0) + 1
    else:
        kept.append({"id": iid, "split": item["split"], "text": item["text"], "output": labels[iid]["output"].strip()})

labelled = len(items) - len(missing)
print(f"labelled {labelled}, kept {len(kept)} ({100 * len(kept) / max(labelled, 1):.0f}%)")
print("dropped, any reason:  ", dict(sorted(any_reason.items(), key=lambda kv: -kv[1])))
print("dropped, first reason:", dict(sorted(first_reason.items(), key=lambda kv: -kv[1])))
print(f"fluent: {fluent_dropped}/{fluent_total} dropped")
if fluent_total and fluent_dropped > fluent_total / 2:
    print("WARNING: over half the fluent dictations dropped: the teacher lacks restraint")
print("kept by split:", {sp: sum(k["split"] == sp for k in kept) for sp in ("sft", "dpo", "synth-eval")})

if kept_path:
    with open(kept_path, "w") as f:
        for k in kept:
            f.write(json.dumps(k) + "\n")

real = open(os.path.join(para, "train.jsonl")).read().splitlines()
before = len(real)
real = [l for l in real if json.loads(l)["messages"][1]["content"] not in skip_text]
if before != len(real):
    print(f"excluded: {before - len(real)} real lines (excluded.json)")
synth = [json.dumps({"messages": [
    {"role": "system", "content": SYSTEM},
    {"role": "user", "content": k["text"]},
    {"role": "assistant", "content": "<think>\n\n</think>\n\n" + k["output"]},
]}) for k in kept if k["split"] == "sft"]
train = real * 2 + synth
random.Random(seed).shuffle(train)
os.makedirs(out, exist_ok=True)
with open(os.path.join(out, "train.jsonl"), "w") as f:
    f.write("\n".join(train) + "\n")
shutil.copy(os.path.join(para, "valid.jsonl"), os.path.join(out, "valid.jsonl"))
print({"train": len(train), "real": len(real) * 2, "synthetic": len(synth)})

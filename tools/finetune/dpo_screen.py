"""Code checks on the student's DPO candidates (synth-dpo-plan.md §4), so the judge reads fewer answers.

usage: dpo_screen.py POOL_CHAT.jsonl GREEDY.json SAMPLES.json ITEMS.jsonl OUT.jsonl

POOL_CHAT/GREEDY/SAMPLES are dpo_candidates.sh's files (greedy: one result per dictation; samples: N per
dictation, in order). ITEMS is synth/items.jsonl (the "questions" count and messiness). OUT has one line per
dictation: {"id", "text", "questions", "messiness", "teacher", "candidates": [{"i", "text", "sources", "flags"}]}.
Identical candidate texts (after trimming and collapsing whitespace) are one candidate whose "sources" lists
every run that wrote it ("greedy", "s0".."sN"); candidate 0 is always the greedy answer.

Flags, with synth_filter.py's thresholds: "empty", "truncated" (cut off at the length cap; also when the app
would refuse the answer, "refused: <why>"), "length ratio" (10+ heard words, answer outside 0.35-1.25x),
"new content words" (over 10% of the answer's content words, at least 2, appear nowhere in the input),
"questions lost" (fewer "?" than the questions the dictation asks), "dropped content words" (over 30% of the
input's content stems, with 8+ of them: the teacher's labels reach 22% at the 95th percentile, 41% at the 99th).
A flag only marks a candidate for the judge's attention in the pairs step; the judge is never told.
"""
import json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from textstats import content, dropped_content, new_content, words

DROPPED_SHARE = 0.30


def flags_for(text, heard, questions, result):
    answer = text.strip()
    found = []
    if not answer:
        return ["empty"]
    if result.get("truncated"):
        found.append("truncated")
    elif result.get("rejected"):
        found.append("refused: " + result["rejected"])
    n_in, n_out = len(words(heard)), len(words(answer))
    if n_in >= 10 and not 0.35 <= n_out / n_in <= 1.25:
        found.append("length ratio")
    if len(new_content(answer, heard)) > max(1, 0.10 * len(content(answer))):
        found.append("new content words")
    if answer.count("?") < questions:
        found.append("questions lost")
    lost, total = dropped_content(answer, heard)
    if len(total) >= 8 and len(lost) > DROPPED_SHARE * len(total):
        found.append("dropped content words")
    return found


def main():
    pool_path, greedy_path, samples_path, items_path, out_path = sys.argv[1:6]
    pool = [json.loads(l) for l in open(pool_path)]
    greedy = json.load(open(greedy_path))["results"]
    samples = json.load(open(samples_path))["results"]
    assert len(greedy) == len(pool), f"{len(greedy)} greedy answers for {len(pool)} dictations"
    assert len(samples) % len(pool) == 0, f"{len(samples)} samples for {len(pool)} dictations"
    per = len(samples) // len(pool)
    items = {it["id"]: it for it in map(json.loads, open(items_path))}

    total_flags, distinct_total, identical = {}, 0, 0
    with open(out_path, "w") as out:
        for n, p in enumerate(pool):
            heard, questions = p["transcript"], items[p["id"]].get("questions", 0)
            runs = [("greedy", greedy[n])] + [(f"s{k}", samples[n * per + k]) for k in range(per)]
            for k in range(per):
                assert samples[n * per + k].get("sample", k) == k, f"samples out of order at dictation {n}"
            candidates, by_text = [], {}
            for source, result in runs:
                key = " ".join(result["output"].split())
                if key in by_text:
                    by_text[key]["sources"].append(source)
                    continue
                c = {"i": len(candidates), "text": result["output"].strip(), "sources": [source],
                     "flags": flags_for(result["output"], heard, questions, result)}
                by_text[key] = c
                candidates.append(c)
            for c in candidates:
                for f in c["flags"]:
                    total_flags[f.split(":")[0]] = total_flags.get(f.split(":")[0], 0) + 1
            distinct_total += len(candidates)
            identical += len(candidates) == 1
            out.write(json.dumps({"id": p["id"], "text": heard, "questions": questions,
                                  "messiness": items[p["id"]]["spec"]["messiness"], "teacher": p["reference"],
                                  "candidates": candidates}) + "\n")
    flagged = sum(1 for l in open(out_path) for c in json.loads(l)["candidates"] if c["flags"])
    print(f"{len(pool)} dictations x {per + 1} runs; {distinct_total} distinct candidates "
          f"({distinct_total / len(pool):.2f} per dictation), {identical} dictations with every run identical")
    print(f"code-flagged candidates: {flagged}; by flag: {dict(sorted(total_flags.items(), key=lambda kv: -kv[1]))}")


main()

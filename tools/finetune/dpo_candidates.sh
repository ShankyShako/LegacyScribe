#!/bin/zsh
# DPO step 1 (synth-dpo-plan.md §4): the SFT student answers the DPO pool dictations through lsbench's
# "chat" mode (the app's inference path, its length cap and repetition-penalty retry): greedy once, then
# $DPO_SAMPLES samples at temperature 0.7.
#   $DPO/pool-chat.jsonl   eval-chat.jsonl format (reference = teacher label, id = synthetic item id)
#   $DPO/greedy.json       lsbench report, one result per dictation, pool order
#   $DPO/samples.json      lsbench report, $DPO_SAMPLES results per dictation (dictation i = results i*N .. i*N+N-1)
# The pool is the split == "dpo" lines of synth/kept.jsonl minus excluded.json's synth_items. Work is done in
# chunks of $DPO_CHUNK dictations (chunks/), so a rerun resumes at the first missing chunk; the sampling seed
# of chunk n is $DPO_SEED + n, so a rerun gives the same answers.
# Env: DPO (output folder, default $F/dpo), DPO_LIMIT (first N dictations only; 0 = all), DPO_SAMPLES (4),
# DPO_CHUNK (40), DPO_SEED (23), STUDENT (default $F/scribe-1.7b-qsynth-4bit).
set -u
F="$HOME/Library/Application Support/LegacyScribe/finetune"
DPO=${DPO:-$F/dpo}
LIMIT=${DPO_LIMIT:-0}
SAMPLES=${DPO_SAMPLES:-4}
CHUNK=${DPO_CHUNK:-40}
SEED=${DPO_SEED:-23}
STUDENT=${STUDENT:-$F/scribe-1.7b-qsynth-4bit}
LSBENCH=/tmp/lsbench-dd/Build/Products/Release/lsbench
[ -x "$LSBENCH" ] || { echo "no lsbench at $LSBENCH: build it (tools/lsbench/README.md)"; exit 1; }
[ -d "$STUDENT" ] || { echo "no student at $STUDENT"; exit 1; }
mkdir -p "$DPO/chunks" || exit 1
cd "$DPO" || exit 1

python3 -I - "$F" "$LIMIT" "$CHUNK" <<'PY' || exit 1
import json, os, sys
F, limit, chunk = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
system = json.loads(open(os.path.join(F, "eval-chat.jsonl")).readline())["system"]
skip = set(json.load(open(os.path.join(F, "excluded.json"))).get("synth_items", []))
pool = [k for k in map(json.loads, open(os.path.join(F, "synth", "kept.jsonl")))
        if k["split"] == "dpo" and k["id"] not in skip]
if limit:
    pool = pool[:limit]
lines = [json.dumps({"mode": "chat", "system": system, "transcript": k["text"], "reference": k["output"], "id": k["id"]}) for k in pool]
open("pool-chat.jsonl", "w").write("\n".join(lines) + "\n")
for n in range(0, len(lines), chunk):
    open("chunks/pool-%03d.jsonl" % (n // chunk), "w").write("\n".join(lines[n:n + chunk]) + "\n")
print(f"{len(pool)} dictations, {(len(lines) + chunk - 1) // chunk} chunks")
PY

done_chunk() {  # $1 report, $2 expected results
  [ -f "$1" ] && [ "$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["results"]))' "$1" 2>/dev/null)" = "$2" ]
}
for pool in chunks/pool-*.jsonl; do
  n=${pool:t:r}; n=${n#pool-}
  count=$(wc -l < "$pool" | tr -d ' ')
  if ! done_chunk "chunks/greedy-$n.json" "$count"; then
    echo "$(date '+%H:%M:%S') chunk $n: greedy ($count dictations)"
    "$LSBENCH" rewrite --model "$STUDENT" --samples "$pool" --no-think --json "chunks/greedy-$n.json" > "chunks/greedy-$n.log" 2>&1 \
      || { echo "lsbench failed on chunk $n greedy"; tail -5 "chunks/greedy-$n.log"; exit 1; }
  fi
  if ! done_chunk "chunks/samples-$n.json" "$((count * SAMPLES))"; then
    echo "$(date '+%H:%M:%S') chunk $n: $SAMPLES samples at temperature 0.7, seed $((SEED + 10#$n))"
    "$LSBENCH" rewrite --model "$STUDENT" --samples "$pool" --no-think --temperature 0.7 --seed $((SEED + 10#$n)) --repeat "$SAMPLES" \
      --json "chunks/samples-$n.json" > "chunks/samples-$n.log" 2>&1 \
      || { echo "lsbench failed on chunk $n samples"; tail -5 "chunks/samples-$n.log"; exit 1; }
  fi
done

python3 -I - <<'PY' || exit 1
import glob, json
for kind in ("greedy", "samples"):
    parts = [json.load(open(p)) for p in sorted(glob.glob(f"chunks/{kind}-*.json"))]
    merged = {"model": parts[0]["model"], "machine": parts[0].get("machine", ""), "loadSeconds": sum(p["loadSeconds"] for p in parts),
              "peakFootprintMB": max(p["peakFootprintMB"] for p in parts), "results": [r for p in parts for r in p["results"]]}
    json.dump(merged, open(f"{kind}.json", "w"), indent=1)
    secs = [r["seconds"] for r in merged["results"]]
    print(f"{kind}.json: {len(secs)} answers, {sum(secs):.0f} s of generation, {sum(secs) / len(secs):.2f} s each, "
          f"{sum(bool(r.get('rejected') or r.get('truncated')) for r in merged['results'])} refused or cut off")
PY
echo "$(date '+%H:%M:%S') candidates done"

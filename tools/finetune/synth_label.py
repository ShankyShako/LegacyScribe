"""Teacher labels for synthetic dictations: the app's Clean prompt (from `lsbench rewrite --messages`)
sent to the primary endpoint with the settings the pasted text was made with (temperature 0.2,
reasoning low).

usage: synth_label.py items.jsonl messages.jsonl OUT.jsonl [--workers 8]

items.jsonl and messages.jsonl are in the same order (synth_build.py's samples.jsonl → lsbench).
OUT.jsonl gets {"id", "output", "finish"} per dictation; a rerun picks up the missing ones.
"""
import json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from teacher import chat, run_parallel

args = sys.argv[1:]
workers = 8
if "--workers" in args:
    i = args.index("--workers"); workers = int(args[i + 1]); del args[i:i + 2]
items = [json.loads(l) for l in open(args[0])]
messages = [json.loads(l) for l in open(args[1])]
assert len(items) == len(messages), "items and messages differ in length"
jobs = [{"id": it["id"], "messages": m} for it, m in zip(items, messages)]

def label(job):
    output, finish = chat(job["messages"], temperature=0.2, max_tokens=4096)
    return {"output": output, "finish": finish}

run_parallel(jobs, label, args[2], workers=workers)

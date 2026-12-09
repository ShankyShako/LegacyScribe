"""Compare lsbench runs of a tuned Cohere model with the base: WER per set and every clip whose text changed.
  python -I cohere_compare.py <model name> [--quiet]     (reads <work>/eval/{base,<name>}-{me,heldout,train}.json)
"""
import json, sys
from pathlib import Path
O = Path.home() / "Library/Application Support/LegacyScribe/finetune/cohere/eval"


def errs(f):
    w = f["wer"]; return w["substitutions"] + w["deletions"] + w["insertions"], w["referenceWords"]


name = sys.argv[1]; quiet = "--quiet" in sys.argv
row = [name]
for s in ("me", "heldout", "train"):
    b = {f["fixture"]: f for f in json.loads((O / f"base-{s}.json").read_text())["fixtures"]}
    t = {f["fixture"]: f for f in json.loads((O / f"{name}-{s}.json").read_text())["fixtures"]}
    be = sum(errs(f)[0] for f in b.values()); te = sum(errs(f)[0] for f in t.values()); n = sum(errs(f)[1] for f in b.values())
    changed = [k for k in b if b[k]["hypothesis"] != t[k]["hypothesis"]]
    row.append(f"{s} {100*be/n:.2f}% -> {100*te/n:.2f}% ({be}->{te}/{n} words, {len(changed)} clips changed)")
    if not quiet:
        for k in changed:
            print(f"  [{s}] {k} {errs(b[k])[0]}->{errs(t[k])[0]}\n     REF  {b[k]['reference']}\n     BASE {b[k]['hypothesis']}\n     TUNE {t[k]['hypothesis']}")
print(" | ".join(row))

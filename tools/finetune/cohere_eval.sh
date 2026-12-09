#!/bin/bash
# Fuse a Cohere LoRA adapter and score it in Swift (tools/lsbench, the app's runtime) on fixtures/me, the
# held-out calibration lines and the train lines, next to the base model's runs in <work>/eval/base-*.json.
#   tools/finetune/cohere_eval.sh <adapter name> [q4|f16|q4-fresh]...   (default: q4 f16)
set -euo pipefail
DR="$HOME/Library/Application Support/LegacyScribe"; W="$DR/finetune/cohere"; V="$DR/finetune/venv-cohere/bin/python"
T="$(cd "$(dirname "$0")" && pwd)"; L=${LSBENCH:-/tmp/lsbench-dd/Build/Products/Release/lsbench}
name=$1; shift; formats=${*:-q4 f16}
for f in $formats; do
  m="$name-$f"; rm -rf "$W/models/$m"
  "$V" -I "$T/cohere_fuse.py" --adapters "$W/adapters/$name" --out "$W/models/$m" --format "$f"
  for s in me heldout train; do
    case $s in me) F="$DR/fixtures/me";; *) F="$W/sets/$s";; esac
    "$L" --engine "cohere:$W/models/$m" --fixtures "$F" --runs 1 --json "$W/eval/$m-$s.json" >/dev/null 2>&1
  done
  "$V" -I "$T/cohere_compare.py" "$m"
done

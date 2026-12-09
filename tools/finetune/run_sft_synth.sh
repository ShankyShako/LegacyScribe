#!/bin/zsh
# SFT of the 4-bit Qwen3-1.7B on data-synth (synth-dpo-plan.md §3), with the control run's recipe
# (adapters-q17-ctrl: batch 1 x accumulation 4, grad checkpoint, lr 1e-4, LoRA rank 8 / scale 20 on all
# layers, mask prompt, max length 2048, seed 17). ~1.5 epochs (iters are micro-batches), eval and save
# every 200. Keeps the lowest-validation-loss checkpoint, fuses it (stays 4-bit) and scores it.
# Log: $F/train-q17-synth.log. Refuses to start on battery, beside a loaded Ollama model or under 40% free memory.
set -u
R=${0:A:h}
F="$HOME/Library/Application Support/LegacyScribe/finetune"
BASE="$HOME/Library/Application Support/LegacyScribe/Models/mlx/mlx-community/Qwen3-1.7B-4bit"
LSBENCH=/tmp/lsbench-dd/Build/Products/Release/lsbench
cd "$F" || exit 1

[ -f data-synth/train.jsonl ] && [ -f data-synth/valid.jsonl ] || { echo "no data-synth/{train,valid}.jsonl (run the labelling first)"; exit 1; }
pmset -g batt | grep -q "AC Power" || { echo "on battery: plug in first"; exit 1; }
[ "$(curl -s localhost:11434/api/ps | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin)["models"]))' 2>/dev/null || echo 0)" = 0 ] \
  || { echo "Ollama holds a model: unload it first"; exit 1; }
free=$(memory_pressure | awk -F': ' '/free percentage/{print $2+0}')
[ "${free:-0}" -ge 40 ] || { echo "only ${free}% memory free (need 40%)"; exit 1; }

n=$(wc -l < data-synth/train.jsonl | tr -d ' ')
iters=$(( (n * 3 / 2 + 199) / 200 * 200 ))
echo "$(date '+%H:%M:%S') training on $n lines for $iters iterations (~1.5 epochs)"

rm -rf adapters-q17-synth
venv/bin/mlx_lm.lora --model "$BASE" --train --data data-synth --adapter-path adapters-q17-synth \
  --iters "$iters" --batch-size 1 --grad-accumulation-steps 4 --grad-checkpoint \
  --learning-rate 1e-4 --num-layers -1 --mask-prompt --max-seq-length 2048 --seed 17 \
  --save-every 200 --steps-per-eval 200 --steps-per-report 50 --val-batches -1 > train-q17-synth.log 2>&1 \
  || { echo "training failed"; tail -8 train-q17-synth.log; exit 1; }

best=$(python3 -I - train-q17-synth.log adapters-q17-synth <<'PY'
import os, re, sys
log, adir = sys.argv[1:3]
text = re.sub(r"\x1b\[[0-9;]*m", "", open(log, errors="replace").read())
best = None
for m in re.finditer(r"^\s*(\d+)\s+val\s+([0-9.]+)", text, re.M):  # mlx_lm's table: "   300    val 0.338    3.08s"
    step, val = int(m.group(1)), float(m.group(2))
    if not os.path.exists(os.path.join(adir, "%07d_adapters.safetensors" % step)): continue
    if best is None or val < best[1]: best = (step, val)
if best is None: sys.exit(1)
print(best[0], "%.3f" % best[1])
PY
) || { echo "no validation loss with a saved checkpoint in train-q17-synth.log"; exit 1; }
step=${best% *}; val=${best#* }
echo "$(date '+%H:%M:%S') best validation loss $val at iter $step (control: 0.338 at iter 300, qpara 0.340)"
rm -rf best-q17-synth && mkdir best-q17-synth
cp adapters-q17-synth/adapter_config.json best-q17-synth/ && cp "adapters-q17-synth/$(printf '%07d' "$step")_adapters.safetensors" best-q17-synth/adapters.safetensors || exit 1

rm -rf scribe-1.7b-qsynth-4bit
venv/bin/mlx_lm.fuse --model "$BASE" --adapter-path best-q17-synth --save-path scribe-1.7b-qsynth-4bit || { echo "fuse failed"; exit 1; }
grep -q '"bits": 4' scribe-1.7b-qsynth-4bit/config.json || { echo "fused model is not 4-bit"; exit 1; }

[ -x "$LSBENCH" ] || { echo "no lsbench at $LSBENCH: build it (tools/lsbench/README.md), then score by hand"; exit 0; }
"$LSBENCH" rewrite --model "$F/scribe-1.7b-qsynth-4bit" --samples eval-chat.jsonl --json out-q17-synth.json --no-think 2>&1 | tail -3
python3 -I "$R/score.py" eval.jsonl out-q17-para.json out-q17-synth.json
echo "$(date '+%H:%M:%S') done"

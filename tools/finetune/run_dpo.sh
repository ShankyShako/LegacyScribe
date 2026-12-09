#!/bin/zsh
# DPO of the SFT student (synth-dpo-plan.md §4): mlx-lm-lora --train-mode dpo on top of scribe-1.7b-qsynth-4bit
# (also the reference model), beta 0.1, LoRA rank 8 on all layers (scale 20, as the SFT recipe), lr 1e-5, batch 1 x
# accumulation 4, grad checkpoint, 2 epochs at most (iterations are micro-batches, as in run_sft_synth.sh).
# Every SAVE_EVERY=100 iterations (25 optimizer steps) it validates on the held-out pairs and saves a checkpoint
# (mlx-lm-lora validates at the start of iteration N, so the val line for step N sees the weights one optimizer
# step before the checkpoint saved at the end of iteration N).
# Checkpoint choice: mlx-lm-lora reports the DPO loss and reward accuracy but NOT the NLL the plan stops on, so
# dpo_checks.py computes the NLL of the 30 real valid dictations (data-synth/valid.jsonl) for the student and every
# checkpoint; checkpoints after the first whose NLL is over 0.03 above the student's are dropped, and of the rest
# the one with the lowest validation DPO loss wins (normally the last good one).
# Then: fuse to 4-bit, the fuse check (fused vs unfused adapter vs the student, 10 dictations; loud warning if the
# fused model answers like the student), lsbench on eval-chat.jsonl, score.py.
# Env (defaults in brackets): DPO [$F/dpo] logs and config; DATA [$F/data-dpo]; ADAPTERS [$F/adapters-q17-dpo];
# MODEL_OUT [$F/scribe-1.7b-qsynth-dpo-4bit]; STUDENT [$F/scribe-1.7b-qsynth-4bit]; ITERS [2 x train pairs, rounded
# to a multiple of 4]; SAVE_EVERY [100]; LR [1e-5]; OUT_JSON [$F/out-q17-synth-dpo.json]; SKIP_EVAL=1 skips lsbench
# and score.py; NLL_SLACK [0.03]; NO_GUARD=1 skips the battery/Ollama/memory refusals (dry runs).
# Refuses to start on battery, beside a loaded Ollama model or under 40% free memory. Exit 2 = finished, but
# the fused model looks like the student's (the warning is in the log).
set -u
R=${0:A:h}
F="$HOME/Library/Application Support/LegacyScribe/finetune"
DPO=${DPO:-$F/dpo}
DATA=${DATA:-$F/data-dpo}
ADAPTERS=${ADAPTERS:-$F/adapters-q17-dpo}
MODEL_OUT=${MODEL_OUT:-$F/scribe-1.7b-qsynth-dpo-4bit}
STUDENT=${STUDENT:-$F/scribe-1.7b-qsynth-4bit}
SAVE_EVERY=${SAVE_EVERY:-100}
LR=${LR:-1e-5}
BETA=${BETA:-0.1}
LOSS_TYPE=${LOSS_TYPE:-sigmoid}  # dpop: adds DELTA x max(0, reference - policy log-prob of the chosen answer) to the loss
DELTA=${DELTA:-50}
OUT_JSON=${OUT_JSON:-$F/out-q17-synth-dpo.json}
LSBENCH=/tmp/lsbench-dd/Build/Products/Release/lsbench
VENV=$F/venv-dpo
mkdir -p "$DPO" || exit 1
cd "$F" || exit 1

[ -f "$DATA/train.jsonl" ] && [ -f "$DATA/valid.jsonl" ] || { echo "no $DATA/{train,valid}.jsonl (run dpo_pairs.py first)"; exit 1; }
[ -d "$STUDENT" ] || { echo "no student at $STUDENT"; exit 1; }
if [ "${NO_GUARD:-0}" != 1 ]; then
  pmset -g batt | grep -q "AC Power" || { echo "on battery: plug in first"; exit 1; }
  [ "$(curl -s localhost:11434/api/ps | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin)["models"]))' 2>/dev/null || echo 0)" = 0 ] \
    || { echo "Ollama holds a model: unload it first"; exit 1; }
  free=$(memory_pressure | awk -F': ' '/free percentage/{print $2+0}')
  [ "${free:-0}" -ge 40 ] || { echo "only ${free}% memory free (need 40%)"; exit 1; }
fi

n=$(wc -l < "$DATA/train.jsonl" | tr -d ' ')
iters=${ITERS:-$(( n * 2 / 4 * 4 ))}
echo "$(date '+%H:%M:%S') DPO on $n pairs ($(wc -l < "$DATA/valid.jsonl" | tr -d ' ') held out) for $iters iterations (2 epochs at most), checkpoints every $SAVE_EVERY, lr $LR, beta $BETA, loss $LOSS_TYPE$([ "$LOSS_TYPE" = dpop ] && echo " delta $DELTA")"

cat > "$DPO/train-config.yaml" <<YAML
lora_parameters: {rank: 8, dropout: 0.0, scale: 20.0}
fuse: false
YAML
rm -rf "$ADAPTERS"
"$VENV/bin/mlx_lm_lora.train" --model "$STUDENT" --reference-model-path "$STUDENT" --train --train-mode dpo --train-type lora \
  --data "$DATA" --adapter-path "$ADAPTERS" --config "$DPO/train-config.yaml" \
  --beta "$BETA" --dpo-cpo-loss-type "$LOSS_TYPE" --delta "$DELTA" --learning-rate "$LR" --iters "$iters" --batch-size 1 --gradient-accumulation-steps 4 --grad-checkpoint \
  --num-layers -1 --max-seq-length 2048 --seed 17 \
  --save-every "$SAVE_EVERY" --steps-per-eval "$SAVE_EVERY" --steps-per-report 20 --val-batches -1 > "$DPO/train-dpo.log" 2>&1 \
  || { echo "training failed"; tail -8 "$DPO/train-dpo.log"; exit 1; }
cp "$ADAPTERS/adapters.safetensors" "$ADAPTERS/$(printf '%07d' "$iters")_adapters.safetensors"  # the final weights are a checkpoint too

# Candidates: every step with a validation line and a saved checkpoint.
stepsraw=$(python3 -I - "$DPO/train-dpo.log" "$ADAPTERS" <<'PY'
import os, re, sys
log, adir = sys.argv[1:3]
text = re.sub(r"\x1b\[[0-9;]*m", "", open(log, errors="replace").read())
for m in re.finditer(r"Iter (\d+): Val loss ([0-9.]+)", text):
    step = int(m.group(1))
    path = os.path.join(adir, "%07d_adapters.safetensors" % step)
    if os.path.exists(path): print(f"{step}={path}")
PY
)
steps=("${(@f)stepsraw}")
[ -n "$stepsraw" ] || { echo "no validation line with a saved checkpoint in train-dpo.log"; exit 1; }
nll_json=$("$VENV/bin/python" "$R/dpo_checks.py" nll "$STUDENT" data-synth/valid.jsonl "$ADAPTERS" "${steps[@]}" 2>"$DPO/nll.err" | tail -1) \
  || { echo "NLL check failed"; tail -5 "$DPO/nll.err"; exit 1; }
best=$(python3 -I - "$DPO/train-dpo.log" "$nll_json" "${NLL_SLACK:-0.03}" <<'PY'
import json, re, sys
text = re.sub(r"\x1b\[[0-9;]*m", "", open(sys.argv[1], errors="replace").read())
nll = json.loads(sys.argv[2])
slack = float(sys.argv[3])
val = {int(m.group(1)): (float(m.group(2)), float(m.group(3))) for m in
       re.finditer(r"Iter (\d+): Val loss ([0-9.]+).*?Val accuracy ([0-9.]+)", text)}
base = nll["0"]
good = []
print(f"student NLL {base:.4f} on the real valid dictations", file=sys.stderr)
for step in sorted(int(s) for s in nll if s != "0"):
    ok = nll[str(step)] <= base + slack
    print(f"  step {step:5d}  val DPO loss {val[step][0]:.3f}  val acc {val[step][1]:.3f}  NLL {nll[str(step)]:.4f} ({nll[str(step)] - base:+.4f})"
          + ("" if ok else f"  over +{slack}: stop"), file=sys.stderr)
    if not ok: break
    good.append(step)
if not good: sys.exit(1)
step = min(good, key=lambda s: (val[s][0], s))
print(step)
PY
) || { echo "no checkpoint kept the NLL within 0.03 of the student's"; exit 1; }
echo "$(date '+%H:%M:%S') checkpoint chosen: step $best (lowest validation DPO loss among those within +0.03 NLL)"
rm -rf "$ADAPTERS-best" && mkdir "$ADAPTERS-best"
cp "$ADAPTERS/adapter_config.json" "$ADAPTERS-best/" && cp "$ADAPTERS/$(printf '%07d' "$best")_adapters.safetensors" "$ADAPTERS-best/adapters.safetensors" || exit 1

rm -rf "$MODEL_OUT"
"$VENV/bin/mlx_lm.fuse" --model "$STUDENT" --adapter-path "$ADAPTERS-best" --save-path "$MODEL_OUT" > "$DPO/fuse.log" 2>&1 \
  || { echo "fuse failed"; tail -5 "$DPO/fuse.log"; exit 1; }
grep -q '"bits": 4' "$MODEL_OUT/config.json" || { echo "fused model is not 4-bit"; exit 1; }

rc=0
check=$("$VENV/bin/python" "$R/dpo_checks.py" fuse "$STUDENT" "$ADAPTERS-best" "$MODEL_OUT" eval-chat.jsonl 10 2>"$DPO/fusecheck.err" | tail -1) \
  || { echo "fuse check failed"; tail -5 "$DPO/fusecheck.err"; exit 1; }
echo "fuse check (10 dictations from eval-chat.jsonl, greedy): $check"
python3 -I - "$check" <<'PY' || rc=2
import json, sys
c = json.loads(sys.argv[1])
if c["fused_vs_student"] == 0:
    print("\n" + "!" * 78)
    if c["adapter_vs_student"]:
        print(f"!! WARNING: THE 4-BIT FUSE ERASED THE ADAPTER: the unfused adapter changes {c['adapter_vs_student']}/{c['n']} answers, the fused model none.")
        print("!! Keep the adapted layers at 8 bits (synth-dpo-plan.md §4) before judging this model.")
    else:
        print(f"!! WARNING: 0 of {c['n']} answers differ from the student, with or without the fuse: the adapter is too small to change a greedy answer.")
    print("!" * 78 + "\n")
    sys.exit(1)
if c["fused_vs_student"] < c["adapter_vs_student"]:
    print(f"NOTE: the 4-bit fuse lost part of the adapter: it changes {c['fused_vs_student']}/{c['n']} answers, the unfused adapter {c['adapter_vs_student']}/{c['n']}.")
print(f"fused model differs from the student on {c['fused_vs_student']}/{c['n']}; the unfused adapter on {c['adapter_vs_student']}/{c['n']}; fused vs unfused adapter on {c['fused_vs_adapter']}/{c['n']}")
PY

# 8-bit fallback (synth-dpo-plan.md §4), built and scored every run beside the 4-bit fuse: the student's weights
# dequantized, the adapter added, everything requantized at 8 bits, so a small DPO delta isn't rounded away.
# (The dry run's 4-bit fuse changed 1 of 10 answers where the unfused adapter changed 5.)
MODEL_OUT8=${MODEL_OUT%-4bit}-8bit
OUT_JSON8=${OUT_JSON%.json}-8bit.json
rm -rf "$MODEL_OUT8" "$DPO/fused-bf16"
if "$VENV/bin/mlx_lm.fuse" --model "$STUDENT" --adapter-path "$ADAPTERS-best" --save-path "$DPO/fused-bf16" --dequantize >> "$DPO/fuse.log" 2>&1 \
  && "$VENV/bin/mlx_lm.convert" --hf-path "$DPO/fused-bf16" --mlx-path "$MODEL_OUT8" -q --q-bits 8 --q-group-size 64 >> "$DPO/fuse.log" 2>&1; then
  check8=$("$VENV/bin/python" "$R/dpo_checks.py" fuse "$STUDENT" "$ADAPTERS-best" "$MODEL_OUT8" eval-chat.jsonl 10 2>>"$DPO/fusecheck.err" | tail -1)
  echo "fuse check, 8-bit (fused_vs_* = the 8-bit model): $check8"
else
  echo "8-bit fuse failed"; tail -5 "$DPO/fuse.log"; MODEL_OUT8=
fi
rm -rf "$DPO/fused-bf16"

if [ "${SKIP_EVAL:-0}" = 1 ]; then echo "$(date '+%H:%M:%S') done (eval skipped)"; exit $rc; fi
[ -x "$LSBENCH" ] || { echo "no lsbench at $LSBENCH: build it (tools/lsbench/README.md), then score by hand"; exit $rc; }
"$LSBENCH" rewrite --model "$MODEL_OUT" --samples eval-chat.jsonl --json "$OUT_JSON" --no-think 2>&1 | tail -3
if [ -n "$MODEL_OUT8" ]; then
  "$LSBENCH" rewrite --model "$MODEL_OUT8" --samples eval-chat.jsonl --json "$OUT_JSON8" --no-think 2>&1 | tail -3
  python3 -I "$R/score.py" eval.jsonl out-q17-para.json out-q17-synth.json "$OUT_JSON" "$OUT_JSON8"
else
  python3 -I "$R/score.py" eval.jsonl out-q17-para.json out-q17-synth.json "$OUT_JSON"
fi
python3 -I - "$OUT_JSON" out-q17-synth.json <<'PY'
import json, sys
a, b = (json.load(open(p))["results"][:10] for p in sys.argv[1:3])
print(f"lsbench greedy, first 10 of eval-chat.jsonl: {sum(x['output'] != y['output'] for x, y in zip(a, b))}/10 answers differ from the student's (out-q17-synth.json)")
PY
echo "$(date '+%H:%M:%S') done"
exit $rc

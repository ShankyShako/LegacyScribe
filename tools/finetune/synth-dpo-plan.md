# Synthetic dictations + DPO for the 1.7B Clean student (draft spec, 2026-10-21)

Goal: cut the 1.7B student's serious faults (invented phrases, questions turned into statements,
dropped points on long dictations) below the 4B's, at the 1.7B's speed and memory. Baseline:
`scribe-1.7b-qpara-4bit` (bench-results "Qwen3-1.7B fine-tunes, judged blind": 7 faults / 40, 4B 4,
mean rank 3.48 vs 4B 2.90, WER 29.7).

Work dir: `<data root>/finetune/` (`F`). Venv `F/venv` (mlx-lm 0.32.2). Base
`<data root>/Models/mlx/mlx-community/Qwen3-1.7B-4bit`. Teacher = the user's primary endpoint
(OmniRoute → groq/openai/gpt-oss-120b, Apache-2.0, so distillation is allowed), the same model
that wrote every pasted reference, called like `F/gptoss_run.py` (key from the Keychain, memory only).

## 1. Synthetic dictations (`tools/finetune/synth_generate.py`)

- gpt-oss, temperature 1.0, one request = 8 dictations as a JSON array, each request with sampled
  attributes: topic (fixed list of ~30 that match this user: coding prompts to an AI assistant,
  app design, class work, email to a professor/teammate, Slack, meeting follow-up, hackathon,
  errands, notes to self, …), destination (chat, email, coding assistant, note), length bucket
  drawn to match the pool (1–10 / 11–40 / 41–80 / 81–200 / 200–400 words, long buckets
  oversampled ~3× because that is where the faults are), and messiness:
  **fluent** (what a good speech engine returns for careful speech: little to fix) at the share of
  the 262 train references within 15% WER of their transcript (measured, expect 10–20%; not 40%:
  oversampled no-ops push toward the untrained 1.7B's "left uncleaned" fault), then light, heavy. Messy ones use speech-engine traits: um/uh, word repeats, restarts, self-corrections
  ("Thursday, no, Friday"), run-ons with "and so", questions without "?", misheard jargon,
  rhetorical questions and floated ideas ("maybe we could…?").
- Style anchor: 3 random transcripts from the 262-dictation **train** split per request (never the
  30 valid or the 40 eval dictations). These transcripts already go to this endpoint in daily use.
- Each generated dictation carries `questions: N` (questions the speaker asks, "?" or not).
- 4,000 kept after dedup (no shared 8-word run between kept dictations).
  **Changed 2026-10-21:** that rule dropped 34% of 4,062 generated, half of every 81+-word bucket,
  though the median "duplicate" shared only 3% of its 8-grams (one stock phrase). Dedup now drops a
  dictation when > 10% of its 8-grams are already in kept text (179 dropped). Also dropped: 252
  (6%) that narrate the engine ("the engine heard Pixel as…") outside the speech topic; the
  misheard-term trait now says to write only the wrong word. Seeded split: 2,900 SFT,
  1,000 DPO pool, 100 `synth-eval` (never trained on), no overlap.
- Contamination check: no synthetic dictation shares an 8-word run with any of the 40 eval or the
  30 valid transcripts.

## 2. Teacher labels

- `lsbench rewrite --messages` dumps the app's real Clean prompt (current defaults, paragraph rule
  included) for every synthetic transcript; the messages go to gpt-oss with the pasted settings
  (temperature 0.2, reasoning low), 8 in parallel, resumable.
- Targets are always the teacher's label, never the input verbatim (copying is the 1.7B's known
  failure, and the app's gpt-oss does touch fluent text).
- Keep a label only if: finish = stop; word ratio out/in in [0.35, 1.25]; content words absent from
  the input ≤ 10% of the answer's; at least N "?"; not empty; fluent inputs: WER ≤ 15% against the
  input. Log the drop rate per reason; over half the fluent ones dropped = the teacher lacks
  restraint, report it.

## 3. SFT (`scribe-1.7b-qsynth-4bit`)

- First a recipe control: data-para (qpara's real data) on the batch-1 × accumulation-4 recipe
  below; done when valid loss ≤ 0.36 by step 150. The earlier batch-1 restart diverged (43.0 WER),
  so without this the recipe and the data would be confounded. No teacher spend before it passes.

- `build_dataset.py`-style chat lines, same system line "Rewrite this dictation as clean written
  text.", Qwen3 empty think block. Train = data-para's 262 real ×2 + the kept synthetic SFT set.
  Valid = the same 30 real dictations (comparable to qpara's 0.340).
- Recipe as qpara (rank 8, all layers, lr 1e-4, mask prompt, max-seq 2048) but batch 1 ×
  accumulation 4 + grad checkpoint (panic rule), ≤ 2 epochs, save/eval every 50; keep the lowest
  valid-loss checkpoint; fuse to 4-bit.

## 4. DPO (`scribe-1.7b-qsynth-dpo-4bit`)

- Student (fused qsynth) answers the 1,000 DPO-pool dictations greedy through `lsbench rewrite`
  "chat" mode (the app's inference path, its length cap) plus 4 samples at temperature 0.7.
- gpt-oss judges the candidates against the heard text with the blind-judge criteria and quotes
  each serious fault's span; a fault whose quote isn't a substring of that answer is dropped (the
  judge is the teacher, so shuffling alone leaves self-preference). rejected = a student answer
  with a verified fault; chosen = a fault-free student sample when one exists (on-policy), else the
  teacher label (log the share). Log chosen/rejected length ratio; subsample if the mean is off by
  over 15%. Expect 150–400 pairs; hold out 10%.
- `mlx-lm-lora` (new venv `F/venv-dpo`, its own mlx-lm) DPO on top of the fused qsynth (also the
  reference model), beta 0.1, LoRA rank 8, lr ~1e-5, batch 1 × accumulation 4, 1–2 epochs. Every
  25 steps: held-out reward accuracy and NLL on the 30 real valid dictations; stop and keep the
  last good checkpoint when NLL rises over 0.03. If mlx-lm-lora can't report NLL, score
  checkpoints with `lsbench rewrite` instead.
- Checked 2026-10-21 (mlx-lm-lora 5.8.6, mlx-lm 0.32.2): `--train-mode dpo` takes JSONL lines
  `{"system", "prompt", "chosen", "rejected"}` with plain answer text (no think block: Qwen3's
  template adds the empty one to the last assistant turn by itself; it lands in both responses and
  cancels in the margin). `--gradient-accumulation-steps`, `--grad-checkpoint`, `--beta`,
  `--reference-model-path` (default: the trained model's own start) exist. Test it through
  `mlx_lm.tokenizer_utils.load`, not a raw transformers 5 tokenizer (returns Encoding objects).
- **4-bit fuse risk** (Cohere spike: a 4-bit fuse rounded a small adapter away): after fusing,
  compare against the unfused adapter on 10 dictations; if the fuse erased it, keep the adapted
  layers at 8 bits.

## 5. Evaluation (unchanged from earlier rounds)

- `lsbench rewrite --no-think` on `eval-chat.jsonl` (40 held-out dictations) for qsynth and
  qsynth-dpo; `score.py` WER next to qpara.
- Blind Opus judge (`judge5/`, the judge3 brief, 6 systems): gpt-oss pasted, 4B
  (`out-qwen4b.json`), untrained 1.7B (`out-base17.json`), qpara (`out-q17-para.json`), qsynth,
  qsynth-dpo; each serious fault tagged invented / question→statement / dropped point / garbled /
  left uncleaned. `unblind.py`. A second judging on `synth-eval` (100) for the students.
- `score.py` also reports "?" kept, new-content-word rate, dropped content words on 80+-word
  dictations, length ratio. Record seeds and pair counts for every step.
- Results to `docs/bench-results.md`. Ship nothing; the 4B stays the default unless a student
  beats it on faults and mean rank.

## Cost and risk

~4K + 4K + 1K teacher calls ≈ 10M tokens on Groq (a few dollars, or rate limits on a free tier:
pilot 40 requests first). Local GPU: SFT ~1 h, DPO ~20 min, at batch 1 with nothing else loaded.

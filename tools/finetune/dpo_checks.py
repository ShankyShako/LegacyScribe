"""Two checks for run_dpo.sh, run with F/venv-dpo's python (mlx-lm).

  dpo_checks.py nll BASE VALID.jsonl ADAPTER_DIR STEP=CHECKPOINT.safetensors ...
      Mean negative log-likelihood per answer token of the real valid dictations (chat-format lines, like
      data-synth/valid.jsonl) under BASE alone ("0") and BASE + each checkpoint. Prints {"0": x, "<step>": y}.
      The plan stops DPO when this rises by more than 0.03; mlx-lm-lora reports only the DPO loss.
  dpo_checks.py fuse STUDENT ADAPTER_DIR FUSED_DIR EVAL_CHAT.jsonl N
      Greedy answers to the first N dictations from three models, all through the same mlx_lm path: the student
      alone, the student with the unfused adapter, and the fused 4-bit model. Prints the answers' differences as
      JSON ({"fused_vs_student", "adapter_vs_student", "fused_vs_adapter": counts of the N that differ}).
"""
import json, sys

import mlx.core as mx
import mlx.nn as nn
from mlx_lm import generate
from mlx_lm.tuner.utils import load_adapters
from mlx_lm.utils import load


def prompt_text(tok, system, user):
    return tok.apply_chat_template([{"role": "system", "content": system}, {"role": "user", "content": user}],
                                   add_generation_prompt=True, tokenize=False, enable_thinking=False)


def nll(model, tok, lines):
    total, count = 0.0, 0
    for m in lines:
        system, user, answer = m[0]["content"], m[1]["content"], m[2]["content"].split("</think>")[-1].strip()
        prompt = tok.encode(prompt_text(tok, system, user))
        full = tok.encode(tok.apply_chat_template(
            [{"role": "system", "content": system}, {"role": "user", "content": user}, {"role": "assistant", "content": answer}],
            tokenize=False))
        assert full[:len(prompt)] == prompt, "the chat template changed the prompt: check the think block"
        x = mx.array(full)[None]
        logits = model(x[:, :-1]).astype(mx.float32)
        losses = nn.losses.cross_entropy(logits, x[:, 1:], reduction="none")[0, len(prompt) - 1:]
        total += losses.sum().item(); count += losses.size
    return total / count


def greedy(model, tok, system, user):
    cap = int(len(user.split()) * 2.5) + 64
    return generate(model, tok, prompt=prompt_text(tok, system, user), max_tokens=cap, verbose=False).strip()


def main():
    mode, args = sys.argv[1], sys.argv[2:]
    if mode == "nll":
        base, valid, adir, ckpts = args[0], args[1], args[2], args[3:]
        lines = [json.loads(l)["messages"] for l in open(valid)]
        model, tok = load(base)
        out = {"0": nll(model, tok, lines)}
        load_adapters(model, adir)
        for spec in ckpts:
            step, path = spec.split("=", 1)
            model.load_weights(list(mx.load(path).items()), strict=False)
            out[step] = nll(model, tok, lines)
        print(json.dumps(out))
    elif mode == "fuse":
        student, adir, fused, evalf, n = args[0], args[1], args[2], args[3], int(args[4])
        samples = [json.loads(l) for l in open(evalf)][:n]
        answers = {}
        model, tok = load(student)
        answers["student"] = [greedy(model, tok, s["system"], s["transcript"]) for s in samples]
        model, tok = load(student, adapter_path=adir)
        answers["adapter"] = [greedy(model, tok, s["system"], s["transcript"]) for s in samples]
        model, tok = load(fused)
        answers["fused"] = [greedy(model, tok, s["system"], s["transcript"]) for s in samples]
        diff = lambda a, b: sum(x != y for x, y in zip(answers[a], answers[b]))
        print(json.dumps({"n": len(samples), "fused_vs_student": diff("fused", "student"),
                          "adapter_vs_student": diff("adapter", "student"), "fused_vs_adapter": diff("fused", "adapter")}))
    else:
        sys.exit(__doc__)


main()

"""LoRA on Cohere Transcribe 4-bit (QLoRA: frozen quantized base, float LoRA A/B), MLX Python, mlx-audio 0.5.9.

Teacher-forced cross-entropy on the transcript tokens only: decoder input = Swift's 9 prompt tokens + the
reference's SentencePiece tokens, loss on the reference tokens + <|endoftext|> (never on the prompt).

Targets: `dec-attn` (decoder self- and cross-attention q/k/v/out, default), `dec-all` (+ FFN), `enc` (adds
q/k/v/out of the top `--enc-layers` Conformer layers). With decoder-only targets the encoder is frozen, so
each clip's encoder output is computed once and reused every epoch.

Safety (a long MLX run once coincided with a watchdog kernel panic on this Mac): batch 1, clips <= 30 s,
mx.eval every step, a short sleep between steps, a hard wall-clock cap (--max-minutes, default 15) and a
refusal to start when free memory is under 40% or Ollama has a model loaded.

  python -I cohere_lora.py --out <dir> [--fraction 0.5] [--targets dec-attn] [--rank 8] [--epochs 6] [--lr 1e-4]
Writes <out>/adapters.safetensors, adapter_config.json, log.jsonl.
"""
import argparse, json, math, random, re, subprocess, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cohere_common as C
import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
from mlx.utils import tree_flatten, tree_unflatten


class LoRALinear(nn.Module):
    def __init__(self, base: nn.Module, rank: int, alpha: float, dropout: float):
        super().__init__()
        self.base = base
        out_dims, packed = base.weight.shape
        in_dims = packed * 32 // base.bits if isinstance(base, nn.QuantizedLinear) else packed
        bound = 1 / math.sqrt(in_dims)
        self.lora_a = mx.random.uniform(-bound, bound, (in_dims, rank))
        self.lora_b = mx.zeros((rank, out_dims))
        self.scale = alpha / rank
        self.dropout = dropout
        self.active = False  # dropout only while training

    def __call__(self, x):
        y = self.base(x)
        h = x.astype(mx.float32)
        if self.active and self.dropout > 0:
            h = h * (mx.random.uniform(shape=h.shape) >= self.dropout) / (1 - self.dropout)
        return y + (self.scale * ((h @ self.lora_a) @ self.lora_b)).astype(y.dtype)


def target_paths(model, targets: str, enc_layers: int) -> list[str]:
    n_enc = len(model.encoder.layers)
    pats = [r"transf_decoder\.decoder\.layers\.\d+\.(first|second)_sub_layer\.(query_net|key_net|value_net|out_projection)$"]
    if targets in ("dec-all", "enc"):
        pats.append(r"transf_decoder\.decoder\.layers\.\d+\.third_sub_layer\.(dense_in|dense_out)$")
    paths = []
    for path, m in model.named_modules():
        if not isinstance(m, (nn.Linear, nn.QuantizedLinear)):
            continue
        if any(re.match(p, path) for p in pats):
            paths.append(path)
        elif targets == "enc":
            mm = re.match(r"encoder\.layers\.(\d+)\.self_attn\.linear_(q|k|v|out)$", path)
            if mm and int(mm.group(1)) >= n_enc - enc_layers:
                paths.append(path)
    return sorted(paths)


def apply_lora(model, paths, rank, alpha, dropout):
    model.freeze()
    mods = dict(model.named_modules())
    model.update_modules(tree_unflatten([(p, LoRALinear(mods[p], rank, alpha, dropout)) for p in paths]))
    return [m for _, m in model.named_modules() if isinstance(m, LoRALinear)]


def safety_check(min_free: int):
    out = subprocess.run(["memory_pressure"], capture_output=True, text=True).stdout
    m = re.search(r"free percentage: (\d+)%", out)
    free = int(m.group(1)) if m else 0
    ps = subprocess.run(["ollama", "ps"], capture_output=True, text=True).stdout.strip().splitlines() if subprocess.run(["pgrep", "ollama"], capture_output=True).returncode == 0 else []
    loaded = [l for l in ps[1:] if l.strip()]
    if free < min_free or loaded:
        sys.exit(f"refusing to start: free memory {free}% (need {min_free}%), ollama models loaded: {loaded}")
    return free


def load_set(folder: Path, names=None):
    items = C.clips(folder)
    if names is not None:
        by = {n: (n, w, r) for n, w, r in items}
        items = [by[n] for n in names]
    out = []
    for name, wav, ref in items:
        audio = C.read_wav(wav)
        assert len(audio) <= 30 * 16000, f"{name} is over 30 s"
        out.append({"name": name, "audio": audio, "ref": ref})
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--fraction", type=float, default=1.0, help="share of the train split (prefix of split.json train_order)")
    ap.add_argument("--targets", choices=["dec-attn", "dec-all", "enc"], default="dec-attn")
    ap.add_argument("--enc-layers", type=int, default=8)
    ap.add_argument("--rank", type=int, default=8)
    ap.add_argument("--alpha", type=float, default=16)
    ap.add_argument("--dropout", type=float, default=0.05)
    ap.add_argument("--lr", type=float, default=1e-4)
    ap.add_argument("--epochs", type=int, default=6)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--max-minutes", type=float, default=15)
    ap.add_argument("--sleep-ms", type=float, default=5)
    ap.add_argument("--min-free", type=int, default=40)
    ap.add_argument("--add", default="", help="comma-separated held-out clip names to move into training (jargon probe)")
    ap.add_argument("--wer-every", type=int, default=0, help="held-out greedy WER every N epochs (0 = only at the end)")
    a = ap.parse_args()

    free = safety_check(a.min_free)
    mx.random.seed(a.seed)
    random.seed(a.seed)
    a.out.mkdir(parents=True, exist_ok=True)
    log = (a.out / "log.jsonl").open("w")

    def emit(**kw):
        print(json.dumps(kw), flush=True)
        log.write(json.dumps(kw) + "\n"); log.flush()

    split = json.loads((C.WORK / "sets/split.json").read_text())
    k = max(1, round(len(split["train_order"]) * a.fraction))
    train = load_set(C.WORK / "sets/train", split["train_order"][:k])
    held = load_set(C.WORK / "sets/heldout")
    moved = [n for n in a.add.split(",") if n]
    train += [c for c in held if c["name"] in moved]
    held = [c for c in held if c["name"] not in moved]

    model, tok, _ = C.load_model(C.BASE)
    paths = target_paths(model, a.targets, a.enc_layers)
    loras = apply_lora(model, paths, a.rank, a.alpha, a.dropout)
    n_train = sum(v.size for _, v in tree_flatten(model.trainable_parameters()))
    emit(event="start", targets=a.targets, modules=len(paths), trainable_params=n_train, clips=len(train),
         train_seconds=round(sum(len(c["audio"]) for c in train) / 16000, 1), free_memory_pct=free, args={k2: str(v) for k2, v in vars(a).items()})

    cache_enc = a.targets != "enc"
    for c in train + held:
        c["ids"] = tok.prompt + tok.encode(c["ref"])
        c["labels"] = mx.array(tok.encode(c["ref"]) + [tok.eos])
        if cache_enc:
            c["enc"] = mx.stop_gradient(C.encode(model, c["audio"]))
            mx.eval(c["enc"])
    P = len(tok.prompt)

    def loss_fn(model, c):
        enc = c["enc"] if cache_enc else C.encode(model, c["audio"])
        logits = C.decoder_logits(model, enc, c["ids"])[0, P - 1:].astype(mx.float32)
        return nn.losses.cross_entropy(logits, c["labels"]).mean()

    def held_loss():
        tot = 0.0
        for c in held:
            l = loss_fn(model, c); mx.eval(l); tot += l.item()
        return tot / len(held)

    def held_wer():
        e = n = 0
        for c in held:
            ee, nn_ = C.edit_errors(c["ref"], C.transcribe(model, tok, c["audio"])); e += ee; n += nn_
        return e / n

    opt = optim.Adam(learning_rate=a.lr)
    step_fn = nn.value_and_grad(model, loss_fn)
    C.reset_peak()
    emit(event="epoch", epoch=0, held_loss=round(held_loss(), 4))
    t0 = time.time(); step = 0; stopped = False
    for epoch in range(1, a.epochs + 1):
        order = train[:]; random.shuffle(order)
        tl = 0.0; times = []
        for m in loras: m.active = True
        for c in order:
            ts = time.time()
            loss, grads = step_fn(model, c)
            opt.update(model, grads)
            mx.eval(model.trainable_parameters(), opt.state, loss)
            times.append(time.time() - ts); tl += loss.item(); step += 1
            if a.sleep_ms: time.sleep(a.sleep_ms / 1000)
            if time.time() - t0 > a.max_minutes * 60:
                stopped = True; break
        for m in loras: m.active = False
        row = dict(event="epoch", epoch=epoch, steps=step, train_loss=round(tl / max(len(times), 1), 4), held_loss=round(held_loss(), 4),
                   step_ms_median=round(1000 * sorted(times)[len(times) // 2], 1), peak_gb=round(C.peak_gb(), 2), elapsed_s=round(time.time() - t0, 1))
        if a.wer_every and epoch % a.wer_every == 0:
            row["held_wer"] = round(held_wer(), 4)
        emit(**row)
        if stopped:
            emit(event="stopped", reason=f"over {a.max_minutes} min"); break

    adapters = {k2: v for k2, v in tree_flatten(model.trainable_parameters())}
    mx.save_safetensors(str(a.out / "adapters.safetensors"), adapters)
    (a.out / "adapter_config.json").write_text(json.dumps({
        "base": str(C.BASE), "targets": a.targets, "enc_layers": a.enc_layers, "rank": a.rank, "alpha": a.alpha,
        "scale": a.alpha / a.rank, "modules": [p for p in paths], "fraction": a.fraction, "train_clips": [c["name"] for c in train],
        "epochs": a.epochs, "lr": a.lr, "seed": a.seed}, indent=1))
    emit(event="done", held_wer=round(held_wer(), 4), train_seconds_total=round(time.time() - t0, 1), peak_gb=round(C.peak_gb(), 2))


if __name__ == "__main__":
    main()

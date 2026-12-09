"""Fuse a cohere_lora.py adapter into a full Cohere model directory the Swift app (mlx-audio-swift) can load.

The output keeps the checkpoint's own tensor names (mlx-audio-swift's: merged qkv_proj, decoder.core.*, ...);
every tensor the adapter doesn't touch is copied byte for byte. For each adapted Linear:
  W' = dequantize(W) + scale * (A @ B)^T
and then, by --format:
  q4   same affine 4-bit, group-64 format, on the base's own grid: each group keeps its scale s and bias b
       and only the codes move, q' = clip(q + round(delta / s), 0, 15). Exact when delta is 0.
  q4-fresh  requantize W' from scratch (mx.quantize: new scales and biases). Not idempotent: a zero
       adapter already changes ~15% of packed words, so it adds quantization noise of its own.
  Within a merged qkv_proj, rows of a part the adapter didn't touch are kept as they were.
  f16  store W' as a float16 `weight` without `.scales`/`.biases`. mlx-audio-swift only quantizes a layer
       whose `<path>.scales` is in the file, so these layers load as plain Linear (+~4 MB per 1024x1024).
       In Swift they run as float matmuls: slower and heavier than the 4-bit kernels.
  q8   adapted modules (whole merged qkv_proj) requantized at 8-bit, group 64, and named in config.json's
       "quantization" block ("<module path>": {"group_size": 64, "bits": 8}), which mlx-swift-lm's
       BaseConfiguration reads as per-layer quantization for mlx-audio-swift's loader.
The base directory is only read. Non-weight files (config, tokenizer, ...) are copied.

  python -I cohere_fuse.py --adapters <dir> --out <dir> [--format q4|q4-fresh|q8|f16]
"""
import argparse, json, shutil, sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cohere_common as C
import mlx.core as mx


def unpack(wq: mx.array, bits: int) -> mx.array:
    per = 32 // bits
    shifts = mx.arange(per, dtype=mx.uint32) * bits
    q = (wq[..., None] >> shifts) & ((1 << bits) - 1)
    return q.reshape(wq.shape[0], -1).astype(mx.int32)


def pack(q: mx.array, bits: int) -> mx.array:
    per = 32 // bits
    q = q.astype(mx.uint32).reshape(q.shape[0], -1, per)
    shifts = mx.arange(per, dtype=mx.uint32) * bits
    return (q << shifts).sum(axis=-1).astype(mx.uint32)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--adapters", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--format", choices=["q4", "q4-fresh", "q8", "f16"], default="q4")
    ap.add_argument("--base", type=Path, default=C.BASE)
    a = ap.parse_args()
    assert a.out.resolve() != a.base.resolve(), "never write into the base model directory"

    cfg = json.loads((a.base / "config.json").read_text())
    gs, bits = cfg["quantization"]["group_size"], cfg["quantization"]["bits"]
    acfg = json.loads((a.adapters / "adapter_config.json").read_text())
    scale = acfg["scale"]
    ad = mx.load(str(a.adapters / "adapters.safetensors"))
    base_files = sorted(a.base.glob("*.safetensors"))
    assert len(base_files) == 1, base_files
    meta_in = mx.load(str(base_files[0]), return_metadata=True)[1]
    weights = dict(mx.load(str(base_files[0])))

    # file module -> {part or None: delta (out_rows, in)}
    deltas: dict[str, dict] = {}
    for p in acfg["modules"]:
        A, B = ad[f"{p}.lora_a"].astype(mx.float32), ad[f"{p}.lora_b"].astype(mx.float32)
        fm, part = C.py_module_to_file(p)
        deltas.setdefault(fm, {})[part] = scale * (A @ B).T

    out = {}
    changed = 0
    max_abs_delta = 0.0
    moved_codes = []
    per_layer = {}
    for fm, parts in sorted(deltas.items()):
        wq, s, b = weights[f"{fm}.weight"], weights[f"{fm}.scales"], weights[f"{fm}.biases"]
        W = mx.dequantize(wq, s, b, group_size=gs, bits=bits).astype(mx.float32)
        n_parts = 3 if fm.endswith("qkv_proj") else 1
        rows = W.shape[0] // n_parts
        blocks = []
        for i, part in enumerate(("q", "k", "v") if n_parts == 3 else (None,)):
            sl = slice(i * rows, (i + 1) * rows)
            d = parts.get(part)
            if d is not None:
                max_abs_delta = max(max_abs_delta, float(mx.abs(d).max().item()))
            blocks.append((sl, d))
        if a.format == "f16":
            full = mx.concatenate([W[sl] + d if d is not None else W[sl] for sl, d in blocks], axis=0)
            out[f"{fm}.weight"] = full.astype(mx.float16)
            weights.pop(f"{fm}.scales"); weights.pop(f"{fm}.biases")
        elif a.format == "q8":
            full = mx.concatenate([W[sl] + d if d is not None else W[sl] for sl, d in blocks], axis=0)
            q, qs, qb = mx.quantize(full.astype(mx.float16), group_size=gs, bits=8)
            out[f"{fm}.weight"], out[f"{fm}.scales"], out[f"{fm}.biases"] = q, qs.astype(s.dtype), qb.astype(b.dtype)
            per_layer[fm] = {"group_size": gs, "bits": 8}
        else:
            nw, ns, nb = [], [], []
            for sl, d in blocks:
                if d is None:
                    nw.append(wq[sl]); ns.append(s[sl]); nb.append(b[sl])
                elif a.format == "q4":
                    q = unpack(wq[sl], bits)
                    step = mx.repeat(s[sl].astype(mx.float32), gs, axis=1)
                    q2 = mx.clip(q + mx.round(d / step).astype(mx.int32), 0, (1 << bits) - 1)
                    moved_codes.append(float((q2 != q).astype(mx.float32).mean().item()))
                    nw.append(pack(q2, bits)); ns.append(s[sl]); nb.append(b[sl])
                else:
                    q, qs, qb = mx.quantize((W[sl] + d).astype(mx.float16), group_size=gs, bits=bits)
                    nw.append(q); ns.append(qs.astype(s.dtype)); nb.append(qb.astype(b.dtype))
            out[f"{fm}.weight"] = mx.concatenate(nw, axis=0)
            out[f"{fm}.scales"] = mx.concatenate(ns, axis=0)
            out[f"{fm}.biases"] = mx.concatenate(nb, axis=0)
        changed += 1

    for k, v in weights.items():
        out.setdefault(k, v)
    a.out.mkdir(parents=True, exist_ok=True)
    for f in a.base.iterdir():
        if f.is_file() and f.suffix != ".safetensors":
            shutil.copy2(f, a.out / f.name)
    if per_layer:
        for key in ("quantization", "quantization_config"):
            if key in cfg:
                cfg[key].update(per_layer)
        (a.out / "config.json").write_text(json.dumps(cfg, indent=2))
    mx.save_safetensors(str(a.out / "model.safetensors"), out, metadata=meta_in or {"format": "mlx"})
    (a.out / "fuse_info.json").write_text(json.dumps({"adapters": str(a.adapters), "format": a.format, "modules": changed,
                                                      "max_abs_delta": max_abs_delta, "tensors": len(out),
                                                      "codes_moved": sum(moved_codes) / len(moved_codes) if moved_codes else None}, indent=1))
    moved = f", codes moved {100 * sum(moved_codes) / len(moved_codes):.3f}%" if moved_codes else ""
    print(f"fused {changed} modules ({a.format}), max |delta| {max_abs_delta:.3g}{moved}, {len(out)} tensors -> {a.out}")


if __name__ == "__main__":
    main()

"""Shared pieces of the Cohere Transcribe LoRA spike (P4.5).

The app's checkpoint (beshkenadze/cohere-transcribe-03-2026-mlx-4bit) is stored in mlx-audio-swift's names:
merged `qkv_proj`, `decoder.core.*`, `lm_head`, `bridge_proj`, `encoder.subsampling.convN`. mlx-audio 0.5.9's
Python model (`mlx_audio.stt.models.cohere_asr`) uses the original NeMo-style names with separate q/k/v.
`file_to_py` / `py_to_file` map between the two; a merged qkv tensor (packed 4-bit rows, per-row scales and
biases) is split row-wise into thirds, which is exact because quantization groups run along the input axis.

The audio front end here matches mlx-audio-swift @ dbe5eaac964e (`CohereTranscribeAudio.computeFeatures`),
not mlx-audio Python's: no dither, biased variance, every STFT frame kept. The decoder prompt is the one
Swift builds (`CohereTranscribeTokenizer.buildPromptTokens(language: "en", usePunctuation: true)`):
<|startofcontext|> <|startoftranscript|> <|emo:undefined|> <|en|> <|en|> <|pnc|> <|noitn|> <|notimestamp|> <|nodiarize|>
"""
import json
import re
import unicodedata
import wave
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import numpy as np
from mlx.utils import tree_flatten, tree_unflatten

ROOT = Path.home() / "Library/Application Support/LegacyScribe"
BASE = ROOT / "Models/mlx/beshkenadze/cohere-transcribe-03-2026-mlx-4bit"
WORK = ROOT / "finetune/cohere"

PROMPT_PIECES = [
    "<|startofcontext|>", "<|startoftranscript|>", "<|emo:undefined|>", "<|en|>", "<|en|>",
    "<|pnc|>", "<|noitn|>", "<|notimestamp|>", "<|nodiarize|>",
]
QKV = ("q", "k", "v")
DEC_QKV = {"q": "query_net", "k": "key_net", "v": "value_net"}
ENC_QKV = {"q": "linear_q", "k": "linear_k", "v": "linear_v"}


# ---------------------------------------------------------------- names

def _prefix_file_to_py(k: str) -> str:
    for a, b in (("decoder.core.", "transf_decoder.decoder."), ("decoder.embedding.", "transf_decoder.embedding."),
                 ("lm_head.", "log_softmax.mlp.layer0."), ("bridge_proj.", "encoder_decoder_proj."),
                 ("encoder.subsampling.out.", "encoder.pre_encode.out.")):
        if k.startswith(a):
            return b + k[len(a):]
    m = re.match(r"encoder\.subsampling\.conv(\d)\.(.*)", k)
    if m:
        return f"encoder.pre_encode.conv.{m.group(1)}.{m.group(2)}"
    return k


def file_to_py(weights: dict) -> dict:
    """Checkpoint tensors (Swift names) -> mlx-audio Python names. qkv_proj tensors are split row-wise."""
    out = {}
    for k, v in weights.items():
        if k.endswith("num_batches_tracked") or k.startswith("preprocessor."):
            continue
        k2 = _prefix_file_to_py(k)
        enc = k2.startswith("encoder.")
        m = re.match(r"(.*)\.qkv_proj\.(weight|scales|biases|bias)$", k2)
        if m:
            names = ENC_QKV if enc else DEC_QKV
            parts = mx.split(v, 3, axis=0)
            for p, t in zip(QKV, parts):
                out[f"{m.group(1)}.{names[p]}.{m.group(2)}"] = t
            continue
        if enc:
            k2 = k2.replace("self_attn.out_proj.", "self_attn.linear_out.").replace("self_attn.pos_proj.", "self_attn.linear_pos.")
        else:
            k2 = k2.replace(".out_proj.", ".out_projection.")
        out[k2] = v
    return out


def py_module_to_file(path: str) -> tuple[str, str | None]:
    """Python module path of a Linear -> (checkpoint module path, qkv part or None)."""
    for part, name in list(DEC_QKV.items()) + list(ENC_QKV.items()):
        if path.endswith("." + name):
            base = path[: -len(name) - 1]
            return _py_prefix_to_file(base) + ".qkv_proj", part
    p = path
    if p.startswith("encoder."):
        p = p.replace("self_attn.linear_out", "self_attn.out_proj").replace("self_attn.linear_pos", "self_attn.pos_proj")
    else:
        p = p.replace(".out_projection", ".out_proj")
    return _py_prefix_to_file(p), None


def _py_prefix_to_file(k: str) -> str:
    for b, a in (("decoder.core.", "transf_decoder.decoder."), ("decoder.embedding.", "transf_decoder.embedding."),
                 ("lm_head", "log_softmax.mlp.layer0"), ("bridge_proj", "encoder_decoder_proj"),
                 ("encoder.subsampling.out", "encoder.pre_encode.out")):
        if k.startswith(a):
            return b + k[len(a):]
    m = re.match(r"encoder\.pre_encode\.conv\.(\d)(.*)", k)
    if m:
        return f"encoder.subsampling.conv{m.group(1)}{m.group(2)}"
    return k


# ---------------------------------------------------------------- model

class Tokenizer:
    def __init__(self, model_dir: Path):
        import sentencepiece as spm
        self.sp = spm.SentencePieceProcessor()
        self.sp.load(str(model_dir / "tokenizer.model"))
        added = json.loads((model_dir / "tokenizer_config.json").read_text())["added_tokens_decoder"]
        self.special = {int(i) for i in added}
        self.piece = {v["content"]: int(i) for i, v in added.items()}
        self.eos = self.piece["<|endoftext|>"]
        self.prompt = [self.piece[p] for p in PROMPT_PIECES]

    def encode(self, text: str) -> list[int]:
        return list(self.sp.encode(text))

    def decode(self, ids) -> str:
        return self.sp.decode([int(i) for i in ids if int(i) not in self.special]).strip()


def load_model(model_dir: Path = BASE):
    """mlx-audio's Python Cohere model with the checkpoint's weights, quantized where the file is."""
    from mlx_audio.stt.models.cohere_asr.cohere_asr import Model
    cfg = json.loads((model_dir / "config.json").read_text())
    model = Model(cfg)
    raw = {}
    for f in sorted(model_dir.glob("*.safetensors")):
        raw.update(mx.load(str(f)))
    w = file_to_py(raw)
    q = cfg.get("quantization") or {}
    if q:
        nn.quantize(model, group_size=q["group_size"], bits=q["bits"],
                    class_predicate=lambda p, m: f"{p}.scales" in w)
    expected = dict(tree_flatten(model.parameters()))
    missing = [k for k in expected if k not in w and "pos_enc" not in k and not k.endswith(".pe")]
    extra = [k for k in w if k not in expected]
    if missing or extra:
        raise RuntimeError(f"weight mismatch: missing {missing[:5]} ({len(missing)}), extra {extra[:5]} ({len(extra)})")
    for k, v in w.items():
        if expected[k].shape != v.shape:
            raise RuntimeError(f"shape mismatch {k}: model {expected[k].shape} file {v.shape}")
    model.update(tree_unflatten(list(w.items())))
    model.eval()
    mx.eval(model.parameters())
    return model, Tokenizer(model_dir), cfg


# ---------------------------------------------------------------- audio

def read_wav(path: Path) -> np.ndarray:
    with wave.open(str(path)) as w:
        assert w.getframerate() == 16000 and w.getnchannels() == 1, path
        width = w.getsampwidth()
        data = w.readframes(w.getnframes())
    if width == 2:
        return np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768.0
    if width == 4:
        return np.frombuffer(data, dtype="<i4").astype(np.float32) / 2147483648.0
    raise ValueError(f"{path}: {width * 8}-bit WAV not handled")


_FB = None
_WIN = None


def features(audio: np.ndarray) -> mx.array:
    """(1, frames, 128) log-mel features, as mlx-audio-swift computes them."""
    global _FB, _WIN
    from mlx_audio.dsp import hanning, mel_filters
    if _FB is None:
        _FB = mel_filters(16000, 512, 128, norm="slaney", mel_scale="slaney").astype(mx.float32)  # (257, 128) or (128, 257)
        if _FB.shape[0] == 128:
            _FB = _FB.T
        win = hanning(400, periodic=False).astype(mx.float32)
        _WIN = mx.concatenate([mx.zeros((56,)), win, mx.zeros((56,))])
    x = mx.array(audio, dtype=mx.float32)
    x = mx.concatenate([x[:1], x[1:] - 0.97 * x[:-1]])
    x = mx.concatenate([mx.zeros((256,)), x, mx.zeros((256,))])
    n = 1 + (x.shape[0] - 512) // 160
    frames = mx.as_strided(x, (n, 512), (160, 1)) * _WIN
    power = mx.square(mx.abs(mx.fft.rfft(frames, axis=1)))
    mel = mx.log(power @ _FB + 2.0 ** -24)  # (frames, 128)
    mean = mel.mean(axis=0, keepdims=True)
    std = mx.sqrt(mel.var(axis=0, keepdims=True)) + 1e-5
    return ((mel - mean) / std)[None]


def encode(model, audio: np.ndarray) -> mx.array:
    """Encoder output after the bridge projection, (1, T, 1024)."""
    feats = features(audio)
    enc, _ = model.encoder(feats, mx.array([feats.shape[1]], dtype=mx.int32))
    if model.encoder_decoder_proj is not None:
        enc = model.encoder_decoder_proj(enc)
    return enc


def decoder_logits(model, enc: mx.array, ids: list[int]) -> mx.array:
    hidden, _ = model.transf_decoder(mx.array([ids], dtype=mx.int32), enc, cache=None, start_pos=0)
    return model.log_softmax.mlp.layer0(hidden)


def transcribe(model, tok: Tokenizer, audio: np.ndarray, max_tokens: int = 400) -> str:
    """Greedy decoding like CohereTranscribeModel.generateSingleChunk (one pass; all spike clips are < 30 s)."""
    enc = encode(model, audio)
    cache = model.make_cache()
    hidden, cache = model.transf_decoder(mx.array([tok.prompt], dtype=mx.int32), enc, cache=cache, start_pos=0)
    head = model.log_softmax.mlp.layer0
    token = int(mx.argmax(head(hidden[:, -1, :]), axis=-1).item())
    out = []
    pos = len(tok.prompt)
    while token != tok.eos and len(out) < max_tokens:
        out.append(token)
        hidden, cache = model.transf_decoder(mx.array([[token]], dtype=mx.int32), enc, cache=cache, start_pos=pos)
        token = int(mx.argmax(head(hidden[:, -1, :]), axis=-1).item())
        pos += 1
    return tok.decode(out).replace("\n", " ").strip()


# ---------------------------------------------------------------- data + WER

def clips(folder: Path):
    """[(name, wav path, reference)] for an lsbench fixture folder, sorted like lsbench."""
    out = []
    for p in sorted(folder.iterdir(), key=lambda p: p.name):
        if p.suffix.lower() == ".wav":
            ref = p.with_suffix(".txt")
            out.append((p.stem, p, ref.read_text().strip() if ref.exists() else None))
    return out


def wer_words(text: str) -> list[str]:
    """Port of tools/lsbench WER.normalize."""
    t = text.lower().replace("’", "'").replace("-", " ")
    kept = "".join(c if (unicodedata.category(c)[0] in "LNM" or c == "'") else " " for c in t)
    return [w.strip("'") for w in kept.split() if w.strip("'")]


def edit_errors(ref: str, hyp: str) -> tuple[int, int]:
    r, h = wer_words(ref), wer_words(hyp)
    prev = list(range(len(h) + 1))
    for i in range(1, len(r) + 1):
        cur = [i] + [0] * len(h)
        for j in range(1, len(h) + 1):
            cur[j] = min(prev[j - 1] + (r[i - 1] != h[j - 1]), prev[j] + 1, cur[j - 1] + 1)
        prev = cur
    return prev[-1], len(r)


def peak_gb() -> float:
    f = getattr(mx, "get_peak_memory", None) or mx.metal.get_peak_memory
    return f() / 1e9


def reset_peak():
    f = getattr(mx, "reset_peak_memory", None) or mx.metal.reset_peak_memory
    f()

"""Offline diagnostic only. Reads the fixed synthetic TSV and explicit local safetensors."""
import sys
import os
import time
import resource
import hashlib
import json
from pathlib import Path


def offline(event, args):
    if event.startswith("socket.") or event in ("subprocess.Popen", "os.system"):
        raise RuntimeError("offline test")


sys.addaudithook(offline)
os.environ["TOKENIZERS_PARALLELISM"] = "false"
import numpy as np
from tokenizers import Tokenizer


def norm(x, name):
    centered = x - x.mean(-1, keepdims=True)
    return (centered / np.sqrt((centered ** 2).mean(-1, keepdims=True) + 1e-12)
            * weights[name + ".weight"] + weights[name + ".bias"])


def quantize(x):
    scale = np.maximum(np.max(np.abs(x), axis=-1, keepdims=True), 1e-12) / 127
    return np.rint(x / scale).clip(-127, 127).astype(np.int8), scale.astype(np.float32)


def linear(x, name):
    kernel = weights[name + ".weight"]
    if isinstance(kernel, tuple):
        # Reference signed INT8 operands with wide accumulation. This is
        # deliberately portable, not an optimized ONNX Runtime kernel.
        data, factor = quantize(x)
        w, scale = kernel
        acc = np.matmul(data, w.T, dtype=np.int32)
        return acc.astype(np.float32) * factor * scale.T + weights[name + ".bias"]
    return x @ kernel.T + weights[name + ".bias"]


def encode(text):
    ids = tokenizer.encode(text).ids
    n = len(ids)
    x = norm(weights["embeddings.word_embeddings.weight"][ids]
             + weights["embeddings.position_embeddings.weight"][:n]
             + weights["embeddings.token_type_embeddings.weight"][0], "embeddings.LayerNorm")
    for layer in range(12):
        base = f"encoder.layer.{layer}."
        q, k, v = [linear(x, base + "attention.self." + name).reshape(n, 12, 32).transpose(1, 0, 2)
                   for name in ("query", "key", "value")]
        prob = softmax((q @ k.transpose(0, 2, 1)) / np.sqrt(32.0), axis=-1)
        context = (prob @ v).transpose(1, 0, 2).reshape(n, 384)
        x = norm(x + linear(context, base + "attention.output.dense"), base + "attention.output.LayerNorm")
        mid = linear(x, base + "intermediate.dense")
        mid = 0.5 * mid * (1 + erf(mid / np.sqrt(2.0)))
        x = norm(x + linear(mid, base + "output.dense"), base + "output.LayerNorm")
    pooled = x.mean(axis=0)
    return pooled / np.linalg.norm(pooled)


root = Path(sys.argv[1])
if hashlib.sha256((root / "tokenizer.json").read_bytes()).hexdigest() != "2c3387be76557bd40970cec13153b3bbf80407865484b209e655e5e4729076b8":
    raise ValueError("unexpected MiniLM tokenizer")
if "--int8" in sys.argv and "--onnx" in sys.argv:
    raise ValueError("use a prequantized ONNX graph separately")
tokenizer = Tokenizer.from_file(str(root / "tokenizer.json"))
tokenizer.enable_truncation(max_length=128)
corpus = "rc_corpus.tsv" if "--rc" in sys.argv else "hybrid_corpus.tsv"
rows = [line.split("\t") for line in Path(__file__).with_name(corpus).read_text().splitlines()]
if "--onnx" not in sys.argv:
    from scipy.special import erf, softmax
    from safetensors import safe_open
    model = root / "model.safetensors"
    digest = hashlib.sha256()
    with model.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != "eaa086f0ffee582aeb45b36e34cdd1fe2d6de2bef61f8a559a1bbc9bd955917b":
        raise ValueError("unexpected MiniLM weights")
    with safe_open(str(model), framework="numpy") as handle:
        word_key = "embeddings.word_embeddings.weight"
        weights = {key: handle.get_tensor(key) for key in handle.keys() if key != word_key}
        # Map the verified F32 vocabulary instead of copying 250037 rows into RAM.
        with model.open("rb") as stream:
            length = int.from_bytes(stream.read(8), "little")
            desc = json.loads(stream.read(length))[word_key]
        assert desc["dtype"] == "F32" and desc["shape"] == [250037, 384]
        weights[word_key] = np.memmap(model, mode="r", dtype="<f4", shape=tuple(desc["shape"]),
                                      offset=8 + length + desc["data_offsets"][0])

    mode = "minilm"
    if "--int8" in sys.argv:
        mode = "minilm-int8"
        for name in weights:
            if name.startswith("encoder.") and weights[name].ndim == 2:
                weights[name] = quantize(weights[name])

if "--onnx" in sys.argv:
    # Only an explicitly pinned local self-contained encoder is admissible.
    graph = Path(sys.argv[sys.argv.index("--onnx") + 1])
    pin = sys.argv[sys.argv.index("--onnx") + 2]
    import onnxruntime as ort
    payload = graph.read_bytes()
    if hashlib.sha256(payload).hexdigest() != pin:
        raise ValueError("unexpected graph")
    engine = ort.InferenceSession(payload, providers=["CPUExecutionProvider"])
    del payload
    mode = "minilm-onnx"

    def encode(text):
        ids = np.asarray([tokenizer.encode(text).ids], dtype=np.int64)
        available = dict(input_ids=ids, attention_mask=np.ones_like(ids), token_type_ids=np.zeros_like(ids))
        tokens = engine.run(None, {spec.name: available[spec.name] for spec in engine.get_inputs()})[0]
        if tokens.shape != (1, ids.size, 384):
            raise ValueError("expected token vectors")
        pooled = tokens[0].mean(axis=0)
        return pooled / np.linalg.norm(pooled)

start = time.perf_counter()
vectors = np.stack([encode(text) for row in rows for text in row[-2:]])
build = time.perf_counter() - start
assert vectors.shape == (72, 384) and np.isfinite(vectors).all()
assert np.allclose(vectors[0], encode(rows[0][3]))
times, ranks, orders = [], [], []
for i, row in enumerate(rows):
    start = time.perf_counter()
    scores = vectors @ encode(row[2])
    ordered = np.argsort(-scores, kind="stable").tolist()
    orders.append([j for j in ordered if scores[j] > 0][:50])
    ids = ordered[:10]
    times.append((time.perf_counter() - start) * 1000)
    ranks.append(ids.index(i * 2) + 1 if i * 2 in ids else None)
if "--orders" in sys.argv:
    print(json.dumps(orders))
    sys.exit(0)

print(json.dumps(dict(mode=mode, ranks=ranks, p50=round(sorted(times)[17], 2),
                      p95=round(sorted(times)[34], 2), bytes=vectors.nbytes,
                      rss=round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss /
                                (1048576 if sys.platform == "darwin" else 1024), 1),
                      build=round(build, 3), weights=(graph if mode == "minilm-onnx" else model).stat().st_size)))

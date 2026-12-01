"""Measure the installed Python worker's actual Voxtral Fast layer set."""

import sys
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "assets"))
import mlx_tts_worker as worker


def canonical_path(path):
    prefix = "language_model.model.model."
    if not path.startswith(prefix):
        return path
    path = "backbone." + path.removeprefix(prefix)
    for python_name, swift_name in (
        (".self_attn.q_proj", ".attention.wq"),
        (".self_attn.k_proj", ".attention.wk"),
        (".self_attn.v_proj", ".attention.wv"),
        (".self_attn.o_proj", ".attention.wo"),
        (".mlp.gate_proj", ".feed_forward.w1"),
        (".mlp.down_proj", ".feed_forward.w2"),
        (".mlp.up_proj", ".feed_forward.w3"),
    ):
        path = path.replace(python_name, swift_name)
    return path


load = worker._load


def load_with_diagnostics(*args, **kwargs):
    reply = load(*args, **kwargs)
    layers = []
    for path, layer in worker._model.named_modules():
        if isinstance(layer, (nn.QuantizedLinear, nn.QuantizedEmbedding)):
            if (layer.bits, layer.group_size, layer.mode, layer.weight.dtype) != (4, 64, "affine", mx.uint32):
                raise RuntimeError(f"Unexpected quantization on {path}")
            layers.append(canonical_path(path))
    if not layers:
        raise RuntimeError("Python Voxtral Fast loaded without quantized layers")
    return {
        **reply,
        "quantizationBits": 4,
        "quantizationGroupSize": 64,
        "quantizationMode": "affine",
        "quantizedModules": sorted(layers),
        "activeMemoryBytes": mx.get_active_memory(),
        "peakMemoryBytes": mx.get_peak_memory(),
    }


if __name__ == "__main__":
    worker._load = load_with_diagnostics
    raise SystemExit(worker.main())

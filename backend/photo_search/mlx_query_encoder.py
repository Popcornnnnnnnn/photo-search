"""Pure-MLX text-only query encoder extracted from Qwen3-VL-Embedding-2B.

Secondary Macs only encode short text search queries at query time while
reading precomputed image/video vectors from the shared index. Dropping the
vision tower (`model.visual.*`) and quantizing the text tower cuts query-model
memory from ~4.6 GB (PyTorch bf16 VL) down to ~1 GB with zero `torch` or
`transformers` runtime dependencies.
"""

from __future__ import annotations

import gc
import hashlib
import importlib.util
import json
import math
import os
import shutil
import tempfile
import threading
from datetime import datetime, timezone
from functools import lru_cache
from pathlib import Path
from typing import Any

from .config import APP_HOME
from .embeddings import (
    DIMENSIONS,
    EMBEDDING_MODEL,
    EMBEDDING_REVISION,
    QUERY_INSTRUCTION,
    WRAPPER_REVISION,
    normalized,
)

DEFAULT_SOURCE_MODEL_DIR = APP_HOME / "models" / "Qwen3-VL-Embedding-2B"
DEFAULT_MLX_QUERY_DIR = APP_HOME / "models" / "Qwen3-VL-Embedding-2B-text-mlx"
MLX_QUERY_FORMAT = "mlx-text-query-v1"
MLX_QUERY_BACKEND = "mlx-text"
TEXT_WEIGHT_PREFIX = "model.language_model."

_lock = threading.Lock()
_progress_hook = None


def resolve_query_model_dir(path: Path | None = None) -> Path:
    if path is not None:
        return Path(path).expanduser()
    env_path = os.environ.get("PHOTO_SEARCH_QUERY_ENCODER_PATH", "").strip()
    if env_path:
        return Path(env_path).expanduser()
    return DEFAULT_MLX_QUERY_DIR


def format_text_prompt(text: str, *, document: bool = False) -> str:
    """Format a query or document string with the pinned Qwen3-VL chat template."""
    system = "Represent the user's input." if document else QUERY_INSTRUCTION
    return (
        f"<|im_start|>system\n{system}<|im_end|>\n"
        f"<|im_start|>user\n{text}<|im_end|>\n"
        "<|im_start|>assistant\n"
    )


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _load_manifest(model_dir: Path) -> dict[str, Any] | None:
    manifest_path = model_dir / "manifest.json"
    if not manifest_path.is_file():
        return None
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def active_backend_name(model_dir: Path | None = None) -> str:
    manifest = _load_manifest(resolve_query_model_dir(model_dir))
    if manifest and isinstance(manifest.get("bits"), int):
        return f"mlx-text-{manifest['bits']}bit"
    return MLX_QUERY_BACKEND


def is_available(model_dir: Path | None = None) -> bool:
    """Return True when `mlx`, `tokenizers`, and a valid exported checkpoint exist."""
    if importlib.util.find_spec("mlx.core") is None or importlib.util.find_spec("tokenizers") is None:
        return False
    target = resolve_query_model_dir(model_dir)
    required = ("model.safetensors", "config.json", "tokenizer.json", "manifest.json")
    if not all((target / name).is_file() for name in required):
        return False
    manifest = _load_manifest(target)
    if not manifest:
        return False
    return (
        manifest.get("format") == MLX_QUERY_FORMAT
        and manifest.get("model") == EMBEDDING_MODEL
        and manifest.get("model_revision") == EMBEDDING_REVISION
        and manifest.get("wrapper_revision") == WRAPPER_REVISION
        and manifest.get("dimensions") == DIMENSIONS
    )


def _build_qwen3_text_model(text_config: dict[str, Any]):
    import mlx.core as mx
    import mlx.nn as nn

    class Qwen3TextAttention(nn.Module):
        def __init__(self, cfg: dict[str, Any]):
            super().__init__()
            hidden_size = int(cfg["hidden_size"])
            self.num_attention_heads = int(cfg["num_attention_heads"])
            self.num_key_value_heads = int(cfg["num_key_value_heads"])
            self.head_dim = int(cfg.get("head_dim", hidden_size // self.num_attention_heads))
            self.scale = self.head_dim**-0.5
            bias = bool(cfg.get("attention_bias", False))
            eps = float(cfg.get("rms_norm_eps", 1e-6))
            rope_theta = float(cfg.get("rope_theta", 5000000.0))

            self.q_proj = nn.Linear(hidden_size, self.num_attention_heads * self.head_dim, bias=bias)
            self.k_proj = nn.Linear(hidden_size, self.num_key_value_heads * self.head_dim, bias=bias)
            self.v_proj = nn.Linear(hidden_size, self.num_key_value_heads * self.head_dim, bias=bias)
            self.o_proj = nn.Linear(self.num_attention_heads * self.head_dim, hidden_size, bias=bias)
            self.q_norm = nn.RMSNorm(self.head_dim, eps=eps)
            self.k_norm = nn.RMSNorm(self.head_dim, eps=eps)
            self.rope = nn.RoPE(self.head_dim, traditional=False, base=rope_theta)

        def __call__(self, x: mx.array) -> mx.array:
            batch, seq_len, _ = x.shape
            queries = self.q_norm(self.q_proj(x).reshape(batch, seq_len, self.num_attention_heads, self.head_dim))
            keys = self.k_norm(self.k_proj(x).reshape(batch, seq_len, self.num_key_value_heads, self.head_dim))
            values = self.v_proj(x).reshape(batch, seq_len, self.num_key_value_heads, self.head_dim)

            queries = self.rope(queries.transpose(0, 2, 1, 3))
            keys = self.rope(keys.transpose(0, 2, 1, 3))
            values = values.transpose(0, 2, 1, 3)

            mask = "causal" if seq_len > 1 else None
            output = mx.fast.scaled_dot_product_attention(
                queries, keys, values, scale=self.scale, mask=mask
            )
            output = output.transpose(0, 2, 1, 3).reshape(
                batch, seq_len, self.num_attention_heads * self.head_dim
            )
            return self.o_proj(output)

    class Qwen3TextMLP(nn.Module):
        def __init__(self, cfg: dict[str, Any]):
            super().__init__()
            hidden_size = int(cfg["hidden_size"])
            intermediate_size = int(cfg["intermediate_size"])
            self.gate_proj = nn.Linear(hidden_size, intermediate_size, bias=False)
            self.up_proj = nn.Linear(hidden_size, intermediate_size, bias=False)
            self.down_proj = nn.Linear(intermediate_size, hidden_size, bias=False)

        def __call__(self, x: mx.array) -> mx.array:
            return self.down_proj(nn.silu(self.gate_proj(x)) * self.up_proj(x))

    class Qwen3TextDecoderLayer(nn.Module):
        def __init__(self, cfg: dict[str, Any]):
            super().__init__()
            hidden_size = int(cfg["hidden_size"])
            eps = float(cfg.get("rms_norm_eps", 1e-6))
            self.self_attn = Qwen3TextAttention(cfg)
            self.mlp = Qwen3TextMLP(cfg)
            self.input_layernorm = nn.RMSNorm(hidden_size, eps=eps)
            self.post_attention_layernorm = nn.RMSNorm(hidden_size, eps=eps)

        def __call__(self, x: mx.array) -> mx.array:
            h = x + self.self_attn(self.input_layernorm(x))
            return h + self.mlp(self.post_attention_layernorm(h))

    class Qwen3TextEmbeddingModel(nn.Module):
        def __init__(self, cfg: dict[str, Any]):
            super().__init__()
            vocab_size = int(cfg["vocab_size"])
            hidden_size = int(cfg["hidden_size"])
            num_layers = int(cfg["num_hidden_layers"])
            eps = float(cfg.get("rms_norm_eps", 1e-6))
            self.embed_tokens = nn.Embedding(vocab_size, hidden_size)
            self.layers = [Qwen3TextDecoderLayer(cfg) for _ in range(num_layers)]
            self.norm = nn.RMSNorm(hidden_size, eps=eps)

        def __call__(self, input_ids: mx.array) -> mx.array:
            h = self.embed_tokens(input_ids)
            for layer in self.layers:
                h = layer(h)
            return self.norm(h)

    return Qwen3TextEmbeddingModel(text_config)


def apply_quantization(
    model,
    *,
    bits: int,
    group_size: int,
    embed_bits: int | None = None,
) -> None:
    """Quantize linear and (optionally) embedding layers in-place."""
    import mlx.nn as nn

    resolved_embed_bits = bits if embed_bits is None else embed_bits
    if bits not in (4, 5, 6, 8):
        raise ValueError(f"Unsupported linear quantization bits: {bits}")
    if resolved_embed_bits not in (4, 5, 6, 8, 16):
        raise ValueError(f"Unsupported embedding quantization bits: {resolved_embed_bits}")

    if resolved_embed_bits == bits:
        nn.quantize(model, group_size=group_size, bits=bits)
        return

    def predicate(_path: str, module: nn.Module) -> bool | dict[str, int]:
        if isinstance(module, nn.Embedding):
            if resolved_embed_bits == 16:
                return False
            return {"group_size": group_size, "bits": resolved_embed_bits}
        if isinstance(module, nn.Linear):
            return {"group_size": group_size, "bits": bits}
        return False

    nn.quantize(model, group_size=group_size, bits=bits, class_predicate=predicate)


def export_mlx_query_encoder(
    *,
    source_dir: Path = DEFAULT_SOURCE_MODEL_DIR,
    output_dir: Path | None = None,
    bits: int = 6,
    group_size: int = 64,
    embed_bits: int | None = 4,
    weights: dict[str, Any] | None = None,
    text_config: dict[str, Any] | None = None,
    tokenizer_path: Path | None = None,
) -> dict[str, Any]:
    """Strip the vision tower and export a quantized text-only MLX checkpoint."""
    import mlx.core as mx
    from mlx.utils import tree_flatten

    resolved_source = Path(source_dir).expanduser()
    resolved_output = resolve_query_model_dir(output_dir)
    resolved_embed_bits = bits if embed_bits is None else embed_bits

    if text_config is None:
        config_file = resolved_source / "config.json"
        if not config_file.is_file():
            raise RuntimeError(f"Missing source model config at {config_file}")
        full_config = json.loads(config_file.read_text(encoding="utf-8"))
        if full_config.get("model_type") != "qwen3_vl" or "text_config" not in full_config:
            raise RuntimeError(f"Unexpected model config at {config_file}")
        resolved_text_config = dict(full_config["text_config"])
    else:
        resolved_text_config = dict(text_config)

    if int(resolved_text_config["hidden_size"]) != DIMENSIONS and weights is None:
        raise RuntimeError(
            f"Expected hidden_size {DIMENSIONS}, found {resolved_text_config.get('hidden_size')}"
        )

    resolved_tokenizer = tokenizer_path or (resolved_source / "tokenizer.json")
    if not resolved_tokenizer.is_file():
        raise RuntimeError(f"Missing tokenizer.json at {resolved_tokenizer}")

    if weights is None:
        weights_file = resolved_source / "model.safetensors"
        if not weights_file.is_file():
            raise RuntimeError(f"Missing source weights at {weights_file}")
        raw_weights = mx.load(str(weights_file))
    else:
        raw_weights = weights

    text_weights = [
        (key[len(TEXT_WEIGHT_PREFIX):], tensor)
        for key, tensor in raw_weights.items()
        if key.startswith(TEXT_WEIGHT_PREFIX)
    ]
    if not text_weights:
        raise RuntimeError(f"No {TEXT_WEIGHT_PREFIX}* tensors found in source checkpoint")

    model = _build_qwen3_text_model(resolved_text_config)
    model.load_weights(text_weights, strict=True)
    apply_quantization(model, bits=bits, group_size=group_size, embed_bits=resolved_embed_bits)
    mx.eval(model.parameters())

    flat_weights = dict(tree_flatten(model.parameters()))
    resolved_output.parent.mkdir(parents=True, exist_ok=True)
    resolved_output.mkdir(parents=True, exist_ok=True)

    quant_meta = {
        "group_size": int(group_size),
        "bits": int(bits),
        "embed_bits": int(resolved_embed_bits),
    }
    exported_config = {
        **resolved_text_config,
        "model_type": "qwen3_vl_text",
        "quantization": quant_meta,
    }

    with tempfile.TemporaryDirectory(dir=resolved_output.parent) as stage:
        stage_dir = Path(stage)
        stage_weights = stage_dir / "model.safetensors"
        stage_config = stage_dir / "config.json"
        stage_tokenizer = stage_dir / "tokenizer.json"
        stage_manifest = stage_dir / "manifest.json"

        mx.save_safetensors(
            str(stage_weights),
            flat_weights,
            metadata={
                "format": MLX_QUERY_FORMAT,
                "model": EMBEDDING_MODEL,
                "model_revision": EMBEDDING_REVISION,
            },
        )
        shutil.copy2(resolved_tokenizer, stage_tokenizer)
        stage_config.write_text(json.dumps(exported_config, ensure_ascii=False, indent=2), encoding="utf-8")

        manifest = {
            "format": MLX_QUERY_FORMAT,
            "backend": f"{MLX_QUERY_BACKEND}-{int(bits)}bit",
            "model": EMBEDDING_MODEL,
            "model_revision": EMBEDDING_REVISION,
            "wrapper_revision": WRAPPER_REVISION,
            "dimensions": int(resolved_text_config["hidden_size"]),
            **quant_meta,
            "weights_bytes": stage_weights.stat().st_size,
            "weights_sha256": _sha256_file(stage_weights),
            "tokenizer_sha256": _sha256_file(stage_tokenizer),
            "created_at": datetime.now(timezone.utc).isoformat(),
        }
        stage_manifest.write_text(json.dumps(manifest, ensure_ascii=False, indent=2), encoding="utf-8")

        for filename in ("model.safetensors", "config.json", "tokenizer.json", "manifest.json"):
            os.replace(stage_dir / filename, resolved_output / filename)

    return {
        "output_dir": str(resolved_output),
        **manifest,
    }


class MLXQueryEmbedder:
    """Fast pure-MLX text query embedder using the stripped quantized text tower."""

    def __init__(self, model_dir: Path | None = None, progress=None):
        import mlx.core as mx
        from tokenizers import Tokenizer

        def report(fraction: float, stage: str) -> None:
            if progress is not None:
                progress(fraction, stage)

        target = resolve_query_model_dir(model_dir)
        manifest = _load_manifest(target)
        if not manifest or manifest.get("format") != MLX_QUERY_FORMAT:
            raise RuntimeError(
                "Export the 4-bit MLX query encoder before using MLX visual search"
            )
        config_path = target / "config.json"
        weights_path = target / "model.safetensors"
        tokenizer_path = target / "tokenizer.json"
        if not (config_path.is_file() and weights_path.is_file() and tokenizer_path.is_file()):
            raise RuntimeError(f"Incomplete MLX query encoder checkpoint at {target}")

        report(0.10, "Loading quantized query encoder config")
        cfg = json.loads(config_path.read_text(encoding="utf-8"))
        quant = cfg.get("quantization") or manifest
        bits = int(quant["bits"])
        group_size = int(quant["group_size"])
        embed_bits = int(quant.get("embed_bits", bits))

        self.model = _build_qwen3_text_model(cfg)
        apply_quantization(self.model, bits=bits, group_size=group_size, embed_bits=embed_bits)

        report(0.45, f"Loading {bits}-bit text weights into unified memory")
        loaded_weights = mx.load(str(weights_path))
        self.model.load_weights(list(loaded_weights.items()), strict=True)
        mx.eval(self.model.parameters())

        report(0.85, "Loading fast tokenizer")
        self.tokenizer = Tokenizer.from_file(str(tokenizer_path))
        self.endoftext_token_id = self.tokenizer.token_to_id("<|endoftext|>")
        if self.endoftext_token_id is None:
            raise RuntimeError("Tokenizer is missing <|endoftext|> token")
        self.dimensions = int(cfg["hidden_size"])
        report(1.0, "Visual search is ready")

    def encode(self, text: str, *, document: bool = False) -> list[float]:
        import mlx.core as mx

        prompt = format_text_prompt(text, document=document)
        token_ids = self.tokenizer.encode(prompt, add_special_tokens=True).ids
        if not token_ids or token_ids[-1] != self.endoftext_token_id:
            raise RuntimeError("Tokenized query did not end with expected <|endoftext|> token")

        input_ids = mx.array([token_ids], dtype=mx.int32)
        hidden = self.model(input_ids)
        last_hidden = hidden[0, -1].astype(mx.float32)
        mx.eval(last_hidden)
        vector = [float(value) for value in last_hidden.tolist()]
        if len(vector) != self.dimensions:
            raise RuntimeError(f"Expected {self.dimensions} dims, got {len(vector)}")
        return normalized(vector)

    def encode_batch(
        self,
        texts: list[str],
        *,
        document: bool = False,
        batch_size: int = 8,
    ) -> list[list[float]]:
        """Encode multiple texts using right-padded causal last-token pooling.

        Because attention is strictly causal and RoPE positions start at 0,
        right-padding never affects tokens at indices `< seq_len`, preserving
        parity with single-item `encode` while improving throughput.
        """
        if not texts:
            return []
        if len(texts) == 1 or batch_size <= 1:
            return [self.encode(text, document=document) for text in texts]

        import mlx.core as mx

        tokenized: list[tuple[int, int, list[int]]] = []
        for idx, text in enumerate(texts):
            prompt = format_text_prompt(text, document=document)
            token_ids = self.tokenizer.encode(prompt, add_special_tokens=True).ids
            if not token_ids or token_ids[-1] != self.endoftext_token_id:
                raise RuntimeError("Tokenized text did not end with expected <|endoftext|> token")
            tokenized.append((len(token_ids), idx, token_ids))

        tokenized.sort(key=lambda item: item[0])
        results: list[list[float] | None] = [None] * len(texts)
        pad_id = self.endoftext_token_id

        for start in range(0, len(tokenized), batch_size):
            chunk = tokenized[start:start + batch_size]
            max_len = chunk[-1][0]
            padded = [ids + [pad_id] * (max_len - length) for length, _, ids in chunk]
            input_ids = mx.array(padded, dtype=mx.int32)
            hidden = self.model(input_ids)
            last_indices = mx.array([length - 1 for length, _, _ in chunk], dtype=mx.int32)
            row_indices = mx.arange(len(chunk), dtype=mx.int32)
            picked = hidden[row_indices, last_indices].astype(mx.float32)
            mx.eval(picked)
            rows = picked.tolist()
            for (_, orig_idx, _), row_vec in zip(chunk, rows):
                vector = [float(value) for value in row_vec]
                if len(vector) != self.dimensions:
                    raise RuntimeError(f"Expected {self.dimensions} dims, got {len(vector)}")
                results[orig_idx] = normalized(vector)

        return [vec for vec in results if vec is not None]


@lru_cache(maxsize=1)
def mlx_query_embedder() -> MLXQueryEmbedder:
    return MLXQueryEmbedder(progress=_progress_hook)


def load_mlx_query_embedder(progress=None) -> MLXQueryEmbedder:
    global _progress_hook
    _progress_hook = progress
    try:
        return mlx_query_embedder()
    finally:
        _progress_hook = None


def is_mlx_query_loaded() -> bool:
    return mlx_query_embedder.cache_info().currsize > 0


def unload_mlx_query_embedder() -> None:
    mlx_query_embedder.cache_clear()
    mlx_embed_query.cache_clear()
    gc.collect()
    try:
        import mlx.core as mx

        mx.clear_cache()
    except Exception:
        pass


def mlx_query_resident_bytes() -> int:
    if not is_mlx_query_loaded():
        return 0
    try:
        import mlx.core as mx

        return int(mx.get_active_memory())
    except Exception:
        return 0


@lru_cache(maxsize=128)
def mlx_embed_query(query: str) -> tuple[float, ...]:
    with _lock:
        return tuple(mlx_query_embedder().encode(query))


def mlx_embed_documents(texts: list[str], *, batch_size: int = 8) -> list[list[float]]:
    if not texts:
        return []
    with _lock:
        return mlx_query_embedder().encode_batch(texts, document=True, batch_size=batch_size)


def _cosine(left: list[float], right: list[float]) -> float:
    return sum(a * b for a, b in zip(left, right))


def verify_mlx_query_encoder(
    *,
    model_dir: Path | None = None,
    vectors_path: Path | None = None,
    cases_path: Path | None = None,
) -> dict[str, Any]:
    """Compare MLX query embeddings against saved bf16 benchmark query vectors."""
    resolved_dir = resolve_query_model_dir(model_dir)
    default_bench = APP_HOME / "benchmark-run-100-v1"
    resolved_vectors = vectors_path or (default_bench / "vectors.jsonl")
    resolved_cases = cases_path or (default_bench / "cases.json")

    if not (resolved_vectors.is_file() and resolved_cases.is_file()):
        raise RuntimeError("Missing benchmark vectors.jsonl or cases.json for verification")

    ref_vectors: dict[str, list[float]] = {}
    for line in resolved_vectors.read_text(encoding="utf-8").splitlines():
        row = json.loads(line)
        if str(row.get("id", "")).startswith("query:"):
            ref_vectors[row["id"].removeprefix("query:")] = [float(v) for v in row["vector"]]

    cases = json.loads(resolved_cases.read_text(encoding="utf-8"))
    embedder = MLXQueryEmbedder(resolved_dir)
    cosines: list[float] = []
    details: list[dict[str, Any]] = []
    for case in cases:
        case_id = case["id"]
        if case_id not in ref_vectors:
            continue
        vec = embedder.encode(case["query"])
        sim = _cosine(vec, ref_vectors[case_id])
        if not math.isfinite(sim):
            raise RuntimeError(f"Non-finite cosine for {case_id}")
        cosines.append(sim)
        details.append({"id": case_id, "cosine": round(sim, 5)})

    if not cosines:
        raise RuntimeError("No matching benchmark query vectors found")

    cosines_sorted = sorted(cosines)
    mid = len(cosines_sorted) // 2
    median = (
        cosines_sorted[mid]
        if len(cosines_sorted) % 2 == 1
        else 0.5 * (cosines_sorted[mid - 1] + cosines_sorted[mid])
    )
    return {
        "model_dir": str(resolved_dir),
        "query_count": len(cosines),
        "mean_cosine": round(sum(cosines) / len(cosines), 5),
        "median_cosine": round(median, 5),
        "min_cosine": round(cosines_sorted[0], 5),
        "max_cosine": round(cosines_sorted[-1], 5),
        "cases": details,
    }

from __future__ import annotations

import json
import math
import os
import sys
import fcntl
import gc
import threading
from functools import lru_cache
from pathlib import Path

from .config import APP_HOME


EMBEDDING_MODEL = "Qwen/Qwen3-VL-Embedding-2B"
EMBEDDING_REVISION = "9f2f7e710d6d81056aa5c0a4f04764fec6bb7bda"
WRAPPER_REVISION = "393e2978d27852b0d0230d6994f37f9c15bed73c"
EMBEDDING_NAMESPACE = "image-retrieval-v1"
EMBEDDING_PROMPT = f"official-wrapper-{WRAPPER_REVISION[:8]}:document-default-v1"
QUERY_INSTRUCTION = "Retrieve the personal image that best matches this search query."
VIDEO_EMBEDDING_NAMESPACE = "video-retrieval-v1"
VIDEO_EMBEDDING_PROMPT = f"official-wrapper-{WRAPPER_REVISION[:8]}:video-summary-v1"
DOC_EMBEDDING_NAMESPACE = "doc-retrieval-v1"
DOC_EMBEDDING_PROMPT = f"official-wrapper-{WRAPPER_REVISION[:8]}:doc-summary-v1"
DIMENSIONS = 2048
_lock = threading.Lock()
_query_condition = threading.Condition()
_query_waiters = 0


def normalized(vector: list[float]) -> list[float]:
    if not vector or not all(math.isfinite(v) for v in vector):
        raise ValueError("Embedding contains invalid values")
    norm = math.sqrt(sum(v * v for v in vector))
    if norm == 0:
        raise ValueError("Embedding has zero length")
    return [v / norm for v in vector]


class LocalEmbedder:
    """Pinned Qwen image/text encoding, with the official last-token pooling."""

    def __init__(self, progress=None):
        import torch
        from transformers import Qwen3VLModel, Qwen3VLProcessor
        from transformers.models.qwen3_vl.modeling_qwen3_vl import Qwen3VLPreTrainedModel

        def report(fraction: float, stage: str) -> None:
            if progress is not None:
                progress(fraction, stage)

        class EmbeddingModel(Qwen3VLPreTrainedModel):
            # The embedding checkpoint uses the official wrapper's model.* keys.
            _checkpoint_conversion_mapping = {}

            def __init__(self, config):
                super().__init__(config)
                self.model = Qwen3VLModel(config)
                self.post_init()

            def forward(self, **inputs):
                return self.model(**inputs)

        path = Path(os.environ.get(
            "PHOTO_SEARCH_EMBEDDING_MODEL_PATH",
            APP_HOME / "models" / "Qwen3-VL-Embedding-2B",
        ))
        if not (path / "model.safetensors").is_file():
            raise RuntimeError("Download the pinned Qwen3-VL-Embedding-2B model before vector search")
        report(0.05, "Reading the pinned encoder checkpoint")
        self.device = "mps" if torch.backends.mps.is_available() else "cuda" if torch.cuda.is_available() else "cpu"
        dtype = torch.bfloat16 if self.device != "cpu" else torch.float32
        self.model, loading = EmbeddingModel.from_pretrained(
            path, local_files_only=True, dtype=dtype, attn_implementation="sdpa",
            output_loading_info=True,
        )
        if loading["missing_keys"] or loading["unexpected_keys"] or loading["mismatched_keys"]:
            raise RuntimeError("Embedding checkpoint does not match the pinned model architecture")
        report(0.70, f"Moving 4 GB of weights to {self.device.upper()}")
        self.model = self.model.to(self.device).eval()
        report(0.92, "Loading the image and text processor")
        self.processor = Qwen3VLProcessor.from_pretrained(
            path, local_files_only=True, padding_side="right",
            min_pixels=4096, max_pixels=1024 * 1024,
        )
        report(1.0, "Visual search is ready")

    def encode(self, *, text: str | None = None, image: Path | None = None, document: bool = False) -> list[float]:
        import torch
        from PIL import Image

        content = [{"type": "text", "text": text}] if text is not None else [{"type": "image"}]
        conversation = [
            {"role": "system", "content": [{"type": "text", "text": QUERY_INSTRUCTION if text is not None and not document else "Represent the user's input."}]},
            {"role": "user", "content": content},
        ]
        prompt = self.processor.apply_chat_template(conversation, add_generation_prompt=True, tokenize=False)
        images = None
        if image is not None:
            with Image.open(image) as source:
                images = [source.convert("RGB")]
        inputs = self.processor(text=[prompt], images=images, padding=True, return_tensors="pt").to(self.device)
        with torch.inference_mode():
            output = self.model(**inputs, use_cache=False)
            last = int(inputs["attention_mask"][0].sum().item()) - 1
            vector = output.last_hidden_state[0, last].float().cpu().tolist()
        return normalized(vector)


_progress_hook = None


@lru_cache(maxsize=1)
def local_embedder() -> LocalEmbedder:
    return LocalEmbedder(progress=_progress_hook)


def load_local_embedder(progress=None) -> LocalEmbedder:
    """Load the pinned encoder once and keep it resident in this process."""
    global _progress_hook
    _progress_hook = progress
    try:
        return local_embedder()
    finally:
        _progress_hook = None


def unload_local_embedder() -> None:
    """Release the resident encoder so the process returns its memory."""
    local_embedder.cache_clear()
    embed_query.cache_clear()
    gc.collect()
    try:
        import torch

        if torch.backends.mps.is_available():
            torch.mps.empty_cache()
    except Exception:  # pragma: no cover - only reachable without a local accelerator
        pass


def resident_bytes() -> int:
    """Bytes the resident encoder holds on its compute device, or 0 when idle."""
    if local_embedder.cache_info().currsize == 0:
        return 0
    try:
        import torch

        if torch.backends.mps.is_available():
            return int(torch.mps.driver_allocated_memory())
        if torch.cuda.is_available():
            return int(torch.cuda.memory_allocated())
    except Exception:  # pragma: no cover - only reachable without a local accelerator
        pass
    return 0


def query_encoder_backend() -> str:
    """Choose the query-text encoder backend (`mlx-text-<N>bit` or `torch-bf16-vl`).

    Image and video indexing always stay on the full-precision `LocalEmbedder`.
    When `LocalEmbedder` is already resident in this process (e.g. during batch
    indexing or tests), `"auto"` reuses it rather than loading a second model.
    """
    requested = os.environ.get("PHOTO_SEARCH_QUERY_ENCODER_BACKEND", "auto").strip().lower()
    if requested in {"torch", "torch-bf16", "torch-bf16-vl"}:
        return "torch-bf16-vl"
    if requested in {
        "mlx",
        "mlx4",
        "mlx6",
        "mlx8",
        "mlx-text",
        "mlx-4bit",
        "mlx-4bit-text",
        "mlx-6bit",
        "mlx-8bit",
    }:
        from . import mlx_query_encoder

        return mlx_query_encoder.active_backend_name()
    if requested not in {"", "auto"}:
        raise ValueError(f"Unsupported PHOTO_SEARCH_QUERY_ENCODER_BACKEND: {requested}")
    if local_embedder.cache_info().currsize > 0:
        return "torch-bf16-vl"
    from . import mlx_query_encoder

    if mlx_query_encoder.is_available():
        return mlx_query_encoder.active_backend_name()
    return "torch-bf16-vl"


def is_query_embedder_loaded() -> bool:
    if local_embedder.cache_info().currsize > 0:
        return True
    if query_encoder_backend().startswith("mlx-text"):
        from . import mlx_query_encoder

        return mlx_query_encoder.is_mlx_query_loaded()
    return False


def load_query_embedder(progress=None):
    if query_encoder_backend().startswith("mlx-text"):
        from . import mlx_query_encoder

        return mlx_query_encoder.load_mlx_query_embedder(progress=progress)
    return load_local_embedder(progress=progress)


def unload_query_embedder() -> None:
    embed_query.cache_clear()
    if "photo_search.mlx_query_encoder" in sys.modules:
        from . import mlx_query_encoder

        mlx_query_encoder.unload_mlx_query_embedder()
    if local_embedder.cache_info().currsize > 0:
        unload_local_embedder()


def query_resident_bytes() -> int:
    if local_embedder.cache_info().currsize > 0:
        return resident_bytes()
    if query_encoder_backend().startswith("mlx-text"):
        from . import mlx_query_encoder

        return mlx_query_encoder.mlx_query_resident_bytes()
    return 0


@lru_cache(maxsize=128)
def embed_query(query: str) -> tuple[float, ...]:
    global _query_waiters
    backend = query_encoder_backend()
    with _query_condition:
        _query_waiters += 1
    try:
        if backend.startswith("mlx-text"):
            from .mlx_query_encoder import mlx_embed_query

            return mlx_embed_query(query)
        with _lock:
            return tuple(local_embedder().encode(text=query))
    finally:
        with _query_condition:
            _query_waiters -= 1
            _query_condition.notify_all()


def embedding_count(db, *, source_kind: str | None = None) -> int:
    """Count current compatible assets, optionally within one source library."""
    sql = """SELECT COUNT(DISTINCT a.id) FROM embeddings e JOIN assets a ON a.id=e.asset_id
        WHERE ((e.namespace=? AND e.prompt_version=?) OR (e.namespace=? AND e.prompt_version=?))
        AND e.model=? AND e.model_revision=? AND e.dimensions=?
        AND e.input_sha256=a.sha256 AND e.is_active=1 AND a.is_available=1"""
    args = [EMBEDDING_NAMESPACE, EMBEDDING_PROMPT, VIDEO_EMBEDDING_NAMESPACE,
            VIDEO_EMBEDDING_PROMPT, EMBEDDING_MODEL, EMBEDDING_REVISION, DIMENSIONS]
    if source_kind is not None:
        sql += " AND a.source_kind=?"
        args.append(source_kind)
    return int(db.conn.execute(sql, args).fetchone()[0])


def index_embeddings(db, *, limit: int = 100, progress=print, stop: threading.Event | None = None) -> dict[str, int]:
    """Index photos and whole-video descriptions under distinct encoding contracts."""
    contract = dict(namespace=EMBEDDING_NAMESPACE, model=EMBEDDING_MODEL,
                    revision=EMBEDDING_REVISION, prompt=EMBEDDING_PROMPT, dimensions=DIMENSIONS)
    stop = stop or threading.Event()
    with (db.path.parent / "embedding.lock").open("a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"embedded": 0, "busy": 1}
        video_contract = {**contract, "namespace": VIDEO_EMBEDDING_NAMESPACE, "prompt": VIDEO_EMBEDDING_PROMPT}
        pending = db.embedding_pending(**contract, limit=limit)
        pending += db.embedding_pending(**video_contract, media_type="video", limit=max(0, limit - len(pending)))
        processed = failed = 0
        for asset in pending:
            if stop.is_set():
                break
            with _query_condition:
                _query_condition.wait_for(lambda: _query_waiters == 0 or stop.is_set())
            if stop.is_set():
                break
            try:
                with _lock:
                    is_video = json.loads(asset["metadata_json"]).get("media_type") == "video"
                    if is_video:
                        from .db import search_values
                        annotation = db.active_artifact(asset["id"], "annotation")
                        text = "\n".join(search_values(annotation["data"]))
                        vector = local_embedder().encode(text=text, document=True)
                    else:
                        vector = local_embedder().encode(image=Path(asset["file_path"]))
                db.upsert_embedding(
                    asset_id=asset["id"], namespace=VIDEO_EMBEDDING_NAMESPACE if is_video else EMBEDDING_NAMESPACE,
                    model=EMBEDDING_MODEL, model_revision=EMBEDDING_REVISION,
                    prompt_version=VIDEO_EMBEDDING_PROMPT if is_video else EMBEDDING_PROMPT, vector=vector, input_sha256=asset["sha256"],
                )
                processed += 1
                progress(f"Embedded {processed}/{len(pending)}", flush=True)
            except (OSError, ValueError) as error:
                db.record_error(asset["id"], "embedding", repr(error))
                db.mark_processing_skip(asset["id"], "embedding", repr(error))
                failed += 1
            if stop.wait(0.1):
                break
        remaining = db.embedding_pending(**contract, count=True) + db.embedding_pending(**video_contract, media_type="video", count=True)
        total = embedding_count(db)
        return {"embedded": processed, "total": total, "pending": remaining, "failed": failed}


def doc_embedding_count(db, *, source_kind: str | None = None) -> int:
    """Count current compatible document-summary vectors, optionally within one source library."""
    sql = """SELECT COUNT(DISTINCT a.id) FROM embeddings e JOIN assets a ON a.id=e.asset_id
        WHERE e.namespace=? AND e.prompt_version=?
        AND e.model=? AND e.model_revision=? AND e.dimensions=?
        AND e.input_sha256=a.sha256 AND e.is_active=1 AND a.is_available=1"""
    args = [DOC_EMBEDDING_NAMESPACE, DOC_EMBEDDING_PROMPT, EMBEDDING_MODEL, EMBEDDING_REVISION, DIMENSIONS]
    if source_kind is not None:
        sql += " AND a.source_kind=?"
        args.append(source_kind)
    return int(db.conn.execute(sql, args).fetchone()[0])


def embed_documents(texts: list[str], *, batch_size: int = 8) -> list[list[float]]:
    """Encode structured document summaries via the MLX text encoder (or PyTorch fallback)."""
    if not texts:
        return []
    backend = query_encoder_backend()
    if backend.startswith("mlx-text"):
        from .mlx_query_encoder import mlx_embed_documents

        return mlx_embed_documents(texts, batch_size=batch_size)
    with _lock:
        embedder = local_embedder()
        return [embedder.encode(text=text, document=True) for text in texts]


def index_doc_embeddings(
    db,
    *,
    limit: int | None = 200,
    batch_size: int = 4,
    progress=print,
    stop: threading.Event | None = None,
) -> dict[str, int]:
    """Incrementally backfill `doc-retrieval-v1` text embeddings over structured photo summaries."""
    contract = dict(
        namespace=DOC_EMBEDDING_NAMESPACE,
        model=EMBEDDING_MODEL,
        revision=EMBEDDING_REVISION,
        prompt=DOC_EMBEDDING_PROMPT,
        dimensions=DIMENSIONS,
    )
    stop = stop or threading.Event()
    with (db.path.parent / "doc-embedding.lock").open("a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"embedded": 0, "busy": 1}
        from .db import build_doc_summary

        pending = db.doc_embedding_pending(**contract, limit=limit)
        total_pending = len(pending)
        processed = failed = skipped_empty = 0
        chunk_size = max(1, batch_size)
        window_size = max(chunk_size, min(64, chunk_size * 8))
        for start in range(0, total_pending, window_size):
            if stop.is_set():
                break
            with _query_condition:
                _query_condition.wait_for(lambda: _query_waiters == 0 or stop.is_set())
            if stop.is_set():
                break
            chunk = pending[start:start + window_size]
            chunk_ids = [asset["id"] for asset in chunk]
            ann_map = db.active_artifacts_batch(chunk_ids, "annotation")
            ocr_map = db.active_artifacts_batch(chunk_ids, "ocr")
            tr_map = db.active_artifacts_batch(chunk_ids, "transcript")

            batch_assets = []
            batch_texts: list[str] = []
            for asset in chunk:
                aid = asset["id"]
                summary = build_doc_summary(
                    asset,
                    annotation=ann_map.get(aid),
                    ocr=ocr_map.get(aid),
                    transcript=tr_map.get(aid),
                )
                if not summary:
                    db.mark_processing_skip(aid, "doc-embedding", "empty-doc-summary")
                    skipped_empty += 1
                    continue
                batch_assets.append(asset)
                batch_texts.append(summary)

            if not batch_assets:
                continue

            try:
                vectors = embed_documents(batch_texts, batch_size=chunk_size)
                if len(vectors) != len(batch_assets):
                    raise RuntimeError(
                        f"Expected {len(batch_assets)} document vectors, got {len(vectors)}"
                    )
                for asset, vector in zip(batch_assets, vectors):
                    db.upsert_embedding(
                        asset_id=asset["id"],
                        namespace=DOC_EMBEDDING_NAMESPACE,
                        model=EMBEDDING_MODEL,
                        model_revision=EMBEDDING_REVISION,
                        prompt_version=DOC_EMBEDDING_PROMPT,
                        vector=vector,
                        input_sha256=asset["sha256"],
                    )
                    processed += 1
                if progress is not None:
                    progress(f"Doc-embedded {processed}/{total_pending}", flush=True)
            except (OSError, ValueError, RuntimeError):
                # Fall back to one-by-one encoding so a single bad document does not block the batch.
                for asset, summary in zip(batch_assets, batch_texts):
                    try:
                        vector = embed_documents([summary], batch_size=1)[0]
                        db.upsert_embedding(
                            asset_id=asset["id"],
                            namespace=DOC_EMBEDDING_NAMESPACE,
                            model=EMBEDDING_MODEL,
                            model_revision=EMBEDDING_REVISION,
                            prompt_version=DOC_EMBEDDING_PROMPT,
                            vector=vector,
                            input_sha256=asset["sha256"],
                        )
                        processed += 1
                    except (OSError, ValueError, RuntimeError) as item_error:
                        db.record_error(asset["id"], "doc-embedding", repr(item_error))
                        db.mark_processing_skip(asset["id"], "doc-embedding", repr(item_error))
                        failed += 1
                if progress is not None:
                    progress(f"Doc-embedded {processed}/{total_pending}", flush=True)
            if processed and processed % 256 == 0:
                try:
                    import mlx.core as mx
                    mx.clear_cache()
                except Exception:
                    pass
        remaining = db.doc_embedding_pending(**contract, count=True)
        total = doc_embedding_count(db)
        return {
            "embedded": processed,
            "total": total,
            "pending": remaining,
            "failed": failed,
            "skipped_empty": skipped_empty,
        }


def compatible(row: dict) -> bool:
    return (
        row["model"] == EMBEDDING_MODEL
        and row["model_revision"] == EMBEDDING_REVISION
        and (
            (row.get("namespace", EMBEDDING_NAMESPACE) == EMBEDDING_NAMESPACE and row["prompt_version"] == EMBEDDING_PROMPT)
            or (row.get("namespace") == VIDEO_EMBEDDING_NAMESPACE and row["prompt_version"] == VIDEO_EMBEDDING_PROMPT)
            or (row.get("namespace") == DOC_EMBEDDING_NAMESPACE and row["prompt_version"] == DOC_EMBEDDING_PROMPT)
        )
        and row["dimensions"] == DIMENSIONS
    )

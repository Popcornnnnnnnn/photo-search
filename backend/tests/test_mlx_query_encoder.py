import json
import math
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

try:
    import mlx.core as mx
    from mlx.utils import tree_flatten
    from tokenizers import Tokenizer
    from tokenizers.models import WordLevel
    from tokenizers.pre_tokenizers import Whitespace
    from tokenizers.processors import TemplateProcessing

    _HAS_MLX_DEPS = True
except ImportError:
    mx = None
    tree_flatten = None
    Tokenizer = None
    WordLevel = None
    Whitespace = None
    TemplateProcessing = None
    _HAS_MLX_DEPS = False

from photo_search import embeddings, mlx_query_encoder
from photo_search.embeddings import (
    DIMENSIONS,
    EMBEDDING_MODEL,
    EMBEDDING_REVISION,
    QUERY_INSTRUCTION,
    WRAPPER_REVISION,
)


def _make_test_tokenizer(path: Path) -> None:
    vocab = {
        "<|im_start|>": 0,
        "<|im_end|>": 1,
        "<|endoftext|>": 2,
        "system": 3,
        "user": 4,
        "assistant": 5,
        "hello": 6,
        "world": 7,
        "photo": 8,
    }
    tok = Tokenizer(WordLevel(vocab=vocab, unk_token="<|endoftext|>"))
    tok.pre_tokenizer = Whitespace()
    tok.post_processor = TemplateProcessing(
        single="$A <|endoftext|>",
        special_tokens=[("<|endoftext|>", 2)],
    )
    tok.save(str(path))


class MLXQueryEncoderTests(unittest.TestCase):
    def setUp(self):
        mlx_query_encoder.unload_mlx_query_embedder()
        embeddings.local_embedder.cache_clear()
        embeddings.embed_query.cache_clear()

    def tearDown(self):
        mlx_query_encoder.unload_mlx_query_embedder()
        embeddings.local_embedder.cache_clear()
        embeddings.embed_query.cache_clear()

    def test_format_text_prompt_matches_query_and_document_instructions(self):
        query_prompt = mlx_query_encoder.format_text_prompt("sunlit lake")
        self.assertIn(QUERY_INSTRUCTION, query_prompt)
        self.assertIn("user\nsunlit lake<|im_end|>", query_prompt)
        self.assertTrue(query_prompt.endswith("<|im_start|>assistant\n"))

        doc_prompt = mlx_query_encoder.format_text_prompt("video summary", document=True)
        self.assertIn("Represent the user's input.", doc_prompt)
        self.assertNotIn(QUERY_INSTRUCTION, doc_prompt)

    def test_query_encoder_backend_routing(self):
        with patch.dict(os.environ, {"PHOTO_SEARCH_QUERY_ENCODER_BACKEND": "torch"}):
            self.assertEqual(embeddings.query_encoder_backend(), "torch-bf16-vl")

        with patch.dict(os.environ, {"PHOTO_SEARCH_QUERY_ENCODER_BACKEND": "mlx6"}), \
             patch.object(mlx_query_encoder, "active_backend_name", return_value="mlx-text-6bit"):
            self.assertEqual(embeddings.query_encoder_backend(), "mlx-text-6bit")

        with patch.dict(os.environ, {"PHOTO_SEARCH_QUERY_ENCODER_BACKEND": "auto"}), \
             patch.object(mlx_query_encoder, "is_available", return_value=True), \
             patch.object(mlx_query_encoder, "active_backend_name", return_value="mlx-text-6bit"):
            self.assertEqual(embeddings.query_encoder_backend(), "mlx-text-6bit")

        with patch.dict(os.environ, {"PHOTO_SEARCH_QUERY_ENCODER_BACKEND": "auto"}), \
             patch.object(mlx_query_encoder, "is_available", return_value=False):
            self.assertEqual(embeddings.query_encoder_backend(), "torch-bf16-vl")

        with patch.dict(os.environ, {"PHOTO_SEARCH_QUERY_ENCODER_BACKEND": "bogus"}):
            with self.assertRaisesRegex(ValueError, "Unsupported"):
                embeddings.query_encoder_backend()

    def test_is_available_validates_files_and_manifest_contract(self):
        with tempfile.TemporaryDirectory() as tmp:
            model_dir = Path(tmp) / "mlx-query"
            model_dir.mkdir()
            for name in ("model.safetensors", "config.json", "tokenizer.json"):
                (model_dir / name).write_text("{}", encoding="utf-8")

            valid_manifest = {
                "format": mlx_query_encoder.MLX_QUERY_FORMAT,
                "model": EMBEDDING_MODEL,
                "model_revision": EMBEDDING_REVISION,
                "wrapper_revision": WRAPPER_REVISION,
                "dimensions": DIMENSIONS,
                "bits": 6,
            }
            (model_dir / "manifest.json").write_text(json.dumps(valid_manifest), encoding="utf-8")
            with patch.object(mlx_query_encoder.importlib.util, "find_spec", return_value=object()):
                self.assertTrue(mlx_query_encoder.is_available(model_dir))
                self.assertEqual(mlx_query_encoder.active_backend_name(model_dir), "mlx-text-6bit")

                for field, bad_value in [
                    ("format", "old-format"),
                    ("model_revision", "wrong-rev"),
                    ("dimensions", 1024),
                ]:
                    bad = {**valid_manifest, field: bad_value}
                    (model_dir / "manifest.json").write_text(json.dumps(bad), encoding="utf-8")
                    self.assertFalse(mlx_query_encoder.is_available(model_dir))

                (model_dir / "tokenizer.json").unlink()
                (model_dir / "manifest.json").write_text(json.dumps(valid_manifest), encoding="utf-8")
                self.assertFalse(mlx_query_encoder.is_available(model_dir))

    @unittest.skipUnless(_HAS_MLX_DEPS, "mlx and tokenizers are optional runtime dependencies")
    def test_synthetic_export_quantize_load_embed_and_offload_lifecycle(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tok_path = root / "tokenizer.json"
            _make_test_tokenizer(tok_path)
            cfg = {
                "hidden_size": 64,
                "intermediate_size": 128,
                "num_hidden_layers": 1,
                "num_attention_heads": 2,
                "num_key_value_heads": 1,
                "head_dim": 32,
                "vocab_size": 64,
                "rms_norm_eps": 1e-6,
                "rope_theta": 5000000.0,
                "attention_bias": False,
            }
            src_model = mlx_query_encoder._build_qwen3_text_model(cfg)
            mx.eval(src_model.parameters())
            raw_weights = {
                f"{mlx_query_encoder.TEXT_WEIGHT_PREFIX}{k}": v
                for k, v in tree_flatten(src_model.parameters())
            }
            raw_weights["model.visual.blocks.0.attn.weight"] = mx.zeros((8, 8))

            out_dir = root / "exported"
            summary = mlx_query_encoder.export_mlx_query_encoder(
                output_dir=out_dir,
                bits=6,
                group_size=32,
                embed_bits=4,
                weights=raw_weights,
                text_config=cfg,
                tokenizer_path=tok_path,
            )
            self.assertEqual(summary["backend"], "mlx-text-6bit")
            self.assertEqual(summary["bits"], 6)
            self.assertEqual(summary["embed_bits"], 4)
            exported_keys = set(mx.load(str(out_dir / "model.safetensors")).keys())
            self.assertTrue(all(not k.startswith("model.visual.") for k in exported_keys))

            with patch.dict(
                os.environ,
                {
                    "PHOTO_SEARCH_QUERY_ENCODER_PATH": str(out_dir),
                    "PHOTO_SEARCH_QUERY_ENCODER_BACKEND": "mlx6",
                },
            ):
                self.assertFalse(embeddings.is_query_embedder_loaded())
                self.assertEqual(embeddings.query_resident_bytes(), 0)
                embeddings.load_query_embedder()
                self.assertTrue(embeddings.is_query_embedder_loaded())
                vec = embeddings.embed_query("hello photo")
                self.assertEqual(len(vec), 64)
                self.assertTrue(all(math.isfinite(x) for x in vec))
                self.assertAlmostEqual(math.sqrt(sum(x * x for x in vec)), 1.0, places=5)
                embeddings.unload_query_embedder()
                self.assertFalse(embeddings.is_query_embedder_loaded())
                self.assertEqual(embeddings.query_resident_bytes(), 0)

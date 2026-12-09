import unittest
from unittest.mock import patch

from photo_search import encoder_server


class EncoderServerTests(unittest.TestCase):
    """`embed` must answer with the vector and nothing before it.

    An extra `loaded` line ahead of the vector is read as that request's answer,
    which leaves the real vector in the pipe and desynchronises the next request.
    """

    def test_embed_answers_with_only_the_vector_when_already_loaded(self):
        events = []
        with patch.object(encoder_server, "_emit", side_effect=events.append), \
             patch.object(encoder_server, "is_loaded", return_value=True), \
             patch.object(encoder_server, "embed_query", return_value=(0.5, 0.5)):
            encoder_server._embed("约会")
        self.assertEqual([event["event"] for event in events], ["vector"])
        self.assertEqual(events[0]["vector"], [0.5, 0.5])

    def test_embed_loads_without_announcing_loaded(self):
        events = []
        with patch.object(encoder_server, "_emit", side_effect=events.append), \
             patch.object(encoder_server, "is_loaded", return_value=False), \
             patch.object(encoder_server, "load_query_embedder") as loader, \
             patch.object(encoder_server, "embed_query", return_value=(1.0,)):
            encoder_server._embed("约会")
        loader.assert_called_once()
        self.assertEqual([event["event"] for event in events], ["vector"])

    def test_empty_text_is_rejected_without_loading(self):
        events = []
        with patch.object(encoder_server, "_emit", side_effect=events.append), \
             patch.object(encoder_server, "load_query_embedder") as loader:
            encoder_server._embed("   ")
        loader.assert_not_called()
        self.assertEqual([event["event"] for event in events], ["error"])

    def test_load_and_offload_include_backend_metadata(self):
        events = []
        with patch.object(encoder_server, "_emit", side_effect=events.append), \
             patch.object(encoder_server, "is_loaded", return_value=False), \
             patch.object(encoder_server, "load_query_embedder"), \
             patch.object(encoder_server, "unload_query_embedder"), \
             patch.object(encoder_server, "query_resident_bytes", side_effect=[1234, 0]), \
             patch.object(encoder_server, "query_encoder_backend", return_value="mlx-4bit-text"):
            encoder_server._load()
            encoder_server._offload()
        self.assertEqual([e["event"] for e in events], ["loaded", "offloaded"])
        self.assertEqual(events[0]["backend"], "mlx-4bit-text")
        self.assertEqual(events[0]["resident_bytes"], 1234)
        self.assertEqual(events[1]["backend"], "mlx-4bit-text")
        self.assertEqual(events[1]["resident_bytes"], 0)

    def test_embed_f32_b64_format_roundtrips_float32_vector(self):
        from array import array
        import base64

        events = []
        sample = (0.25, -0.5, 0.75, 0.125)
        with patch.object(encoder_server, "_emit", side_effect=events.append), \
             patch.object(encoder_server, "is_loaded", return_value=True), \
             patch.object(encoder_server, "embed_query", return_value=sample):
            encoder_server._embed("约会", fmt="f32_b64")
        self.assertEqual([e["event"] for e in events], ["vector"])
        self.assertNotIn("vector", events[0])
        raw = base64.b64decode(events[0]["vector_f32_b64"])
        decoded = array("f")
        decoded.frombytes(raw)
        self.assertEqual(list(decoded), list(sample))

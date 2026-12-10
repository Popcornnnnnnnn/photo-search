import json
import math
import random
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from datetime import timedelta, timezone
from photo_search.db import (
    Database,
    build_doc_summary,
    capture_time_summary,
    capture_time_terms,
)
from photo_search.embeddings import (
    DIMENSIONS, DOC_EMBEDDING_NAMESPACE, DOC_EMBEDDING_PROMPT,
    EMBEDDING_MODEL, EMBEDDING_NAMESPACE, EMBEDDING_PROMPT,
    EMBEDDING_REVISION, doc_embedding_count, index_doc_embeddings, index_embeddings,
    VIDEO_EMBEDDING_NAMESPACE, VIDEO_EMBEDDING_PROMPT,
    normalized,
)
from photo_search.search import (
    fts_candidate_query,
    query_terms,
    score_lexical_docs,
    search,
    text_coverage,
)
from photo_search.worker import sync_due


class SearchTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.path = Path(self.temporary.name) / "test.sqlite3"
        self.db = Database(self.path)

    def tearDown(self):
        self.db.close()
        self.temporary.cleanup()

    def add_photo(self, asset_id, caption, asset_type="photo", axis=None, model=EMBEDDING_MODEL):
        self.db.upsert_asset({
            "id": asset_id, "source_kind": "file", "source_identifier": asset_id,
            "file_path": "/unused.jpg", "thumbnail_path": "/unused.jpg",
            "sha256": asset_id, "filename": asset_id + ".jpg", "metadata": {},
        })
        self.db.add_artifact(
            asset_id=asset_id, kind="annotation", producer="test", input_sha256=asset_id,
            data={"asset_type": asset_type, "short_caption": caption},
        )
        self.db.rebuild_search_doc(asset_id)
        if axis is not None:
            vector = [0.0] * DIMENSIONS
            vector[axis] = 1.0
            self.db.upsert_embedding(
                asset_id=asset_id, namespace=EMBEDDING_NAMESPACE, model=model,
                model_revision=EMBEDDING_REVISION, prompt_version=EMBEDDING_PROMPT, vector=vector,
            )

    def test_shared_ranking_cases_match_the_native_contract(self):
        fixture = Path(__file__).resolve().parents[2] / "Tests/LiquidGlassDemoTests/Fixtures/search-ranking.json"
        sections = {"chatScreenshot": "chat_screenshot"}
        for sample in json.loads(fixture.read_text())["cases"]:
            with self.subTest(case=sample["id"]), tempfile.TemporaryDirectory() as directory, Database(Path(directory) / "index.sqlite3") as db:
                for asset in sample["assets"]:
                    db.upsert_asset({
                        "id": asset["id"], "source_kind": "file", "source_identifier": asset["id"],
                        "file_path": "/unused.jpg", "thumbnail_path": "/unused.jpg", "sha256": asset["id"],
                        "filename": asset["id"] + ".jpg", "metadata": {},
                        "captured_at": asset.get("capturedAt", "2025-01-01T00:00:00Z"),
                    })
                    db.add_artifact(asset_id=asset["id"], kind="annotation", producer="test",
                                    input_sha256=asset["id"],
                                    data={"asset_type": asset.get("type", "photo"), "short_caption": asset["caption"]})
                    db.rebuild_search_doc(asset["id"])
                    if "similarity" in asset:
                        video = asset.get("type") == "video"
                        similarity = asset["similarity"]
                        db.upsert_embedding(asset_id=asset["id"],
                                            namespace=VIDEO_EMBEDDING_NAMESPACE if video else EMBEDDING_NAMESPACE,
                                            model=EMBEDDING_MODEL, model_revision=EMBEDDING_REVISION,
                                            prompt_version=VIDEO_EMBEDDING_PROMPT if video else EMBEDDING_PROMPT,
                                            vector=[similarity, math.sqrt(1 - similarity * similarity)] + [0.0] * (DIMENSIONS - 2))
                with patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
                    output = search(db, sample["query"], limit=100, hybrid=sample.get("hybrid", False),
                                    asset_type=sections.get(sample.get("section")))
                self.assertEqual([r["asset_id"] for r in output["results"]], sample["expected"])

    def test_visual_match_without_shared_words(self):
        self.add_photo("scene", "高架水泥柱旁的骑行者", axis=0)
        self.add_photo("other", "室内桌面", axis=1)
        with patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
            result = search(self.db, "桥下休息", expand=False)
        self.assertEqual(result["plan"]["retrieval"], "hybrid")
        self.assertEqual(result["results"][0]["asset_id"], "scene")

    def test_password_rejects_weak_video_recall_without_losing_text_or_semantics(self):
        def add(asset_id, caption, similarity, video=False):
            self.add_photo(asset_id, caption, "video" if video else "photo")
            vector = [similarity, (1 - similarity ** 2) ** 0.5] + [0.0] * (DIMENSIONS - 2)
            self.db.upsert_embedding(
                asset_id=asset_id,
                namespace=VIDEO_EMBEDDING_NAMESPACE if video else EMBEDDING_NAMESPACE,
                model=EMBEDDING_MODEL, model_revision=EMBEDDING_REVISION,
                prompt_version=VIDEO_EMBEDDING_PROMPT if video else EMBEDDING_PROMPT,
                vector=vector,
            )

        add("password-photo", "密码输入框", 0.47)
        add("cycling", "夜间公路自行车骑行", 0.46, video=True)
        add("weak-video", "户外运动", 0.54, video=True)
        add("semantic-video", "登录认证界面", 0.56, video=True)
        add("spoken-password", "讲解密码设置步骤", 0.20, video=True)
        add("semantic-photo", "账号安全窗口", 0.47)
        add("weak-photo", "工伤保险咨询聊天", 0.41)
        with patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
            result = search(self.db, "密码", limit=100)
            videos = search(self.db, "密码", asset_type="video")
        self.assertEqual({r["asset_id"] for r in result["results"]},
                         {"password-photo", "semantic-video", "spoken-password", "semantic-photo"})
        self.assertEqual({r["asset_id"] for r in videos["results"]},
                         {"semantic-video", "spoken-password"})

    def test_partial_text_evidence_preserves_lower_confidence_image_recall(self):
        query = "从副驾驶看别人开宝马走在林荫路上"
        caption = "宝马林荫路"
        coverage = text_coverage(query, caption)
        self.assertGreaterEqual(coverage, 0.25)
        self.assertLess(coverage, 0.50)
        self.add_photo("car", caption, axis=0)
        vector = [0.42, (1 - 0.42 ** 2) ** 0.5] + [0.0] * (DIMENSIONS - 2)
        with patch("photo_search.search.embed_query", return_value=vector):
            result = search(self.db, query)
        self.assertEqual([r["asset_id"] for r in result["results"]], ["car"])

    def test_category_filter_precedes_ranking_and_limit(self):
        self.add_photo("scene", "headphones", "photo", axis=0)
        self.add_photo("chat", "headphones discussion", "chat_screenshot", axis=1)
        with patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
            result = search(self.db, "headphones", expand=False, asset_type="chat_screenshot", limit=1)
        self.assertEqual([r["asset_id"] for r in result["results"]], ["chat"])
        self.assertEqual(result["plan"]["embedding_count"], 1)

    def test_visual_search_does_not_wait_for_annotation(self):
        self.db.upsert_asset({
            "id": "unannotated", "source_kind": "file", "source_identifier": "unannotated",
            "file_path": "/unused.jpg", "thumbnail_path": "/unused.jpg",
            "sha256": "new", "filename": "new.jpg", "metadata": {},
        })
        vector = [1.0] + [0.0] * (DIMENSIONS - 1)
        self.db.upsert_embedding(
            asset_id="unannotated", namespace=EMBEDDING_NAMESPACE, model=EMBEDDING_MODEL,
            model_revision=EMBEDDING_REVISION, prompt_version=EMBEDDING_PROMPT, vector=vector,
        )
        with patch("photo_search.search.embed_query", return_value=vector):
            result = search(self.db, "桥下休息")
            categorized = search(self.db, "桥下休息", asset_type="photo")
        self.assertEqual(result["results"][0]["asset_id"], "unannotated")
        self.assertIsNone(result["results"][0]["annotation"])
        self.assertEqual(result["plan"]["searchable_count"], 1)
        self.assertEqual(result["plan"]["embedding_count"], 1)
        self.assertEqual(categorized["results"], [])
        self.assertEqual(self.db.stats()["search_docs"], 0)

    def test_embedding_failure_returns_chinese_text_matches_with_notice(self):
        self.add_photo("scene", "一位骑行者戴着头盔站在立交桥下", axis=0)
        with patch("photo_search.search.embed_query", side_effect=RuntimeError("model unavailable")):
            result = search(self.db, "立交桥下面戴头盔", expand=False)
        self.assertEqual(result["results"][0]["asset_id"], "scene")
        self.assertEqual(result["plan"]["retrieval"], "lexical")
        self.assertIn("embedding_error", result["plan"])

    def test_incompatible_vectors_are_not_compared(self):
        self.add_photo("scene", "骑车", axis=0, model="unrelated-model")
        with patch("photo_search.search.embed_query") as encoder:
            result = search(self.db, "骑车", expand=False)
        encoder.assert_not_called()
        self.assertEqual(result["plan"]["embedding_count"], 0)

    def test_unrelated_vectors_and_incidental_words_return_no_results(self):
        self.add_photo("scene", "一张普通的照片，骑车的男子", axis=1)
        with patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
            result = search(self.db, "月球表面弹钢琴的章鱼照片")
        self.assertEqual(result["results"], [])
        self.assertEqual(result["plan"]["match_status"], "none")

    def test_unknown_identifier_cannot_be_replaced_by_visual_lookalike(self):
        self.add_photo("scene", "An ERROR in an editor", axis=0)
        with patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
            result = search(self.db, "ZXQ_UNSEEN_942761_ERROR")
        self.assertEqual(result["results"], [])

    def test_borderline_visual_match_is_labelled_possible(self):
        self.add_photo("scene", "sunrise", axis=0)
        vector = [0.47, (1 - 0.47 ** 2) ** 0.5] + [0.0] * (DIMENSIONS - 2)
        with patch("photo_search.search.embed_query", return_value=vector):
            result = search(self.db, "morning light")
        self.assertEqual(result["plan"]["match_status"], "possible")

    def test_batched_visual_scores_and_order_match_scalar_cosine(self):
        rng = random.Random(42)
        for index in range(24):
            asset_id = f"scene-{index:02}"
            self.add_photo(asset_id, "unrelated caption")
            # Exercise non-unit vectors, close scores, and both sides of the cutoff.
            vector = [rng.uniform(-1, 1) for _ in range(DIMENSIONS)]
            vector[0] = index * 3
            self.db.upsert_embedding(
                asset_id=asset_id, namespace=EMBEDDING_NAMESPACE, model=EMBEDDING_MODEL,
                model_revision=EMBEDDING_REVISION, prompt_version=EMBEDDING_PROMPT, vector=vector,
            )
        query_vector = [1.0] + [0.0] * (DIMENSIONS - 1)
        expected = []
        for row in self.db.active_embeddings(EMBEDDING_NAMESPACE):
            score = sum(a * b for a, b in zip(query_vector, normalized(row["vector"])))
            if score >= 0.45:
                expected.append((row["asset_id"], score))
        expected.sort(key=lambda item: (-item[1], item[0]))
        with patch("photo_search.search.embed_query", return_value=query_vector):
            result = search(self.db, "visual-only query", limit=100)
        self.assertEqual([row["asset_id"] for row in result["results"]], [item[0] for item in expected])
        for row, (_, score) in zip(result["results"], expected):
            self.assertAlmostEqual(row["visual_similarity"], score, places=12)

    def test_invalid_packed_vectors_preserve_text_fallback(self):
        self.add_photo("scene", "骑行头盔")
        for vector in ([0.0] * DIMENSIONS, [float("nan")] * DIMENSIONS, [1.0, 0.0]):
            with self.subTest(vector_length=len(vector)):
                self.db.upsert_embedding(
                    asset_id="scene", namespace=EMBEDDING_NAMESPACE, model=EMBEDDING_MODEL,
                    model_revision=EMBEDDING_REVISION, prompt_version=EMBEDDING_PROMPT, vector=vector,
                )
                # A corrupt payload can disagree with its declared dimensions.
                self.db.conn.execute("UPDATE embeddings SET dimensions=?", (DIMENSIONS,))
                self.db.conn.commit()
                with patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
                    result = search(self.db, "骑行头盔")
                self.assertEqual(result["plan"]["retrieval"], "lexical")
                self.assertIn("embedding_error", result["plan"])
                self.assertEqual([row["asset_id"] for row in result["results"]], ["scene"])

    def test_one_unreadable_photo_does_not_block_the_next_vector(self):
        self.add_photo("bad", "broken")
        self.add_photo("good", "working")
        with patch("photo_search.embeddings.local_embedder") as encoder:
            encoder.return_value.encode.side_effect = [OSError("unreadable"), [1.0] + [0.0] * (DIMENSIONS - 1)]
            result = index_embeddings(self.db, limit=2, progress=lambda *a, **kw: None)
        self.assertEqual(result["failed"], 1)
        self.assertEqual(result["embedded"], 1)
        self.assertEqual(result["pending"], 0)

    def test_exact_error_code_keeps_priority_over_visual_lookalike(self):
        self.add_photo("correct", "OpenCode ECONNREFUSED", axis=1)
        self.add_photo("lookalike", "OpenCode editor", axis=0)
        with patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
            result = search(self.db, "ECONNREFUSED", expand=False)
        self.assertEqual(result["results"][0]["asset_id"], "correct")

    def test_resuming_batch_skips_existing_vectors(self):
        self.add_photo("existing", "indexed", axis=0)
        self.add_photo("pending", "new")
        with patch("photo_search.embeddings.local_embedder") as encoder:
            encoder.return_value.encode.return_value = [1.0] + [0.0] * (DIMENSIONS - 1)
            first = index_embeddings(self.db, limit=1, progress=lambda *a, **kw: None)
            second = index_embeddings(self.db, limit=1, progress=lambda *a, **kw: None)
        self.assertEqual(first["embedded"], 1)
        self.assertEqual(second["embedded"], 0)
        encoder.return_value.encode.assert_called_once()

    def test_result_payload_carries_the_fields_the_app_reads(self):
        self.add_photo("scene", "骑行头盔", axis=0)
        with patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
            result = search(self.db, "cycling", limit=1, asset_type="photo")
        self.assertEqual(result["plan"]["retrieval"], "hybrid")
        self.assertEqual(result["results"][0]["asset_id"], "scene")
        self.assertEqual(result["results"][0]["file_path"], "/unused.jpg")

    def test_sync_is_separate_from_annotation_batches(self):
        from datetime import datetime, timedelta, timezone
        now = datetime.now(timezone.utc)
        self.assertFalse(sync_due({"last_sync_at": now.isoformat()}))
        self.assertTrue(sync_due({"last_sync_at": (now - timedelta(minutes=6)).isoformat()}))
        self.assertTrue(sync_due({}))

    def test_fts_candidate_query_rules(self):
        self.assertEqual(
            fts_candidate_query("opencode econnrefused", ["opencode econnrefused", "opencode", "econnrefused"], [], set()),
            '"opencode econnrefused" OR "opencode" OR "econnrefused"',
        )
        self.assertEqual(
            fts_candidate_query("foo_bar 密码", ["foo_bar 密码", "foo_bar", "密码"], ["foo_bar"], set()),
            '"foo_bar"',
        )
        self.assertIsNone(fts_candidate_query("密码", ["密码"], [], set()))
        self.assertIsNone(fts_candidate_query("opencode", ["opencode"], [], {"chat_screenshot"}))
        self.assertEqual(
            fts_candidate_query('a"b', ['a"b'], [], set()),
            '"a""b"',
        )

    def test_fts_matches_full_scan_for_lexical_and_hybrid(self):
        self.add_photo("alpha", "OpenCode ECONNREFUSED error in terminal", "chat_screenshot", axis=1)
        self.add_photo("beta", "ZXQ_9942_ERR port-tools status", "photo", axis=0)
        self.add_photo("gamma", "高架水泥柱骑行照片", "photo", axis=0)
        # Unannotated asset with embedding only (present in assets/embeddings, absent from search_docs/search_fts)
        self.db.upsert_asset({
            "id": "unannotated-visual", "source_kind": "file", "source_identifier": "unannotated-visual",
            "file_path": "/unused.jpg", "thumbnail_path": "/unused.jpg",
            "sha256": "uv1", "filename": "uv1.jpg", "metadata": {},
        })
        self.db.upsert_embedding(
            asset_id="unannotated-visual", namespace=EMBEDDING_NAMESPACE, model=EMBEDDING_MODEL,
            model_revision=EMBEDDING_REVISION, prompt_version=EMBEDDING_PROMPT,
            vector=[1.0] + [0.0] * (DIMENSIONS - 1),
        )

        queries = [
            ("OpenCode ECONNREFUSED", None),
            ("port-tools", "photo"),
            ("ZXQ_9942_ERR", None),
            ("高架水泥柱", None),
        ]
        for query, section in queries:
            for hybrid in (False, True):
                with self.subTest(query=query, section=section, hybrid=hybrid):
                    with patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
                        fts_res = search(self.db, query, limit=50, expand=False, hybrid=hybrid, asset_type=section)
                    with patch("photo_search.search.fts_candidate_query", return_value=None), \
                         patch("photo_search.search.embed_query", return_value=[1.0] + [0.0] * (DIMENSIONS - 1)):
                        scan_res = search(self.db, query, limit=50, expand=False, hybrid=hybrid, asset_type=section)
                    self.assertEqual(fts_res["plan"]["searchable_count"], scan_res["plan"]["searchable_count"])
                    self.assertEqual(fts_res["plan"]["embedding_count"], scan_res["plan"]["embedding_count"])
                    self.assertEqual(
                        [(r["asset_id"], r["score"], r.get("matched_terms"), r.get("text_coverage"), r.get("visual_similarity")) for r in fts_res["results"]],
                        [(r["asset_id"], r["score"], r.get("matched_terms"), r.get("text_coverage"), r.get("visual_similarity")) for r in scan_res["results"]],
                    )

    def test_score_lexical_docs_edge_cases(self):
        docs = [
            ("d1", "HIGHWAY 水泥柱旁 OpenCode err404_test", "photo"),
            ("d2", "高架水泥柱旁边的骑行者", "photo"),
            ("d3", "unrelated document", "chat_screenshot"),
        ]
        # Overlapping CJK n-grams + uppercase search_text + requested_types boost
        scored = score_lexical_docs(
            "高架水泥",
            ["高架水泥", "高架水", "架水泥", "高架", "水泥", "高架"],
            ["chat_screenshot"],
            docs,
        )
        by_id = {row[0]: row for row in scored}
        self.assertEqual(set(by_id.keys()), {"d1", "d2", "d3"})
        self.assertEqual(by_id["d1"][1], 4.4)
        self.assertEqual(by_id["d1"][2], ["水泥"])
        self.assertAlmostEqual(by_id["d1"][3], 0.5, places=9)
        self.assertEqual(by_id["d2"][1], 39.75)
        self.assertEqual(by_id["d2"][2], ["高架水泥", "高架水", "架水泥", "高架", "水泥"])
        self.assertEqual(by_id["d2"][3], 1.0)
        self.assertEqual(by_id["d3"][1], 2.0)
        self.assertEqual(by_id["d3"][2], [])
        self.assertEqual(by_id["d3"][3], 0.0)

        # Mandatory identifier filter
        ident_scored = score_lexical_docs("err404_test opencode", ["err404_test", "opencode"], [], docs)
        self.assertEqual([r[0] for r in ident_scored], ["d1"])

    def test_database_migrates_v1_to_v2_and_backfills_search_fts(self):
        legacy_path = Path(self.temporary.name) / "legacy-v1.sqlite3"
        conn = sqlite3.connect(legacy_path)
        conn.executescript(
            """
            CREATE TABLE assets (
                id TEXT PRIMARY KEY,
                source_kind TEXT NOT NULL,
                source_identifier TEXT NOT NULL,
                file_path TEXT NOT NULL,
                thumbnail_path TEXT NOT NULL,
                sha256 TEXT NOT NULL,
                filename TEXT NOT NULL,
                captured_at TEXT,
                width INTEGER,
                height INTEGER,
                metadata_json TEXT NOT NULL,
                imported_at TEXT NOT NULL,
                is_available INTEGER NOT NULL DEFAULT 1
            );
            CREATE TABLE artifacts (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                asset_id TEXT NOT NULL, kind TEXT NOT NULL, producer TEXT NOT NULL,
                model TEXT NOT NULL DEFAULT '', prompt_version TEXT NOT NULL DEFAULT '',
                schema_version TEXT NOT NULL DEFAULT '', preprocess_version TEXT NOT NULL DEFAULT '',
                input_sha256 TEXT NOT NULL, data_json TEXT NOT NULL, raw_text TEXT NOT NULL DEFAULT '',
                created_at TEXT NOT NULL, is_active INTEGER NOT NULL DEFAULT 1
            );
            CREATE TABLE embeddings (
                asset_id TEXT NOT NULL, namespace TEXT NOT NULL, model TEXT NOT NULL,
                model_revision TEXT NOT NULL DEFAULT '', prompt_version TEXT NOT NULL DEFAULT '',
                input_sha256 TEXT NOT NULL, dimensions INTEGER NOT NULL, vector BLOB NOT NULL,
                created_at TEXT NOT NULL, is_active INTEGER NOT NULL DEFAULT 1
            );
            CREATE TABLE search_docs (
                asset_id TEXT PRIMARY KEY, asset_type TEXT NOT NULL DEFAULT 'other',
                short_caption TEXT NOT NULL DEFAULT '', search_text TEXT NOT NULL, updated_at TEXT NOT NULL
            );
            INSERT INTO assets VALUES (
                'legacy-1', 'file', 'legacy-1', '/tmp/a.jpg', '/tmp/a.jpg', 'sha',
                'a.jpg', NULL, 100, 100, '{}', '2026-01-01T00:00:00Z', 1
            );
            INSERT INTO search_docs VALUES (
                'legacy-1', 'photo', 'Vintage espresso machine', 'vintage espresso machine counter', '2026-01-01T00:00:00Z'
            );
            PRAGMA user_version=1;
            """
        )
        conn.close()

        with Database(legacy_path) as migrated:
            version = migrated.conn.execute("PRAGMA user_version").fetchone()[0]
            self.assertGreaterEqual(version, 2)
            hits = migrated.search_docs_fts('"espresso"')
            self.assertEqual([row["asset_id"] for row in hits], ["legacy-1"])

    def test_warm_caches_invalidate_on_same_connection_writes(self):
        self.add_photo("initial", "密码输入框", axis=0)
        qvec = [1.0] + [0.0] * (DIMENSIONS - 1)
        with patch("photo_search.search.embed_query", return_value=qvec):
            first_lex = search(self.db, "密码", expand=False, hybrid=False)
            first_hyb = search(self.db, "桥下休息", expand=False, hybrid=True)
        self.assertEqual([r["asset_id"] for r in first_lex["results"]], ["initial"])
        self.assertEqual([r["asset_id"] for r in first_hyb["results"]], ["initial"])

        # Same-connection writes via Database.transaction() must invalidate both caches.
        self.add_photo("added", "新的密码页面", axis=0)
        self.db.upsert_embedding(
            asset_id="initial", namespace=EMBEDDING_NAMESPACE, model=EMBEDDING_MODEL,
            model_revision=EMBEDDING_REVISION, prompt_version=EMBEDDING_PROMPT,
            vector=[0.0, 1.0] + [0.0] * (DIMENSIONS - 2),
        )
        with patch("photo_search.search.embed_query", return_value=qvec):
            second_lex = search(self.db, "密码", expand=False, hybrid=False)
            second_hyb = search(self.db, "桥下休息", expand=False, hybrid=True)
        self.assertEqual({r["asset_id"] for r in second_lex["results"]}, {"initial", "added"})
        self.assertEqual([r["asset_id"] for r in second_hyb["results"]], ["added"])

        # Direct SQL on db.conn (bypassing Database.transaction) must also invalidate caches.
        self.db.conn.execute("UPDATE assets SET is_available=0 WHERE id='added'")
        self.db.conn.commit()
        with patch("photo_search.search.embed_query", return_value=qvec):
            third_lex = search(self.db, "密码", expand=False, hybrid=False)
            third_hyb = search(self.db, "桥下休息", expand=False, hybrid=True)
        self.assertEqual([r["asset_id"] for r in third_lex["results"]], ["initial"])
        self.assertEqual(third_hyb["results"], [])

    def test_warm_caches_invalidate_on_external_connection_writes(self):
        self.add_photo("first", "密码备忘录", axis=1)
        qvec = [1.0] + [0.0] * (DIMENSIONS - 1)
        # Prime both non-FTS search_docs cache and hybrid embedding cache on self.db.
        with patch("photo_search.search.embed_query", return_value=qvec):
            before_lex = search(self.db, "密码", expand=False, hybrid=False)
            before_hyb = search(self.db, "桥下休息", expand=False, hybrid=True)
        self.assertEqual([r["asset_id"] for r in before_lex["results"]], ["first"])
        self.assertEqual(before_hyb["results"], [])

        # Mutate the SQLite database through a completely separate connection.
        with Database(self.path) as external:
            external.upsert_asset({
                "id": "ext-photo", "source_kind": "file", "source_identifier": "ext-photo",
                "file_path": "/ext.jpg", "thumbnail_path": "/ext.jpg",
                "sha256": "ext-photo", "filename": "ext.jpg", "metadata": {},
            })
            external.add_artifact(
                asset_id="ext-photo", kind="annotation", producer="test",
                input_sha256="ext-photo",
                data={"asset_type": "photo", "short_caption": "外部写入密码截图"},
            )
            external.rebuild_search_doc("ext-photo")
            external.upsert_embedding(
                asset_id="ext-photo", namespace=EMBEDDING_NAMESPACE, model=EMBEDDING_MODEL,
                model_revision=EMBEDDING_REVISION, prompt_version=EMBEDDING_PROMPT,
                vector=qvec,
            )

        with patch("photo_search.search.embed_query", return_value=qvec):
            after_lex = search(self.db, "密码", expand=False, hybrid=False)
            after_hyb = search(self.db, "桥下休息", expand=False, hybrid=True)
        self.assertEqual({r["asset_id"] for r in after_lex["results"]}, {"first", "ext-photo"})
        self.assertEqual([r["asset_id"] for r in after_hyb["results"]], ["ext-photo"])

    def test_float64_boundary_verification_matches_exact_thresholds(self):
        # Construct vectors with exact float64 cosine similarities tightly straddling
        # MIN_UNCORROBORATED_VISUAL_SIMILARITY (0.45), MIN_VISUAL_SIMILARITY (0.40),
        # and MIN_VIDEO_SIMILARITY (0.55) within float32 rounding noise (~1e-7).
        import struct

        def make_unit_pair(target: float, delta: float) -> tuple[list[float], float]:
            # Compute float32-stored vector and its exact float64 cosine against [1, 0, ...].
            raw_x = struct.unpack("<f", struct.pack("<f", target + delta))[0]
            raw_y = struct.unpack("<f", struct.pack("<f", math.sqrt(max(0.0, 1.0 - raw_x * raw_x))))[0]
            exact = raw_x / math.sqrt(raw_x * raw_x + raw_y * raw_y)
            return [raw_x, raw_y] + [0.0] * (DIMENSIONS - 2), exact

        qvec = [1.0] + [0.0] * (DIMENSIONS - 1)
        below_uncorr, exact_below = make_unit_pair(0.45, -1e-6)
        above_uncorr, exact_above = make_unit_pair(0.45, +1e-6)
        below_corr, exact_below_corr = make_unit_pair(0.40, -1e-6)
        above_corr, exact_above_corr = make_unit_pair(0.40, +1e-6)
        below_video, _ = make_unit_pair(0.55, -1e-6)
        above_video, exact_video = make_unit_pair(0.55, +1e-6)
        self.assertLess(exact_below, 0.45)
        self.assertGreaterEqual(exact_above, 0.45)
        self.assertLess(exact_below_corr, 0.40)
        self.assertGreaterEqual(exact_above_corr, 0.40)
        self.assertGreaterEqual(exact_video, 0.55)

        query = "mountain ocean river forest"
        for aid, caption, vec, is_video in (
            ("below-uncorr", "kitchen table lamp", below_uncorr, False),
            ("above-uncorr", "kitchen table lamp", above_uncorr, False),
            ("below-corr", "mountain cabin", below_corr, False),
            ("above-corr", "mountain cabin", above_corr, False),
            ("below-video", "kitchen table lamp", below_video, True),
            ("above-video", "kitchen table lamp", above_video, True),
        ):
            self.add_photo(aid, caption, asset_type="video" if is_video else "photo")
            self.db.upsert_embedding(
                asset_id=aid,
                namespace=VIDEO_EMBEDDING_NAMESPACE if is_video else EMBEDDING_NAMESPACE,
                model=EMBEDDING_MODEL, model_revision=EMBEDDING_REVISION,
                prompt_version=VIDEO_EMBEDDING_PROMPT if is_video else EMBEDDING_PROMPT,
                vector=vec,
            )

        with patch("photo_search.search.embed_query", return_value=qvec):
            res = search(self.db, query, limit=20)
        by_id = {r["asset_id"]: r for r in res["results"]}
        self.assertEqual(set(by_id.keys()), {"above-uncorr", "above-corr", "above-video"})
        self.assertAlmostEqual(by_id["above-uncorr"]["visual_similarity"], exact_above, places=15)
        self.assertAlmostEqual(by_id["above-corr"]["visual_similarity"], exact_above_corr, places=15)
        self.assertAlmostEqual(by_id["above-video"]["visual_similarity"], exact_video, places=15)

    def test_active_artifacts_batch_matches_single_lookup_contract(self):
        self.assertEqual(self.db.active_artifacts_batch([], "annotation"), {})
        self.add_photo("a1", "first caption", axis=0)
        self.add_photo("a2", "second caption", axis=0)
        # Add a second active artifact with higher id on a1 to confirm newest wins.
        self.db.add_artifact(
            asset_id="a1", kind="annotation", producer="test", model="v2-model",
            input_sha256="a1", data={"asset_type": "photo", "short_caption": "newer caption"},
        )
        # Unannotated asset should be omitted from the batch result.
        self.db.upsert_asset({
            "id": "no-ann", "source_kind": "file", "source_identifier": "no-ann",
            "file_path": "/unused.jpg", "thumbnail_path": "/unused.jpg",
            "sha256": "no-ann", "filename": "no-ann.jpg", "metadata": {},
        })
        batch = self.db.active_artifacts_batch(["a1", "a2", "no-ann", "a1"], "annotation")
        self.assertEqual(set(batch.keys()), {"a1", "a2"})
        self.assertEqual(batch["a1"], self.db.active_artifact("a1", "annotation"))
        self.assertEqual(batch["a2"], self.db.active_artifact("a2", "annotation"))
        self.assertEqual(batch["a1"]["model"], "v2-model")

    def test_corrupt_vector_filtered_out_by_asset_type_does_not_break_search(self):
        self.add_photo("good-photo", "骑行头盔", asset_type="photo", axis=0)
        self.add_photo("bad-chat", "聊天记录", asset_type="chat_screenshot")
        self.db.upsert_embedding(
            asset_id="bad-chat", namespace=EMBEDDING_NAMESPACE, model=EMBEDDING_MODEL,
            model_revision=EMBEDDING_REVISION, prompt_version=EMBEDDING_PROMPT,
            vector=[float("nan")] * DIMENSIONS,
        )
        qvec = [1.0] + [0.0] * (DIMENSIONS - 1)
        with patch("photo_search.search.embed_query", return_value=qvec):
            filtered = search(self.db, "桥下休息", asset_type="photo")
            unfiltered = search(self.db, "骑行头盔")
        self.assertEqual(filtered["plan"]["retrieval"], "hybrid")
        self.assertNotIn("embedding_error", filtered["plan"])
        self.assertEqual([r["asset_id"] for r in filtered["results"]], ["good-photo"])
        self.assertEqual(unfiltered["plan"]["retrieval"], "lexical")
        self.assertIn("embedding_error", unfiltered["plan"])

    def test_cjk_bigram_index_matches_full_scan_and_invalidates_on_write(self):
        self.add_photo("cjk-cat", "白色猫咪在窗台晒太阳", asset_type="photo")
        self.add_photo("cjk-id", "身份证正反面扫描件", asset_type="ui_screenshot")
        self.add_photo("cjk-menu", "咖啡厅菜单与甜点价格", asset_type="photo")
        self.add_photo("cjk-nul", "骑行\x00头盔与夜间道路", asset_type="video")

        for query, asset_type in [
            ("猫咪", None),
            ("身份证", None),
            ("咖啡厅菜单", None),
            ("骑行", "video"),
            ("骑行", "photo"),
            ("照片", None),
        ]:
            indexed = search(self.db, query, hybrid=False, asset_type=asset_type)
            with patch("photo_search.search._get_cjk_bigram_index", return_value=None):
                baseline = search(self.db, query, hybrid=False, asset_type=asset_type)
            self.assertEqual(indexed, baseline, f"Mismatch for {query!r} asset_type={asset_type!r}")

        # Verify cache invalidation after adding a new CJK document on the same connection
        self.add_photo("cjk-cat-2", "橘色猫咪趴在键盘上", asset_type="photo")
        updated = search(self.db, "猫咪", hybrid=False)
        self.assertEqual({r["asset_id"] for r in updated["results"]}, {"cjk-cat", "cjk-cat-2"})

    def test_local_capture_time_terms_and_summary_cover_all_day_buckets_and_edge_cases(self):
        cst = timezone(timedelta(hours=8))
        # 15:37Z -> 23:37 CST (same day late night)
        late = capture_time_terms("2026-08-17T15:37:37.385Z", tz=cst)
        self.assertIn("2026-08-17", late)
        self.assertIn("2026年8月17日", late)
        self.assertIn("2026年8月", late)
        self.assertIn("2026年", late)
        self.assertIn("8月", late)
        self.assertIn("23:37", late)
        self.assertIn("晚上", late)
        self.assertIn("深夜", late)

        # 16:23Z -> 00:23 CST next day (crosses midnight)
        midnight = capture_time_terms("2026-08-12T16:23:52.726Z", tz=cst)
        self.assertIn("2026-08-13", midnight)
        self.assertIn("2026年8月13日", midnight)
        self.assertIn("00:23", midnight)
        self.assertIn("凌晨", midnight)
        self.assertIn("晚上", midnight)

        # Explicit non-UTC offset keeps wall clock time without tz parameter
        dawn = capture_time_terms("2026-08-17T06:15:00+08:00")
        self.assertIn("清晨", dawn)
        self.assertIn("早上", dawn)
        self.assertIn("06:15", dawn)

        self.assertIn("上午", capture_time_terms("2026-08-17T10:00:00+08:00"))
        self.assertIn("中午", capture_time_terms("2026-08-17T12:30:00+08:00"))
        self.assertIn("下午", capture_time_terms("2026-08-17T15:00:00+08:00"))
        self.assertIn("傍晚", capture_time_terms("2026-08-17T18:00:00+08:00"))
        self.assertIn("晚上", capture_time_terms("2026-08-17T20:00:00+08:00"))

        self.assertEqual(capture_time_terms(None), [])
        self.assertEqual(capture_time_terms(""), [])
        self.assertEqual(capture_time_terms("not-a-timestamp"), [])
        self.assertEqual(capture_time_summary(None), "")
        self.assertIn("2026年8月17日 23:37 晚上 深夜", capture_time_summary("2026-08-17T15:37:37.385Z", tz=cst))

        # rebuild_search_doc indexes local time-of-day even when VLM caption omits time
        self.db.upsert_asset({
            "id": "xj-night", "source_kind": "file", "source_identifier": "xj-night",
            "file_path": "/unused.jpg", "thumbnail_path": "/unused.jpg",
            "sha256": "xj-night", "filename": "xj-night.jpg",
            "captured_at": "2026-08-17T23:37:37+08:00",
            "metadata": {
                "location": {
                    "country": "中国",
                    "admin_area": "新疆维吾尔自治区",
                    "city": "昌吉回族自治州",
                    "district": "奇台县",
                    "place_name": "五马场哈萨克族乡",
                    "display_name": "昌吉回族自治州 · 奇台县 · 五马场哈萨克族乡",
                }
            },
        })
        self.db.add_artifact(
            asset_id="xj-night", kind="annotation", producer="test", input_sha256="xj-night",
            data={"asset_type": "photo", "short_caption": "手持两瓶红盖矿泉水"},
        )
        self.db.rebuild_search_doc("xj-night")
        hit = search(self.db, "在新疆晚上对着矿泉水拍照的一张照片", hybrid=False)
        self.assertEqual([r["asset_id"] for r in hit["results"]], ["xj-night"])

    def test_build_doc_summary_includes_structured_fields_and_strips_control_tokens(self):
        asset = {
            "captured_at": "2026-08-17T23:37:37+08:00",
            "metadata_json": json.dumps({
                "location": {
                    "country": "中国",
                    "admin_area": "新疆维吾尔自治区",
                    "city": "昌吉回族自治州",
                    "district": "奇台县",
                    "place_name": "五马场哈萨克族乡",
                }
            }, ensure_ascii=False),
        }
        summary = build_doc_summary(
            asset,
            annotation={
                "short_caption": "手持两瓶矿泉水",
                "detailed_description": "第一人称俯拍<|im_end|>水泥地面",
                "scene": "户外水泥地面",
                "entities": ["矿泉水瓶", "红色瓶盖"],
                "actions": ["手持水瓶"],
                "topics": ["日常记录"],
            },
            ocr={"text": "经口<|endoftext|>葡萄糖补水液"},
        )
        self.assertIn("地点：中国 新疆维吾尔自治区 昌吉回族自治州 奇台县 五马场哈萨克族乡", summary)
        self.assertIn("时间：2026年8月17日 23:37 晚上 深夜", summary)
        self.assertIn("摘要：手持两瓶矿泉水", summary)
        self.assertIn("物体：矿泉水瓶、红色瓶盖", summary)
        self.assertIn("文字：经口 葡萄糖补水液", summary)
        self.assertNotIn("<|im_end|>", summary)
        self.assertNotIn("<|endoftext|>", summary)
        self.assertEqual(build_doc_summary(asset, annotation=None, ocr=None, transcript=None), "")

    def test_doc_retrieval_v1_thresholds_corroboration_rrf_and_invalidation(self):
        def unit_vec(sim: float) -> list[float]:
            return [sim, math.sqrt(max(0.0, 1.0 - sim * sim))] + [0.0] * (DIMENSIONS - 2)

        def add_doc_vec(asset_id: str, sim: float) -> None:
            self.db.upsert_embedding(
                asset_id=asset_id, namespace=DOC_EMBEDDING_NAMESPACE,
                model=EMBEDDING_MODEL, model_revision=EMBEDDING_REVISION,
                prompt_version=DOC_EMBEDDING_PROMPT, vector=unit_vec(sim),
            )

        # Uncorroborated doc threshold is 0.60, strong match status is 0.65.
        self.add_photo("doc-below", "厨房台灯")
        add_doc_vec("doc-below", 0.59)
        self.add_photo("doc-possible", "便利店货架")
        add_doc_vec("doc-possible", 0.62)
        self.add_photo("doc-strong", "新疆夜间买矿泉水")
        add_doc_vec("doc-strong", 0.68)

        # Corroborated doc threshold is 0.56 when text_coverage >= 0.25.
        self.add_photo("doc-corr-below", "新疆 晚上 路口")
        add_doc_vec("doc-corr-below", 0.55)
        self.add_photo("doc-corr-above", "新疆 晚上 商店")
        add_doc_vec("doc-corr-above", 0.57)

        # Multi-vector asset (both image-retrieval-v1 and doc-retrieval-v1) must not duplicate
        # and should rank ahead via 3-way RRF when both modalities agree.
        self.add_photo("dual-hit", "新疆 晚上 便利店", axis=0)
        add_doc_vec("dual-hit", 0.66)

        qvec = [1.0] + [0.0] * (DIMENSIONS - 1)
        query = "在新疆将一矿里面晚上卖水对着水拍照的一张照片"
        with patch("photo_search.search.embed_query", return_value=qvec):
            res = search(self.db, query, limit=20)
        ids = [r["asset_id"] for r in res["results"]]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertEqual(set(ids), {"dual-hit", "doc-strong", "doc-possible", "doc-corr-above"})
        self.assertEqual(ids[0], "dual-hit")
        self.assertEqual(res["plan"]["match_status"], "matches")
        self.assertEqual(res["plan"]["embedding_count"], 6)
        by_id = {r["asset_id"]: r for r in res["results"]}
        self.assertTrue(by_id["doc-strong"]["match_evidence"]["visual_matched"])
        self.assertAlmostEqual(by_id["doc-strong"]["doc_similarity"], 0.68, places=6)

        # Unknown identifier must still reject doc-retrieval-v1 even at similarity 1.0
        with patch("photo_search.search.embed_query", return_value=qvec):
            ident_res = search(self.db, "ZXQ_UNSEEN_942761_ERROR", limit=20)
        self.assertEqual(ident_res["results"], [])

        # Updating search_text via rebuild_search_doc invalidates stale doc-retrieval-v1
        # while keeping image-retrieval-v1 active.
        self.db.add_artifact(
            asset_id="dual-hit", kind="annotation", producer="test", input_sha256="dual-hit",
            data={"asset_type": "photo", "short_caption": "新疆 晚上 矿泉水 修订标题"},
        )
        self.db.rebuild_search_doc("dual-hit")
        self.assertEqual(len(self.db.active_embeddings(EMBEDDING_NAMESPACE)), 1)
        self.assertNotIn("dual-hit", {row["asset_id"] for row in self.db.active_embeddings(DOC_EMBEDDING_NAMESPACE)})

    def test_index_doc_embeddings_backfill_resumes_and_falls_back_on_batch_error(self):
        self.add_photo("d1", "新疆晚上买矿泉水")
        self.add_photo("d2", "上海手冲咖啡")
        # Unannotated asset without search_docs must not be queued for doc-retrieval-v1.
        self.db.upsert_asset({
            "id": "unindexed", "source_kind": "file", "source_identifier": "unindexed",
            "file_path": "/unused.jpg", "thumbnail_path": "/unused.jpg",
            "sha256": "unindexed", "filename": "unindexed.jpg", "metadata": {},
        })

        vec = [1.0] + [0.0] * (DIMENSIONS - 1)
        # First call fails as a batch, then single-item fallback fails on first item and succeeds on second.
        calls = {"count": 0}
        def fake_embed_docs(texts, batch_size=8):
            calls["count"] += 1
            if len(texts) > 1:
                raise RuntimeError("transient batch failure")
            if calls["count"] == 2:
                raise ValueError("bad doc")
            return [vec]

        with patch("photo_search.embeddings.embed_documents", side_effect=fake_embed_docs):
            first = index_doc_embeddings(self.db, limit=10, batch_size=2, progress=None)
            second = index_doc_embeddings(self.db, limit=10, batch_size=2, progress=None)

        self.assertEqual(first["embedded"], 1)
        self.assertEqual(first["failed"], 1)
        self.assertEqual(first["pending"], 0)
        self.assertEqual(first["total"], 1)
        self.assertEqual(doc_embedding_count(self.db), 1)
        self.assertEqual(second["embedded"], 0)
        self.assertEqual(second["pending"], 0)

    def test_conversational_fillers_and_cjk_index_parity(self):
        # Pure-filler queries fall back safely
        self.assertEqual(query_terms("照片"), ["照片"])
        self.assertEqual(query_terms("拍照"), ["拍照"])
        # Single-char '里' inside '五公里' is preserved
        terms = query_terms("在上海跑了五公里的 Apple Watch 记录")
        self.assertIn("五公里", terms)
        self.assertIn("上海", terms)
        self.assertNotIn("在上海", terms)

        # Conversational query avoids filler noise terms and matches full-scan parity
        self.add_photo("xj-water", "新疆维吾尔自治区 晚上 手持矿泉水")
        self.add_photo("noise-photo", "一张普通的室内拍照照片")
        q = "在新疆晚上对着矿泉水拍照的一张照片"
        indexed = search(self.db, q, hybrid=False)
        with patch("photo_search.search._get_cjk_bigram_index", return_value=None):
            baseline = search(self.db, q, hybrid=False)
        self.assertEqual(indexed, baseline)
        self.assertEqual([r["asset_id"] for r in indexed["results"]], ["xj-water"])

    def test_rebuild_all_search_docs_is_idempotent_and_preserves_sha256(self):
        self.add_photo("p1", "咖啡馆手冲咖啡", axis=0)
        first = self.db.rebuild_all_search_docs()
        second = self.db.rebuild_all_search_docs()
        self.assertEqual(first["visited"], 1)
        self.assertEqual(second["visited"], 1)
        self.assertEqual(second["updated"], 0)
        self.assertEqual(second["unchanged"], 1)
        self.assertEqual(len(self.db.active_embeddings(EMBEDDING_NAMESPACE)), 1)

    def test_date_only_captured_at_does_not_fabricate_midnight_time_of_day(self):
        terms = capture_time_terms("2026-08-17")
        self.assertIn("2026-08-17", terms)
        self.assertIn("2026年8月17日", terms)
        self.assertIn("2026年", terms)
        self.assertIn("8月", terms)
        self.assertNotIn("00:00", terms)
        self.assertNotIn("凌晨", terms)
        self.assertNotIn("晚上", terms)
        self.assertEqual(capture_time_summary("2026-08-17"), "2026年8月17日")

    def test_compound_zai_exact_match_and_standalone_cjk_content_tokens(self):
        # Bound lexical compounds containing '在' must not be split
        self.assertEqual(query_terms("现在"), ["现在"])
        self.assertEqual(query_terms("在线"), ["在线"])
        self.assertEqual(query_terms("存在"), ["存在"])
        self.assertIn("在线", query_terms("在线支付"))
        self.assertEqual(text_coverage("现在", "现在时间"), 1.0)
        self.assertEqual(text_coverage("在线", "在线支付"), 1.0)
        self.assertEqual(text_coverage("了解", "了解更多"), 1.0)
        self.assertEqual(text_coverage("为了", "为了更好的体验"), 1.0)
        self.assertEqual(text_coverage("目的", "旅行目的地"), 1.0)

        # Standalone 1-char CJK content nouns survive filler stripping; function chars do not
        self.assertEqual(query_terms("对着猫拍照"), ["猫"])
        self.assertIn("猫", query_terms("我的猫"))
        self.assertNotIn("我", query_terms("我的猫"))
        self.assertEqual(text_coverage("对着猫拍照", "一只长毛虎斑猫"), 1.0)
        self.assertEqual(text_coverage("我的猫", "我的订单截图"), 0.0)
        self.assertEqual(text_coverage("我的猫", "一只橘猫"), 0.5)

        self.add_photo("now-doc", "现在时间 10:00")
        self.add_photo("online-doc", "在线支付账单")
        self.add_photo("night-chat", "晚上 聊天界面截图")
        self.add_photo("night-dog", "晚上 户外小狗散步")
        self.add_photo("cat-photo", "一只橘猫趴在窗台")

        self.assertEqual([r["asset_id"] for r in search(self.db, "现在", hybrid=False)["results"]], ["now-doc"])
        self.assertEqual([r["asset_id"] for r in search(self.db, "在线", hybrid=False)["results"]], ["online-doc"])
        self.assertEqual([r["asset_id"] for r in search(self.db, "对着猫拍照", hybrid=False)["results"]], ["cat-photo"])
        dog_hits = search(self.db, "晚上拍的狗", hybrid=False)["results"]
        self.assertEqual(dog_hits[0]["asset_id"], "night-dog")
        self.assertEqual(dog_hits[0]["text_coverage"], 1.0)

    def test_video_dual_text_vectors_do_not_double_vote_in_rrf(self):
        def unit_vec(sim: float) -> list[float]:
            return [sim, math.sqrt(max(0.0, 1.0 - sim * sim))] + [0.0] * (DIMENSIONS - 2)

        # Photo has true cross-modal agreement: pixel (image-retrieval-v1) + doc (doc-retrieval-v1).
        self.add_photo("photo-cross-modal", "户外风景", axis=0)
        self.db.upsert_embedding(
            asset_id="photo-cross-modal", namespace=DOC_EMBEDDING_NAMESPACE,
            model=EMBEDDING_MODEL, model_revision=EMBEDDING_REVISION,
            prompt_version=DOC_EMBEDDING_PROMPT, vector=unit_vec(0.68),
        )
        # Video has both video-retrieval-v1 and doc-retrieval-v1 (both text summaries).
        self.db.upsert_asset({
            "id": "vid-dual-text", "source_kind": "file", "source_identifier": "vid-dual-text",
            "file_path": "/unused.mp4", "thumbnail_path": "/unused.jpg",
            "sha256": "vid-dual-text", "filename": "vid.mp4",
            "metadata": {"media_type": "video", "duration_seconds": 12},
        })
        self.db.add_artifact(
            asset_id="vid-dual-text", kind="annotation", producer="test", input_sha256="vid-dual-text",
            data={"asset_type": "video", "short_caption": "户外风景"},
        )
        self.db.rebuild_search_doc("vid-dual-text")
        self.db.upsert_embedding(
            asset_id="vid-dual-text", namespace=VIDEO_EMBEDDING_NAMESPACE,
            model=EMBEDDING_MODEL, model_revision=EMBEDDING_REVISION,
            prompt_version=VIDEO_EMBEDDING_PROMPT, vector=unit_vec(0.95),
        )
        self.db.upsert_embedding(
            asset_id="vid-dual-text", namespace=DOC_EMBEDDING_NAMESPACE,
            model=EMBEDDING_MODEL, model_revision=EMBEDDING_REVISION,
            prompt_version=DOC_EMBEDDING_PROMPT, vector=unit_vec(0.92),
        )

        qvec = [1.0] + [0.0] * (DIMENSIONS - 1)
        with patch("photo_search.search.embed_query", return_value=qvec):
            res = search(self.db, "雪山日出", limit=10)
        by_id = {r["asset_id"]: r for r in res["results"]}
        # Video only receives ONE semantic RRF vote (in doc_ranked), so cross-modal photo outranks it.
        self.assertEqual([r["asset_id"] for r in res["results"]], ["photo-cross-modal", "vid-dual-text"])
        self.assertIsNone(by_id["vid-dual-text"].get("visual_similarity"))
        self.assertAlmostEqual(by_id["vid-dual-text"]["doc_similarity"], 0.95, places=5)

    def test_doc_embedding_skips_empty_ocr_until_annotation_and_clears_skip_on_update(self):
        self.db.upsert_asset({
            "id": "ocr-first", "source_kind": "file", "source_identifier": "ocr-first",
            "file_path": "/unused.jpg", "thumbnail_path": "/unused.jpg",
            "sha256": "ocr-first", "filename": "ocr-first.jpg", "metadata": {},
        })
        # Empty OCR creates search_doc before VLM annotation runs.
        self.db.add_artifact(
            asset_id="ocr-first", kind="ocr", producer="apple-vision",
            input_sha256="ocr-first", data={"text": ""},
        )
        self.db.rebuild_search_doc("ocr-first")

        # Must not be prematurely queued or poisoned in processing_skips.
        vec = [1.0] + [0.0] * (DIMENSIONS - 1)
        with patch("photo_search.embeddings.embed_documents", return_value=[vec]):
            before_ann = index_doc_embeddings(self.db, limit=10, progress=None)
        self.assertEqual(before_ann["embedded"], 0)
        self.assertEqual(before_ann["skipped_empty"], 0)
        self.assertFalse(self.db.is_processing_skipped("ocr-first", "doc-embedding"))

        # Even if a prior doc-embedding skip existed, adding an annotation clears it.
        self.db.mark_processing_skip("ocr-first", "doc-embedding", "transient-error")
        self.db.add_artifact(
            asset_id="ocr-first", kind="annotation", producer="qwen",
            input_sha256="ocr-first", data={"asset_type": "photo", "short_caption": "新疆夜间手持矿泉水"},
        )
        self.db.rebuild_search_doc("ocr-first")
        self.assertFalse(self.db.is_processing_skipped("ocr-first", "doc-embedding"))

        with patch("photo_search.embeddings.embed_documents", return_value=[vec]):
            after_ann = index_doc_embeddings(self.db, limit=10, progress=None)
        self.assertEqual(after_ann["embedded"], 1)
        self.assertEqual(doc_embedding_count(self.db), 1)

import fcntl
import gzip
import json
import math
import os
import plistlib
import sqlite3
import subprocess
import tempfile
import unittest
from array import array
from pathlib import Path
from unittest.mock import patch

from photo_search.db import Database
from photo_search.embeddings import (
    DIMENSIONS,
    DOC_EMBEDDING_NAMESPACE,
    DOC_EMBEDDING_PROMPT,
    EMBEDDING_MODEL,
    EMBEDDING_NAMESPACE,
    EMBEDDING_REVISION,
)
from photo_search.native import NativeHelperError
from photo_search.search import search
from photo_search.sync_store import (
    DEFAULT_COMPACT_DELTA_LIMIT,
    pack_vector_fp16,
    publish_sync_if_enabled,
    sync_pull,
    sync_push,
    sync_status,
    unpack_vector_fp16,
)


def _unit_vec(index: int, dims: int = DIMENSIONS) -> list[float]:
    vec = [0.0] * dims
    vec[index % dims] = 1.0
    return vec


class SyncStoreTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.sync_dir = self.root / "PhotoSearchSync"
        self.writer_db = Database(self.root / "writer.sqlite3")
        self.reader_db = Database(self.root / "reader.sqlite3")

    def tearDown(self):
        self.writer_db.close()
        self.reader_db.close()
        self.tmp.cleanup()

    def _add_photo(
        self,
        db: Database,
        asset_id: str,
        *,
        caption: str,
        ocr_text: str = "",
        cloud_id: str = "",
        local_id: str = "LOCAL/001",
        vec_axis: int = 0,
        sha: str | None = None,
    ) -> None:
        digest = sha or f"sha-{asset_id}"
        db.upsert_asset(
            {
                "id": asset_id,
                "source_kind": "apple-photos-full",
                "source_identifier": local_id,
                "cloud_identifier": cloud_id,
                "file_path": f"/Users/example/Library/Application Support/PhotoSearch/imports/{asset_id}.jpg",
                "thumbnail_path": f"/Users/example/Library/Application Support/PhotoSearch/imports/{asset_id}.jpg",
                "sha256": digest,
                "filename": f"{asset_id}.jpg",
                "captured_at": "2026-11-28T10:00:00Z",
                "width": 1600,
                "height": 1200,
                "metadata": {
                    "favorite": True,
                    "media_subtypes": 0,
                    "preprocess_version": "photos-thumbnail-1600-v1",
                    "preview_mtime_ns": 123456,
                    "preview_size": 99999,
                    "original_path": "/Users/example/secret/orig.jpg",
                },
            }
        )
        db.add_artifact(
            asset_id=asset_id,
            kind="annotation",
            producer="qwen-vlm",
            model="qwen3.8-27b-fp8",
            prompt_version="universal-v1",
            schema_version="1.0",
            preprocess_version="photos-thumbnail-1600-v1",
            input_sha256=digest,
            data={"asset_type": "photo", "short_caption": caption},
        )
        if ocr_text:
            db.add_artifact(
                asset_id=asset_id,
                kind="ocr",
                producer="apple-vision",
                model="vision-v1",
                prompt_version="recognize-text-v1",
                schema_version="1.0",
                preprocess_version="photos-thumbnail-1600-v1",
                input_sha256=digest,
                data={"text": ocr_text},
                raw_text=ocr_text,
            )
        db.rebuild_search_doc(asset_id)
        db.upsert_embedding(
            asset_id=asset_id,
            namespace="image-retrieval-v1",
            model="Qwen/Qwen3-VL-Embedding-2B",
            model_revision="9f2f7e710d6d81056aa5c0a4f04764fec6bb7bda",
            prompt_version="official-wrapper-393e2978:document-default-v1",
            vector=_unit_vec(vec_axis),
            input_sha256=digest,
        )

    def test_v2_to_v3_migration_preserves_rows_and_adds_sync_tables(self):
        legacy_path = self.root / "legacy_v2.sqlite3"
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
            INSERT INTO assets VALUES ('p1', 'apple-photos-full', 'L1', '/p1.jpg', '/p1.jpg', 'h1', 'p1.jpg', NULL, 10, 10, '{}', '2026-01-01', 1);
            CREATE TABLE artifacts (id INTEGER PRIMARY KEY AUTOINCREMENT, asset_id TEXT NOT NULL, kind TEXT NOT NULL, producer TEXT NOT NULL, model TEXT NOT NULL DEFAULT '', prompt_version TEXT NOT NULL DEFAULT '', schema_version TEXT NOT NULL DEFAULT '', preprocess_version TEXT NOT NULL DEFAULT '', input_sha256 TEXT NOT NULL, data_json TEXT NOT NULL, raw_text TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL, is_active INTEGER NOT NULL DEFAULT 1, UNIQUE(asset_id, kind, producer, model, prompt_version, schema_version, preprocess_version, input_sha256));
            CREATE TABLE embeddings (asset_id TEXT NOT NULL, namespace TEXT NOT NULL, model TEXT NOT NULL, model_revision TEXT NOT NULL DEFAULT '', prompt_version TEXT NOT NULL DEFAULT '', input_sha256 TEXT NOT NULL, dimensions INTEGER NOT NULL, vector BLOB NOT NULL, created_at TEXT NOT NULL, is_active INTEGER NOT NULL DEFAULT 1, PRIMARY KEY(asset_id, namespace, model, model_revision, prompt_version, input_sha256));
            CREATE TABLE search_docs (asset_id TEXT PRIMARY KEY, asset_type TEXT NOT NULL DEFAULT 'other', short_caption TEXT NOT NULL DEFAULT '', search_text TEXT NOT NULL, updated_at TEXT NOT NULL);
            CREATE VIRTUAL TABLE search_fts USING fts5(asset_id UNINDEXED, search_text, tokenize='trigram');
            PRAGMA user_version=2;
            """
        )
        conn.commit()
        conn.close()

        migrated = Database(legacy_path)
        try:
            self.assertGreaterEqual(migrated.conn.execute("PRAGMA user_version").fetchone()[0], 3)
            row = migrated.get_asset("p1")
            self.assertEqual(row["cloud_identifier"], "")
            migrated.set_sync_state("sync_role", "reader")
            self.assertEqual(migrated.get_sync_state("sync_role"), "reader")
        finally:
            migrated.close()

    def test_fp16_pack_unpack_round_trip_preserves_cosine(self):
        raw_vec = [math.sin(i * 0.13) for i in range(2048)]
        norm = math.sqrt(sum(v * v for v in raw_vec))
        unit = [v / norm for v in raw_vec]
        packed = pack_vector_fp16(array("f", unit).tobytes())
        unpacked_bytes = unpack_vector_fp16(packed, 2048)
        restored = array("f")
        restored.frombytes(unpacked_bytes)
        cosine = sum(a * b for a, b in zip(unit, restored))
        self.assertGreaterEqual(cosine, 0.99999)

    def test_snapshot_push_pull_sanitizes_paths_rebuilds_fts_and_resolves_local_ids(self):
        self._add_photo(
            self.writer_db,
            "photos-1",
            caption="夜色下湖边亮灯建筑倒影",
            ocr_text="湖边民宿",
            cloud_id="",
            local_id="WRITER-LOCAL-1",
            vec_axis=0,
        )

        push_res = sync_push(
            self.writer_db,
            sync_dir=self.sync_dir,
            backfill_cloud_ids=True,
            mapper=lambda ids: {"WRITER-LOCAL-1": "CLOUD-UUID-1"},
        )
        self.assertEqual(push_res["status"], "pushed_snapshot")
        self.assertEqual(push_res["seq"], 1)

        # Verify no machine-local paths or local Photos IDs leaked into the chunk.
        chunk_file = self.sync_dir / push_res["chunk_path"]
        raw_text = gzip.open(chunk_file, "rt", encoding="utf-8").read()
        self.assertNotIn("/Users/example", raw_text)
        self.assertNotIn("WRITER-LOCAL-1", raw_text)
        self.assertNotIn("preview_mtime_ns", raw_text)
        self.assertNotIn("original_path", raw_text)
        self.assertIn("CLOUD-UUID-1", raw_text)

        # Second push with no changes is a clean no-op.
        noop = sync_push(self.writer_db, sync_dir=self.sync_dir)
        self.assertEqual(noop["status"], "up_to_date")

        pull_res = sync_pull(
            self.reader_db,
            sync_dir=self.sync_dir,
            resolver=lambda cids: {"CLOUD-UUID-1": "READER-LOCAL-1"},
        )
        self.assertEqual(pull_res["status"], "pulled")
        self.assertEqual(pull_res["upserts"], 1)

        reader_row = self.reader_db.get_asset("photos-1")
        self.assertEqual(reader_row["file_path"], "")
        self.assertEqual(reader_row["thumbnail_path"], "")
        self.assertEqual(reader_row["cloud_identifier"], "CLOUD-UUID-1")
        self.assertEqual(reader_row["source_identifier"], "READER-LOCAL-1")

        # Lexical FTS5 search works on rebuilt reader DB.
        lex = search(self.reader_db, "湖边民宿", expand=False, hybrid=False)
        self.assertEqual([r["asset_id"] for r in lex["results"]], ["photos-1"])

        # Hybrid search uses synced embeddings cleanly.
        with patch("photo_search.search.embed_query", return_value=tuple(_unit_vec(0))):
            hyb = search(self.reader_db, "lake reflection", expand=False, hybrid=True)
        self.assertEqual(hyb["plan"]["retrieval"], "hybrid")
        self.assertEqual([r["asset_id"] for r in hyb["results"]], ["photos-1"])

    def test_delta_upsert_tombstone_and_compaction(self):
        self._add_photo(self.writer_db, "photos-1", caption="first bike", cloud_id="C1", local_id="L1")
        self._add_photo(self.writer_db, "photos-2", caption="second coffee", cloud_id="C2", local_id="L2")
        sync_push(self.writer_db, sync_dir=self.sync_dir)
        sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)

        # Update photos-1 caption, add photos-3, mark photos-2 unavailable -> delta seq 2
        self._add_photo(self.writer_db, "photos-1", caption="updated mountain bike", cloud_id="C1", local_id="L1", sha="sha-photos-1-v2")
        self._add_photo(self.writer_db, "photos-3", caption="third receipt", cloud_id="C3", local_id="L3")
        self.writer_db.reconcile_photos({"photos-1", "photos-3"})
        delta_res = sync_push(self.writer_db, sync_dir=self.sync_dir)
        self.assertEqual(delta_res["status"], "pushed_delta")
        self.assertEqual(delta_res["seq"], 2)
        self.assertEqual(delta_res["upserts"], 2)
        self.assertEqual(delta_res["tombstones"], 1)

        pull_delta = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)
        self.assertEqual(pull_delta["status"], "pulled")
        self.assertEqual(pull_delta["seq"], 2)
        self.assertEqual(self.reader_db.get_asset("photos-2")["is_available"], 0)
        self.assertEqual([r["asset_id"] for r in search(self.reader_db, "mountain bike", hybrid=False)["results"]], ["photos-1"])
        self.assertEqual(search(self.reader_db, "second coffee", hybrid=False)["results"], [])

        # Compaction triggers snapshot when existing delta count reaches limit
        self._add_photo(self.writer_db, "photos-4", caption="fourth sunset", cloud_id="C4", local_id="L4")
        compact_res = sync_push(self.writer_db, sync_dir=self.sync_dir, compact_delta_limit=1)
        self.assertEqual(compact_res["status"], "pushed_snapshot")
        self.assertEqual(compact_res["seq"], 3)
        self.assertEqual(list((self.sync_dir / "deltas").glob("*.jsonl.gz")), [])

    def test_icloud_placeholder_checksum_and_role_guardrails(self):
        self._add_photo(self.writer_db, "photos-1", caption="parked car", cloud_id="C1", local_id="L1")
        push_res = sync_push(self.writer_db, sync_dir=self.sync_dir)

        # Corrupt chunk checksum -> reader refuses without mutating SQLite
        chunk_file = self.sync_dir / push_res["chunk_path"]
        original_bytes = chunk_file.read_bytes()
        chunk_file.write_bytes(b"corrupted")
        wait_res = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)
        self.assertEqual(wait_res["status"], "waiting_for_icloud_download")
        self.assertIsNone(self.reader_db.get_asset("photos-1"))

        # .icloud placeholder -> waiting_for_icloud_download
        chunk_file.write_bytes(original_bytes)
        placeholder = chunk_file.parent / f".{chunk_file.name}.icloud"
        placeholder.write_bytes(b"placeholder")
        wait_placeholder = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)
        self.assertEqual(wait_placeholder["status"], "waiting_for_icloud_download")
        placeholder.unlink()

        # Writer cannot sync_pull; reader cannot sync_push
        with self.assertRaisesRegex(RuntimeError, "writer"):
            sync_pull(self.writer_db, sync_dir=self.sync_dir, resolve_photos=False)

        sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)
        with self.assertRaisesRegex(RuntimeError, "reader"):
            sync_push(self.reader_db, sync_dir=self.sync_dir)

        status = sync_status(self.writer_db, sync_dir=self.sync_dir)
        self.assertEqual(status["sync_role"], "writer")
        self.assertEqual(status["published_seq"], 1)
        self.assertEqual(status["remote_manifest"]["latest_seq"], 1)

        # publish_sync_if_enabled no-ops on unconfigured DB and runs on writer DB
        fresh_db = Database(self.root / "fresh.sqlite3")
        try:
            self.assertIsNone(publish_sync_if_enabled(fresh_db, sync_dir=self.sync_dir))
        finally:
            fresh_db.close()
        self.assertEqual(publish_sync_if_enabled(self.writer_db, sync_dir=self.sync_dir)["status"], "up_to_date")

    def test_sync_pull_returns_already_running_when_locked(self):
        self._add_photo(self.writer_db, "photos-1", caption="parked car", cloud_id="C1", local_id="L1")
        sync_push(self.writer_db, sync_dir=self.sync_dir)

        lock_path = self.reader_db.path.with_name(f"{self.reader_db.path.name}.sync-pull.lock")
        with lock_path.open("a+", encoding="utf-8") as handle:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            try:
                res = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)
            finally:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)

        self.assertEqual(res["status"], "already_running")
        self.assertIsNone(self.reader_db.get_asset("photos-1"))

    def test_sync_pull_persists_state_when_photos_resolution_fails_then_recovers(self):
        self._add_photo(self.writer_db, "photos-1", caption="parked car", cloud_id="C1", local_id="L1")
        sync_push(self.writer_db, sync_dir=self.sync_dir)

        def failing_resolver(_cloud_ids):
            raise NativeHelperError("Photos access was not granted (status: 0)")

        res1 = sync_pull(
            self.reader_db,
            sync_dir=self.sync_dir,
            resolve_photos=True,
            resolver=failing_resolver,
        )
        self.assertEqual(res1["status"], "pulled")
        self.assertEqual(res1["seq"], 1)
        self.assertEqual(
            res1["resolve_photos"]["error"],
            "Photos access was not granted (status: 0)",
        )
        self.assertEqual(self.reader_db.get_sync_state("sync_role"), "reader")
        self.assertEqual(self.reader_db.get_sync_state("applied_seq"), "1")
        self.assertEqual(
            self.reader_db.get_sync_state("last_resolve_error"),
            "Photos access was not granted (status: 0)",
        )

        status1 = sync_status(self.reader_db, sync_dir=self.sync_dir)
        self.assertEqual(status1["unresolved_photos"], 1)
        self.assertEqual(
            status1["last_resolve_error"],
            "Photos access was not granted (status: 0)",
        )

        res2 = sync_pull(
            self.reader_db,
            sync_dir=self.sync_dir,
            resolve_photos=True,
            resolver=lambda cids: {cid: f"LOCAL/{cid}" for cid in cids},
        )
        self.assertEqual(res2["status"], "up_to_date")
        self.assertEqual(res2["resolve_photos"]["updated"], 1)
        self.assertEqual(self.reader_db.get_sync_state("last_resolve_error"), "")

        status2 = sync_status(self.reader_db, sync_dir=self.sync_dir)
        self.assertEqual(status2["unresolved_photos"], 0)
        self.assertIsNone(status2["last_resolve_error"])

        observer = sqlite3.connect(self.reader_db.path)
        try:
            dv_before = observer.execute("PRAGMA data_version").fetchone()[0]
            res3 = sync_pull(
                self.reader_db,
                sync_dir=self.sync_dir,
                resolve_photos=True,
                resolver=lambda _: {},
            )
            dv_after = observer.execute("PRAGMA data_version").fetchone()[0]
        finally:
            observer.close()

        self.assertEqual(res3["status"], "up_to_date")
        self.assertEqual(dv_after, dv_before)

    def test_install_reader_sync_script_generates_plist_and_refuses_writer(self):
        script = Path(__file__).resolve().parents[1] / "scripts" / "install_reader_sync.sh"
        isolated_home = self.root / "isolated-home"
        isolated_home.mkdir()
        env = {
            **os.environ,
            "HOME": str(isolated_home),
            "PHOTO_SEARCH_SYNC_DIR": str(self.sync_dir),
        }

        proc = subprocess.run(
            [str(script), "--no-load"],
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(proc.returncode, 0)

        app_home = isolated_home / "Library" / "Application Support" / "PhotoSearch"
        backend_json = json.loads((app_home / "backend.json").read_text(encoding="utf-8"))
        self.assertEqual(backend_json["encoder_command"][-1], "encoder-serve")

        plist_path = (
            isolated_home / "Library" / "LaunchAgents" / "com.popcornnn.photo-search.reader-sync.plist"
        )
        plist_data = plistlib.loads(plist_path.read_bytes())
        self.assertEqual(plist_data["Label"], "com.popcornnn.photo-search.reader-sync")
        self.assertTrue(plist_data["MaterializeDatalessFiles"])
        self.assertEqual(plist_data["ProgramArguments"][-1], "sync-pull")
        self.assertEqual(plist_data["StartInterval"], 300)
        self.assertEqual(plist_data["ThrottleInterval"], 15)
        self.assertEqual(
            plist_data["WatchPaths"],
            [str(self.sync_dir), str(self.sync_dir / "manifest.json")],
        )
        self.assertEqual(
            plist_data["EnvironmentVariables"]["PHOTO_SEARCH_SYNC_DIR"],
            str(self.sync_dir),
        )

        writer_db = Database(app_home / "photo-search.sqlite3")
        try:
            writer_db.set_sync_state("sync_role", "writer")
        finally:
            writer_db.close()

        refused = subprocess.run(
            [str(script), "--no-load"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("writer", refused.stderr.lower())

        forced = subprocess.run(
            [str(script), "--no-load", "--force"],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(forced.returncode, 0)

    def test_sync_pull_waits_gracefully_on_dataless_edeadlk_chunk(self):
        import errno
        from unittest.mock import patch

        self._add_photo(self.writer_db, "a1", caption="ocean waves", cloud_id="CLOUD-1")
        pushed = sync_push(self.writer_db, sync_dir=self.sync_dir)
        self.assertEqual(pushed["status"], "pushed_snapshot")

        with (
            patch("photo_search.sync_store._enable_dataless_materialization", return_value=True),
            patch(
                "photo_search.sync_store._sha256_file",
                side_effect=OSError(errno.EDEADLK, "Resource deadlock avoided"),
            ),
            patch("photo_search.sync_store._request_icloud_download") as req_dl,
        ):
            res = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)

        self.assertEqual(res["status"], "waiting_for_icloud_download")
        self.assertEqual(res["missing_or_incomplete"], [pushed["chunk_path"]])
        req_dl.assert_called_once_with(self.sync_dir / pushed["chunk_path"])
        self.assertIsNone(self.reader_db.get_sync_state("applied_seq"))

    def test_sync_pull_and_status_handle_dataless_edeadlk_manifest(self):
        import errno
        from unittest.mock import patch

        self._add_photo(self.writer_db, "a1", caption="mountain trail", cloud_id="CLOUD-1")
        sync_push(self.writer_db, sync_dir=self.sync_dir)

        with (
            patch("photo_search.sync_store._enable_dataless_materialization", return_value=True),
            patch(
                "photo_search.sync_store._read_manifest",
                side_effect=OSError(errno.EDEADLK, "Resource deadlock avoided"),
            ),
            patch("photo_search.sync_store._request_icloud_download") as req_dl,
        ):
            pull_res = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)
            status_res = sync_status(self.reader_db, sync_dir=self.sync_dir)

        self.assertEqual(pull_res["status"], "waiting_for_icloud_download")
        self.assertEqual(pull_res["missing_or_incomplete"], ["manifest.json"])
        self.assertIsNone(status_res["remote_manifest"])
        self.assertEqual(req_dl.call_count, 2)

    def test_compaction_does_not_prune_deltas_before_manifest_update(self):
        self._add_photo(self.writer_db, "a1", caption="sunset beach", cloud_id="CLOUD-1")
        sync_push(self.writer_db, sync_dir=self.sync_dir, compact_delta_limit=1)
        self._add_photo(self.writer_db, "a2", caption="mountain lake", cloud_id="CLOUD-2")
        sync_push(self.writer_db, sync_dir=self.sync_dir, compact_delta_limit=1)

        with patch(
            "photo_search.sync_store._atomic_write_text",
            side_effect=RuntimeError("simulated crash before manifest.json write"),
        ):
            with self.assertRaisesRegex(RuntimeError, "simulated crash"):
                sync_push(self.writer_db, sync_dir=self.sync_dir, compact_delta_limit=1)

        manifest = json.loads((self.sync_dir / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["latest_seq"], 2)
        for delta in manifest["deltas"]:
            self.assertTrue((self.sync_dir / delta["path"]).is_file())

        pull_res = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)
        self.assertEqual(pull_res["status"], "pulled")
        self.assertEqual(pull_res["seq"], 2)

    def test_writer_recovers_with_snapshot_when_crashed_after_manifest_write(self):
        self._add_photo(self.writer_db, "a1", caption="sunset beach", cloud_id="CLOUD-1")

        with patch.object(
            self.writer_db,
            "transaction",
            side_effect=RuntimeError("simulated crash before sync_published commit"),
        ):
            with self.assertRaisesRegex(RuntimeError, "simulated crash"):
                sync_push(self.writer_db, sync_dir=self.sync_dir, compact_delta_limit=1)

        with self.writer_db.transaction() as conn:
            conn.execute("UPDATE assets SET is_available=0 WHERE id='a1'")

        push_res = sync_push(self.writer_db, sync_dir=self.sync_dir, compact_delta_limit=1)
        self.assertEqual(push_res["status"], "pushed_snapshot")
        self.assertEqual(push_res["seq"], 2)
        self.assertEqual(push_res["assets"], 0)

        pull_res = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)
        self.assertEqual(pull_res["status"], "pulled")
        self.assertEqual(pull_res["seq"], 2)
        reader_avail = self.reader_db.conn.execute(
            "SELECT COUNT(*) FROM assets WHERE is_available=1"
        ).fetchone()[0]
        self.assertEqual(reader_avail, 0)

    def test_reader_pull_rolls_back_atomically_on_mid_apply_failure_and_edeadlk(self):
        import errno

        self._add_photo(self.writer_db, "a1", caption="sunset beach", cloud_id="CLOUD-1")
        sync_push(self.writer_db, sync_dir=self.sync_dir, compact_delta_limit=5)
        self._add_photo(self.writer_db, "a2", caption="mountain lake", cloud_id="CLOUD-2")
        delta = sync_push(self.writer_db, sync_dir=self.sync_dir, compact_delta_limit=5)
        self.assertEqual(delta["status"], "pushed_delta")

        real_gzip_open = gzip.open
        calls = {"n": 0}

        def fail_on_second_chunk(path, *args, **kwargs):
            calls["n"] += 1
            if calls["n"] == 2:
                raise OSError(errno.EDEADLK, "Resource deadlock avoided")
            return real_gzip_open(path, *args, **kwargs)

        with (
            patch("photo_search.sync_store.gzip.open", side_effect=fail_on_second_chunk),
            patch("photo_search.sync_store._request_icloud_download") as req_dl,
        ):
            res = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)

        self.assertEqual(res["status"], "waiting_for_icloud_download")
        self.assertEqual(res["missing_or_incomplete"], [delta["chunk_path"]])
        req_dl.assert_called_once_with(self.sync_dir / delta["chunk_path"])

        ro = sqlite3.connect(self.root / "reader.sqlite3")
        try:
            self.assertEqual(ro.execute("SELECT COUNT(*) FROM assets").fetchone()[0], 0)
            self.assertEqual(ro.execute("SELECT COUNT(*) FROM search_fts").fetchone()[0], 0)
            self.assertIsNone(
                ro.execute("SELECT value FROM sync_state WHERE key='applied_seq'").fetchone()
            )
        finally:
            ro.close()

        # Subsequent clean pull applies both chunks atomically.
        ok = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)
        self.assertEqual(ok["status"], "pulled")
        self.assertEqual(ok["seq"], 2)
        self.assertEqual(
            self.reader_db.conn.execute("SELECT COUNT(*) FROM assets WHERE is_available=1").fetchone()[0],
            2,
        )
        self.assertEqual(
            self.reader_db.conn.execute("SELECT COUNT(*) FROM search_fts").fetchone()[0],
            2,
        )

    def test_sync_round_trips_both_image_and_doc_retrieval_embeddings(self):
        self._add_photo(
            self.writer_db,
            "photos-doc-sync",
            caption="新疆夜间手持矿泉水",
            cloud_id="CLOUD/DOC1",
            vec_axis=0,
        )
        self.writer_db.upsert_embedding(
            asset_id="photos-doc-sync",
            namespace=DOC_EMBEDDING_NAMESPACE,
            model=EMBEDDING_MODEL,
            model_revision=EMBEDDING_REVISION,
            prompt_version=DOC_EMBEDDING_PROMPT,
            vector=_unit_vec(1),
        )
        pushed = sync_push(self.writer_db, sync_dir=self.sync_dir)
        self.assertEqual(pushed["status"], "pushed_snapshot")
        pulled = sync_pull(self.reader_db, sync_dir=self.sync_dir, resolve_photos=False)
        self.assertEqual(pulled["status"], "pulled")

        img_rows = self.reader_db.active_embeddings(EMBEDDING_NAMESPACE)
        doc_rows = self.reader_db.active_embeddings(DOC_EMBEDDING_NAMESPACE)
        self.assertEqual([r["asset_id"] for r in img_rows], ["photos-doc-sync"])
        self.assertEqual([r["asset_id"] for r in doc_rows], ["photos-doc-sync"])
        self.assertAlmostEqual(doc_rows[0]["vector"][1], 1.0, places=3)

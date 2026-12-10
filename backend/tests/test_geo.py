import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from photo_search.db import Database
from photo_search.embeddings import (
    DIMENSIONS,
    EMBEDDING_MODEL,
    EMBEDDING_NAMESPACE,
    EMBEDDING_PROMPT,
    EMBEDDING_REVISION,
)
from photo_search.geo import (
    SOURCE_APPLE,
    backfill_locations,
    is_valid_coordinate,
    normalize_placemark,
    quantize_coordinate,
)
from photo_search.search import search
from photo_search.sources import import_photos_manifest


class GeoLocationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmp.name) / "test.sqlite3"
        self.db = Database(self.db_path)

    def tearDown(self):
        self.db.close()
        self.tmp.cleanup()

    def _add_indexed_photo(
        self,
        asset_id: str,
        caption: str,
        *,
        source_kind: str = "apple-photos-full",
        source_identifier: str | None = None,
        metadata: dict | None = None,
    ) -> None:
        self.db.upsert_asset({
            "id": asset_id,
            "source_kind": source_kind,
            "source_identifier": source_identifier or f"local-{asset_id}",
            "file_path": f"/unused/{asset_id}.jpg",
            "thumbnail_path": f"/unused/{asset_id}.jpg",
            "sha256": f"sha-{asset_id}",
            "filename": f"{asset_id}.jpg",
            "captured_at": "2026-03-01T10:00:00Z",
            "width": 1600,
            "height": 1200,
            "metadata": metadata or {"favorite": False},
        })
        self.db.add_artifact(
            asset_id=asset_id,
            kind="annotation",
            producer="test",
            model="test-model",
            input_sha256=f"sha-{asset_id}",
            data={"asset_type": "photo", "short_caption": caption},
        )
        self.db.upsert_embedding(
            asset_id=asset_id,
            namespace=EMBEDDING_NAMESPACE,
            model=EMBEDDING_MODEL,
            model_revision=EMBEDDING_REVISION,
            prompt_version=EMBEDDING_PROMPT,
            vector=[1.0] + [0.0] * (DIMENSIONS - 1),
        )
        self.db.rebuild_search_doc(asset_id)

    def test_coordinate_validation_and_quantization(self):
        self.assertTrue(is_valid_coordinate(31.2304, 121.4737))
        self.assertFalse(is_valid_coordinate(0.0, 0.0))
        self.assertFalse(is_valid_coordinate(95.0, 121.0))
        self.assertFalse(is_valid_coordinate(float("nan"), 121.0))
        self.assertFalse(is_valid_coordinate(True, 121.0))

        key1, _, _ = quantize_coordinate(31.2301, 121.4741)
        key2, _, _ = quantize_coordinate(31.2319, 121.4759)
        self.assertEqual(key1, key2)
        self.assertEqual(key1, "31.230,121.475")

    def test_normalize_placemark_cn_and_overseas_aliases(self):
        cn = normalize_placemark(
            {
                "country": "中国",
                "iso_country_code": "CN",
                "admin_area": "上海市",
                "city": "上海市",
                "district": "静安区",
                "thoroughfare": "万荣路1199弄",
                "place_name": "静安府西区(西门)",
                "areas_of_interest": ["静安府"],
            },
            source=SOURCE_APPLE,
            cell_key="31.285,121.445",
        )
        self.assertEqual(cn["display_name"], "上海市 · 静安区 · 静安府")
        self.assertIn("Shanghai", cn["aliases"])
        self.assertIn("上海", cn["aliases"])
        self.assertIn("静安", cn["aliases"])
        self.assertIn("China", cn["aliases"])

        jp = normalize_placemark(
            {
                "country": "日本",
                "iso_country_code": "JP",
                "admin_area": "京都府",
                "city": "京都市",
                "district": "东山区",
                "areas_of_interest": ["清水寺"],
            },
            source=SOURCE_APPLE,
            cell_key="34.995,135.785",
        )
        self.assertEqual(jp["display_name"], "日本 · 京都市 · 东山区")
        self.assertIn("Kyoto", jp["aliases"])
        self.assertIn("Japan", jp["aliases"])

    def test_backfill_dedupes_cells_preserves_sha256_and_enables_location_search(self):
        self._add_indexed_photo("p1", "手冲拿铁咖啡")
        self._add_indexed_photo("p2", "傍晚公园散步")
        self._add_indexed_photo("p3", "夜间寺庙红叶")

        # p1 and p2 fall into the exact same 0.005deg cell; p3 is in Kyoto.
        mock_coords = {
            "local-p1": (31.2301, 121.4741),
            "local-p2": (31.2312, 121.4752),
            "local-p3": (34.9949, 135.7850),
        }
        geocode_calls = []

        def fake_reverse_geocode(cells, *, delay_ms=1250, timeout=None):
            geocode_calls.append(cells)
            results = {}
            for cell in cells:
                if cell["key"].startswith("31.230"):
                    results[cell["key"]] = {
                        "country": "中国",
                        "iso_country_code": "CN",
                        "city": "上海市",
                        "district": "黄浦区",
                        "areas_of_interest": ["人民广场"],
                    }
                else:
                    results[cell["key"]] = {
                        "country": "日本",
                        "iso_country_code": "JP",
                        "admin_area": "京都府",
                        "city": "京都市",
                        "areas_of_interest": ["清水寺"],
                    }
            return {"results": results, "requested": len(cells), "resolved": len(results), "stopped_reason": None}

        with patch("photo_search.geo.export_photo_locations", return_value=mock_coords), \
             patch("photo_search.geo.reverse_geocode_cells", side_effect=fake_reverse_geocode):
            summary = backfill_locations(self.db, include_files=False)

        self.assertEqual(summary["assets_with_gps"], 3)
        self.assertEqual(summary["unique_cells"], 2)
        self.assertEqual(summary["apple_resolved_cells"], 2)
        self.assertEqual(summary["remaining_cells"], 0)
        self.assertEqual(summary["search_docs_rebuilt"], 3)
        self.assertEqual(len(geocode_calls), 1)
        self.assertEqual(len(geocode_calls[0]), 2)

        # Second run hits geo_cache and performs zero reverse-geocode calls.
        with patch("photo_search.geo.export_photo_locations", return_value={}) as export_mock, \
             patch("photo_search.geo.reverse_geocode_cells") as geo_mock:
            second = backfill_locations(self.db, include_files=False)
        export_mock.assert_not_called()
        geo_mock.assert_not_called()
        self.assertEqual(second["assets_updated"], 0)

        # Annotations and embeddings remain active (sha256 untouched).
        self.assertEqual(len(self.db.active_embeddings(EMBEDDING_NAMESPACE, decode_vectors=False)), 3)
        self.assertIsNotNone(self.db.active_artifact("p1", "annotation"))

        # Raw numeric coordinates must NOT be indexed into search_text.
        doc_row = self.db.conn.execute("SELECT search_text FROM search_docs WHERE asset_id='p1'").fetchone()
        self.assertNotIn("31.2301", doc_row["search_text"])
        self.assertNotIn("121.4741", doc_row["search_text"])
        self.assertIn("人民广场", doc_row["search_text"])

        # Location + content search works in both Chinese and English:
        # p1 matches both "上海" and "咖啡" (ranked first), p2 matches "上海" (50% coverage).
        res_zh = search(self.db, "上海 咖啡", hybrid=False)
        self.assertEqual(res_zh["results"][0]["asset_id"], "p1")
        self.assertEqual(res_zh["results"][0]["text_coverage"], 1.0)
        res_en = search(self.db, "Shanghai", hybrid=False)
        self.assertEqual({r["asset_id"] for r in res_en["results"]}, {"p1", "p2"})
        res_kyoto = search(self.db, "京都 清水寺", hybrid=False)
        self.assertEqual([r["asset_id"] for r in res_kyoto["results"]], ["p3"])

    def test_import_photos_manifest_attaches_cached_location(self):
        preview = Path(self.tmp.name) / "img.jpg"
        preview.write_bytes(b"fake-jpeg-bytes")
        cell_key, q_lat, q_lon = quantize_coordinate(31.2304, 121.4737)
        loc = normalize_placemark(
            {"country": "中国", "iso_country_code": "CN", "city": "上海市", "district": "静安区"},
            source=SOURCE_APPLE,
            cell_key=cell_key,
        )
        from photo_search.geo import upsert_cached_locations
        upsert_cached_locations(self.db, [(cell_key, q_lat, q_lon, loc)])

        manifest = Path(self.tmp.name) / "manifest.jsonl"
        manifest.write_text(
            json.dumps({
                "id": "photos-abc",
                "local_identifier": "L1",
                "cloud_identifier": "C1",
                "path": str(preview),
                "filename": "photos-abc.jpg",
                "captured_at": "2026-03-01T10:00:00Z",
                "width": 100,
                "height": 100,
                "favorite": False,
                "media_subtypes": 0,
                "modified_at": "2026-03-01T10:00:00Z",
                "thumbnail_path": str(preview),
                "media_type": "image",
                "latitude": 31.2304,
                "longitude": 121.4737,
            }) + "\n",
            encoding="utf-8",
        )
        count = import_photos_manifest(self.db, manifest, "apple-photos-full")
        self.assertEqual(count, 1)
        asset = self.db.get_asset("photos-abc")
        meta = json.loads(asset["metadata_json"])
        self.assertAlmostEqual(meta["latitude"], 31.2304)
        self.assertEqual(meta["location"]["display_name"], "上海市 · 静安区")

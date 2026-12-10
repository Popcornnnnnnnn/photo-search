from __future__ import annotations

import json
import os
import sqlite3
from array import array
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone, tzinfo
from pathlib import Path
from typing import Any, Iterator

from .config import DATABASE_PATH, ensure_app_dirs


SCHEMA = """
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS assets (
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
    is_available INTEGER NOT NULL DEFAULT 1,
    cloud_identifier TEXT NOT NULL DEFAULT ''
);

CREATE INDEX IF NOT EXISTS assets_sha256_idx ON assets(sha256);
CREATE INDEX IF NOT EXISTS assets_captured_at_idx ON assets(captured_at);

CREATE TABLE IF NOT EXISTS artifacts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    kind TEXT NOT NULL,
    producer TEXT NOT NULL,
    model TEXT NOT NULL DEFAULT '',
    prompt_version TEXT NOT NULL DEFAULT '',
    schema_version TEXT NOT NULL DEFAULT '',
    preprocess_version TEXT NOT NULL DEFAULT '',
    input_sha256 TEXT NOT NULL,
    data_json TEXT NOT NULL,
    raw_text TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL,
    is_active INTEGER NOT NULL DEFAULT 1,
    UNIQUE(asset_id, kind, producer, model, prompt_version, schema_version, preprocess_version, input_sha256)
);

CREATE INDEX IF NOT EXISTS artifacts_active_idx ON artifacts(asset_id, kind, is_active);

CREATE TABLE IF NOT EXISTS embeddings (
    asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    namespace TEXT NOT NULL,
    model TEXT NOT NULL,
    model_revision TEXT NOT NULL DEFAULT '',
    prompt_version TEXT NOT NULL DEFAULT '',
    input_sha256 TEXT NOT NULL,
    dimensions INTEGER NOT NULL,
    vector BLOB NOT NULL,
    created_at TEXT NOT NULL,
    is_active INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY(asset_id, namespace, model, model_revision, prompt_version, input_sha256)
);

CREATE TABLE IF NOT EXISTS search_docs (
    asset_id TEXT PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
    asset_type TEXT NOT NULL DEFAULT 'other',
    short_caption TEXT NOT NULL DEFAULT '',
    search_text TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE VIRTUAL TABLE IF NOT EXISTS search_fts USING fts5(
    asset_id UNINDEXED,
    search_text,
    tokenize='trigram'
);

CREATE TABLE IF NOT EXISTS processing_errors (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    asset_id TEXT REFERENCES assets(id) ON DELETE CASCADE,
    stage TEXT NOT NULL,
    error TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS processing_skips (
    asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
    stage TEXT NOT NULL,
    reason TEXT NOT NULL,
    created_at TEXT NOT NULL,
    PRIMARY KEY(asset_id, stage)
);

CREATE TABLE IF NOT EXISTS sync_state (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sync_published (
    asset_id TEXT PRIMARY KEY,
    content_hash TEXT NOT NULL,
    seq INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS geo_cache (
    cell_key TEXT PRIMARY KEY,
    latitude REAL NOT NULL,
    longitude REAL NOT NULL,
    data_json TEXT NOT NULL,
    source TEXT NOT NULL DEFAULT '',
    updated_at TEXT NOT NULL
);
"""


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def parse_local_capture_time(
    captured_at: str | None,
    *,
    tz: tzinfo | None = None,
) -> datetime | None:
    """Parse an ISO-8601 capture timestamp into local wall-clock time.

    Apple Photos exports UTC timestamps ending with `Z`, which are converted to
    the host's local timezone (or `tz` when provided). Timestamps that already
    carry a non-UTC offset keep their recorded wall-clock offset unless `tz` is
    passed explicitly.
    """
    if not captured_at or not isinstance(captured_at, str):
        return None
    text = captured_at.strip()
    if not text:
        return None
    if text.endswith(("Z", "z")):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if tz is not None:
        if dt.tzinfo is None:
            return dt.replace(tzinfo=tz)
        return dt.astimezone(tz)
    if dt.tzinfo is not None:
        if dt.utcoffset() == timedelta(0):
            return dt.astimezone()
        return dt
    return dt


def _time_of_day_terms(hour: int) -> tuple[str, ...]:
    if hour < 5:
        return ("凌晨", "深夜", "晚上", "夜间")
    if hour < 7:
        return ("清晨", "早上", "早晨")
    if hour < 9:
        return ("早上", "早晨", "上午")
    if hour < 12:
        return ("上午", "白天")
    if hour < 14:
        return ("中午", "白天")
    if hour < 17:
        return ("下午", "白天")
    if hour < 19:
        return ("傍晚", "下午", "黄昏")
    if hour < 22:
        return ("晚上", "夜间", "夜晚")
    return ("晚上", "深夜", "夜间", "夜晚")


def _has_time_component(captured_at: str | None) -> bool:
    if not captured_at or not isinstance(captured_at, str):
        return False
    text = captured_at.strip()
    return ("T" in text or "t" in text or " " in text)


def capture_time_terms(
    captured_at: str | None,
    *,
    tz: tzinfo | None = None,
) -> list[str]:
    """Derive local calendar and time-of-day search terms from `captured_at`."""
    dt = parse_local_capture_time(captured_at, tz=tz)
    if dt is None:
        return []
    terms = [
        f"{dt.year:04d}-{dt.month:02d}-{dt.day:02d}",
        f"{dt.year}年{dt.month}月{dt.day}日",
        f"{dt.year}年{dt.month}月",
        f"{dt.year}年",
        f"{dt.month}月",
    ]
    if _has_time_component(captured_at):
        terms.append(f"{dt.hour:02d}:{dt.minute:02d}")
        terms.extend(_time_of_day_terms(dt.hour))
    return terms


def capture_time_summary(
    captured_at: str | None,
    *,
    tz: tzinfo | None = None,
) -> str:
    """Derive a concise local date/time-of-day summary line for document embeddings."""
    dt = parse_local_capture_time(captured_at, tz=tz)
    if dt is None:
        return ""
    if not _has_time_component(captured_at):
        return f"{dt.year}年{dt.month}月{dt.day}日"
    tod = " ".join(_time_of_day_terms(dt.hour))
    return f"{dt.year}年{dt.month}月{dt.day}日 {dt.hour:02d}:{dt.minute:02d} {tod}"


_CONTROL_TOKENS = ("<|im_start|>", "<|im_end|>", "<|endoftext|>")
_MAX_DOC_SUMMARY_CHARS = 1200


def _clean_summary_piece(text: str) -> str:
    cleaned = text
    for token in _CONTROL_TOKENS:
        if token in cleaned:
            cleaned = cleaned.replace(token, " ")
    return " ".join(cleaned.split()).strip()


def build_doc_summary(
    asset: dict[str, Any] | sqlite3.Row,
    *,
    annotation: dict[str, Any] | None = None,
    ocr: dict[str, Any] | None = None,
    transcript: dict[str, Any] | None = None,
    tz: tzinfo | None = None,
) -> str:
    """Build a structured text summary (location + local time + VLM/OCR/speech) for `doc-retrieval-v1`."""
    ann_data = annotation.get("data", annotation) if isinstance(annotation, dict) else {}
    ocr_data = ocr.get("data", ocr) if isinstance(ocr, dict) else {}
    tr_data = transcript.get("data", transcript) if isinstance(transcript, dict) else {}
    if not isinstance(ann_data, dict):
        ann_data = {}
    if not isinstance(ocr_data, dict):
        ocr_data = {}
    if not isinstance(tr_data, dict):
        tr_data = {}

    parts: list[str] = []
    raw_meta = asset["metadata_json"] if "metadata_json" in asset.keys() else "{}"
    try:
        meta = json.loads(raw_meta) if isinstance(raw_meta, str) else (raw_meta or {})
    except (TypeError, ValueError):
        meta = {}
    loc = meta.get("location") if isinstance(meta, dict) else None
    if isinstance(loc, dict):
        loc_bits: list[str] = []
        for key in ("country", "admin_area", "city", "district", "place_name", "display_name"):
            val = loc.get(key)
            if isinstance(val, str):
                cleaned = _clean_summary_piece(val)
                if cleaned:
                    loc_bits.append(cleaned)
        if loc_bits:
            parts.append("地点：" + " ".join(dict.fromkeys(loc_bits)))

    time_str = capture_time_summary(asset["captured_at"], tz=tz)
    if time_str:
        parts.append("时间：" + time_str)

    has_content = False
    short_caption = _clean_summary_piece(str(ann_data.get("short_caption") or ""))
    if short_caption:
        parts.append("摘要：" + short_caption)
        has_content = True

    detailed = _clean_summary_piece(str(ann_data.get("detailed_description") or ""))
    if detailed:
        parts.append("描述：" + detailed[:320])
        has_content = True

    for label, key, limit in (
        ("场景", "scene", 1),
        ("物体", "entities", 12),
        ("动作", "actions", 10),
        ("主题", "topics", 10),
    ):
        value = ann_data.get(key)
        if isinstance(value, list):
            items = [_clean_summary_piece(str(item)) for item in value[:limit]]
            items = [item for item in items if item]
            if items:
                parts.append(f"{label}：" + "、".join(dict.fromkeys(items)))
                has_content = True
        elif isinstance(value, str):
            cleaned = _clean_summary_piece(value)
            if cleaned:
                parts.append(f"{label}：" + cleaned[:160])
                has_content = True

    ocr_text = _clean_summary_piece(str(ocr_data.get("text") or ""))
    if ocr_text:
        parts.append("文字：" + ocr_text[:200])
        has_content = True

    speech_text = _clean_summary_piece(str(tr_data.get("text") or ""))
    if speech_text:
        parts.append("语音：" + speech_text[:200])
        has_content = True

    if not has_content:
        return ""
    summary = "\n".join(parts)
    if len(summary) > _MAX_DOC_SUMMARY_CHARS:
        summary = summary[:_MAX_DOC_SUMMARY_CHARS]
    return summary


def search_values(value: Any) -> Iterator[str]:
    """Yield searchable leaf values without indexing schema field names."""
    if isinstance(value, str):
        cleaned = value.strip()
        if cleaned:
            yield cleaned
    elif isinstance(value, dict):
        for child in value.values():
            yield from search_values(child)
    elif isinstance(value, (list, tuple)):
        for child in value:
            yield from search_values(child)
    elif isinstance(value, (int, float)) and not isinstance(value, bool):
        yield str(value)


class Database:
    def __init__(self, path: Path = DATABASE_PATH):
        ensure_app_dirs()
        self.path = Path(path)
        self.path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.conn = sqlite3.connect(self.path)
        self.conn.row_factory = sqlite3.Row
        self.conn.executescript(SCHEMA)
        self.conn.commit()
        self._migrate()
        try:
            self.conn.execute("PRAGMA mmap_size = 1073741824")
        except sqlite3.Error:
            pass
        self._local_write_version = 0
        self._search_docs_cache: dict[bool, tuple[tuple[int, int, int], dict[str, sqlite3.Row], list[tuple[str, str, str]]]] = {}
        self._searchable_count_cache: dict[tuple[bool, str | None], tuple[tuple[int, int, int], int]] = {}
        self._cjk_bigram_cache: dict[bool, Any] = {}
        self._embedding_cache: Any = None
        try:
            os.chmod(self.path, 0o600)
        except FileNotFoundError:
            pass

    def _migrate(self) -> None:
        version = self.conn.execute("PRAGMA user_version").fetchone()[0]
        if version >= 4:
            return
        with self.conn:
            self.conn.execute("BEGIN IMMEDIATE")
            if version < 1:
                columns = {row[1] for row in self.conn.execute("PRAGMA table_info(assets)")}
                if "is_available" not in columns:
                    self.conn.execute("ALTER TABLE assets ADD COLUMN is_available INTEGER NOT NULL DEFAULT 1")
                columns = {row[1] for row in self.conn.execute("PRAGMA table_info(embeddings)")}
                if "input_sha256" not in columns:
                    self.conn.execute("ALTER TABLE embeddings RENAME TO embeddings_legacy")
                    self.conn.execute("""
                        CREATE TABLE embeddings (
                            asset_id TEXT NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                            namespace TEXT NOT NULL, model TEXT NOT NULL,
                            model_revision TEXT NOT NULL DEFAULT '', prompt_version TEXT NOT NULL DEFAULT '',
                            input_sha256 TEXT NOT NULL, dimensions INTEGER NOT NULL, vector BLOB NOT NULL,
                            created_at TEXT NOT NULL, is_active INTEGER NOT NULL DEFAULT 1,
                            PRIMARY KEY(asset_id, namespace, model, model_revision, prompt_version, input_sha256)
                        )
                    """)
                    # Previous imports never replaced cached previews. Bind those vectors
                    # to the existing cache hash before enabling source-change detection.
                    self.conn.execute("""
                        INSERT INTO embeddings
                        SELECT e.asset_id,e.namespace,e.model,e.model_revision,e.prompt_version,
                               a.sha256,e.dimensions,e.vector,e.created_at,e.is_active
                        FROM embeddings_legacy e JOIN assets a ON a.id=e.asset_id
                    """)
                    self.conn.execute("DROP TABLE embeddings_legacy")
            if version < 2:
                self.conn.execute("DELETE FROM search_fts")
                self.conn.execute(
                    "INSERT INTO search_fts(asset_id, search_text) SELECT asset_id, search_text FROM search_docs"
                )
            if version < 3:
                columns = {row[1] for row in self.conn.execute("PRAGMA table_info(assets)")}
                if "cloud_identifier" not in columns:
                    self.conn.execute("ALTER TABLE assets ADD COLUMN cloud_identifier TEXT NOT NULL DEFAULT ''")
                self.conn.execute("CREATE INDEX IF NOT EXISTS assets_cloud_id_idx ON assets(cloud_identifier)")
                self.conn.execute(
                    "CREATE TABLE IF NOT EXISTS sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)"
                )
                self.conn.execute(
                    "CREATE TABLE IF NOT EXISTS sync_published (asset_id TEXT PRIMARY KEY, content_hash TEXT NOT NULL, seq INTEGER NOT NULL)"
                )
            if version < 4:
                self.conn.execute(
                    """
                    CREATE TABLE IF NOT EXISTS geo_cache (
                        cell_key TEXT PRIMARY KEY,
                        latitude REAL NOT NULL,
                        longitude REAL NOT NULL,
                        data_json TEXT NOT NULL,
                        source TEXT NOT NULL DEFAULT '',
                        updated_at TEXT NOT NULL
                    )
                    """
                )
            self.conn.execute("PRAGMA user_version=4")

    def close(self) -> None:
        self._search_docs_cache.clear()
        self._searchable_count_cache.clear()
        self._cjk_bigram_cache.clear()
        self._embedding_cache = None
        self.conn.close()

    def __enter__(self) -> "Database":
        return self

    def __exit__(self, *_: object) -> None:
        self.close()

    def cache_version(self) -> tuple[int, int, int]:
        data_version = int(self.conn.execute("PRAGMA data_version").fetchone()[0])
        return (data_version, self._local_write_version, self.conn.total_changes)

    @contextmanager
    def transaction(self) -> Iterator[sqlite3.Connection]:
        try:
            with self.conn:
                yield self.conn
        finally:
            self._local_write_version += 1

    def upsert_asset(self, asset: dict[str, Any]) -> None:
        previous = self.get_asset(asset["id"])
        changed = previous is not None and previous["sha256"] != asset["sha256"]
        previous_native_only = False
        if changed and previous is not None:
            try:
                previous_meta = json.loads(previous["metadata_json"])
            except Exception:
                previous_meta = {}
            has_non_native_annotation = (
                self.conn.execute(
                    """
                    SELECT 1 FROM artifacts
                    WHERE asset_id=? AND kind='annotation' AND is_active=1
                      AND producer != 'apple-vision-native'
                    LIMIT 1
                    """,
                    (asset["id"],),
                ).fetchone()
                is not None
            )
            previous_native_only = (
                previous_meta.get("source") == "apple-vision-native"
                and not has_non_native_annotation
            )
        with self.transaction() as conn:
            if changed:
                conn.execute("UPDATE artifacts SET is_active=0 WHERE asset_id=?", (asset["id"],))
                conn.execute("UPDATE embeddings SET is_active=0 WHERE asset_id=?", (asset["id"],))
                if not previous_native_only:
                    conn.execute("DELETE FROM search_docs WHERE asset_id=?", (asset["id"],))
                    conn.execute("DELETE FROM search_fts WHERE asset_id=?", (asset["id"],))
                conn.execute("DELETE FROM processing_skips WHERE asset_id=?", (asset["id"],))
            elif previous and not previous["is_available"]:
                conn.execute("DELETE FROM processing_skips WHERE asset_id=?", (asset["id"],))
            conn.execute(
                """
                INSERT INTO assets(
                    id, source_kind, source_identifier, file_path, thumbnail_path,
                    sha256, filename, captured_at, width, height, metadata_json, imported_at,
                    cloud_identifier
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    source_kind=CASE
                        WHEN assets.source_kind='apple-photos-full' THEN assets.source_kind
                        ELSE excluded.source_kind
                    END,
                    source_identifier=excluded.source_identifier,
                    file_path=excluded.file_path,
                    thumbnail_path=excluded.thumbnail_path,
                    sha256=excluded.sha256,
                    filename=excluded.filename,
                    captured_at=excluded.captured_at,
                    width=excluded.width,
                    height=excluded.height,
                    metadata_json=excluded.metadata_json,
                    is_available=1,
                    cloud_identifier=CASE
                        WHEN excluded.cloud_identifier != '' THEN excluded.cloud_identifier
                        ELSE assets.cloud_identifier
                    END
                """,
                (
                    asset["id"], asset["source_kind"], asset["source_identifier"],
                    asset["file_path"], asset["thumbnail_path"], asset["sha256"],
                    asset["filename"], asset.get("captured_at"), asset.get("width"),
                    asset.get("height"), json.dumps(asset.get("metadata", {}), ensure_ascii=False),
                    now_iso(), asset.get("cloud_identifier") or "",
                ),
            )
        if previous and not changed and self.active_artifact(asset["id"], "annotation") and (
            not previous["is_available"] or previous["metadata_json"] != json.dumps(asset.get("metadata", {}), ensure_ascii=False)
            or previous["captured_at"] != asset.get("captured_at")
        ):
            self.rebuild_search_doc(asset["id"])

    def reconcile_photos(self, present_ids: set[str], *, failed_ids: set[str] | None = None,
                         media_types: set[str] | None = None) -> int:
        """Hide missing/inaccessible source assets; keep previews and derived history."""
        unavailable = [row["id"] for row in self.conn.execute(
            "SELECT id, metadata_json FROM assets WHERE source_kind IN ('apple-photos','apple-photos-full','apple-photos-benchmark') AND is_available=1"
        ) if (media_types is None or json.loads(row["metadata_json"]).get("media_type", "image") in media_types)
             and (row["id"] not in present_ids or row["id"] in (failed_ids or set()))]
        with self.transaction() as conn:
            conn.executemany("UPDATE assets SET is_available=0 WHERE id=?", ((id_,) for id_ in unavailable))
        return len(unavailable)

    def assets(self, limit: int | None = None) -> list[sqlite3.Row]:
        sql = "SELECT * FROM assets WHERE is_available=1 ORDER BY captured_at DESC, imported_at DESC"
        params: tuple[Any, ...] = ()
        if limit is not None:
            sql += " LIMIT ?"
            params = (limit,)
        return list(self.conn.execute(sql, params))

    def assets_missing_artifact(
        self,
        *,
        kind: str,
        producer: str,
        model: str,
        prompt_version: str,
        schema_version: str,
        preprocess_version: str,
        source_kinds: set[str] | None = None,
        skip_stage: str | None = None,
        limit: int | None = None,
    ) -> list[sqlite3.Row]:
        conditions = ["a.is_available=1",
            """
            NOT EXISTS (
                SELECT 1 FROM artifacts r
                WHERE r.asset_id=a.id AND r.kind=? AND r.producer=? AND r.model=? AND r.is_active=1
                  AND r.prompt_version=? AND r.schema_version=?
                  AND r.preprocess_version=? AND r.input_sha256=a.sha256
            )
            """
        ]
        params: list[Any] = [
            kind, producer, model, prompt_version, schema_version, preprocess_version,
        ]
        if source_kinds:
            placeholders = ", ".join("?" for _ in source_kinds)
            conditions.append(f"a.source_kind IN ({placeholders})")
            params.extend(sorted(source_kinds))
        if skip_stage:
            conditions.append(
                "NOT EXISTS (SELECT 1 FROM processing_skips s WHERE s.asset_id=a.id AND s.stage=?)"
            )
            params.append(skip_stage)

        sql = f"""
            SELECT a.* FROM assets a
            WHERE {' AND '.join(conditions)}
            ORDER BY a.captured_at DESC, a.imported_at DESC
        """
        if limit is not None:
            sql += " LIMIT ?"
            params.append(limit)
        return list(self.conn.execute(sql, params))

    def assets_missing_active_artifact(
        self,
        *,
        kind: str,
        source_kinds: set[str] | None = None,
        skip_stage: str | None = None,
        limit: int | None = None,
    ) -> list[sqlite3.Row]:
        conditions = ["a.is_available=1",
            """
            NOT EXISTS (
                SELECT 1 FROM artifacts r
                WHERE r.asset_id=a.id AND r.kind=? AND r.is_active=1
                  AND r.input_sha256=a.sha256
                  AND NOT (r.kind='annotation' AND r.producer='apple-vision-native')
            )
            """
        ]
        params: list[Any] = [kind]
        if source_kinds:
            placeholders = ", ".join("?" for _ in source_kinds)
            conditions.append(f"a.source_kind IN ({placeholders})")
            params.extend(sorted(source_kinds))
        if skip_stage:
            conditions.append(
                "NOT EXISTS (SELECT 1 FROM processing_skips s WHERE s.asset_id=a.id AND s.stage=?)"
            )
            params.append(skip_stage)
        sql = f"""
            SELECT a.* FROM assets a
            WHERE {' AND '.join(conditions)}
            ORDER BY a.captured_at DESC, a.imported_at DESC
        """
        if limit is not None:
            sql += " LIMIT ?"
            params.append(limit)
        return list(self.conn.execute(sql, params))

    def get_asset(self, asset_id: str) -> sqlite3.Row | None:
        return self.conn.execute("SELECT * FROM assets WHERE id = ?", (asset_id,)).fetchone()

    def has_artifact(
        self,
        asset_id: str,
        kind: str,
        producer: str,
        model: str,
        prompt_version: str,
        schema_version: str,
        preprocess_version: str,
        input_sha256: str,
    ) -> bool:
        row = self.conn.execute(
            """
            SELECT 1 FROM artifacts
            WHERE asset_id=? AND kind=? AND producer=? AND model=?
              AND prompt_version=? AND schema_version=? AND preprocess_version=?
              AND input_sha256=? AND is_active=1
            """,
            (
                asset_id, kind, producer, model, prompt_version, schema_version,
                preprocess_version, input_sha256,
            ),
        ).fetchone()
        return row is not None

    def add_artifact(
        self,
        *,
        asset_id: str,
        kind: str,
        producer: str,
        model: str = "",
        prompt_version: str = "",
        schema_version: str = "",
        preprocess_version: str = "",
        input_sha256: str,
        data: dict[str, Any],
        raw_text: str = "",
    ) -> None:
        with self.transaction() as conn:
            asset = self.get_asset(asset_id)
            active = int(asset is not None and asset["sha256"] == input_sha256 and asset["is_available"])
            if active:
                conn.execute("UPDATE artifacts SET is_active=0 WHERE asset_id=? AND kind=?", (asset_id, kind))
            conn.execute(
                """
                INSERT INTO artifacts(
                    asset_id, kind, producer, model, prompt_version, schema_version,
                    preprocess_version, input_sha256, data_json, raw_text, created_at, is_active
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(asset_id, kind, producer, model, prompt_version, schema_version, preprocess_version, input_sha256)
                DO UPDATE SET data_json=excluded.data_json, raw_text=excluded.raw_text,
                              created_at=excluded.created_at, is_active=excluded.is_active
                """,
                (
                    asset_id, kind, producer, model, prompt_version, schema_version,
                    preprocess_version, input_sha256,
                    json.dumps(data, ensure_ascii=False), raw_text, now_iso(), active,
                ),
            )

            if active and kind == "annotation" and json.loads(asset["metadata_json"]).get("media_type") == "video":
                conn.execute("UPDATE embeddings SET is_active=0 WHERE asset_id=? AND namespace='video-retrieval-v1'", (asset_id,))
            if active and kind in ("annotation", "ocr", "transcript", "video-scenes"):
                conn.execute("UPDATE embeddings SET is_active=0 WHERE asset_id=? AND namespace='doc-retrieval-v1'", (asset_id,))
                conn.execute("DELETE FROM processing_skips WHERE asset_id=? AND stage='doc-embedding'", (asset_id,))

    def active_artifact(self, asset_id: str, kind: str) -> dict[str, Any] | None:
        row = self.conn.execute(
            """
            SELECT r.* FROM artifacts r JOIN assets a ON a.id=r.asset_id
            WHERE r.asset_id=? AND r.kind=? AND r.is_active=1
              AND r.input_sha256=a.sha256 AND a.is_available=1
            ORDER BY r.id DESC LIMIT 1
            """,
            (asset_id, kind),
        ).fetchone()
        if row is None:
            return None
        result = dict(row)
        result["data"] = json.loads(result.pop("data_json"))
        return result

    def active_artifacts_batch(self, asset_ids: list[str], kind: str) -> dict[str, dict[str, Any]]:
        if not asset_ids:
            return {}
        artifacts: dict[str, dict[str, Any]] = {}
        unique_ids = list(dict.fromkeys(asset_ids))
        for start in range(0, len(unique_ids), 500):
            chunk = unique_ids[start:start + 500]
            placeholders = ",".join("?" for _ in chunk)
            rows = self.conn.execute(
                f"""
                SELECT r.* FROM artifacts r JOIN assets a ON a.id=r.asset_id
                WHERE a.id IN ({placeholders}) AND r.kind=? AND r.is_active=1
                  AND r.input_sha256=a.sha256 AND a.is_available=1
                ORDER BY r.id DESC
                """,
                [*chunk, kind],
            )
            for row in rows:
                asset_id = row["asset_id"]
                if asset_id in artifacts:
                    continue
                result = dict(row)
                result["data"] = json.loads(result.pop("data_json"))
                artifacts[asset_id] = result
        return artifacts

    def _build_search_doc_fields(
        self,
        asset: sqlite3.Row,
        ocr: dict[str, Any] | None,
        annotation: dict[str, Any] | None,
        transcript: dict[str, Any] | None,
        scenes: dict[str, Any] | None,
        *,
        tz: tzinfo | None = None,
    ) -> tuple[str, str, str]:
        ocr_data = ocr["data"] if ocr else {}
        ann_data = annotation["data"] if annotation else {}
        metadata_obj = json.loads(asset["metadata_json"])
        searchable_metadata: dict[str, Any] = {}
        for key, value in metadata_obj.items():
            if key in {
                "preview_mtime_ns", "preview_size", "source_modified_at",
                "preprocess_version", "sampling_strategy",
                "latitude", "longitude",
            }:
                continue
            if key == "location" and isinstance(value, dict):
                searchable_metadata["location"] = {
                    k: v for k, v in value.items()
                    if k not in {"source", "iso_country_code", "cell_key"}
                }
            else:
                searchable_metadata[key] = value
        searchable = [
            asset["filename"],
            asset["captured_at"] or "",
            capture_time_terms(asset["captured_at"], tz=tz),
            searchable_metadata,
            ocr_data.get("text", ""),
            transcript["data"].get("text", "") if transcript else "",
            transcript["data"].get("original_text", "") if transcript else "",
            scenes["data"].get("chunks", []) if scenes else [],
            ann_data,
        ]
        search_text = "\n".join(search_values(searchable)).lower()
        asset_type = "video" if metadata_obj.get("media_type") == "video" else str(ann_data.get("asset_type") or "other")
        short_caption = str(ann_data.get("short_caption") or "")
        return asset_type, short_caption, search_text

    def rebuild_search_doc(self, asset_id: str, *, tz: tzinfo | None = None) -> None:
        asset = self.get_asset(asset_id)
        if asset is None or not asset["is_available"]:
            return
        ocr = self.active_artifact(asset_id, "ocr")
        annotation = self.active_artifact(asset_id, "annotation")
        transcript = self.active_artifact(asset_id, "transcript")
        scenes = self.active_artifact(asset_id, "video-scenes")
        if ocr is None and annotation is None:
            return
        asset_type, short_caption, search_text = self._build_search_doc_fields(
            asset, ocr, annotation, transcript, scenes, tz=tz
        )
        previous = self.conn.execute(
            "SELECT asset_type, short_caption, search_text FROM search_docs WHERE asset_id=?",
            (asset_id,),
        ).fetchone()
        changed = previous is not None and (
            previous["search_text"] != search_text or previous["short_caption"] != short_caption
        )
        with self.transaction() as conn:
            conn.execute(
                """
                INSERT INTO search_docs(asset_id, asset_type, short_caption, search_text, updated_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(asset_id) DO UPDATE SET
                    asset_type=excluded.asset_type,
                    short_caption=excluded.short_caption,
                    search_text=excluded.search_text,
                    updated_at=excluded.updated_at
                """,
                (asset_id, asset_type, short_caption, search_text, now_iso()),
            )
            conn.execute("DELETE FROM search_fts WHERE asset_id=?", (asset_id,))
            conn.execute(
                "INSERT INTO search_fts(asset_id, search_text) VALUES (?, ?)",
                (asset_id, search_text),
            )
            if changed:
                conn.execute(
                    "UPDATE embeddings SET is_active=0 WHERE asset_id=? AND namespace='doc-retrieval-v1'",
                    (asset_id,),
                )
                conn.execute(
                    "DELETE FROM processing_skips WHERE asset_id=? AND stage='doc-embedding'",
                    (asset_id,),
                )

    def rebuild_all_search_docs(self, *, tz: tzinfo | None = None) -> dict[str, int]:
        """Rebuild `search_docs` and `search_fts` for all indexed available assets.

        Preserves `assets.sha256` and visual embeddings; only writes rows whose
        derived `search_text`, `short_caption`, or `asset_type` changed.
        """
        assets = self.assets()
        existing_docs = {
            row["asset_id"]: (row["asset_type"], row["short_caption"], row["search_text"])
            for row in self.conn.execute("SELECT asset_id, asset_type, short_caption, search_text FROM search_docs")
        }
        visited = updated = unchanged = 0
        for start in range(0, len(assets), 500):
            chunk = assets[start:start + 500]
            chunk_ids = [row["id"] for row in chunk]
            ocr_map = self.active_artifacts_batch(chunk_ids, "ocr")
            ann_map = self.active_artifacts_batch(chunk_ids, "annotation")
            tr_map = self.active_artifacts_batch(chunk_ids, "transcript")
            sc_map = self.active_artifacts_batch(chunk_ids, "video-scenes")
            writes: list[tuple[str, str, str, str, bool]] = []
            for asset in chunk:
                asset_id = asset["id"]
                ocr = ocr_map.get(asset_id)
                annotation = ann_map.get(asset_id)
                if ocr is None and annotation is None:
                    continue
                visited += 1
                asset_type, short_caption, search_text = self._build_search_doc_fields(
                    asset, ocr, annotation, tr_map.get(asset_id), sc_map.get(asset_id), tz=tz
                )
                prev = existing_docs.get(asset_id)
                if prev == (asset_type, short_caption, search_text):
                    unchanged += 1
                    continue
                writes.append((asset_id, asset_type, short_caption, search_text, prev is not None))
            if writes:
                ts = now_iso()
                with self.transaction() as conn:
                    for asset_id, asset_type, short_caption, search_text, had_prev in writes:
                        conn.execute(
                            """
                            INSERT INTO search_docs(asset_id, asset_type, short_caption, search_text, updated_at)
                            VALUES (?, ?, ?, ?, ?)
                            ON CONFLICT(asset_id) DO UPDATE SET
                                asset_type=excluded.asset_type,
                                short_caption=excluded.short_caption,
                                search_text=excluded.search_text,
                                updated_at=excluded.updated_at
                            """,
                            (asset_id, asset_type, short_caption, search_text, ts),
                        )
                        if had_prev:
                            conn.execute(
                                "UPDATE embeddings SET is_active=0 WHERE asset_id=? AND namespace='doc-retrieval-v1'",
                                (asset_id,),
                            )
                            conn.execute(
                                "DELETE FROM processing_skips WHERE asset_id=? AND stage='doc-embedding'",
                                (asset_id,),
                            )
                        updated += 1
        if updated > 0:
            # Rebuild FTS5 in one O(N) pass rather than O(N^2) per-row unindexed deletes.
            with self.transaction() as conn:
                conn.execute("DELETE FROM search_fts")
                conn.execute(
                    "INSERT INTO search_fts(asset_id, search_text) SELECT asset_id, search_text FROM search_docs"
                )
        return {"visited": visited, "updated": updated, "unchanged": unchanged}

    def search_docs(self, *, include_unindexed: bool = False) -> list[sqlite3.Row]:
        return list(
            self.conn.execute(
                """
                SELECT a.id AS asset_id, COALESCE(d.asset_type, CASE WHEN json_extract(a.metadata_json, '$.media_type')='video' THEN 'video' ELSE 'other' END) AS asset_type,
                       COALESCE(d.short_caption, '') AS short_caption,
                       COALESCE(d.search_text, '') AS search_text, d.updated_at,
                       a.thumbnail_path, a.file_path, a.filename, a.captured_at, a.width, a.height
                FROM assets a LEFT JOIN search_docs d ON a.id=d.asset_id
                WHERE a.is_available=1 AND (? OR d.asset_id IS NOT NULL)
                """,
                (include_unindexed,),
            )
        )

    def cached_search_docs(
        self,
        *,
        include_unindexed: bool = False,
        version: tuple[int, int, int] | None = None,
    ) -> tuple[dict[str, sqlite3.Row], list[tuple[str, str, str]]]:
        current = version if version is not None else self.cache_version()
        cached = self._search_docs_cache.get(include_unindexed)
        if cached is not None and cached[0] == current:
            return cached[1], cached[2]
        rows = self.search_docs(include_unindexed=include_unindexed)
        documents_by_id = {row["asset_id"]: row for row in rows}
        docs_tuples = [(row["asset_id"], row["search_text"], row["asset_type"]) for row in rows]
        self._search_docs_cache[include_unindexed] = (current, documents_by_id, docs_tuples)
        return documents_by_id, docs_tuples

    def searchable_count(
        self,
        *,
        include_unindexed: bool = False,
        asset_type: str | None = None,
        version: tuple[int, int, int] | None = None,
    ) -> int:
        current = version if version is not None else self.cache_version()
        key = (include_unindexed, asset_type)
        cached = self._searchable_count_cache.get(key)
        if cached is not None and cached[0] == current:
            return cached[1]
        if not include_unindexed:
            if asset_type is None:
                sql = "SELECT COUNT(*) FROM assets a JOIN search_docs d ON a.id=d.asset_id WHERE a.is_available=1"
                count = int(self.conn.execute(sql).fetchone()[0])
            else:
                sql = "SELECT COUNT(*) FROM assets a JOIN search_docs d ON a.id=d.asset_id WHERE a.is_available=1 AND d.asset_type=?"
                count = int(self.conn.execute(sql, (asset_type,)).fetchone()[0])
        elif asset_type is None:
            count = int(self.conn.execute("SELECT COUNT(*) FROM assets a WHERE a.is_available=1").fetchone()[0])
        else:
            sql = """
                SELECT COUNT(*)
                FROM assets a LEFT JOIN search_docs d ON a.id=d.asset_id
                WHERE a.is_available=1
                  AND COALESCE(d.asset_type, CASE WHEN json_extract(a.metadata_json, '$.media_type')='video' THEN 'video' ELSE 'other' END) = ?
            """
            count = int(self.conn.execute(sql, (asset_type,)).fetchone()[0])
        self._searchable_count_cache[key] = (current, count)
        return count

    def search_docs_fts(self, fts_query: str, *, asset_type: str | None = None) -> list[sqlite3.Row]:
        return list(
            self.conn.execute(
                """
                SELECT a.id AS asset_id, d.asset_type,
                       d.short_caption, d.search_text, d.updated_at,
                       a.thumbnail_path, a.file_path, a.filename, a.captured_at, a.width, a.height
                FROM (SELECT DISTINCT asset_id FROM search_fts WHERE search_fts MATCH ?) f
                JOIN assets a ON a.id = f.asset_id
                JOIN search_docs d ON d.asset_id = f.asset_id
                WHERE a.is_available = 1 AND (? IS NULL OR d.asset_type = ?)
                """,
                (fts_query, asset_type, asset_type),
            )
        )

    def search_docs_by_ids(
        self,
        asset_ids: list[str],
        *,
        include_unindexed: bool = False,
        asset_type: str | None = None,
    ) -> list[sqlite3.Row]:
        if not asset_ids:
            return []
        rows: list[sqlite3.Row] = []
        unique_ids = list(dict.fromkeys(asset_ids))
        for start in range(0, len(unique_ids), 500):
            chunk = unique_ids[start:start + 500]
            placeholders = ",".join("?" for _ in chunk)
            sql = f"""
                SELECT a.id AS asset_id,
                       COALESCE(d.asset_type, CASE WHEN json_extract(a.metadata_json, '$.media_type')='video' THEN 'video' ELSE 'other' END) AS asset_type,
                       COALESCE(d.short_caption, '') AS short_caption,
                       COALESCE(d.search_text, '') AS search_text, d.updated_at,
                       a.thumbnail_path, a.file_path, a.filename, a.captured_at, a.width, a.height
                FROM assets a LEFT JOIN search_docs d ON a.id=d.asset_id
                WHERE a.id IN ({placeholders})
                  AND a.is_available=1
                  AND (? OR d.asset_id IS NOT NULL)
            """
            params: list[Any] = [*chunk, include_unindexed]
            if asset_type is not None:
                sql += " AND COALESCE(d.asset_type, CASE WHEN json_extract(a.metadata_json, '$.media_type')='video' THEN 'video' ELSE 'other' END) = ?"
                params.append(asset_type)
            rows.extend(self.conn.execute(sql, params))
        return rows

    def available_asset_ids(self, *, asset_type: str | None = None) -> set[str]:
        if asset_type is None:
            return {row[0] for row in self.conn.execute("SELECT id FROM assets WHERE is_available=1")}
        rows = self.conn.execute(
            """
            SELECT a.id
            FROM assets a LEFT JOIN search_docs d ON a.id=d.asset_id
            WHERE a.is_available=1
              AND COALESCE(d.asset_type, CASE WHEN json_extract(a.metadata_json, '$.media_type')='video' THEN 'video' ELSE 'other' END) = ?
            """,
            (asset_type,),
        )
        return {row[0] for row in rows}

    def upsert_embedding(
        self,
        *,
        asset_id: str,
        namespace: str,
        model: str,
        model_revision: str,
        prompt_version: str,
        vector: list[float],
        input_sha256: str | None = None,
    ) -> None:
        packed = array("f", vector).tobytes()
        with self.transaction() as conn:
            asset = self.get_asset(asset_id)
            if asset is None:
                raise ValueError("Embedding asset does not exist")
            input_sha256 = input_sha256 if input_sha256 is not None else asset["sha256"]
            active = int(asset["sha256"] == input_sha256 and asset["is_available"])
            if active:
                conn.execute("UPDATE embeddings SET is_active=0 WHERE asset_id=? AND namespace=?", (asset_id, namespace))
            conn.execute(
                """
                INSERT INTO embeddings(
                    asset_id, namespace, model, model_revision, prompt_version,
                    input_sha256, dimensions, vector, created_at, is_active
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(asset_id, namespace, model, model_revision, prompt_version, input_sha256)
                DO UPDATE SET dimensions=excluded.dimensions, vector=excluded.vector,
                              created_at=excluded.created_at, is_active=excluded.is_active
                """,
                (
                    asset_id, namespace, model, model_revision, prompt_version,
                    input_sha256, len(vector), packed, now_iso(), active,
                ),
            )

    def active_embeddings(self, namespace: str, *, decode_vectors: bool = True) -> list[dict[str, Any]]:
        rows = self.conn.execute(
            """
            SELECT e.*, a.filename, a.thumbnail_path
            FROM embeddings e JOIN assets a ON a.id=e.asset_id
            WHERE e.namespace=? AND e.is_active=1 AND e.input_sha256=a.sha256 AND a.is_available=1
            """,
            (namespace,),
        )
        result: list[dict[str, Any]] = []
        for row in rows:
            item = dict(row)
            if decode_vectors:
                values = array("f")
                values.frombytes(item.pop("vector"))
                item["vector"] = list(values)
            result.append(item)
        return result

    def compatible_embedding_blobs(
        self,
        *,
        model: str,
        model_revision: str,
        dimensions: int,
        image_namespace: str,
        image_prompt: str,
        video_namespace: str,
        video_prompt: str,
        doc_namespace: str | None = None,
        doc_prompt: str | None = None,
    ) -> list[tuple[str, str, bytes, str]]:
        ns_clauses = [
            "(e.namespace=? AND e.prompt_version=?)",
            "(e.namespace=? AND e.prompt_version=?)",
        ]
        params: list[Any] = [
            model,
            model_revision,
            dimensions,
            image_namespace,
            image_prompt,
            video_namespace,
            video_prompt,
        ]
        if doc_namespace is not None and doc_prompt is not None:
            ns_clauses.append("(e.namespace=? AND e.prompt_version=?)")
            params.extend([doc_namespace, doc_prompt])
        rows = self.conn.execute(
            f"""
            SELECT e.asset_id, e.namespace, e.vector,
                   COALESCE(d.asset_type, CASE WHEN json_extract(a.metadata_json, '$.media_type')='video' THEN 'video' ELSE 'other' END) AS asset_type
            FROM embeddings e
            JOIN assets a ON a.id=e.asset_id
            LEFT JOIN search_docs d ON d.asset_id=a.id
            WHERE e.is_active=1
              AND e.input_sha256=a.sha256
              AND a.is_available=1
              AND e.model=?
              AND e.model_revision=?
              AND e.dimensions=?
              AND ({' OR '.join(ns_clauses)})
            """,
            params,
        )
        return [(row[0], row[1], row[2], row[3]) for row in rows]

    def record_error(self, asset_id: str | None, stage: str, error: str) -> None:
        with self.transaction() as conn:
            conn.execute(
                "INSERT INTO processing_errors(asset_id, stage, error, created_at) VALUES (?, ?, ?, ?)",
                (asset_id, stage, error[:8000], now_iso()),
            )

    def error_count(self, asset_id: str, stage: str) -> int:
        return int(
            self.conn.execute(
                "SELECT COUNT(*) FROM processing_errors WHERE asset_id=? AND stage=?",
                (asset_id, stage),
            ).fetchone()[0]
        )

    def mark_processing_skip(self, asset_id: str, stage: str, reason: str) -> None:
        with self.transaction() as conn:
            conn.execute(
                """
                INSERT INTO processing_skips(asset_id, stage, reason, created_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(asset_id, stage) DO UPDATE SET
                    reason=excluded.reason, created_at=excluded.created_at
                """,
                (asset_id, stage, reason[:8000], now_iso()),
            )

    def is_processing_skipped(self, asset_id: str, stage: str) -> bool:
        return self.conn.execute(
            "SELECT 1 FROM processing_skips WHERE asset_id=? AND stage=?",
            (asset_id, stage),
        ).fetchone() is not None

    def release_processing_skips(self, stage: str, before: str) -> int:
        with self.transaction() as conn:
            cursor = conn.execute(
                "DELETE FROM processing_skips WHERE stage=? AND created_at<=?",
                (stage, before),
            )
        return max(0, cursor.rowcount)

    def embedding_pending(self, *, namespace: str, model: str, revision: str,
                          prompt: str, dimensions: int, limit: int | None = None,
                          count: bool = False, media_type: str = "image"):
        columns = "COUNT(*)" if count else "a.*"
        sql = f"""SELECT {columns} FROM assets a WHERE a.is_available=1
            AND NOT EXISTS (
                SELECT 1 FROM embeddings e WHERE e.asset_id=a.id AND e.namespace=?
                AND e.model=? AND e.model_revision=? AND e.prompt_version=? AND e.dimensions=?
                AND e.input_sha256=a.sha256 AND e.is_active=1)
            AND NOT EXISTS (SELECT 1 FROM processing_skips s WHERE s.asset_id=a.id AND s.stage='embedding')
        """
        sql += " AND COALESCE(json_extract(a.metadata_json, '$.media_type'), 'image')=?"
        args: list[Any] = [namespace, model, revision, prompt, dimensions, media_type]
        if media_type == "video":
            sql += (
                " AND EXISTS (SELECT 1 FROM artifacts r WHERE r.asset_id=a.id"
                " AND r.kind='annotation' AND r.is_active=1 AND r.input_sha256=a.sha256"
                " AND r.producer != 'apple-vision-native')"
            )
        if not count:
            sql += " ORDER BY a.captured_at DESC, a.imported_at DESC"
            if limit is not None:
                sql += " LIMIT ?"
                args.append(limit)
        cursor = self.conn.execute(sql, args)
        return int(cursor.fetchone()[0]) if count else list(cursor)

    def doc_embedding_pending(
        self,
        *,
        namespace: str,
        model: str,
        revision: str,
        prompt: str,
        dimensions: int,
        limit: int | None = None,
        count: bool = False,
    ):
        columns = "COUNT(*)" if count else "a.*"
        sql = f"""SELECT {columns} FROM assets a
            JOIN search_docs d ON d.asset_id=a.id
            WHERE a.is_available=1
              AND EXISTS (
                  SELECT 1 FROM artifacts r
                  WHERE r.asset_id=a.id AND r.is_active=1 AND r.input_sha256=a.sha256
                    AND (
                        r.kind='annotation'
                        OR (r.kind IN ('ocr', 'transcript') AND trim(COALESCE(json_extract(r.data_json, '$.text'), '')) != '')
                    )
              )
              AND NOT EXISTS (
                  SELECT 1 FROM embeddings e WHERE e.asset_id=a.id AND e.namespace=?
                  AND e.model=? AND e.model_revision=? AND e.prompt_version=? AND e.dimensions=?
                  AND e.input_sha256=a.sha256 AND e.is_active=1
              )
              AND NOT EXISTS (SELECT 1 FROM processing_skips s WHERE s.asset_id=a.id AND s.stage='doc-embedding')
        """
        args: list[Any] = [namespace, model, revision, prompt, dimensions]
        if not count:
            sql += " ORDER BY a.captured_at DESC, a.imported_at DESC"
            if limit is not None:
                sql += " LIMIT ?"
                args.append(limit)
        cursor = self.conn.execute(sql, args)
        return int(cursor.fetchone()[0]) if count else list(cursor)

    def stats(self) -> dict[str, int]:
        names = ("assets", "artifacts", "search_docs", "embeddings", "processing_errors")
        counts = {
            name: int(self.conn.execute(f"SELECT COUNT(*) FROM {name}").fetchone()[0])
            for name in names
        }
        counts["assets"] = self.conn.execute("SELECT COUNT(*) FROM assets WHERE is_available=1").fetchone()[0]
        counts["search_docs"] = self.conn.execute("SELECT COUNT(*) FROM search_docs d JOIN assets a ON a.id=d.asset_id WHERE a.is_available=1").fetchone()[0]
        return counts

    def pipeline_counts(self, source_prefix: str = "apple-photos-") -> dict[str, int]:
        pattern = source_prefix + "%"
        assets = int(
            self.conn.execute(
                "SELECT COUNT(*) FROM assets WHERE source_kind LIKE ? AND is_available=1", (pattern,)
            ).fetchone()[0]
        )
        ocr = int(
            self.conn.execute(
                """
                SELECT COUNT(DISTINCT a.id)
                FROM assets a JOIN artifacts r ON r.asset_id=a.id
                WHERE a.source_kind LIKE ? AND a.is_available=1 AND r.kind='ocr' AND r.is_active=1 AND r.input_sha256=a.sha256
                """,
                (pattern,),
            ).fetchone()[0]
        )
        annotated = int(
            self.conn.execute(
                """
                SELECT COUNT(DISTINCT a.id)
                FROM assets a JOIN artifacts r ON r.asset_id=a.id
                WHERE a.source_kind LIKE ? AND a.is_available=1 AND r.kind='annotation' AND r.is_active=1 AND r.input_sha256=a.sha256
                """,
                (pattern,),
            ).fetchone()[0]
        )
        skipped = int(
            self.conn.execute(
                """
                SELECT COUNT(DISTINCT a.id)
                FROM assets a JOIN processing_skips s ON s.asset_id=a.id
                WHERE a.source_kind LIKE ? AND a.is_available=1 AND s.stage='index'
                """,
                (pattern,),
            ).fetchone()[0]
        )
        videos_annotated = int(self.conn.execute(
            """SELECT COUNT(DISTINCT a.id) FROM assets a JOIN artifacts r ON r.asset_id=a.id
               WHERE a.source_kind LIKE ? AND a.is_available=1
                 AND json_extract(a.metadata_json, '$.media_type')='video'
                 AND r.kind='annotation' AND r.is_active=1 AND r.input_sha256=a.sha256""",
            (pattern,),
        ).fetchone()[0])
        return {"assets": assets, "ocr": ocr, "annotated": annotated, "skipped": skipped,
                "videos_annotated": videos_annotated}

    def get_sync_state(self, key: str) -> str | None:
        row = self.conn.execute("SELECT value FROM sync_state WHERE key=?", (key,)).fetchone()
        return str(row["value"]) if row is not None else None

    def set_sync_state(self, key: str, value: str) -> None:
        with self.transaction() as conn:
            conn.execute(
                """
                INSERT INTO sync_state(key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value=excluded.value
                """,
                (key, value),
            )

    def update_cloud_identifiers(self, mappings: dict[str, str]) -> int:
        if not mappings:
            return 0
        updated = 0
        items = [(cloud_id, local_id) for local_id, cloud_id in mappings.items() if local_id and cloud_id]
        with self.transaction() as conn:
            for start in range(0, len(items), 500):
                chunk = items[start:start + 500]
                cursor = conn.executemany(
                    """
                    UPDATE assets SET cloud_identifier=?
                    WHERE source_identifier=? AND source_kind IN ('apple-photos','apple-photos-full','apple-photos-benchmark')
                      AND is_available=1 AND cloud_identifier != ?
                    """,
                    [(cloud_id, local_id, cloud_id) for cloud_id, local_id in chunk],
                )
                if cursor.rowcount > 0:
                    updated += cursor.rowcount
        return updated

    def update_local_identifiers_by_cloud_id(self, mappings: dict[str, str]) -> int:
        if not mappings:
            return 0
        updated = 0
        items = [(local_id, cloud_id) for cloud_id, local_id in mappings.items() if cloud_id and local_id]
        with self.transaction() as conn:
            for start in range(0, len(items), 500):
                chunk = items[start:start + 500]
                cursor = conn.executemany(
                    """
                    UPDATE assets SET source_identifier=?
                    WHERE cloud_identifier=? AND source_kind IN ('apple-photos','apple-photos-full','apple-photos-benchmark')
                      AND is_available=1 AND source_identifier != ?
                    """,
                    [(local_id, cloud_id, local_id) for local_id, cloud_id in chunk],
                )
                if cursor.rowcount > 0:
                    updated += cursor.rowcount
        return updated

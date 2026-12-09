"""Append-only iCloud Drive sync store for cross-Mac Photo Search libraries.

The primary Mac (writer) publishes immutable, SHA-256-verified gzipped NDJSON snapshots
and incremental deltas into an iCloud Drive folder (`PhotoSearchSync/`),
stripping all machine-local paths (`file_path`, `thumbnail_path`) and local
Photos identifiers (`PHAsset.localIdentifier`) in favor of `PHCloudIdentifier`.

Secondary Macs (readers) stream snapshots/deltas safely only after verifying
that every required file is locally downloaded and matches its SHA-256, never
exposing a live SQLite WAL file to cloud file-sync races.
"""

from __future__ import annotations

import base64
from contextlib import contextmanager
import ctypes
import errno
import fcntl
import gzip
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Iterator

import numpy as np

from .config import DEFAULT_SYNC_DIR
from .db import Database
from .native import NativeHelperError, map_cloud_identifiers, resolve_cloud_identifiers

SYNC_FORMAT = "photo-search-sync-v1"
PHOTO_SOURCE_KINDS = ("apple-photos", "apple-photos-full", "apple-photos-benchmark")
DEFAULT_COMPACT_DELTA_LIMIT = 50
STRIPPED_METADATA_KEYS = frozenset({"preview_mtime_ns", "preview_size", "original_path"})
_IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES = 3
_IOPOL_SCOPE_PROCESS = 0
_IOPOL_MATERIALIZE_DATALESS_FILES_ON = 2


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def resolve_sync_dir(sync_dir: Path | None = None) -> Path:
    if sync_dir is not None:
        return Path(sync_dir).expanduser()
    env_dir = os.environ.get("PHOTO_SEARCH_SYNC_DIR", "").strip()
    if env_dir:
        return Path(env_dir).expanduser()
    return DEFAULT_SYNC_DIR


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _icloud_placeholder(path: Path) -> Path:
    return path.parent / f".{path.name}.icloud"


def _enable_dataless_materialization() -> bool:
    """Allow this process to materialize APFS FileProvider dataless iCloud files on macOS.

    macOS launchd defaults LaunchAgents to IOPOL_MATERIALIZE_DATALESS_FILES_OFF,
    which causes read(2) on undownloaded iCloud Drive files to fail with EDEADLK
    (Errno 11). Enabling materialization lets FileProvider fault chunks in cleanly.
    """
    if sys.platform != "darwin":
        return False
    try:
        libsystem = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        setiopolicy = libsystem.setiopolicy_np
        setiopolicy.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
        setiopolicy.restype = ctypes.c_int
        return (
            setiopolicy(
                _IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES,
                _IOPOL_SCOPE_PROCESS,
                _IOPOL_MATERIALIZE_DATALESS_FILES_ON,
            )
            == 0
        )
    except (OSError, AttributeError):
        return False


def _is_edeadlk(exc: BaseException) -> bool:
    return isinstance(exc, OSError) and exc.errno == errno.EDEADLK


def _request_icloud_download(path: Path) -> None:
    """Best-effort nudge to macOS FileProvider / CloudDocs to download a dataless file."""
    if sys.platform != "darwin":
        return
    try:
        subprocess.run(
            ["brctl", "download", str(path)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        pass


def _atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        mode="w",
        encoding="utf-8",
        dir=path.parent,
        prefix=f".{path.name}.",
        suffix=".tmp",
        delete=False,
    ) as handle:
        tmp_path = Path(handle.name)
        handle.write(text)
    os.replace(tmp_path, path)


def _atomic_write_ndjson_gz(path: Path, lines: list[dict[str, Any]]) -> tuple[int, str]:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        mode="wb",
        dir=path.parent,
        prefix=f".{path.name}.",
        suffix=".tmp",
        delete=False,
    ) as handle:
        tmp_path = Path(handle.name)
    try:
        with gzip.open(tmp_path, "wt", encoding="utf-8", compresslevel=6) as gz:
            for item in lines:
                gz.write(json.dumps(item, ensure_ascii=False, separators=(",", ":")) + "\n")
        os.replace(tmp_path, path)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise
    return path.stat().st_size, _sha256_file(path)


def pack_vector_fp16(blob: bytes) -> str:
    arr = np.frombuffer(blob, dtype="<f4")
    if arr.size == 0 or not np.all(np.isfinite(arr)):
        raise ValueError("Cannot pack empty or non-finite embedding vector")
    return base64.b64encode(arr.astype("<f2").tobytes()).decode("ascii")


def unpack_vector_fp16(b64: str, dimensions: int) -> bytes:
    if dimensions <= 0:
        raise ValueError(f"Invalid embedding dimensions: {dimensions}")
    raw = base64.b64decode(b64.encode("ascii"))
    arr = np.frombuffer(raw, dtype="<f2")
    if arr.size != dimensions:
        raise ValueError(f"Expected {dimensions} float16 values, got {arr.size}")
    vec = arr.astype("<f4")
    if not np.all(np.isfinite(vec)):
        raise ValueError("Unpacked embedding contains non-finite values")
    norm = float(np.linalg.norm(vec))
    if norm == 0.0:
        raise ValueError("Unpacked embedding has zero norm")
    return (vec / norm).astype("<f4").tobytes()


def backfill_cloud_identifiers(
    db: Database,
    *,
    mapper: Callable[[list[str]], dict[str, str]] | None = None,
) -> dict[str, int]:
    """Populate missing `assets.cloud_identifier` values via PhotoKit batch lookup."""
    placeholders = ",".join("?" for _ in PHOTO_SOURCE_KINDS)
    rows = db.conn.execute(
        f"""
        SELECT DISTINCT source_identifier
        FROM assets
        WHERE source_kind IN ({placeholders})
          AND is_available=1
          AND source_identifier != ''
          AND cloud_identifier = ''
        """,
        PHOTO_SOURCE_KINDS,
    ).fetchall()
    local_ids = [str(row["source_identifier"]) for row in rows]
    if not local_ids:
        return {"requested": 0, "mapped": 0, "updated": 0}
    resolver = mapper or map_cloud_identifiers
    mappings = resolver(local_ids)
    updated = db.update_cloud_identifiers(mappings)
    return {"requested": len(local_ids), "mapped": len(mappings), "updated": updated}


def _sanitize_metadata(raw_json: str) -> dict[str, Any]:
    try:
        parsed = json.loads(raw_json)
    except (TypeError, ValueError):
        return {}
    if not isinstance(parsed, dict):
        return {}
    return {k: v for k, v in parsed.items() if k not in STRIPPED_METADATA_KEYS}


def _build_asset_bundles(db: Database) -> dict[str, tuple[dict[str, Any], str]]:
    placeholders = ",".join("?" for _ in PHOTO_SOURCE_KINDS)
    assets = db.conn.execute(
        f"""
        SELECT id, source_kind, cloud_identifier, sha256, filename,
               captured_at, width, height, metadata_json, imported_at
        FROM assets
        WHERE source_kind IN ({placeholders}) AND is_available=1
        ORDER BY id
        """,
        PHOTO_SOURCE_KINDS,
    ).fetchall()

    artifacts_by_asset: dict[str, list[dict[str, Any]]] = {}
    for row in db.conn.execute(
        f"""
        SELECT r.asset_id, r.kind, r.producer, r.model, r.prompt_version,
               r.schema_version, r.preprocess_version, r.input_sha256,
               r.data_json, r.raw_text, r.created_at
        FROM artifacts r
        JOIN assets a ON a.id = r.asset_id
        WHERE a.source_kind IN ({placeholders})
          AND a.is_available = 1
          AND r.is_active = 1
          AND r.input_sha256 = a.sha256
        ORDER BY r.asset_id, r.kind, r.id
        """,
        PHOTO_SOURCE_KINDS,
    ):
        artifacts_by_asset.setdefault(str(row["asset_id"]), []).append(
            {
                "kind": row["kind"],
                "producer": row["producer"],
                "model": row["model"],
                "prompt_version": row["prompt_version"],
                "schema_version": row["schema_version"],
                "preprocess_version": row["preprocess_version"],
                "input_sha256": row["input_sha256"],
                "data": json.loads(row["data_json"]),
                "raw_text": row["raw_text"],
                "created_at": row["created_at"],
            }
        )

    docs_by_asset: dict[str, dict[str, Any]] = {}
    for row in db.conn.execute(
        f"""
        SELECT d.asset_id, d.asset_type, d.short_caption, d.search_text, d.updated_at
        FROM search_docs d
        JOIN assets a ON a.id = d.asset_id
        WHERE a.source_kind IN ({placeholders}) AND a.is_available = 1
        """,
        PHOTO_SOURCE_KINDS,
    ):
        docs_by_asset[str(row["asset_id"])] = {
            "asset_type": row["asset_type"],
            "short_caption": row["short_caption"],
            "search_text": row["search_text"],
            "updated_at": row["updated_at"],
        }

    embeddings_by_asset: dict[str, list[dict[str, Any]]] = {}
    for row in db.conn.execute(
        f"""
        SELECT e.asset_id, e.namespace, e.model, e.model_revision, e.prompt_version,
               e.input_sha256, e.dimensions, e.vector, e.created_at
        FROM embeddings e
        JOIN assets a ON a.id = e.asset_id
        WHERE a.source_kind IN ({placeholders})
          AND a.is_available = 1
          AND e.is_active = 1
          AND e.input_sha256 = a.sha256
        ORDER BY e.asset_id, e.namespace
        """,
        PHOTO_SOURCE_KINDS,
    ):
        embeddings_by_asset.setdefault(str(row["asset_id"]), []).append(
            {
                "namespace": row["namespace"],
                "model": row["model"],
                "model_revision": row["model_revision"],
                "prompt_version": row["prompt_version"],
                "input_sha256": row["input_sha256"],
                "dimensions": int(row["dimensions"]),
                "vector_fp16_b64": pack_vector_fp16(bytes(row["vector"])),
                "created_at": row["created_at"],
            }
        )

    bundles: dict[str, tuple[dict[str, Any], str]] = {}
    for row in assets:
        asset_id = str(row["id"])
        bundle = {
            "type": "asset",
            "asset": {
                "id": asset_id,
                "source_kind": row["source_kind"],
                "cloud_identifier": row["cloud_identifier"] or "",
                "sha256": row["sha256"],
                "filename": row["filename"],
                "captured_at": row["captured_at"],
                "width": row["width"],
                "height": row["height"],
                "metadata": _sanitize_metadata(row["metadata_json"]),
                "imported_at": row["imported_at"],
            },
            "artifacts": artifacts_by_asset.get(asset_id, []),
            "search_doc": docs_by_asset.get(asset_id),
            "embeddings": embeddings_by_asset.get(asset_id, []),
        }
        digest = hashlib.sha256(
            json.dumps(bundle, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
        ).hexdigest()
        bundles[asset_id] = (bundle, digest)
    return bundles


def _read_manifest(sync_dir: Path) -> dict[str, Any] | None:
    manifest_path = sync_dir / "manifest.json"
    if not manifest_path.is_file():
        return None
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    if manifest.get("format") != SYNC_FORMAT:
        raise RuntimeError(f"Unsupported sync manifest format: {manifest.get('format')}")
    return manifest


def _prune_old_chunks(sync_dir: Path, keep_snapshot_paths: set[str]) -> int:
    removed = 0
    snapshots_dir = sync_dir / "snapshots"
    if snapshots_dir.is_dir():
        for file in snapshots_dir.glob("*.jsonl.gz"):
            rel = f"snapshots/{file.name}"
            if rel not in keep_snapshot_paths:
                file.unlink(missing_ok=True)
                removed += 1
    deltas_dir = sync_dir / "deltas"
    if deltas_dir.is_dir():
        for file in deltas_dir.glob("*.jsonl.gz"):
            file.unlink(missing_ok=True)
            removed += 1
    return removed


def sync_push(
    db: Database,
    *,
    sync_dir: Path | None = None,
    full_snapshot: bool = False,
    backfill_cloud_ids: bool = False,
    compact_delta_limit: int = DEFAULT_COMPACT_DELTA_LIMIT,
    mapper: Callable[[list[str]], dict[str, str]] | None = None,
    force_writer: bool = False,
) -> dict[str, Any]:
    """Publish a sanitized snapshot or delta chunk to the iCloud Drive sync folder."""
    if db.get_sync_state("sync_role") == "reader" and not force_writer:
        raise RuntimeError(
            "This database is configured as a sync reader; refusing to push over writer state."
        )

    backfill_stats = backfill_cloud_identifiers(db, mapper=mapper) if backfill_cloud_ids else None
    target_dir = resolve_sync_dir(sync_dir)
    target_dir.mkdir(parents=True, exist_ok=True)

    existing_manifest = _read_manifest(target_dir)
    writer_id = (
        db.get_sync_state("writer_id")
        or (str(existing_manifest["writer_id"]) if existing_manifest else None)
        or str(uuid.uuid4())
    )
    bundles = _build_asset_bundles(db)
    published = {
        str(row["asset_id"]): str(row["content_hash"])
        for row in db.conn.execute("SELECT asset_id, content_hash FROM sync_published")
    }

    existing_deltas = list(existing_manifest.get("deltas") or []) if existing_manifest else []
    published_seq = int(db.get_sync_state("published_seq") or 0)
    manifest_seq = int(existing_manifest["latest_seq"]) if existing_manifest else 0
    published_out_of_sync = existing_manifest is not None and published_seq != manifest_seq
    upserts = [aid for aid, (_, digest) in bundles.items() if published.get(aid) != digest]
    tombstones = sorted(set(published) - set(bundles)) if existing_manifest is not None else []
    need_snapshot = (
        existing_manifest is None
        or full_snapshot
        or published_out_of_sync
        or len(existing_deltas) >= compact_delta_limit
    )

    if not need_snapshot and not upserts and not tombstones:
        return {
            "status": "up_to_date",
            "sync_dir": str(target_dir),
            "writer_id": writer_id,
            "seq": int(existing_manifest["latest_seq"]),
            "assets": len(bundles),
            "backfill": backfill_stats,
        }

    now = _now_iso()
    prev_seq = int(existing_manifest["latest_seq"]) if existing_manifest else 0
    next_seq = prev_seq + 1

    keep_snapshots: set[str] | None = None
    if need_snapshot:
        rel_path = f"snapshots/snapshot-{next_seq:06d}.jsonl.gz"
        chunk_path = target_dir / rel_path
        lines: list[dict[str, Any]] = [
            {
                "type": "header",
                "format": SYNC_FORMAT,
                "kind": "snapshot",
                "writer_id": writer_id,
                "seq": next_seq,
                "created_at": now,
            }
        ]
        for aid in sorted(bundles):
            lines.append(bundles[aid][0])
        size_bytes, digest = _atomic_write_ndjson_gz(chunk_path, lines)
        chunk_entry = {
            "seq": next_seq,
            "path": rel_path,
            "sha256": digest,
            "bytes": size_bytes,
            "assets": len(bundles),
            "created_at": now,
        }
        keep_snapshots = {rel_path}
        if existing_manifest and existing_manifest.get("snapshot"):
            keep_snapshots.add(str(existing_manifest["snapshot"]["path"]))
        new_manifest = {
            "format": SYNC_FORMAT,
            "writer_id": writer_id,
            "latest_seq": next_seq,
            "updated_at": now,
            "snapshot": chunk_entry,
            "deltas": [],
        }
        kind = "snapshot"
    else:
        rel_path = f"deltas/delta-{next_seq:06d}.jsonl.gz"
        chunk_path = target_dir / rel_path
        lines = [
            {
                "type": "header",
                "format": SYNC_FORMAT,
                "kind": "delta",
                "writer_id": writer_id,
                "seq": next_seq,
                "created_at": now,
            }
        ]
        for aid in sorted(upserts):
            lines.append(bundles[aid][0])
        for aid in tombstones:
            lines.append({"type": "tombstone", "asset_id": aid})
        size_bytes, digest = _atomic_write_ndjson_gz(chunk_path, lines)
        chunk_entry = {
            "seq": next_seq,
            "path": rel_path,
            "sha256": digest,
            "bytes": size_bytes,
            "upserts": len(upserts),
            "tombstones": len(tombstones),
            "created_at": now,
        }
        new_manifest = {
            "format": SYNC_FORMAT,
            "writer_id": writer_id,
            "latest_seq": next_seq,
            "updated_at": now,
            "snapshot": existing_manifest["snapshot"],
            "deltas": [*existing_deltas, chunk_entry],
        }
        kind = "delta"

    _atomic_write_text(
        target_dir / "manifest.json",
        json.dumps(new_manifest, ensure_ascii=False, indent=2) + "\n",
    )

    with db.transaction() as conn:
        if need_snapshot:
            conn.execute("DELETE FROM sync_published")
            conn.executemany(
                "INSERT INTO sync_published(asset_id, content_hash, seq) VALUES (?, ?, ?)",
                [(aid, digest, next_seq) for aid, (_, digest) in bundles.items()],
            )
        else:
            if upserts:
                conn.executemany(
                    """
                    INSERT INTO sync_published(asset_id, content_hash, seq) VALUES (?, ?, ?)
                    ON CONFLICT(asset_id) DO UPDATE SET content_hash=excluded.content_hash, seq=excluded.seq
                    """,
                    [(aid, bundles[aid][1], next_seq) for aid in upserts],
                )
            if tombstones:
                conn.executemany(
                    "DELETE FROM sync_published WHERE asset_id=?",
                    [(aid,) for aid in tombstones],
                )
        for key, value in (
            ("sync_role", "writer"),
            ("writer_id", writer_id),
            ("published_seq", str(next_seq)),
            ("last_pushed_at", now),
        ):
            conn.execute(
                """
                INSERT INTO sync_state(key, value) VALUES (?, ?)
                ON CONFLICT(key) DO UPDATE SET value=excluded.value
                """,
                (key, value),
            )

    # Prune obsolete snapshots and compacted deltas only after manifest.json
    # and local sync_published state point to the new snapshot.
    pruned = _prune_old_chunks(target_dir, keep_snapshots) if keep_snapshots is not None else 0

    return {
        "status": f"pushed_{kind}",
        "sync_dir": str(target_dir),
        "writer_id": writer_id,
        "seq": next_seq,
        "chunk_path": rel_path,
        "bytes": size_bytes,
        "sha256": digest,
        "assets": len(bundles),
        "upserts": len(bundles) if need_snapshot else len(upserts),
        "tombstones": 0 if need_snapshot else len(tombstones),
        "pruned_chunks": pruned,
        "backfill": backfill_stats,
    }


def _apply_asset_record(conn, record: dict[str, Any]) -> str:
    asset = record["asset"]
    asset_id = str(asset["id"])
    cloud_id = str(asset.get("cloud_identifier") or "")
    metadata_json = json.dumps(asset.get("metadata") or {}, ensure_ascii=False)

    conn.execute(
        """
        INSERT INTO assets(
            id, source_kind, source_identifier, file_path, thumbnail_path,
            sha256, filename, captured_at, width, height, metadata_json, imported_at,
            is_available, cloud_identifier
        ) VALUES (?, ?, '', '', '', ?, ?, ?, ?, ?, ?, ?, 1, ?)
        ON CONFLICT(id) DO UPDATE SET
            source_kind=excluded.source_kind,
            source_identifier=CASE
                WHEN assets.cloud_identifier = excluded.cloud_identifier AND excluded.cloud_identifier != ''
                THEN assets.source_identifier
                ELSE ''
            END,
            file_path='',
            thumbnail_path='',
            sha256=excluded.sha256,
            filename=excluded.filename,
            captured_at=excluded.captured_at,
            width=excluded.width,
            height=excluded.height,
            metadata_json=excluded.metadata_json,
            imported_at=excluded.imported_at,
            is_available=1,
            cloud_identifier=excluded.cloud_identifier
        """,
        (
            asset_id,
            asset["source_kind"],
            asset["sha256"],
            asset["filename"],
            asset.get("captured_at"),
            asset.get("width"),
            asset.get("height"),
            metadata_json,
            asset["imported_at"],
            cloud_id,
        ),
    )

    conn.execute("DELETE FROM artifacts WHERE asset_id=?", (asset_id,))
    for art in record.get("artifacts") or []:
        conn.execute(
            """
            INSERT INTO artifacts(
                asset_id, kind, producer, model, prompt_version, schema_version,
                preprocess_version, input_sha256, data_json, raw_text, created_at, is_active
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
            """,
            (
                asset_id,
                art["kind"],
                art["producer"],
                art.get("model", ""),
                art.get("prompt_version", ""),
                art.get("schema_version", ""),
                art.get("preprocess_version", ""),
                art["input_sha256"],
                json.dumps(art["data"], ensure_ascii=False),
                art.get("raw_text", ""),
                art["created_at"],
            ),
        )

    conn.execute("DELETE FROM search_docs WHERE asset_id=?", (asset_id,))
    doc = record.get("search_doc")
    if doc is not None:
        conn.execute(
            """
            INSERT INTO search_docs(asset_id, asset_type, short_caption, search_text, updated_at)
            VALUES (?, ?, ?, ?, ?)
            """,
            (
                asset_id,
                doc["asset_type"],
                doc.get("short_caption", ""),
                doc["search_text"],
                doc["updated_at"],
            ),
        )

    conn.execute("DELETE FROM embeddings WHERE asset_id=?", (asset_id,))
    for emb in record.get("embeddings") or []:
        dims = int(emb["dimensions"])
        vector_bytes = unpack_vector_fp16(emb["vector_fp16_b64"], dims)
        conn.execute(
            """
            INSERT INTO embeddings(
                asset_id, namespace, model, model_revision, prompt_version,
                input_sha256, dimensions, vector, created_at, is_active
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
            """,
            (
                asset_id,
                emb["namespace"],
                emb["model"],
                emb.get("model_revision", ""),
                emb.get("prompt_version", ""),
                emb["input_sha256"],
                dims,
                vector_bytes,
                emb["created_at"],
            ),
        )
    return asset_id


@contextmanager
def _sync_pull_lock(db_path: Path) -> Iterator[bool]:
    """Acquire a non-blocking exclusive pull lock for one reader SQLite path."""
    if str(db_path) == ":memory:":
        yield True
        return
    lock_path = db_path.with_name(f"{db_path.name}.sync-pull.lock")
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    handle = lock_path.open("a+", encoding="utf-8")
    try:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield False
            return
        try:
            yield True
        finally:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
    finally:
        handle.close()


def _resolve_reader_local_identifiers(
    db: Database,
    *,
    resolver: Callable[[list[str]], dict[str, str]] | None = None,
) -> dict[str, int | str]:
    placeholders = ",".join("?" for _ in PHOTO_SOURCE_KINDS)
    rows = db.conn.execute(
        f"""
        SELECT DISTINCT cloud_identifier
        FROM assets
        WHERE source_kind IN ({placeholders})
          AND is_available=1
          AND cloud_identifier != ''
          AND source_identifier = ''
        """,
        PHOTO_SOURCE_KINDS,
    ).fetchall()
    cloud_ids = [str(row["cloud_identifier"]) for row in rows]
    if not cloud_ids:
        return {"requested": 0, "resolved": 0, "updated": 0}
    mapper = resolver or resolve_cloud_identifiers
    try:
        mappings = mapper(cloud_ids)
    except NativeHelperError as error:
        return {
            "requested": len(cloud_ids),
            "resolved": 0,
            "updated": 0,
            "error": str(error),
        }
    updated = db.update_local_identifiers_by_cloud_id(mappings)
    return {"requested": len(cloud_ids), "resolved": len(mappings), "updated": updated}


def sync_pull(
    db: Database,
    *,
    sync_dir: Path | None = None,
    resolve_photos: bool = True,
    resolver: Callable[[list[str]], dict[str, str]] | None = None,
    force_reader: bool = False,
) -> dict[str, Any]:
    """Verify and stream synced iCloud Drive snapshot/delta chunks into a reader DB."""
    if db.get_sync_state("sync_role") == "writer" and not force_reader:
        raise RuntimeError(
            "Refusing to pull synced chunks into the writer database; use a secondary database."
        )

    target_dir = resolve_sync_dir(sync_dir)
    with _sync_pull_lock(db.path) as acquired:
        if not acquired:
            return {"status": "already_running", "sync_dir": str(target_dir)}
        if db.get_sync_state("sync_role") == "writer" and not force_reader:
            raise RuntimeError(
                "Refusing to pull synced chunks into the writer database; use a secondary database."
            )
        return _sync_pull_locked(
            db,
            target_dir=target_dir,
            resolve_photos=resolve_photos,
            resolver=resolver,
        )


def _sync_pull_locked(
    db: Database,
    *,
    target_dir: Path,
    resolve_photos: bool,
    resolver: Callable[[list[str]], dict[str, str]] | None,
) -> dict[str, Any]:
    _enable_dataless_materialization()
    manifest_path = target_dir / "manifest.json"
    try:
        if not manifest_path.is_file():
            if _icloud_placeholder(manifest_path).is_file():
                return {
                    "status": "waiting_for_icloud_download",
                    "missing_or_incomplete": ["manifest.json"],
                    "sync_dir": str(target_dir),
                }
            return {"status": "not_initialized", "sync_dir": str(target_dir)}

        manifest = _read_manifest(target_dir)
    except OSError as exc:
        if _is_edeadlk(exc):
            _request_icloud_download(manifest_path)
            return {
                "status": "waiting_for_icloud_download",
                "missing_or_incomplete": ["manifest.json"],
                "sync_dir": str(target_dir),
            }
        raise
    assert manifest is not None
    writer_id = str(manifest["writer_id"])
    latest_seq = int(manifest["latest_seq"])
    snapshot_entry = manifest["snapshot"]
    snapshot_seq = int(snapshot_entry["seq"])
    delta_entries = sorted(manifest.get("deltas") or [], key=lambda item: int(item["seq"]))

    applied_seq = int(db.get_sync_state("applied_seq") or 0)
    applied_writer = db.get_sync_state("writer_id")

    need_snapshot = (
        applied_seq == 0
        or applied_writer != writer_id
        or snapshot_seq > applied_seq
    )
    if not need_snapshot:
        pending_deltas = [d for d in delta_entries if int(d["seq"]) > applied_seq]
        expected_seq = applied_seq + 1
        for delta in pending_deltas:
            if int(delta["seq"]) != expected_seq:
                need_snapshot = True
                break
            expected_seq += 1

    if need_snapshot:
        chunks = [snapshot_entry, *[d for d in delta_entries if int(d["seq"]) > snapshot_seq]]
    else:
        chunks = [d for d in delta_entries if int(d["seq"]) > applied_seq]

    if not chunks and applied_seq == latest_seq and applied_writer == writer_id:
        resolve_stats = (
            _resolve_reader_local_identifiers(db, resolver=resolver) if resolve_photos else None
        )
        if resolve_photos:
            resolve_error = str((resolve_stats or {}).get("error") or "")
            previous_error = db.get_sync_state("last_resolve_error") or ""
            if resolve_error != previous_error:
                db.set_sync_state("last_resolve_error", resolve_error)
        return {
            "status": "up_to_date",
            "sync_dir": str(target_dir),
            "writer_id": writer_id,
            "seq": applied_seq,
            "resolve_photos": resolve_stats,
        }

    # Verify every chunk exists locally (not an .icloud placeholder or unreadable
    # FileProvider dataless stub) and matches SHA-256 before mutating SQLite.
    missing_or_incomplete: list[str] = []
    for entry in chunks:
        rel_path = str(entry["path"])
        chunk_path = target_dir / rel_path
        try:
            if _icloud_placeholder(chunk_path).is_file() or not chunk_path.is_file():
                missing_or_incomplete.append(rel_path)
                continue
            if _sha256_file(chunk_path) != entry["sha256"]:
                missing_or_incomplete.append(rel_path)
        except OSError as exc:
            if _is_edeadlk(exc):
                _request_icloud_download(chunk_path)
                missing_or_incomplete.append(rel_path)
                continue
            raise

    if missing_or_incomplete:
        return {
            "status": "waiting_for_icloud_download",
            "sync_dir": str(target_dir),
            "missing_or_incomplete": missing_or_incomplete,
        }

    applied_upserts = 0
    applied_tombstones = 0
    now = _now_iso()
    active_chunk_rel: str | None = None
    active_chunk_path: Path | None = None
    try:
        # Apply every planned chunk, tombstone sweep, search_fts rebuild, and
        # applied_seq update inside one SQLite transaction so concurrent app
        # readers and mid-pull crashes never observe a torn database state.
        with db.transaction() as conn:
            for entry in chunks:
                rel_path = str(entry["path"])
                chunk_path = target_dir / rel_path
                active_chunk_rel = rel_path
                active_chunk_path = chunk_path
                is_snapshot = rel_path.startswith("snapshots/")
                seen_snapshot_ids: set[str] = set()
                touched_delta_ids: set[str] = set()

                with gzip.open(chunk_path, "rt", encoding="utf-8") as gz:
                    header_line = gz.readline()
                    if not header_line:
                        raise RuntimeError(f"Empty sync chunk: {rel_path}")
                    header = json.loads(header_line)
                    if header.get("format") != SYNC_FORMAT or int(header.get("seq", -1)) != int(entry["seq"]):
                        raise RuntimeError(f"Invalid header in sync chunk: {rel_path}")
                    for line in gz:
                        line = line.strip()
                        if not line:
                            continue
                        rec = json.loads(line)
                        rec_type = rec.get("type")
                        if rec_type == "asset":
                            aid = _apply_asset_record(conn, rec)
                            applied_upserts += 1
                            if is_snapshot:
                                seen_snapshot_ids.add(aid)
                            else:
                                touched_delta_ids.add(aid)
                        elif rec_type == "tombstone":
                            aid = str(rec["asset_id"])
                            conn.execute("UPDATE assets SET is_available=0 WHERE id=?", (aid,))
                            conn.execute("DELETE FROM search_fts WHERE asset_id=?", (aid,))
                            applied_tombstones += 1
                            touched_delta_ids.add(aid)

                if is_snapshot:
                    placeholders = ",".join("?" for _ in PHOTO_SOURCE_KINDS)
                    missing_ids = [
                        str(row[0])
                        for row in conn.execute(
                            f"SELECT id FROM assets WHERE source_kind IN ({placeholders}) AND is_available=1",
                            PHOTO_SOURCE_KINDS,
                        )
                        if str(row[0]) not in seen_snapshot_ids
                    ]
                    if missing_ids:
                        conn.executemany(
                            "UPDATE assets SET is_available=0 WHERE id=?",
                            [(aid,) for aid in missing_ids],
                        )
                    conn.execute("DELETE FROM search_fts")
                    conn.execute(
                        """
                        INSERT INTO search_fts(asset_id, search_text)
                        SELECT d.asset_id, d.search_text
                        FROM search_docs d
                        JOIN assets a ON a.id = d.asset_id
                        WHERE a.is_available = 1
                        """
                    )
                elif touched_delta_ids:
                    for aid in sorted(touched_delta_ids):
                        conn.execute("DELETE FROM search_fts WHERE asset_id=?", (aid,))
                    placeholders = ",".join("?" for _ in touched_delta_ids)
                    conn.execute(
                        f"""
                        INSERT INTO search_fts(asset_id, search_text)
                        SELECT d.asset_id, d.search_text
                        FROM search_docs d
                        JOIN assets a ON a.id = d.asset_id
                        WHERE a.is_available = 1 AND d.asset_id IN ({placeholders})
                        """,
                        tuple(sorted(touched_delta_ids)),
                    )

            state_pairs = [
                ("sync_role", "reader"),
                ("writer_id", writer_id),
                ("applied_seq", str(latest_seq)),
                ("last_pulled_at", now),
            ]
            if not resolve_photos:
                state_pairs.append(("last_resolve_error", ""))
            for key, value in state_pairs:
                conn.execute(
                    """
                    INSERT INTO sync_state(key, value) VALUES (?, ?)
                    ON CONFLICT(key) DO UPDATE SET value=excluded.value
                    """,
                    (key, value),
                )
    except OSError as exc:
        if _is_edeadlk(exc) and active_chunk_path is not None and active_chunk_rel is not None:
            _request_icloud_download(active_chunk_path)
            return {
                "status": "waiting_for_icloud_download",
                "sync_dir": str(target_dir),
                "missing_or_incomplete": [active_chunk_rel],
            }
        raise

    resolve_stats = (
        _resolve_reader_local_identifiers(db, resolver=resolver) if resolve_photos else None
    )
    if resolve_photos:
        resolve_error = str((resolve_stats or {}).get("error") or "")
        db.set_sync_state("last_resolve_error", resolve_error)

    return {
        "status": "pulled",
        "sync_dir": str(target_dir),
        "writer_id": writer_id,
        "seq": latest_seq,
        "chunks_applied": len(chunks),
        "upserts": applied_upserts,
        "tombstones": applied_tombstones,
        "resolve_photos": resolve_stats,
    }


def sync_status(db: Database, *, sync_dir: Path | None = None) -> dict[str, Any]:
    _enable_dataless_materialization()
    target_dir = resolve_sync_dir(sync_dir)
    try:
        manifest = _read_manifest(target_dir)
    except OSError as exc:
        if _is_edeadlk(exc):
            _request_icloud_download(target_dir / "manifest.json")
            manifest = None
        else:
            raise
    placeholders = ",".join("?" for _ in PHOTO_SOURCE_KINDS)
    counts = db.conn.execute(
        f"""
        SELECT
            COUNT(*) AS total_photos,
            SUM(CASE WHEN cloud_identifier != '' THEN 1 ELSE 0 END) AS with_cloud_id,
            SUM(CASE WHEN source_identifier != '' THEN 1 ELSE 0 END) AS with_local_id,
            SUM(CASE WHEN cloud_identifier != '' AND source_identifier = '' THEN 1 ELSE 0 END) AS unresolved_photos
        FROM assets
        WHERE source_kind IN ({placeholders}) AND is_available=1
        """,
        PHOTO_SOURCE_KINDS,
    ).fetchone()
    state = {
        str(row["key"]): str(row["value"])
        for row in db.conn.execute("SELECT key, value FROM sync_state")
    }
    return {
        "sync_dir": str(target_dir),
        "sync_role": state.get("sync_role"),
        "writer_id": state.get("writer_id"),
        "published_seq": int(state["published_seq"]) if "published_seq" in state else None,
        "applied_seq": int(state["applied_seq"]) if "applied_seq" in state else None,
        "last_pushed_at": state.get("last_pushed_at"),
        "last_pulled_at": state.get("last_pulled_at"),
        "available_photos": int(counts["total_photos"] or 0),
        "with_cloud_identifier": int(counts["with_cloud_id"] or 0),
        "with_local_identifier": int(counts["with_local_id"] or 0),
        "unresolved_photos": int(counts["unresolved_photos"] or 0),
        "last_resolve_error": state.get("last_resolve_error") or None,
        "remote_manifest": (
            {
                "writer_id": manifest["writer_id"],
                "latest_seq": manifest["latest_seq"],
                "updated_at": manifest["updated_at"],
                "delta_count": len(manifest.get("deltas") or []),
                "snapshot_bytes": manifest["snapshot"]["bytes"],
            }
            if manifest
            else None
        ),
    }


def publish_sync_if_enabled(db: Database, *, sync_dir: Path | None = None) -> dict[str, Any] | None:
    if db.get_sync_state("sync_role") != "writer":
        return None
    return sync_push(db, sync_dir=sync_dir)

from __future__ import annotations

import json
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Any

from .config import APP_HOME, PHOTO_EXPORTER, PROJECT_ROOT, VISION_OCR


class NativeHelperError(RuntimeError):
    pass


def build_native() -> None:
    script = PROJECT_ROOT / "scripts" / "build_native.sh"
    subprocess.run([str(script)], cwd=PROJECT_ROOT, check=True)


def ensure_native() -> None:
    if not PHOTO_EXPORTER.exists() or not VISION_OCR.exists():
        build_native()


def run_ocr(image_path: Path) -> dict[str, Any]:
    ensure_native()
    process = subprocess.run(
        [str(VISION_OCR), str(image_path)],
        capture_output=True,
        text=True,
        timeout=180,
    )
    if process.returncode != 0:
        raise NativeHelperError(process.stderr.strip() or "Vision OCR failed")
    return json.loads(process.stdout)


def simplify_chinese(text: str) -> str:
    ensure_native()
    process = subprocess.run([str(VISION_OCR), "--simplify-text"], input=text,
                             capture_output=True, text=True, timeout=180)
    if process.returncode:
        raise NativeHelperError(process.stderr.strip() or "Local Chinese normalization failed")
    return process.stdout


def export_library_photos(output_dir: Path, limit: int, strategy: str = "recent") -> dict[str, Any]:
    ensure_native()
    output_dir.mkdir(parents=True, exist_ok=True)
    manifest = output_dir / "manifest.jsonl"
    result_path = output_dir / "result.json"
    app_bundle = PHOTO_EXPORTER.parents[2]
    started_at = time.time()
    process = subprocess.run(
        [
            "open", "-g", "-W", "-n", str(app_bundle), "--args", "--output", str(output_dir),
            "--limit", str(limit), "--strategy", strategy, "--no-prompt",
        ],
        capture_output=True,
        text=True,
        timeout=max(300, min(limit * 60, 24 * 60 * 60)),
    )
    if process.returncode != 0:
        raise NativeHelperError(process.stderr.strip() or "Photo export failed")
    if not result_path.is_file():
        raise NativeHelperError("Photo exporter did not report a result")
    if result_path.stat().st_mtime < started_at - 1:
        raise NativeHelperError("Photo exporter did not finish this run")
    result = json.loads(result_path.read_text(encoding="utf-8"))
    if result.get("error"):
        raise NativeHelperError(result["error"])
    if not manifest.is_file():
        raise NativeHelperError("Photo exporter did not create a manifest")
    return result


def export_recent_photos(output_dir: Path, limit: int) -> dict[str, Any]:
    return export_library_photos(output_dir, limit, "recent")


def export_video_for_indexing(identifier: str, modified_at: str | None, output_dir: Path) -> Path:
    """Export one current Photos video to a private, caller-owned temporary directory."""
    ensure_native()
    app_bundle = PHOTO_EXPORTER.parents[2]
    result_path = output_dir / "result.json"
    try:
        process = subprocess.run(
            ["open", "-g", "-W", "-n", str(app_bundle), "--args", "--output", str(output_dir),
             "--video-id", identifier, "--expected-modified-at", modified_at or "", "--no-prompt"],
            capture_output=True, text=True, timeout=3600,
        )
    except subprocess.TimeoutExpired as error:
        raise NativeHelperError("Photos video export timed out") from error
    if process.returncode or not result_path.is_file():
        raise NativeHelperError(process.stderr.strip() or "Photos could not export the video")
    result = json.loads(result_path.read_text(encoding="utf-8"))
    if result.get("error"):
        raise NativeHelperError(result["error"])
    raw_video = result.get("video")
    if not isinstance(raw_video, str) or not raw_video:
        raise NativeHelperError("Photos did not produce the requested video")
    candidate = Path(raw_video)
    root = output_dir.resolve()
    try:
        resolved = candidate.resolve(strict=True)
    except OSError as error:
        raise NativeHelperError("Photos did not produce the requested video") from error
    if candidate.is_symlink() or resolved.parent != root:
        raise NativeHelperError("Photos did not produce the requested video")
    name = resolved.name
    if not name.startswith("video.") or len(name) <= len("video."):
        raise NativeHelperError("Photos did not produce the requested video")
    ext = name[len("video."):]
    if not (ext.isascii() and ext.isalnum()) or not resolved.is_file():
        raise NativeHelperError("Photos did not produce the requested video")
    return resolved


def authorize_photos() -> dict[str, Any]:
    """Only a user-invoked action may display the Photos consent dialog."""
    ensure_native()
    output = APP_HOME / "imports/photos-authorization"
    output.mkdir(parents=True, exist_ok=True, mode=0o700)
    started = time.time()
    process = subprocess.run(["open", "-g", "-W", "-n", str(PHOTO_EXPORTER.parents[2]),
                              "--args", "--output", str(output), "--authorize"],
                             capture_output=True, text=True, timeout=300)
    result = output / "result.json"
    if process.returncode or not result.is_file() or result.stat().st_mtime < started - 1:
        raise NativeHelperError(process.stderr.strip() or "Photos authorization did not finish")
    payload = json.loads(result.read_text(encoding="utf-8"))
    if payload.get("error") or not payload.get("authorized"):
        raise NativeHelperError(payload.get("error") or "Photos access was not granted")
    return payload


def _run_cloud_id_mapping(flag: str, identifiers: list[str], error_message: str) -> dict[str, str]:
    cleaned = [item for item in dict.fromkeys(identifiers) if item]
    if not cleaned:
        return {}
    ensure_native()
    app_bundle = PHOTO_EXPORTER.parents[2]
    with tempfile.TemporaryDirectory() as tmp:
        tmp_dir = Path(tmp)
        input_path = tmp_dir / "ids.json"
        input_path.write_text(json.dumps(cleaned), encoding="utf-8")
        result_path = tmp_dir / "result.json"
        started_at = time.time()
        process = subprocess.run(
            [
                "open", "-g", "-W", "-n", str(app_bundle), "--args",
                "--output", str(tmp_dir), flag, str(input_path), "--no-prompt",
            ],
            capture_output=True,
            text=True,
            timeout=600,
        )
        if process.returncode != 0 or not result_path.is_file() or result_path.stat().st_mtime < started_at - 1:
            raise NativeHelperError(process.stderr.strip() or error_message)
        payload = json.loads(result_path.read_text(encoding="utf-8"))
        if payload.get("error"):
            raise NativeHelperError(payload["error"])
        mappings = payload.get("mappings") or {}
        return {str(key): str(val) for key, val in mappings.items() if key and val}


def map_cloud_identifiers(local_ids: list[str]) -> dict[str, str]:
    """Batch-map local `PHAsset.localIdentifier` values to cross-device `PHCloudIdentifier` strings."""
    return _run_cloud_id_mapping(
        "--map-cloud-ids", local_ids, "Photo exporter failed to map cloud identifiers"
    )


def resolve_cloud_identifiers(cloud_ids: list[str]) -> dict[str, str]:
    """Batch-resolve cross-device `PHCloudIdentifier` strings to local `PHAsset.localIdentifier` values."""
    return _run_cloud_id_mapping(
        "--resolve-cloud-ids", cloud_ids, "Photo exporter failed to resolve cloud identifiers"
    )


def export_photo_locations(local_ids: list[str]) -> dict[str, tuple[float, float]]:
    """Batch-read valid GPS coordinates `(latitude, longitude)` from Apple Photos."""
    cleaned = [item for item in dict.fromkeys(local_ids) if item]
    if not cleaned:
        return {}
    ensure_native()
    app_bundle = PHOTO_EXPORTER.parents[2]
    with tempfile.TemporaryDirectory() as tmp:
        tmp_dir = Path(tmp)
        input_path = tmp_dir / "ids.json"
        input_path.write_text(json.dumps(cleaned), encoding="utf-8")
        result_path = tmp_dir / "result.json"
        started_at = time.time()
        process = subprocess.run(
            [
                "open", "-g", "-W", "-n", str(app_bundle), "--args",
                "--output", str(tmp_dir), "--export-locations", str(input_path), "--no-prompt",
            ],
            capture_output=True,
            text=True,
            timeout=600,
        )
        if process.returncode != 0 or not result_path.is_file() or result_path.stat().st_mtime < started_at - 1:
            raise NativeHelperError(process.stderr.strip() or "Photo exporter failed to export GPS locations")
        payload = json.loads(result_path.read_text(encoding="utf-8"))
        if payload.get("error"):
            raise NativeHelperError(payload["error"])
        raw_locations = payload.get("locations") or {}
        out: dict[str, tuple[float, float]] = {}
        for local_id, coord in raw_locations.items():
            if not isinstance(coord, dict):
                continue
            lat = coord.get("latitude")
            lon = coord.get("longitude")
            if isinstance(lat, (int, float)) and isinstance(lon, (int, float)):
                out[str(local_id)] = (float(lat), float(lon))
        return out


def reverse_geocode_cells(
    cells: list[dict[str, Any]],
    *,
    delay_ms: int = 1250,
    timeout: int | None = None,
) -> dict[str, Any]:
    """Reverse-geocode quantized `(key, latitude, longitude)` cells via macOS CoreLocation."""
    if not cells:
        return {"results": {}, "requested": 0, "resolved": 0, "stopped_reason": None}
    ensure_native()
    app_bundle = PHOTO_EXPORTER.parents[2]
    effective_timeout = timeout or max(120, int(len(cells) * (delay_ms / 1000.0 + 3.0)) + 60)
    with tempfile.TemporaryDirectory() as tmp:
        tmp_dir = Path(tmp)
        input_path = tmp_dir / "cells.json"
        input_path.write_text(json.dumps(cells, ensure_ascii=False), encoding="utf-8")
        result_path = tmp_dir / "result.json"
        started_at = time.time()
        process = subprocess.run(
            [
                "open", "-g", "-W", "-n", str(app_bundle), "--args",
                "--output", str(tmp_dir), "--reverse-geocode", str(input_path),
                "--delay-ms", str(max(0, int(delay_ms))),
            ],
            capture_output=True,
            text=True,
            timeout=effective_timeout,
        )
        if process.returncode != 0 or not result_path.is_file() or result_path.stat().st_mtime < started_at - 1:
            raise NativeHelperError(process.stderr.strip() or "Photo exporter failed during reverse geocoding")
        payload = json.loads(result_path.read_text(encoding="utf-8"))
        if payload.get("error"):
            raise NativeHelperError(payload["error"])
        return {
            "results": payload.get("results") or {},
            "requested": int(payload.get("requested", len(cells))),
            "resolved": int(payload.get("resolved", 0)),
            "stopped_reason": payload.get("stopped_reason"),
        }

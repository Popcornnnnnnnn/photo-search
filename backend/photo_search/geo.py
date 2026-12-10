"""GPS coordinate quantization, reverse geocoding cache, and location backfill.

Locations are quantized into ~550m grid cells (0.005 degrees) and cached in the
SQLite `geo_cache` table so thousands of photos taken in the same neighborhood
reuse one reverse-geocode lookup. Resolved human-readable place names and
bilingual aliases are stored in `assets.metadata_json["location"]` and indexed
into `search_docs` / `search_fts` without changing `assets.sha256` (so existing
VLM annotations and 2048-dim embeddings stay valid).
"""

from __future__ import annotations

import json
import math
from pathlib import Path
from typing import Any, Callable

from .db import Database, now_iso
from .native import export_photo_locations, reverse_geocode_cells

GRID_STEP_DEGREES = 0.005
SOURCE_APPLE = "apple-clgeocoder"
SOURCE_APPLE_EMPTY = "apple-clgeocoder-empty"
SOURCE_OFFLINE = "offline-cities"
GEOCODE_CHUNK_SIZE = 40

# Common Chinese <-> English aliases for countries, provinces, and major cities
# so both Chinese ("上海 咖啡") and English ("Shanghai coffee") queries match.
_BILINGUAL_ALIASES: dict[str, tuple[str, ...]] = {
    "中国": ("China",),
    "中国大陆": ("China",),
    "中国香港": ("Hong Kong", "香港"),
    "香港": ("Hong Kong",),
    "香港特别行政区": ("Hong Kong", "香港"),
    "澳门": ("Macau", "Macao"),
    "澳门特别行政区": ("Macau", "Macao", "澳门"),
    "台湾": ("Taiwan",),
    "日本": ("Japan",),
    "韩国": ("South Korea", "Korea"),
    "美国": ("United States", "USA"),
    "英国": ("United Kingdom", "UK"),
    "法国": ("France",),
    "德国": ("Germany",),
    "意大利": ("Italy",),
    "西班牙": ("Spain",),
    "瑞士": ("Switzerland",),
    "澳大利亚": ("Australia",),
    "加拿大": ("Canada",),
    "新加坡": ("Singapore",),
    "泰国": ("Thailand",),
    "马来西亚": ("Malaysia",),
    "越南": ("Vietnam",),
    "印度尼西亚": ("Indonesia",),
    "新西兰": ("New Zealand",),
    "上海市": ("Shanghai",),
    "北京市": ("Beijing",),
    "深圳市": ("Shenzhen",),
    "广州市": ("Guangzhou",),
    "杭州市": ("Hangzhou",),
    "成都市": ("Chengdu",),
    "重庆市": ("Chongqing",),
    "南京市": ("Nanjing",),
    "苏州市": ("Suzhou",),
    "武汉市": ("Wuhan",),
    "西安市": ("Xi'an", "Xian"),
    "天津市": ("Tianjin",),
    "长沙市": ("Changsha",),
    "厦门市": ("Xiamen",),
    "青岛市": ("Qingdao",),
    "大理白族自治州": ("Dali", "大理"),
    "丽江市": ("Lijiang",),
    "三亚市": ("Sanya",),
    "珠海市": ("Zhuhai",),
    "宁波市": ("Ningbo",),
    "无锡市": ("Wuxi",),
    "合肥市": ("Hefei",),
    "福州市": ("Fuzhou",),
    "郑州市": ("Zhengzhou",),
    "济南市": ("Jinan",),
    "哈尔滨市": ("Harbin",),
    "沈阳市": ("Shenyang",),
    "大连市": ("Dalian",),
    "昆明市": ("Kunming",),
    "拉萨市": ("Lhasa",),
    "乌鲁木齐市": ("Urumqi",),
    "东京都": ("Tokyo", "东京"),
    "东京": ("Tokyo",),
    "京都府": ("Kyoto", "京都"),
    "京都市": ("Kyoto",),
    "大阪府": ("Osaka", "大阪"),
    "大阪市": ("Osaka",),
    "北海道": ("Hokkaido",),
    "冲绳县": ("Okinawa", "冲绳"),
    "首尔特别市": ("Seoul", "首尔"),
    "首尔": ("Seoul",),
    "济州特别自治道": ("Jeju", "济州"),
    "曼谷": ("Bangkok",),
    "清迈": ("Chiang Mai",),
    "普吉": ("Phuket",),
    "伦敦": ("London",),
    "巴黎": ("Paris",),
    "纽约": ("New York",),
    "旧金山": ("San Francisco",),
    "洛杉矶": ("Los Angeles",),
    "西雅图": ("Seattle",),
    "悉尼": ("Sydney",),
    "墨尔本": ("Melbourne",),
    "温哥华": ("Vancouver",),
    "多伦多": ("Toronto",),
    "Shanghai": ("上海", "上海市"),
    "Beijing": ("北京", "北京市"),
    "Shenzhen": ("深圳", "深圳市"),
    "Guangzhou": ("广州", "广州市"),
    "Hangzhou": ("杭州", "杭州市"),
    "Chengdu": ("成都", "成都市"),
    "Hong Kong": ("香港",),
    "Tokyo": ("东京",),
    "Kyoto": ("京都",),
    "Osaka": ("大阪",),
    "Seoul": ("首尔",),
    "Singapore": ("新加坡",),
    "London": ("伦敦",),
    "Paris": ("巴黎",),
    "New York": ("纽约",),
    "San Francisco": ("旧金山",),
    "Los Angeles": ("洛杉矶",),
}

_CN_ADMIN_SUFFIXES = (
    "特别行政区",
    "自治区",
    "自治州",
    "自治县",
    "省",
    "市",
    "区",
    "县",
    "盟",
    "都",
    "府",
)


def is_valid_coordinate(latitude: Any, longitude: Any) -> bool:
    if not isinstance(latitude, (int, float)) or not isinstance(longitude, (int, float)):
        return False
    if isinstance(latitude, bool) or isinstance(longitude, bool):
        return False
    lat = float(latitude)
    lon = float(longitude)
    if not (math.isfinite(lat) and math.isfinite(lon)):
        return False
    if not (-90.0 <= lat <= 90.0 and -180.0 <= lon <= 180.0):
        return False
    if abs(lat) < 1e-6 and abs(lon) < 1e-6:
        return False
    return True


def quantize_coordinate(
    latitude: float,
    longitude: float,
    *,
    step: float = GRID_STEP_DEGREES,
) -> tuple[str, float, float]:
    q_lat = round(round(latitude / step) * step, 4)
    q_lon = round(round(longitude / step) * step, 4)
    if abs(q_lat) < 1e-9:
        q_lat = 0.0
    if abs(q_lon) < 1e-9:
        q_lon = 0.0
    return f"{q_lat:.3f},{q_lon:.3f}", q_lat, q_lon


def _dms_to_decimal(values: Any, ref: str | None) -> float | None:
    try:
        degrees, minutes, seconds = (float(v) for v in values)
    except (TypeError, ValueError):
        return None
    decimal = degrees + (minutes / 60.0) + (seconds / 3600.0)
    if ref and str(ref).upper() in {"S", "W"}:
        decimal = -decimal
    return decimal


def extract_exif_gps(path: Path) -> tuple[float, float] | None:
    """Read `(latitude, longitude)` from an image file's EXIF GPS IFD, if present."""
    if not path.is_file():
        return None
    try:
        from PIL import Image
    except ImportError:
        return None
    try:
        with Image.open(path) as img:
            exif = img.getexif()
            if not exif:
                return None
            gps_ifd = exif.get_ifd(0x8825)
            if not gps_ifd:
                return None
            lat_ref = gps_ifd.get(1)
            lat_val = gps_ifd.get(2)
            lon_ref = gps_ifd.get(3)
            lon_val = gps_ifd.get(4)
            if lat_val is None or lon_val is None:
                return None
            lat = _dms_to_decimal(lat_val, lat_ref)
            lon = _dms_to_decimal(lon_val, lon_ref)
            if is_valid_coordinate(lat, lon):
                return (float(lat), float(lon))
    except Exception:
        return None
    return None


def _clean_text(value: Any) -> str:
    if not isinstance(value, str):
        return ""
    return " ".join(value.strip().split())


def _dedupe_strings(items: list[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for raw in items:
        text = _clean_text(raw)
        if not text:
            continue
        key = text.casefold()
        if key not in seen:
            seen.add(key)
            out.append(text)
    return out


def _derive_aliases(fields: list[str]) -> list[str]:
    base_keys = {text.casefold() for text in fields if text}
    candidates: list[str] = []
    for text in fields:
        if not text:
            continue
        if text in _BILINGUAL_ALIASES:
            candidates.extend(_BILINGUAL_ALIASES[text])
        for suffix in _CN_ADMIN_SUFFIXES:
            if text.endswith(suffix) and len(text) - len(suffix) >= 2:
                stem = text[: -len(suffix)]
                candidates.append(stem)
                if stem in _BILINGUAL_ALIASES:
                    candidates.extend(_BILINGUAL_ALIASES[stem])
                break
    return [item for item in _dedupe_strings(candidates) if item.casefold() not in base_keys]


def _build_display_name(
    *,
    country: str,
    iso_country_code: str,
    admin_area: str,
    city: str,
    district: str,
    place_name: str,
    areas_of_interest: list[str],
    ocean: str,
    inland_water: str,
) -> str:
    parts: list[str] = []
    seen: set[str] = set()

    def push(value: str) -> None:
        cleaned = _clean_text(value)
        if not cleaned:
            return
        key = cleaned.casefold()
        if key in seen:
            return
        # Avoid repeating a prefix already contained in an existing part (e.g. "上海市" vs "上海市静安区").
        for existing in parts:
            if cleaned in existing or existing in cleaned:
                if len(cleaned) > len(existing) and existing == parts[-1]:
                    parts[-1] = cleaned
                    seen.add(key)
                return
        seen.add(key)
        parts.append(cleaned)

    is_domestic_cn = iso_country_code.upper() == "CN" or country in {"中国", "中国大陆"}
    if not is_domestic_cn and country:
        push(country)
    if city:
        push(city)
    elif admin_area:
        push(admin_area)
    if district:
        push(district)

    poi = areas_of_interest[0] if areas_of_interest else ""
    if poi:
        push(poi)
    elif place_name and len(parts) < 3:
        # Skip raw street-number-only place names if we already have city + district,
        # unless place_name adds useful landmark detail.
        if not any(ch.isdigit() for ch in place_name) or len(parts) < 2:
            push(place_name)

    if not parts:
        for fallback in (inland_water, ocean, admin_area, country):
            if fallback:
                push(fallback)
                break
    return " · ".join(parts[:3])


def normalize_placemark(
    raw: dict[str, Any],
    *,
    source: str,
    cell_key: str,
) -> dict[str, Any]:
    if raw.get("empty"):
        return {"source": SOURCE_APPLE_EMPTY, "cell_key": cell_key, "empty": True}

    country = _clean_text(raw.get("country"))
    iso_code = _clean_text(raw.get("iso_country_code")).upper()
    admin_area = _clean_text(raw.get("admin_area"))
    sub_admin = _clean_text(raw.get("sub_admin_area"))
    city = _clean_text(raw.get("city")) or sub_admin
    district = _clean_text(raw.get("district"))
    thoroughfare = _clean_text(raw.get("thoroughfare"))
    place_name = _clean_text(raw.get("place_name"))
    ocean = _clean_text(raw.get("ocean"))
    inland_water = _clean_text(raw.get("inland_water"))
    raw_aoi = raw.get("areas_of_interest") or []
    areas_of_interest = _dedupe_strings([str(x) for x in raw_aoi if isinstance(x, str)])

    display_name = _build_display_name(
        country=country,
        iso_country_code=iso_code,
        admin_area=admin_area,
        city=city,
        district=district,
        place_name=place_name,
        areas_of_interest=areas_of_interest,
        ocean=ocean,
        inland_water=inland_water,
    )
    if not display_name:
        return {"source": SOURCE_APPLE_EMPTY if source == SOURCE_APPLE else source, "cell_key": cell_key, "empty": True}

    core_fields = _dedupe_strings(
        [country, admin_area, city, district, thoroughfare, place_name, ocean, inland_water, *areas_of_interest]
    )
    aliases = _derive_aliases(core_fields)

    location: dict[str, Any] = {
        "display_name": display_name,
        "source": source,
        "cell_key": cell_key,
    }
    if country:
        location["country"] = country
    if iso_code:
        location["iso_country_code"] = iso_code
    if admin_area and admin_area != city:
        location["admin_area"] = admin_area
    if city:
        location["city"] = city
    if district:
        location["district"] = district
    if thoroughfare:
        location["thoroughfare"] = thoroughfare
    if place_name and place_name != thoroughfare:
        location["place_name"] = place_name
    if areas_of_interest:
        location["areas_of_interest"] = areas_of_interest
    if aliases:
        location["aliases"] = aliases
    return location


def _offline_lookup_cells(cells: list[tuple[str, float, float]]) -> dict[str, dict[str, Any]]:
    """Best-effort offline city lookup if optional `reverse_geocoder` is installed."""
    if not cells:
        return {}
    try:
        import reverse_geocoder as rg  # type: ignore[import-not-found]
    except ImportError:
        return {}
    coords = [(lat, lon) for _, lat, lon in cells]
    try:
        matches = rg.search(coords, mode=1)
    except Exception:
        return {}
    out: dict[str, dict[str, Any]] = {}
    for (cell_key, _, _), match in zip(cells, matches):
        if not isinstance(match, dict):
            continue
        raw = {
            "country": match.get("cc", ""),
            "iso_country_code": match.get("cc", ""),
            "admin_area": match.get("admin1", ""),
            "city": match.get("name", ""),
            "district": match.get("admin2", ""),
        }
        loc = normalize_placemark(raw, source=SOURCE_OFFLINE, cell_key=cell_key)
        if not loc.get("empty"):
            out[cell_key] = loc
    return out


def get_cached_locations(db: Database, cell_keys: list[str]) -> dict[str, dict[str, Any]]:
    unique = list(dict.fromkeys(k for k in cell_keys if k))
    if not unique:
        return {}
    cached: dict[str, dict[str, Any]] = {}
    for start in range(0, len(unique), 500):
        chunk = unique[start:start + 500]
        placeholders = ",".join("?" for _ in chunk)
        rows = db.conn.execute(
            f"SELECT cell_key, data_json, source FROM geo_cache WHERE cell_key IN ({placeholders})",
            chunk,
        ).fetchall()
        for row in rows:
            try:
                data = json.loads(row["data_json"])
            except ValueError:
                continue
            if isinstance(data, dict):
                data.setdefault("source", row["source"])
                cached[str(row["cell_key"])] = data
    return cached


def upsert_cached_locations(
    db: Database,
    entries: list[tuple[str, float, float, dict[str, Any]]],
) -> None:
    if not entries:
        return
    stamp = now_iso()
    with db.transaction() as conn:
        conn.executemany(
            """
            INSERT INTO geo_cache(cell_key, latitude, longitude, data_json, source, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(cell_key) DO UPDATE SET
                latitude=excluded.latitude,
                longitude=excluded.longitude,
                data_json=excluded.data_json,
                source=excluded.source,
                updated_at=excluded.updated_at
            """,
            [
                (
                    cell_key,
                    float(lat),
                    float(lon),
                    json.dumps(data, ensure_ascii=False),
                    str(data.get("source") or ""),
                    stamp,
                )
                for cell_key, lat, lon, data in entries
            ],
        )


def _apply_location_to_asset(
    db: Database,
    asset_id: str,
    metadata: dict[str, Any],
    *,
    has_search_doc: bool,
) -> None:
    with db.transaction() as conn:
        conn.execute(
            "UPDATE assets SET metadata_json=? WHERE id=?",
            (json.dumps(metadata, ensure_ascii=False), asset_id),
        )
    if has_search_doc:
        db.rebuild_search_doc(asset_id)


def backfill_locations(
    db: Database,
    *,
    export_photos_gps: bool = True,
    include_files: bool = True,
    limit_geocode: int | None = None,
    offline_only: bool = False,
    delay_ms: int = 1250,
    progress: Callable[[str], None] | None = None,
) -> dict[str, Any]:
    """Populate GPS coordinates and reverse-geocoded place names for available assets.

    Preserves `assets.sha256` so existing VLM annotations and embeddings remain active.
    Rebuilds `search_docs` and `search_fts` only for assets whose location metadata changes.
    """
    rows = db.conn.execute(
        """
        SELECT a.id, a.source_kind, a.source_identifier, a.file_path, a.metadata_json,
               (d.asset_id IS NOT NULL) AS has_search_doc
        FROM assets a
        LEFT JOIN search_docs d ON d.asset_id = a.id
        WHERE a.is_available = 1
        """
    ).fetchall()

    assets_meta: dict[str, dict[str, Any]] = {}
    has_doc_by_id: dict[str, bool] = {}
    photos_missing_gps: list[tuple[str, str]] = []
    files_missing_gps: list[tuple[str, Path]] = []

    for row in rows:
        asset_id = str(row["id"])
        has_doc_by_id[asset_id] = bool(row["has_search_doc"])
        try:
            meta = json.loads(row["metadata_json"])
            if not isinstance(meta, dict):
                meta = {}
        except ValueError:
            meta = {}
        assets_meta[asset_id] = meta

        if is_valid_coordinate(meta.get("latitude"), meta.get("longitude")):
            continue
        source_kind = str(row["source_kind"] or "")
        source_identifier = str(row["source_identifier"] or "")
        if source_kind.startswith("apple-photos") and source_identifier:
            photos_missing_gps.append((asset_id, source_identifier))
        elif include_files:
            orig = meta.get("original_path") or row["file_path"]
            if isinstance(orig, str) and orig:
                files_missing_gps.append((asset_id, Path(orig)))

    coords_added = 0
    if export_photos_gps and photos_missing_gps:
        if progress:
            progress(f"Reading GPS coordinates from Apple Photos for {len(photos_missing_gps)} assets...")
        local_to_coords = export_photo_locations([lid for _, lid in photos_missing_gps])
        for asset_id, local_id in photos_missing_gps:
            coord = local_to_coords.get(local_id)
            if coord is not None:
                assets_meta[asset_id]["latitude"] = coord[0]
                assets_meta[asset_id]["longitude"] = coord[1]
                coords_added += 1

    if include_files and files_missing_gps:
        for asset_id, path in files_missing_gps:
            coord = extract_exif_gps(path)
            if coord is not None:
                assets_meta[asset_id]["latitude"] = coord[0]
                assets_meta[asset_id]["longitude"] = coord[1]
                coords_added += 1

    # Group GPS assets into quantized grid cells.
    cell_coords: dict[str, tuple[float, float]] = {}
    cell_assets: dict[str, list[str]] = {}
    for asset_id, meta in assets_meta.items():
        if not is_valid_coordinate(meta.get("latitude"), meta.get("longitude")):
            continue
        cell_key, q_lat, q_lon = quantize_coordinate(float(meta["latitude"]), float(meta["longitude"]))
        cell_coords.setdefault(cell_key, (q_lat, q_lon))
        cell_assets.setdefault(cell_key, []).append(asset_id)

    cached = get_cached_locations(db, list(cell_coords.keys()))

    # Tier 1: optional offline baseline for cells not yet in geo_cache.
    missing_cells = [
        (key, cell_coords[key][0], cell_coords[key][1])
        for key in cell_coords
        if key not in cached
    ]
    offline_resolved = 0
    if missing_cells:
        offline_map = _offline_lookup_cells(missing_cells)
        if offline_map:
            upsert_cached_locations(
                db,
                [(k, cell_coords[k][0], cell_coords[k][1], loc) for k, loc in offline_map.items()],
            )
            cached.update(offline_map)
            offline_resolved = len(offline_map)

    # Tier 2: Apple CLGeocoder for cells not yet resolved by Apple (prioritize highest photo-count cells).
    pending_apple = [
        key for key in cell_coords
        if cached.get(key, {}).get("source") not in {SOURCE_APPLE, SOURCE_APPLE_EMPTY}
    ]
    pending_apple.sort(key=lambda k: (-len(cell_assets[k]), k))
    to_geocode = pending_apple if limit_geocode is None else pending_apple[: max(0, limit_geocode)]

    apple_resolved = 0
    stopped_reason: str | None = None
    if not offline_only and to_geocode:
        for start in range(0, len(to_geocode), GEOCODE_CHUNK_SIZE):
            chunk_keys = to_geocode[start:start + GEOCODE_CHUNK_SIZE]
            if progress:
                progress(
                    f"Reverse geocoding {start + 1}..{start + len(chunk_keys)} / {len(to_geocode)} "
                    f"unique location cells via CoreLocation..."
                )
            chunk_payload = [
                {"key": k, "latitude": cell_coords[k][0], "longitude": cell_coords[k][1]}
                for k in chunk_keys
            ]
            batch = reverse_geocode_cells(chunk_payload, delay_ms=delay_ms)
            raw_results = batch.get("results") or {}
            to_store: list[tuple[str, float, float, dict[str, Any]]] = []
            for key, raw_pm in raw_results.items():
                if key not in cell_coords or not isinstance(raw_pm, dict):
                    continue
                loc = normalize_placemark(raw_pm, source=SOURCE_APPLE, cell_key=key)
                to_store.append((key, cell_coords[key][0], cell_coords[key][1], loc))
                cached[key] = loc
            if to_store:
                upsert_cached_locations(db, to_store)
                apple_resolved += len(to_store)
            if batch.get("stopped_reason"):
                stopped_reason = str(batch["stopped_reason"])
                break

    # Apply metadata updates + rebuild search_docs only where metadata actually changed.
    original_meta_json: dict[str, str] = {str(r["id"]): str(r["metadata_json"]) for r in rows}
    assets_updated = 0
    search_docs_rebuilt = 0

    for asset_id, meta in assets_meta.items():
        if is_valid_coordinate(meta.get("latitude"), meta.get("longitude")):
            cell_key, _, _ = quantize_coordinate(float(meta["latitude"]), float(meta["longitude"]))
            loc = cached.get(cell_key)
            if loc and not loc.get("empty"):
                meta["location"] = {k: v for k, v in loc.items() if k != "empty"}
            elif loc and loc.get("empty") and "location" in meta:
                meta.pop("location", None)
        encoded = json.dumps(meta, ensure_ascii=False)
        if encoded != original_meta_json[asset_id]:
            _apply_location_to_asset(db, asset_id, meta, has_search_doc=has_doc_by_id[asset_id])
            assets_updated += 1
            if has_doc_by_id[asset_id]:
                search_docs_rebuilt += 1

    remaining_apple = sum(
        1 for key in cell_coords
        if cached.get(key, {}).get("source") not in {SOURCE_APPLE, SOURCE_APPLE_EMPTY}
    )
    return {
        "available_assets": len(rows),
        "assets_with_gps": sum(len(ids) for ids in cell_assets.values()),
        "coords_added": coords_added,
        "unique_cells": len(cell_coords),
        "offline_resolved_cells": offline_resolved,
        "apple_resolved_cells": apple_resolved,
        "remaining_cells": remaining_apple,
        "assets_updated": assets_updated,
        "search_docs_rebuilt": search_docs_rebuilt,
        "stopped_reason": stopped_reason,
    }

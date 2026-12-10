from __future__ import annotations

from dataclasses import dataclass
import re
import sqlite3
from typing import Any

from .db import Database
from .qwen import QwenClient
from .embeddings import (
    DIMENSIONS,
    DOC_EMBEDDING_NAMESPACE,
    DOC_EMBEDDING_PROMPT,
    EMBEDDING_MODEL,
    EMBEDDING_NAMESPACE,
    EMBEDDING_PROMPT,
    EMBEDDING_REVISION,
    VIDEO_EMBEDDING_NAMESPACE,
    VIDEO_EMBEDDING_PROMPT,
    embed_query,
    normalized,
)

LEXICAL_CONFIDENCE_RATIO = 1.5
FUSION_CANDIDATES = 100
# Calibrated on existing positives plus a separate negative-query set.
# Cosine is a retrieval signal, not a probability of a correct match.
MIN_VISUAL_SIMILARITY = 0.40
MIN_UNCORROBORATED_VISUAL_SIMILARITY = 0.45
MIN_VISUAL_TEXT_COVERAGE = 0.25
# Text-encoded video summaries have a higher unrelated-query baseline than
# image vectors. Calibrated separately against password/login false positives
# and relevant cycling videos; lexical matches remain eligible independently.
MIN_VIDEO_SIMILARITY = 0.55
# Text-encoded structured photo summaries (`doc-retrieval-v1`) share the
# text-to-text cosine scale. Calibrated independently against positive benchmark
# queries and negative distractors on the live library.
MIN_DOC_SIMILARITY = 0.56
MIN_UNCORROBORATED_DOC_SIMILARITY = 0.60
MIN_STRONG_DOC_SIMILARITY = 0.65
MIN_TEXT_COVERAGE = 0.50

_STOPWORDS = (
    "帮我找",
    "找一下",
    "帮我查",
    "查一下",
    "搜一下",
    "有没有",
    "请问",
    "那一张",
    "哪一张",
    "哪两张",
    "哪张",
    "那张",
    "一张",
    "这张",
    "那个",
    "这个",
    "的时候",
    "时候",
    "之前",
    "对着",
    "拍的",
    "拍照",
    "拍摄",
    "拍到",
    "里面",
    "里边",
    "当中",
    "之中",
    "视频",
    "照片",
    "截图",
    "图片",
    "画面",
    "一下",
    "在",
    "的",
    "了",
)
_ZAI_PROTECTED_PREV = "现存所实自内外潜健不正仍犹重贵志好"
_ZAI_PROTECTED_NEXT = "线场校职乎意于世座售途读编逃案握"
_STOPWORDS_RE = re.compile(
    "|".join(
        f"(?<![{_ZAI_PROTECTED_PREV}])在(?![{_ZAI_PROTECTED_NEXT}])"
        if word == "在"
        else re.escape(word)
        for word in _STOPWORDS
    )
)
_STANDALONE_CJK_STOP = frozenset(
    "我你他她它这那有是去来上下中里前后内外年月日号个张只条块件把被给跟和与或也都还就才又再很太最不没对"
)
_STANDALONE_CJK_RE = re.compile(r"(?<![\u3400-\u9fff])[\u3400-\u9fff](?![\u3400-\u9fff])")
_CHUNK_RE = re.compile(r"[A-Za-z0-9_./:+-]{2,}|[\u3400-\u9fff]{2,}")
_CJK_FULL_RE = re.compile(r"[\u3400-\u9fff]+")
_CJK_BIGRAM_RUN_RE = re.compile(r"[\u3400-\u9fff]{2,}")
_IDENT_RE = re.compile(r"[a-z][a-z0-9]*(?:_[a-z0-9]+)+|\b[a-z]{1,5}\d{2,}[a-z0-9]*\b")
_FLOAT32_BOUNDARY_MARGIN = 1e-4


@dataclass(slots=True)
class _CjkBigramIndex:
    version: tuple[int, int, int]
    unique_bigrams: Any
    offsets: Any
    doc_ids: Any

    def lookup(self, ch1: str, ch2: str):
        if len(self.unique_bigrams) == 0:
            return None
        import numpy as np

        key = np.uint32((ord(ch1) << 16) | ord(ch2))
        idx = int(np.searchsorted(self.unique_bigrams, key))
        if idx < len(self.unique_bigrams) and self.unique_bigrams[idx] == key:
            return self.doc_ids[self.offsets[idx]:self.offsets[idx + 1]]
        return None


def _get_cjk_bigram_index(
    db: Database,
    *,
    include_unindexed: bool,
    version: tuple[int, int, int],
    all_docs: list[tuple[str, str, str]],
) -> _CjkBigramIndex | None:
    cache = getattr(db, "_cjk_bigram_cache", None)
    if cache is not None:
        cached = cache.get(include_unindexed)
        if cached is not None and cached.version == version:
            return cached
    try:
        import numpy as np
    except ImportError:
        return None

    if not all_docs:
        index = _CjkBigramIndex(
            version=version,
            unique_bigrams=np.empty(0, dtype=np.uint32),
            offsets=np.empty(0, dtype=np.int32),
            doc_ids=np.empty(0, dtype=np.int32),
        )
        if cache is not None:
            cache[include_unindexed] = index
        return index

    # Sentinel '\x00' is outside U+3400..U+9FFF; sanitize embedded NULs so cumsum maps
    # every UTF-16LE code unit to its exact document index. UTF-16 surrogate pairs
    # (0xD800..0xDFFF) also fall outside 0x3400..0x9FFF, and all U+3400..U+9FFF scalars
    # are lowercase-invariant.
    joined = "\x00".join(
        text.replace("\x00", "\x01") if "\x00" in text else text
        for _, text, _ in all_docs
    )
    u16 = np.frombuffer(joined.encode("utf-16-le"), dtype=np.uint16)
    is_cjk = (u16 >= 0x3400) & (u16 <= 0x9FFF)
    if len(u16) < 2:
        pos = np.empty(0, dtype=np.intp)
    else:
        pos = np.flatnonzero(is_cjk[:-1] & is_cjk[1:])

    if len(pos) == 0:
        index = _CjkBigramIndex(
            version=version,
            unique_bigrams=np.empty(0, dtype=np.uint32),
            offsets=np.empty(0, dtype=np.int32),
            doc_ids=np.empty(0, dtype=np.int32),
        )
        if cache is not None:
            cache[include_unindexed] = index
        return index

    doc_ids_full = np.cumsum(u16 == 0, dtype=np.int32)
    keys = (u16[pos].astype(np.uint32) << 16) | u16[pos + 1].astype(np.uint32)
    packed = (keys.astype(np.uint64) << 32) | doc_ids_full[pos].astype(np.uint64)
    packed.sort()

    keep = np.empty(len(packed), dtype=bool)
    keep[0] = True
    keep[1:] = packed[1:] != packed[:-1]
    uniq = packed[keep]

    uniq_keys = (uniq >> 32).astype(np.uint32)
    uniq_dids = (uniq & 0xFFFFFFFF).astype(np.int32)

    change = np.empty(len(uniq_keys) + 1, dtype=bool)
    change[0] = True
    change[-1] = True
    change[1:-1] = uniq_keys[1:] != uniq_keys[:-1]
    boundaries = np.flatnonzero(change).astype(np.int32)
    unique_bigrams = uniq_keys[boundaries[:-1]]

    index = _CjkBigramIndex(
        version=version,
        unique_bigrams=unique_bigrams,
        offsets=boundaries,
        doc_ids=uniq_dids,
    )
    if cache is not None:
        cache[include_unindexed] = index
    return index


def _score_lexical_cjk_indexed(
    query: str,
    terms: list[str],
    requested_types: set[str],
    all_docs: list[tuple[str, str, str]],
    index: _CjkBigramIndex,
    *,
    asset_type: str | None = None,
) -> list[tuple[str, float, list[str], float]] | None:
    if requested_types:
        return None
    query_lower_full = query.lower()
    query_lower = query_lower_full.strip()
    if _IDENT_RE.findall(query_lower):
        return None

    weighted_terms = [(term, max(1.0, 5.0 - idx * 0.15)) for idx, term in enumerate(terms)]
    significant = _STOPWORDS_RE.sub(" ", query_lower_full)
    pos_mask = 0
    pos_count = 0
    for idx, character in enumerate(significant):
        if character.isalnum():
            pos_mask |= 1 << idx
            pos_count += 1
    cov_terms: list[tuple[str, int]] = []
    if pos_count > 0:
        for cov_term in _coverage_terms(significant):
            span_mask = 0
            for match in re.finditer(re.escape(cov_term), significant):
                span_mask |= ((1 << (match.end() - match.start())) - 1) << match.start()
            span_mask &= pos_mask
            if span_mask:
                cov_terms.append((cov_term, span_mask))

    raw_needles = ([query_lower] if query_lower else []) + terms + [ct for ct, _ in cov_terms]
    if pos_count == 0 and query_lower_full:
        raw_needles.append(query_lower_full)
    all_needles = list(dict.fromkeys(raw_needles))
    if not all_needles:
        return []

    needle_hits: dict[str, set[int]] = {}
    for needle in all_needles:
        runs = _CJK_BIGRAM_RUN_RE.findall(needle)
        if not runs:
            return None
        if len(needle) == 2 and len(runs) == 1 and len(runs[0]) == 2:
            arr = index.lookup(needle[0], needle[1])
            if arr is None:
                needle_hits[needle] = set()
            elif asset_type is None:
                needle_hits[needle] = set(arr.tolist())
            else:
                needle_hits[needle] = {i for i in arr.tolist() if all_docs[i][2] == asset_type}
        else:
            posting_arrays = []
            missing = False
            for run in runs:
                for pos_i in range(len(run) - 1):
                    arr = index.lookup(run[pos_i], run[pos_i + 1])
                    if arr is None:
                        missing = True
                        break
                    posting_arrays.append(arr)
                if missing:
                    break
            if missing or not posting_arrays:
                needle_hits[needle] = set()
                continue
            posting_arrays.sort(key=len)
            candidates = set(posting_arrays[0].tolist())
            for arr in posting_arrays[1:]:
                candidates.intersection_update(arr.tolist())
                if not candidates:
                    break
            if asset_type is None:
                needle_hits[needle] = {i for i in candidates if needle in all_docs[i][1].lower()}
            else:
                needle_hits[needle] = {
                    i for i in candidates
                    if all_docs[i][2] == asset_type and needle in all_docs[i][1].lower()
                }

    doc_scores: dict[int, float] = {}
    doc_matched: dict[int, list[str]] = {}
    if query_lower:
        for i in needle_hits[query_lower]:
            doc_scores[i] = 12.0
            doc_matched[i] = [query]
    for term, weight in weighted_terms:
        for i in needle_hits[term]:
            if i in doc_scores:
                doc_scores[i] += weight
                doc_matched[i].append(term)
            else:
                doc_scores[i] = weight
                doc_matched[i] = [term]

    results: list[tuple[str, float, list[str], float]] = []
    for i in sorted(doc_scores):
        score = doc_scores[i]
        if score <= 0.0:
            continue
        if query_lower and i in needle_hits[query_lower]:
            coverage = 1.0
        elif pos_count == 0:
            coverage = 1.0 if (query_lower_full and i in needle_hits[query_lower_full]) else 0.0
        else:
            hit_mask = 0
            for cov_term, span_mask in cov_terms:
                if i in needle_hits[cov_term]:
                    hit_mask |= span_mask
                    if hit_mask == pos_mask:
                        break
            coverage = hit_mask.bit_count() / pos_count
        results.append((all_docs[i][0], round(score, 3), list(dict.fromkeys(doc_matched[i])), coverage))
    return results


@dataclass(slots=True)
class _EmbeddingIndex:
    version: tuple[int, int, int]
    asset_ids: tuple[str, ...]
    asset_types: tuple[str, ...]
    asset_ids_set: frozenset[str]
    asset_to_rows: dict[str, tuple[int, ...]]
    is_video: Any
    is_doc: Any
    base_thresholds: Any
    raw_f32: Any
    norms_f64: Any
    inv_norms_f32: Any
    extreme_norm_mask: Any
    has_extreme_norms: bool
    invalid_dim_indices: frozenset[int]
    invalid_value_indices: frozenset[int]
    zero_norm_indices: frozenset[int]


def _get_embedding_index(db: Database, version: tuple[int, int, int]) -> _EmbeddingIndex:
    cached = db._embedding_cache
    if cached is not None and cached.version == version:
        return cached
    rows = db.compatible_embedding_blobs(
        model=EMBEDDING_MODEL,
        model_revision=EMBEDDING_REVISION,
        dimensions=DIMENSIONS,
        image_namespace=EMBEDDING_NAMESPACE,
        image_prompt=EMBEDDING_PROMPT,
        video_namespace=VIDEO_EMBEDDING_NAMESPACE,
        video_prompt=VIDEO_EMBEDDING_PROMPT,
        doc_namespace=DOC_EMBEDDING_NAMESPACE,
        doc_prompt=DOC_EMBEDDING_PROMPT,
    )
    if not rows:
        index = _EmbeddingIndex(
            version=version,
            asset_ids=(),
            asset_types=(),
            asset_ids_set=frozenset(),
            asset_to_rows={},
            is_video=None,
            is_doc=None,
            base_thresholds=None,
            raw_f32=None,
            norms_f64=None,
            inv_norms_f32=None,
            extreme_norm_mask=None,
            has_extreme_norms=False,
            invalid_dim_indices=frozenset(),
            invalid_value_indices=frozenset(),
            zero_norm_indices=frozenset(),
        )
        db._embedding_cache = index
        return index

    import numpy as np

    n = len(rows)
    expected_bytes = DIMENSIONS * 4
    asset_ids_list: list[str] = []
    namespaces_list: list[str] = []
    asset_types_list: list[str] = []
    asset_to_rows_mut: dict[str, list[int]] = {}
    invalid_dim: set[int] = set()
    blobs: list[bytes] = []
    zero_blob = b"\x00" * expected_bytes

    for row_idx, (asset_id, namespace, blob, asset_type) in enumerate(rows):
        asset_ids_list.append(asset_id)
        namespaces_list.append(namespace)
        asset_types_list.append(asset_type)
        asset_to_rows_mut.setdefault(asset_id, []).append(row_idx)
        if len(blob) != expected_bytes:
            invalid_dim.add(row_idx)
            blobs.append(zero_blob)
        else:
            blobs.append(blob)

    raw_f32 = np.frombuffer(b"".join(blobs), dtype=np.float32).reshape(n, DIMENSIONS)
    norms_f64 = np.empty(n, dtype=np.float64)
    invalid_val: set[int] = set()
    zero_norm: set[int] = set()

    for start in range(0, n, 1024):
        end = min(start + 1024, n)
        chunk = raw_f32[start:end].astype(np.float64)
        finite_rows = np.isfinite(chunk).all(axis=1)
        if not finite_rows.all():
            for offset in np.flatnonzero(~finite_rows):
                row_idx = start + int(offset)
                if row_idx not in invalid_dim:
                    invalid_val.add(row_idx)
            chunk = np.where(np.isfinite(chunk), chunk, 0.0)
        chunk_norms = np.linalg.norm(chunk, axis=1)
        norms_f64[start:end] = chunk_norms
        for offset in np.flatnonzero(chunk_norms == 0.0):
            row_idx = start + int(offset)
            if row_idx not in invalid_dim and row_idx not in invalid_val:
                zero_norm.add(row_idx)

    if invalid_val:
        raw_f32 = raw_f32.copy()
        for row_idx in invalid_val:
            raw_f32[row_idx] = 0.0

    safe_norms = np.where(norms_f64 > 0.0, norms_f64, 1.0)
    inv_norms_f32 = (1.0 / safe_norms).astype(np.float32)
    extreme_norm_mask = (norms_f64 < 1e-15) | (norms_f64 > 1e15)
    is_video = np.fromiter(
        (ns == VIDEO_EMBEDDING_NAMESPACE for ns in namespaces_list),
        dtype=bool,
        count=n,
    )
    is_doc = np.fromiter(
        (ns == DOC_EMBEDDING_NAMESPACE for ns in namespaces_list),
        dtype=bool,
        count=n,
    )
    base_thresholds = np.where(
        is_video,
        MIN_VIDEO_SIMILARITY,
        np.where(is_doc, MIN_UNCORROBORATED_DOC_SIMILARITY, MIN_UNCORROBORATED_VISUAL_SIMILARITY),
    )
    asset_ids = tuple(asset_ids_list)
    index = _EmbeddingIndex(
        version=version,
        asset_ids=asset_ids,
        asset_types=tuple(asset_types_list),
        asset_ids_set=frozenset(asset_ids),
        asset_to_rows={aid: tuple(indices) for aid, indices in asset_to_rows_mut.items()},
        is_video=is_video,
        is_doc=is_doc,
        base_thresholds=base_thresholds,
        raw_f32=raw_f32,
        norms_f64=norms_f64,
        inv_norms_f32=inv_norms_f32,
        extreme_norm_mask=extreme_norm_mask,
        has_extreme_norms=bool(extreme_norm_mask.any()),
        invalid_dim_indices=frozenset(invalid_dim),
        invalid_value_indices=frozenset(invalid_val),
        zero_norm_indices=frozenset(zero_norm),
    )
    db._embedding_cache = index
    return index


def _validate_candidates(
    index: _EmbeddingIndex,
    candidate_indices: list[int] | None,
    query_dim: int,
) -> None:
    if query_dim != DIMENSIONS:
        raise ValueError("Query and image embedding dimensions differ")
    if candidate_indices is None:
        if index.invalid_dim_indices:
            raise ValueError("Query and image embedding dimensions differ")
        if index.invalid_value_indices:
            raise ValueError("Embedding contains invalid values")
        if index.zero_norm_indices:
            raise ValueError("Embedding has zero length")
        return
    if index.invalid_dim_indices and any(i in index.invalid_dim_indices for i in candidate_indices):
        raise ValueError("Query and image embedding dimensions differ")
    if index.invalid_value_indices and any(i in index.invalid_value_indices for i in candidate_indices):
        raise ValueError("Embedding contains invalid values")
    if index.zero_norm_indices and any(i in index.zero_norm_indices for i in candidate_indices):
        raise ValueError("Embedding has zero length")


def _score_embeddings(
    index: _EmbeddingIndex,
    candidate_indices: list[int] | None,
    query_vector: list[float],
    supported_text_ids: set[str],
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    if candidate_indices is not None and not candidate_indices:
        return [], []
    _validate_candidates(index, candidate_indices, len(query_vector))

    import numpy as np

    query_f64 = np.asarray(query_vector, dtype=np.float64)
    query_f32 = query_f64.astype(np.float32)

    thresholds = index.base_thresholds
    if supported_text_ids:
        thresholds = thresholds.copy()
        for asset_id in supported_text_ids:
            for row_idx in index.asset_to_rows.get(asset_id, ()):
                if index.is_doc[row_idx]:
                    thresholds[row_idx] = MIN_DOC_SIMILARITY
                elif not index.is_video[row_idx]:
                    thresholds[row_idx] = MIN_VISUAL_SIMILARITY

    if candidate_indices is None:
        sims_f32 = (index.raw_f32 @ query_f32) * index.inv_norms_f32
        verify_mask = (sims_f32 >= thresholds - _FLOAT32_BOUNDARY_MARGIN) | ~np.isfinite(sims_f32)
        if index.has_extreme_norms:
            verify_mask |= index.extreme_norm_mask
        verify_rows = np.flatnonzero(verify_mask)
        verify_thresholds = thresholds[verify_rows]
    else:
        idx_arr = np.asarray(candidate_indices, dtype=np.intp)
        if len(idx_arr) * 8 >= len(index.asset_ids):
            sims_f32 = ((index.raw_f32 @ query_f32) * index.inv_norms_f32)[idx_arr]
        else:
            sims_f32 = (index.raw_f32[idx_arr] @ query_f32) * index.inv_norms_f32[idx_arr]
        thresholds = thresholds[idx_arr]
        verify_mask = (sims_f32 >= thresholds - _FLOAT32_BOUNDARY_MARGIN) | ~np.isfinite(sims_f32)
        if index.has_extreme_norms:
            verify_mask |= index.extreme_norm_mask[idx_arr]
        verify_pos = np.flatnonzero(verify_mask)
        verify_rows = idx_arr[verify_pos]
        verify_thresholds = thresholds[verify_pos]

    if len(verify_rows) == 0:
        return [], []

    sub = index.raw_f32[verify_rows].astype(np.float64)
    sub /= index.norms_f64[verify_rows, None]
    exact_sims = sub @ query_f64

    visual_best: dict[str, float] = {}
    video_best: dict[str, float] = {}
    doc_best: dict[str, float] = {}
    for pos in np.flatnonzero(exact_sims >= verify_thresholds):
        row_idx = int(verify_rows[pos])
        asset_id = index.asset_ids[row_idx]
        similarity = float(exact_sims[pos])
        if index.is_doc[row_idx]:
            if similarity > doc_best.get(asset_id, -2.0):
                doc_best[asset_id] = similarity
        elif index.is_video[row_idx]:
            if similarity > video_best.get(asset_id, -2.0):
                video_best[asset_id] = similarity
        else:
            if similarity > visual_best.get(asset_id, -2.0):
                visual_best[asset_id] = similarity

    # Both `video-retrieval-v1` and `doc-retrieval-v1` encode text summaries;
    # avoid double-counting a video across both semantic RRF lists when it has both.
    for asset_id, similarity in video_best.items():
        if asset_id in doc_best:
            if similarity > doc_best[asset_id]:
                doc_best[asset_id] = similarity
        elif similarity > visual_best.get(asset_id, -2.0):
            visual_best[asset_id] = similarity

    visual_ranked = [
        {"asset_id": asset_id, "score": similarity, "visual_similarity": similarity}
        for asset_id, similarity in visual_best.items()
    ]
    doc_ranked = [
        {"asset_id": asset_id, "score": similarity, "doc_similarity": similarity}
        for asset_id, similarity in doc_best.items()
    ]
    return visual_ranked, doc_ranked


def standalone_cjk_terms(text: str) -> list[str]:
    """Extract isolated 1-char CJK content tokens (e.g. 猫/狗/水) left after filler separation."""
    return list(dict.fromkeys(
        ch for ch in _STANDALONE_CJK_RE.findall(text)
        if ch not in _STANDALONE_CJK_STOP
    ))


def _coverage_terms(significant: str) -> list[str]:
    return list(dict.fromkeys([
        *(term for term in fallback_terms(significant) if len(term) >= 2),
        *standalone_cjk_terms(significant),
    ]))


def text_coverage(query: str, text: str) -> float:
    query_lower = query.lower()
    query_trimmed = query_lower.strip()
    if query_trimmed and query_trimmed in text:
        return 1.0
    significant = _STOPWORDS_RE.sub(" ", query_lower)
    positions = {index for index, character in enumerate(significant) if character.isalnum()}
    if not positions:
        return 1.0 if query_lower in text else 0.0
    covered: set[int] = set()
    for term in _coverage_terms(significant):
        if term not in text:
            continue
        for match in re.finditer(re.escape(term), significant):
            covered.update(range(match.start(), match.end()))
    return len(covered & positions) / len(positions)


def fallback_terms(query: str) -> list[str]:
    normalized = query.lower().strip()
    chunks = _CHUNK_RE.findall(normalized)
    chinese_ngrams: list[str] = []
    for chunk in chunks:
        if not _CJK_FULL_RE.fullmatch(chunk):
            continue
        for size in (3, 2):
            if len(chunk) > size:
                chinese_ngrams.extend(chunk[index:index + size] for index in range(len(chunk) - size + 1))
    return list(dict.fromkeys([normalized, *chunks, *chinese_ngrams]))


def query_terms(query: str) -> list[str]:
    """Extract lexical search terms after dropping conversational filler words."""
    cleaned = " ".join(_STOPWORDS_RE.sub(" ", query.lower()).split())
    if cleaned:
        terms = [term for term in fallback_terms(cleaned) if len(term.strip()) >= 2]
        combined = list(dict.fromkeys([*terms, *standalone_cjk_terms(cleaned)]))
        if combined:
            return combined
    return [term for term in fallback_terms(query) if len(term.strip()) >= 2]


def _fts_quote(term: str) -> str:
    return '"' + term.replace('"', '""') + '"'


def fts_candidate_query(
    query_lower: str,
    terms: list[str],
    identifiers: list[str],
    requested_types: set[str],
) -> str | None:
    """Build a zero-false-negative SQLite FTS5 trigram query, or None to fall back to full scan."""
    if identifiers:
        if all(len(tok) >= 3 and "\x00" not in tok for tok in identifiers):
            return " AND ".join(_fts_quote(tok) for tok in dict.fromkeys(identifiers))
        return None
    if requested_types:
        return None
    candidates = [c for c in dict.fromkeys(([query_lower] if query_lower else []) + terms) if c]
    if not candidates:
        return None
    if all(len(c) >= 3 and "\x00" not in c for c in candidates):
        return " OR ".join(_fts_quote(c) for c in candidates)
    return None


def score_lexical_docs(
    query: str,
    terms: list[str],
    requested_types: list[str],
    docs: list[tuple[str, str, str]],
) -> list[tuple[str, float, list[str], float]]:
    query_lower_full = query.lower()
    query_lower = query_lower_full.strip()
    identifiers = _IDENT_RE.findall(query_lower)
    requested_type_set = set(requested_types)
    weighted_terms = [(term, max(1.0, 5.0 - index * 0.15)) for index, term in enumerate(terms)]

    significant = _STOPWORDS_RE.sub(" ", query_lower_full)
    pos_mask = 0
    pos_count = 0
    for index, character in enumerate(significant):
        if character.isalnum():
            pos_mask |= 1 << index
            pos_count += 1
    cov_terms: list[tuple[str, int]] = []
    if pos_count > 0:
        for cov_term in _coverage_terms(significant):
            span_mask = 0
            for match in re.finditer(re.escape(cov_term), significant):
                span_mask |= ((1 << (match.end() - match.start())) - 1) << match.start()
            span_mask &= pos_mask
            if span_mask:
                cov_terms.append((cov_term, span_mask))

    results: list[tuple[str, float, list[str], float]] = []
    for asset_id, search_text, asset_type in docs:
        text = search_text.lower()
        if identifiers and not all(token in text for token in identifiers):
            continue
        matched: list[str] = []
        score = 0.0
        if query_lower and query_lower in text:
            score += 12.0
            matched.append(query)
        for term, weight in weighted_terms:
            if term in text:
                score += weight
                matched.append(term)
        if requested_type_set and asset_type in requested_type_set:
            score += 2.0
        if score <= 0.0:
            continue
        if query_lower and query_lower in text:
            coverage = 1.0
        elif pos_count == 0:
            coverage = 1.0 if query_lower_full in text else 0.0
        else:
            hit_mask = 0
            for cov_term, span_mask in cov_terms:
                if cov_term in text:
                    hit_mask |= span_mask
                    if hit_mask == pos_mask:
                        break
            coverage = hit_mask.bit_count() / pos_count
        results.append((asset_id, round(score, 3), list(dict.fromkeys(matched)), coverage))
    return results


def search(
    db: Database,
    query: str,
    *,
    limit: int = 20,
    expand: bool = False,
    hybrid: bool = True,
    asset_type: str | None = None,
) -> dict[str, Any]:
    query = query.strip()
    if not query:
        return {"query": query, "plan": {"terms": [], "retrieval": "lexical"}, "results": []}
    plan: dict[str, Any] = {"terms": query_terms(query), "asset_types": [], "intent": query}
    if expand:
        try:
            expanded = QwenClient().expand_query(query)
            terms = [str(term).strip().lower() for term in expanded.get("terms", []) if str(term).strip()]
            plan = expanded
            plan["terms"] = list(dict.fromkeys([query.lower(), *terms, *query_terms(query)]))
        except Exception as error:
            plan["expansion_error"] = str(error)

    terms = [
        term for term in plan.get("terms", [])
        if len(term.strip()) >= 2 or (len(term.strip()) == 1 and _CJK_FULL_RE.fullmatch(term.strip()))
    ]
    requested_types = {str(value) for value in plan.get("asset_types", [])}
    query_lower = query.lower().strip()
    identifiers = _IDENT_RE.findall(query_lower)
    fts_query = fts_candidate_query(query_lower, terms, identifiers, requested_types)

    cache_version = db.cache_version()
    use_fts = False
    documents: dict[str, Any] = {}
    searchable_count = 0
    if fts_query is not None:
        try:
            fts_rows = db.search_docs_fts(fts_query, asset_type=asset_type)
            documents = {row["asset_id"]: row for row in fts_rows}
            searchable_count = db.searchable_count(
                include_unindexed=hybrid,
                asset_type=asset_type,
                version=cache_version,
            )
            use_fts = True
        except sqlite3.OperationalError:
            use_fts = False

    scored_rows: list[tuple[str, float, list[str], float]] | None = None
    if not use_fts:
        all_documents, all_docs = db.cached_search_docs(include_unindexed=hybrid, version=cache_version)
        if asset_type is None:
            documents = all_documents
        else:
            documents = {doc[0]: all_documents[doc[0]] for doc in all_docs if doc[2] == asset_type}
        searchable_count = len(documents)
        if not identifiers and not requested_types and _CJK_BIGRAM_RUN_RE.search(query_lower):
            cjk_index = _get_cjk_bigram_index(
                db,
                include_unindexed=hybrid,
                version=cache_version,
                all_docs=all_docs,
            )
            if cjk_index is not None:
                scored_rows = _score_lexical_cjk_indexed(
                    query,
                    terms,
                    requested_types,
                    all_docs,
                    cjk_index,
                    asset_type=asset_type,
                )
        if scored_rows is None:
            docs = all_docs if asset_type is None else [doc for doc in all_docs if doc[2] == asset_type]
            scored_rows = score_lexical_docs(query, terms, sorted(requested_types), docs)
    else:
        docs = [(row["asset_id"], row["search_text"], row["asset_type"]) for row in documents.values()]
        scored_rows = score_lexical_docs(query, terms, sorted(requested_types), docs)
    lexical: list[dict[str, Any]] = []
    for asset_id, score, matched_terms, coverage in scored_rows:
        row = documents[asset_id]
        lexical.append(
            {
                "asset_id": asset_id,
                "score": score,
                "matched_terms": matched_terms,
                "text_coverage": coverage,
                "asset_type": row["asset_type"],
                "short_caption": row["short_caption"],
                "captured_at": row["captured_at"],
                "filename": row["filename"],
                "thumbnail_path": row["thumbnail_path"],
            }
        )
    lexical.sort(key=lambda item: (item.get("captured_at") or "", item["asset_id"]), reverse=True)
    lexical.sort(key=lambda item: -item["score"])
    strong_text_ids = {item["asset_id"] for item in lexical if item["text_coverage"] >= MIN_TEXT_COVERAGE}
    supported_text_ids = {item["asset_id"] for item in lexical if item["text_coverage"] >= MIN_VISUAL_TEXT_COVERAGE}
    results = [item for item in lexical if item["asset_id"] in strong_text_ids]
    plan["retrieval"] = "lexical"
    plan["embedding_count"] = 0
    plan["searchable_count"] = searchable_count
    if hybrid:
        index = _get_embedding_index(db, cache_version)
        if not index.asset_ids:
            vector_indices: list[int] | None = []
            vector_count = 0
        elif use_fts:
            if asset_type is None:
                vector_indices = None
                vector_count = len(index.asset_ids_set)
            else:
                vector_indices = [i for i, kind in enumerate(index.asset_types) if kind == asset_type]
                vector_count = len({index.asset_ids[i] for i in vector_indices})
        else:
            if asset_type is None and index.asset_ids_set <= documents.keys():
                vector_indices = None
                vector_count = len(index.asset_ids_set)
            else:
                vector_indices = [i for i, aid in enumerate(index.asset_ids) if aid in documents]
                vector_count = len({index.asset_ids[i] for i in vector_indices})
        plan["embedding_count"] = vector_count
        if vector_count:
            try:
                query_vector = normalized(list(embed_query(query)))
                if not identifiers:
                    candidate_indices = vector_indices
                elif use_fts:
                    allowed_set = None if vector_indices is None else {index.asset_ids[i] for i in vector_indices}
                    candidate_indices = []
                    for aid, doc in documents.items():
                        if allowed_set is not None and aid not in allowed_set:
                            continue
                        text_lower = doc["search_text"].lower()
                        if all(token in text_lower for token in identifiers):
                            candidate_indices.extend(index.asset_to_rows.get(aid, ()))
                else:
                    row_iter = range(len(index.asset_ids)) if vector_indices is None else vector_indices
                    candidate_indices = [
                        i for i in row_iter
                        if all(token in documents[index.asset_ids[i]]["search_text"].lower() for token in identifiers)
                    ]
                visual_ranked, doc_ranked = _score_embeddings(index, candidate_indices, query_vector, supported_text_ids)
                visual_ranked.sort(key=lambda item: (-item["score"], item["asset_id"]))
                doc_ranked.sort(key=lambda item: (-item["score"], item["asset_id"]))
                eligible = (
                    strong_text_ids
                    | {item["asset_id"] for item in visual_ranked}
                    | {item["asset_id"] for item in doc_ranked}
                )
                results = [
                    item for item in merge_rankings(lexical, visual_ranked, FUSION_CANDIDATES, doc=doc_ranked)
                    if item["asset_id"] in eligible
                ]
                plan["retrieval"] = "hybrid"
            except Exception as error:
                plan["embedding_error"] = f"{type(error).__name__}: {error}"

    if use_fts and results:
        missing_ids = [result["asset_id"] for result in results[:limit] if result["asset_id"] not in documents]
        if missing_ids:
            for row in db.search_docs_by_ids(missing_ids, include_unindexed=hybrid, asset_type=asset_type):
                documents[row["asset_id"]] = row

    top_results = results[:limit]
    artifacts_by_id = db.active_artifacts_batch(
        [result["asset_id"] for result in top_results],
        "annotation",
    )
    output = []
    for result in top_results:
        row = documents[result["asset_id"]]
        artifact = artifacts_by_id.get(row["asset_id"])
        output.append({
            **result,
            "asset_type": row["asset_type"], "short_caption": row["short_caption"],
            "captured_at": row["captured_at"], "filename": row["filename"],
            "thumbnail_path": row["thumbnail_path"], "file_path": row["file_path"],
            "width": row["width"], "height": row["height"],
            "model": artifact["model"] if artifact else None,
            "annotation": artifact["data"] if artifact else None,
            "match_evidence": {
                "text_matched": result.get("text_coverage", 0) > 0,
                "visual_matched": (
                    result.get("visual_similarity") is not None
                    or result.get("doc_similarity") is not None
                ),
                "is_video": row["asset_type"] == "video",
            },
        })
    plan["match_status"] = "none" if not output else "matches" if (
        output[0].get("text_coverage", 0) >= 0.8
        or output[0].get("visual_similarity", 0) >= 0.5
        or output[0].get("doc_similarity", 0) >= MIN_STRONG_DOC_SIMILARITY
    ) else "possible"
    return {"query": query, "plan": plan, "results": output}


def merge_rankings(
    lexical: list[dict],
    visual: list[dict],
    limit: int,
    *,
    doc: list[dict] | None = None,
) -> list[dict]:
    """Fuse ranks rather than adding incompatible lexical and cosine scores."""
    combined: dict[str, dict] = {}
    rankings: tuple[list[dict], ...] = (lexical[:limit], visual[:limit], (doc or [])[:limit])
    for ranking in rankings:
        for rank, item in enumerate(ranking, 1):
            result = combined.setdefault(item["asset_id"], {
                "asset_id": item["asset_id"], "score": 0.0, "matched_terms": [],
            })
            result["score"] += 1.0 / (60 + rank)
            if "matched_terms" in item:
                result["matched_terms"] = item["matched_terms"]
                result["text_coverage"] = item.get("text_coverage", 0)
            if "visual_similarity" in item:
                result["visual_similarity"] = item["visual_similarity"]
            if "doc_similarity" in item:
                result["doc_similarity"] = item["doc_similarity"]
    results = sorted(combined.values(), key=lambda item: (-item["score"], item["asset_id"]))
    # Preserve the existing benchmark's strong lexical match ahead of visual lookalikes.
    if lexical and (len(lexical) == 1 or lexical[0]["score"] >= LEXICAL_CONFIDENCE_RATIO * lexical[1]["score"]):
        preferred = lexical[0]["asset_id"]
        results.sort(key=lambda item: item["asset_id"] != preferred)
    return results

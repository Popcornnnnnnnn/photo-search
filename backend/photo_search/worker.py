from __future__ import annotations

import fcntl
import json
import os
import signal
import sqlite3
import subprocess
import threading
import time
from datetime import datetime, timedelta, timezone
from typing import Any

from .config import (
    APP_HOME,
    DATABASE_PATH,
    IMPORT_DIR,
    SKIP_RETRY_HOURS,
    WORKER_BATCH_SIZE,
    WORKER_STATUS_PATH,
    ensure_app_dirs,
)
from .cleanup_previews import prune_superseded_previews
from .db import Database
from .geo import backfill_locations
from .indexer import index_assets, pending_annotation_assets
from .native import export_library_photos
from .qwen import ModelProviderError, QwenClient
from .providers import ModelProvider, load_fallback_provider, load_indexing_schedule, load_provider
from .local_model import (
    ensure_local_model,
    in_time_window,
    indexing_window_decision,
    load_indexing_override,
    local_model_state,
    save_indexing_override,
    unload_local_model,
    uses_lm_studio,
)
from .sources import import_photos_manifest
from .embedding_worker import load_embedding_status, pending_embedding_count, run_embedding_batch
from .embeddings import (
    DIMENSIONS,
    DOC_EMBEDDING_NAMESPACE,
    DOC_EMBEDDING_PROMPT,
    EMBEDDING_MODEL,
    EMBEDDING_REVISION,
    embedding_count,
    index_doc_embeddings,
    unload_query_embedder,
)
from .sync_store import publish_sync_if_enabled


LOCK_PATH = APP_HOME / "worker.lock"
PID_PATH = APP_HOME / "worker.pid"
WORKER_LAUNCHD_LABEL = "com.popcornnn.photo-search.worker"
FULL_IMPORT_DIR = IMPORT_DIR / "photos-full"
PHOTO_SOURCE_KINDS = {"apple-photos-full"}
_STATUS_LOCK = threading.Lock()


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def load_worker_status() -> dict[str, Any]:
    if not WORKER_STATUS_PATH.is_file():
        return {
            "status": "not_started",
            "stage": "idle",
            "message": "The full-library worker has not started yet.",
        }
    try:
        state = json.loads(WORKER_STATUS_PATH.read_text(encoding="utf-8"))
        if state.get("status") == "running" and state.get("stage") == "exporting":
            state["exported_previews"] = sum(1 for _ in FULL_IMPORT_DIR.glob("*.jpg"))
        return state
    except (OSError, json.JSONDecodeError) as error:
        return {"status": "unknown", "stage": "status", "message": str(error)}


def write_worker_status(state: dict[str, Any]) -> None:
    with _STATUS_LOCK:
        ensure_app_dirs()
        payload = {**state, "updated_at": now_iso()}
        temporary = WORKER_STATUS_PATH.with_name(f"{WORKER_STATUS_PATH.name}.{os.getpid()}.tmp")
        temporary.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        os.chmod(temporary, 0o600)
        os.replace(temporary, WORKER_STATUS_PATH)


def start_heartbeat(state: dict[str, Any], interval: float = 30):
    """Keep a long local transcription/model call distinct from a stopped worker."""
    stopped = threading.Event()

    def pulse():
        while not stopped.wait(interval):
            if state.get("status") == "running":
                try:
                    write_worker_status(state)
                except OSError:
                    # The main path also writes and reports a status-file failure.
                    pass

    thread = threading.Thread(target=pulse, name="photo-search-worker-heartbeat", daemon=True)
    thread.start()

    def stop():
        stopped.set()
        thread.join(timeout=1)

    return stop


def update_rate(state: dict[str, Any], annotated: int) -> None:
    state.setdefault("index_started_at", now_iso())
    state.setdefault("index_start_annotated", annotated)
    started = datetime.fromisoformat(str(state["index_started_at"]))
    elapsed = max(0.001, (datetime.now(timezone.utc) - started).total_seconds())
    processed = max(0, annotated - int(state["index_start_annotated"]))
    if processed == 0:
        return
    per_second = processed / elapsed
    remaining = max(0, int(state.get("library_images", annotated)) - annotated)
    state["rate_per_hour"] = round(per_second * 3600, 1)
    state["eta_at"] = (datetime.now(timezone.utc) + timedelta(seconds=remaining / per_second)).isoformat()


def _confirm_model_reachable(provider: ModelProvider, attempts: int = 3) -> None:
    """Verify the private model answers before spending a batch on it.

    A single probe is unreliable here: the tunnel to the 4090 accepts the TCP
    connection and then sometimes never answers, while the model service is
    healthy. Retrying keeps one unlucky sample from pausing indexing for the
    full retry interval.
    """
    last_error: Exception | None = None
    for _ in range(attempts):
        try:
            models = QwenClient(provider).models()
            if not any(item.get("id") == provider.model for item in models.get("data", [])):
                raise ModelProviderError(f"The provider does not offer the configured model {provider.model!r}.")
            return
        except Exception as error:
            last_error = error
    raise last_error if last_error is not None else ModelProviderError("model unreachable")


def sync_due(state: dict[str, Any]) -> bool:
    try:
        last_sync = datetime.fromisoformat(str(state["last_sync_at"]))
        return (datetime.now(timezone.utc) - last_sync).total_seconds() >= 300
    except (KeyError, TypeError, ValueError):
        return True


def select_processing_provider(preferred: ModelProvider, fallback: ModelProvider | None,
                               state: dict[str, Any]) -> ModelProvider:
    state["requested_provider_id"] = preferred.id
    state.pop("fallback_reason", None)
    if fallback is None:
        return preferred
    # A remote fallback is allowed only through the explicit app-owned ChatGPT grant.
    if not uses_lm_studio(fallback) and fallback.kind != "chatgpt":
        raise ValueError("The fallback provider must be local LM Studio or a connected ChatGPT account.")
    state.update(status="running", stage="checking_model",
                 message=f"Checking preferred provider {preferred.name}.")
    write_worker_status(state)
    try:
        _confirm_model_reachable(preferred)
        return preferred
    except ModelProviderError as error:
        state["fallback_reason"] = str(error)
        if fallback.kind == "chatgpt":
            _confirm_model_reachable(fallback, attempts=1)
        return fallback


def _record_worker_sync(db: Database, state: dict[str, Any]) -> None:
    try:
        summary = publish_sync_if_enabled(db)
    except Exception as error:
        state["sync_error"] = f"{type(error).__name__}: {error}"
        return
    if summary is not None:
        state.pop("sync_error", None)
        state["sync_status"] = summary.get("status")
        state["sync_seq"] = summary.get("seq")


def run_full_library_worker() -> dict[str, Any]:
    ensure_app_dirs()
    with LOCK_PATH.open("a+") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"status": "already_running", "stage": "lock"}

        state = load_worker_status()
        provider = load_provider()
        state.setdefault("started_at", now_iso())
        state.pop("last_error", None)
        state.pop("next_retry_at", None)
        stop_heartbeat = start_heartbeat(state)
        try:
            PID_PATH.write_text(f"{os.getpid()}\n", encoding="utf-8")
            os.chmod(PID_PATH, 0o600)
            if load_indexing_override() == "paused":
                if uses_lm_studio(provider) and local_model_state(provider) != "unloaded":
                    unload_local_model(provider)
                state.update(
                    status="waiting",
                    stage="paused_manual",
                    message="Indexing is paused manually. Start Indexing Now to resume.",
                )
                state.pop("overnight_defer_reason", None)
                write_worker_status(state)
                return state
            if sync_due(state):
                state.update(status="running", stage="syncing", message="Checking Apple Photos for changed or deleted photos and videos.")
                write_worker_status(state)
                result = export_library_photos(FULL_IMPORT_DIR, 1_000_000, "all")
                state.update(stage="importing", message="Updating changed Photos previews and source availability.")
                write_worker_status(state)
                with Database() as db:
                    imported = import_photos_manifest(
                        db, FULL_IMPORT_DIR / "manifest.jsonl", "apple-photos-full",
                        sampling_strategy="full-library-v1", snapshot=result,
                    )
                    pruned = prune_superseded_previews(db.conn, FULL_IMPORT_DIR, FULL_IMPORT_DIR / "manifest.jsonl")
                state.update(
                    full_import_complete=True, last_sync_at=now_iso(),
                    library_images=int(result.get("library_assets", result.get("library_images", imported))),
                    library_videos=int(result.get("library_videos", 0)), imported=imported,
                    export_failed=int(result.get("failed", 0)),
                    regenerated_previews=int(result.get("regenerated", 0)),
                    pruned_previews=pruned,
                )
            # Visual indexing is independent of annotation-provider availability.
            if pending_embedding_count():
                state.update(status="running", stage="embedding", message="Filling photo and video vectors for the pinned local encoder.")
                write_worker_status(state)
                run_embedding_batch()

            with Database() as db:
                retry_before = (
                    datetime.now(timezone.utc) - timedelta(hours=SKIP_RETRY_HOURS)
                ).isoformat()
                released_skips = db.release_processing_skips("index", retry_before)
                counts = db.pipeline_counts("apple-photos-full")
                pending = pending_annotation_assets(
                    db,
                    provider,
                    source_kinds=PHOTO_SOURCE_KINDS,
                )
            if pending:
                selected = select_processing_provider(provider, load_fallback_provider(), state)
                if selected != provider:
                    provider = selected
                    # Fallback profiles can have a different reprocessing policy.
                    with Database() as db:
                        pending = pending_annotation_assets(
                            db, provider, source_kinds=PHOTO_SOURCE_KINDS,
                        )
            state.update(
                pending=len(pending),
                batch_size=WORKER_BATCH_SIZE,
                auto_retried_skips=released_skips,
                provider_id=provider.id,
                provider_name=provider.name,
                provider_model=provider.model,
                **counts,
            )
            write_worker_status(state)

            visual = load_embedding_status()
            # Match the library denominator and publish newly imported/embedded
            # changes to reader Macs before any annotation defer/early-return.
            with Database() as db:
                try:
                    geo_summary = backfill_locations(
                        db,
                        export_photos_gps=False,
                        include_files=False,
                        limit_geocode=25,
                    )
                    state["locations_resolved_cells"] = geo_summary["apple_resolved_cells"]
                    state["locations_remaining_cells"] = geo_summary["remaining_cells"]
                except Exception as error:
                    state["locations_error"] = f"{type(error).__name__}: {error}"
                try:
                    pending_docs = db.doc_embedding_pending(
                        namespace=DOC_EMBEDDING_NAMESPACE,
                        model=EMBEDDING_MODEL,
                        revision=EMBEDDING_REVISION,
                        prompt=DOC_EMBEDDING_PROMPT,
                        dimensions=DIMENSIONS,
                        count=True,
                    )
                    if isinstance(pending_docs, int) and pending_docs > 0:
                        try:
                            doc_summary = index_doc_embeddings(
                                db,
                                limit=WORKER_BATCH_SIZE,
                                progress=lambda *a, **kw: None,
                            )
                        finally:
                            unload_query_embedder()
                        if not doc_summary.get("busy"):
                            state["doc_embedded"] = doc_summary.get("total", 0)
                            state["doc_embedding_pending"] = doc_summary.get("pending", 0)
                            state.pop("doc_embedding_error", None)
                except Exception as error:
                    state["doc_embedding_error"] = f"{type(error).__name__}: {error}"
                embedded = embedding_count(db, source_kind="apple-photos-full")
                _record_worker_sync(db, state)
            state.update(embeddings=visual.get("status"), embedded=embedded,
                         embedding_pending=pending_embedding_count(), embedding_error=visual.get("error"))

            schedule = load_indexing_schedule()
            if not pending:
                if load_indexing_override() == "run_now":
                    save_indexing_override("auto")
                if uses_lm_studio(provider):
                    unload_local_model(provider)
                state.pop("overnight_defer_reason", None)
                completed_status = "complete_with_errors" if counts["skipped"] else "complete"
                visual_pending = state.get("embedding_pending") != 0 or bool(state.get("embedding_error"))
                state.update(
                    status="waiting" if visual_pending else completed_status,
                    stage="embedding" if visual_pending else "complete",
                    message=("Text indexing is up to date; visual indexing will continue in scheduled batches."
                             if visual_pending else "Photo index is up to date. The next scheduled run will check for new Photos."),
                    finished_at=None if visual_pending else now_iso(),
                )
                write_worker_status(state)
                return state

            # An idle scheduled check must not reload a manually offloaded model,
            # and overnight-only gating keeps the 27B model unloaded during daytime work.
            if uses_lm_studio(provider):
                allowed, reason = indexing_window_decision(schedule)
                if not allowed:
                    unload_local_model(provider)
                    window_label = f"{schedule.start_hour:02d}:00–{schedule.end_hour:02d}:00"
                    noun = "photo" if len(pending) == 1 else "photos"
                    state.update(
                        status="waiting",
                        stage="scheduled_overnight",
                        message=(
                            f"Scheduled for overnight idle indexing ({window_label}). "
                            f"{len(pending)} {noun} queued. {reason}"
                        ),
                        overnight_defer_reason=reason,
                    )
                    write_worker_status(state)
                    return state
                state.pop("overnight_defer_reason", None)
                state.update(status="running", stage="loading_model",
                             message=f"Loading {provider.model} locally.")
                write_worker_status(state)
                ensure_local_model(provider)

            state.update(
                status="running",
                stage="checking_model",
                message=f"Preparing {provider.name} before indexing.",
            )
            write_worker_status(state)
            _confirm_model_reachable(provider)

            with Database() as db:
                counts = db.pipeline_counts("apple-photos-full")
                update_rate(state, counts["annotated"])
                state.update(
                    status="running",
                    stage="indexing",
                    message="Indexing photos and videos, including local speech recognition.",
                    **counts,
                )
                write_worker_status(state)

                def progress(message: str) -> None:
                    current_counts = db.pipeline_counts("apple-photos-full")
                    update_rate(state, current_counts["annotated"])
                    state.update(message=message, **current_counts)
                    write_worker_status(state)
                    print(message, flush=True)

                index_assets(
                    db,
                    limit=WORKER_BATCH_SIZE,
                    source_kinds=PHOTO_SOURCE_KINDS,
                    halt_on_error=True,
                    pending_only=True,
                    provider=provider,
                    progress=progress,
                    should_stop=lambda: load_indexing_override() == "paused",
                )
                counts = db.pipeline_counts("apple-photos-full")
                pending = pending_annotation_assets(
                    db,
                    provider,
                    source_kinds=PHOTO_SOURCE_KINDS,
                )
                _record_worker_sync(db, state)

            if uses_lm_studio(provider):
                still_allowed, _ = indexing_window_decision(schedule)
                if not pending or not still_allowed:
                    unload_local_model(provider)

            complete = not pending and state.get("embedding_pending") == 0 and not state.get("embedding_error")
            completed_status = "complete_with_errors" if counts["skipped"] else "complete"
            state.update(
                status=completed_status if complete else "waiting",
                stage="complete" if complete else "indexing" if pending else "embedding",
                message=(
                    "Photo index is up to date. The next scheduled run will check for new Photos."
                    if complete
                    else "This batch is complete; the scheduled worker will continue with the next batch."
                ),
                finished_at=now_iso() if complete else None,
                pending=len(pending),
                **counts,
            )
            write_worker_status(state)
            return state
        except Exception as error:
            retry_at = datetime.now(timezone.utc) + timedelta(minutes=10)
            state.update(
                status="waiting",
                stage=state.get("stage", "unknown"),
                message="Paused after an error; launchd will retry automatically.",
                last_error=f"{type(error).__name__}: {error}",
                next_retry_at=retry_at.isoformat(),
            )
            write_worker_status(state)
            raise
        finally:
            stop_heartbeat()
            PID_PATH.unlink(missing_ok=True)


def _is_worker_lock_held() -> bool:
    if not LOCK_PATH.exists():
        return False
    try:
        with LOCK_PATH.open("a+") as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return True
            fcntl.flock(handle, fcntl.LOCK_UN)
            return False
    except OSError:
        return False


def _stop_running_worker_process(timeout: float = 3.0) -> bool:
    if not _is_worker_lock_held():
        PID_PATH.unlink(missing_ok=True)
        return False
    if not PID_PATH.is_file():
        return False
    try:
        pid = int(PID_PATH.read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        PID_PATH.unlink(missing_ok=True)
        return False
    if pid <= 1 or pid == os.getpid():
        return False
    try:
        ps = subprocess.run(
            ["/bin/ps", "-p", str(pid), "-o", "uid=,args="],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        line = ps.stdout.strip()
        if ps.returncode != 0 or not line:
            PID_PATH.unlink(missing_ok=True)
            return False
        parts = line.split(None, 1)
        if len(parts) != 2 or int(parts[0]) != os.getuid():
            PID_PATH.unlink(missing_ok=True)
            return False
        command = parts[1]
        if "photo-search" not in command or "worker-run" not in command:
            PID_PATH.unlink(missing_ok=True)
            return False
    except (OSError, ValueError, subprocess.SubprocessError):
        return False

    try:
        subprocess.run(["/usr/bin/pkill", "-TERM", "-u", str(os.getuid()), "-P", str(pid)], check=False, timeout=5)
        os.kill(pid, signal.SIGTERM)
    except (OSError, subprocess.SubprocessError):
        PID_PATH.unlink(missing_ok=True)
        return False

    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except OSError:
            PID_PATH.unlink(missing_ok=True)
            return True
        time.sleep(0.1)

    try:
        subprocess.run(["/usr/bin/pkill", "-KILL", "-u", str(os.getuid()), "-P", str(pid)], check=False, timeout=5)
        os.kill(pid, signal.SIGKILL)
    except (OSError, subprocess.SubprocessError):
        pass
    PID_PATH.unlink(missing_ok=True)
    return True


def _kickstart_worker_agent() -> bool:
    try:
        result = subprocess.run(
            ["/bin/launchctl", "kickstart", f"gui/{os.getuid()}/{WORKER_LAUNCHD_LABEL}"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        return result.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def _read_sync_role() -> str:
    if not DATABASE_PATH.is_file():
        return "none"
    try:
        conn = sqlite3.connect(f"file:{DATABASE_PATH}?mode=ro", uri=True, timeout=0.5)
        try:
            row = conn.execute(
                "SELECT value FROM sync_state WHERE key = 'sync_role'"
            ).fetchone()
            if row and row[0]:
                role = str(row[0]).strip().lower()
                if role in {"writer", "reader", "none"}:
                    return role
        finally:
            conn.close()
    except sqlite3.Error:
        pass
    return "none"


def _is_recent_timestamp(value: Any, max_age_seconds: float = 20.0) -> bool:
    if not value:
        return False
    try:
        ts = datetime.fromisoformat(str(value))
        if ts.tzinfo is None:
            ts = ts.replace(tzinfo=timezone.utc)
        return (datetime.now(timezone.utc) - ts).total_seconds() <= max_age_seconds
    except ValueError:
        return False


def indexing_control_status() -> dict[str, Any]:
    """Return live background indexing, schedule, and local-model state for UI clients."""
    provider = load_provider()
    schedule = load_indexing_schedule()
    override = load_indexing_override()
    sync_role = _read_sync_role()
    worker = load_worker_status()
    worker_running = _is_worker_lock_held()
    is_local = uses_lm_studio(provider)
    model_state = local_model_state(provider) if (is_local and sync_role != "reader") else "unloaded"
    model_loaded = model_state == "loaded"
    schedule_allows_now, schedule_reason = indexing_window_decision(schedule, override="auto")
    window_label = f"{schedule.start_hour:02d}:00–{schedule.end_hour:02d}:00"

    pending = int(worker.get("pending") or 0)
    stage = str(worker.get("stage") or "idle")
    status = str(worker.get("status") or "not_started")
    if not worker_running and status == "running":
        if stage != "loading_model" or not _is_recent_timestamp(worker.get("updated_at")):
            status = "waiting"

    return {
        "sync_role": sync_role,
        "override": override,
        "worker_running": worker_running,
        "status": status,
        "stage": stage,
        "message": str(worker.get("message") or ""),
        "pending": pending,
        "annotated": int(worker.get("annotated") or 0),
        "total": int(worker.get("assets") or worker.get("library_images") or 0),
        "rate_per_hour": worker.get("rate_per_hour"),
        "provider_id": provider.id,
        "provider_name": provider.name,
        "provider_model": provider.model,
        "is_local_model": is_local,
        "model_loaded": model_loaded,
        "model_state": model_state,
        "overnight_only": schedule.overnight_only,
        "window_label": window_label,
        "schedule_allows_now": schedule_allows_now,
        "schedule_reason": schedule_reason,
        "updated_at": worker.get("updated_at"),
    }


def start_indexing_now() -> dict[str, Any]:
    """Override schedule and immediately trigger the background worker to load the model and index."""
    if _read_sync_role() == "reader":
        raise RuntimeError(
            "This Mac is configured as a read-only iCloud reader. Start indexing on your writer Mac."
        )
    ensure_app_dirs()
    provider = load_provider()
    save_indexing_override("run_now")

    is_local = uses_lm_studio(provider)
    currently_loaded = local_model_state(provider) == "loaded" if is_local else False
    already_running = _is_worker_lock_held()
    kickstarted = True if already_running else _kickstart_worker_agent()
    if not already_running:
        state = load_worker_status()
        state.pop("overnight_defer_reason", None)
        state.pop("last_error", None)
        if kickstarted:
            state.update(
                status="running",
                stage="loading_model" if (is_local and not currently_loaded) else "indexing",
                message=(
                    f"Loading {provider.model} locally and starting indexing…"
                    if (is_local and not currently_loaded)
                    else f"Starting indexing with {provider.name}…"
                ),
                provider_id=provider.id,
                provider_name=provider.name,
                provider_model=provider.model,
            )
            write_worker_status(state)
        else:
            save_indexing_override("auto")
            raise RuntimeError(
                "Background worker LaunchAgent is not loaded. Run backend/scripts/install_background_services.sh first."
            )

    return indexing_control_status()


def stop_indexing_now() -> dict[str, Any]:
    """Stop active indexing immediately and unload the local indexing model."""
    if _read_sync_role() == "reader":
        raise RuntimeError(
            "This Mac is configured as a read-only iCloud reader. Stop indexing on your writer Mac."
        )
    ensure_app_dirs()
    provider = load_provider()
    schedule = load_indexing_schedule()
    _, reason = indexing_window_decision(schedule, override="auto")
    inside_schedule_window = (
        not schedule.overnight_only
        or in_time_window(datetime.now().hour, schedule.start_hour, schedule.end_hour)
    )

    # Outside the overnight hours, reverting to 'auto' stops indexing now while
    # preserving tonight's scheduled run. Inside the window (even if currently
    # active/on battery) or in anytime mode, set 'paused' so launchd won't
    # resume once idle.
    target_override = "paused" if inside_schedule_window else "auto"
    save_indexing_override(target_override)
    _stop_running_worker_process()

    if uses_lm_studio(provider):
        unload_local_model(provider)

    state = load_worker_status()
    pending = int(state.get("pending") or 0)
    window_label = f"{schedule.start_hour:02d}:00–{schedule.end_hour:02d}:00"
    if target_override == "paused":
        state.update(
            status="waiting",
            stage="paused_manual",
            message="Indexing stopped and model unloaded. Start Indexing Now or resume schedule when ready.",
        )
        state.pop("overnight_defer_reason", None)
    else:
        noun = "photo" if pending == 1 else "photos"
        state.update(
            status="waiting",
            stage="scheduled_overnight",
            message=(
                f"Stopped and model unloaded. Scheduled for overnight idle indexing ({window_label}). "
                f"{pending} {noun} queued. {reason}"
            ),
            overnight_defer_reason=reason,
        )
    write_worker_status(state)
    return indexing_control_status()


def resume_indexing_schedule() -> dict[str, Any]:
    """Clear any manual pause/override and return to the saved indexing schedule."""
    ensure_app_dirs()
    save_indexing_override("auto")
    schedule = load_indexing_schedule()
    schedule_allows_now, reason = indexing_window_decision(schedule, override="auto")
    state = load_worker_status()
    if schedule_allows_now:
        _kickstart_worker_agent()
    else:
        pending = int(state.get("pending") or 0)
        window_label = f"{schedule.start_hour:02d}:00–{schedule.end_hour:02d}:00"
        noun = "photo" if pending == 1 else "photos"
        state.update(
            status="waiting",
            stage="scheduled_overnight",
            message=(
                f"Scheduled for overnight idle indexing ({window_label}). "
                f"{pending} {noun} queued. {reason}"
            ),
            overnight_defer_reason=reason,
        )
        write_worker_status(state)
    return indexing_control_status()

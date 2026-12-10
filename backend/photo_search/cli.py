from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from .benchmark import evaluate_benchmark, evaluate_query_expansion, evaluate_search, prepare_benchmark
from .config import APP_HOME, DATABASE_PATH, PHOTO_EXPORTER, VISION_OCR
from .db import Database
from .encoder_server import serve as serve_encoder
from .indexer import index_assets
from .native import build_native, authorize_photos
from .qwen import QwenClient
from .providers import load_provider
from .search import search
from .sources import import_files, import_library_benchmark_sample, import_photos_selection
from .worker import (
    indexing_control_status,
    load_worker_status,
    resume_indexing_schedule,
    run_full_library_worker,
    start_indexing_now,
    stop_indexing_now,
)
from .network import load_network_status, recover_model_connection
from .embeddings import index_doc_embeddings, index_embeddings


def parser() -> argparse.ArgumentParser:
    root = argparse.ArgumentParser(prog="photo-search", description="Private photo search pilot")
    commands = root.add_subparsers(dest="command", required=True)

    commands.add_parser("build-native", help="Build the PhotoKit and Vision helpers")
    commands.add_parser("authorize-photos", help="Request Photos access after an explicit user action")
    commands.add_parser("doctor", help="Check local helpers, database, and Qwen API")

    sample = commands.add_parser("sample", help="Import the current selection from Apple Photos")
    sample.add_argument("--limit", type=int, default=12)
    sample.add_argument("--index", action="store_true", help="Run OCR and Qwen after import")

    library_sample = commands.add_parser(
        "sample-library", help="Read a time-spread Photos sample with extra screenshots"
    )
    library_sample.add_argument("--limit", type=int, default=100)
    library_sample.add_argument("--index", action="store_true")

    ingest = commands.add_parser("ingest", help="Import image files or directories")
    ingest.add_argument("paths", nargs="+")
    ingest.add_argument("--limit", type=int)
    ingest.add_argument("--index", action="store_true")

    indexing = commands.add_parser("index", help="Create OCR and Qwen artifacts")
    indexing.add_argument("--limit", type=int)

    searching = commands.add_parser("search", help="Search from the terminal")
    searching.add_argument("query")
    searching.add_argument("--limit", type=int, default=20)
    searching.add_argument("--no-expand", action="store_true")
    searching.add_argument("--expand", action="store_true", help="Also ask the annotation model to expand query terms")
    searching.add_argument("--lexical-only", action="store_true")
    searching.add_argument("--json", action="store_true")

    embedding = commands.add_parser("index-embeddings", help="Resume a local image-vector batch")
    embedding.add_argument("--limit", type=int, default=100)

    commands.add_parser("encoder-serve", help="Serve query vectors to the app over stdio")
    export_query = commands.add_parser(
        "export-query-encoder",
        help="Export a lightweight quantized MLX text-only query encoder from Qwen3-VL-Embedding-2B",
    )
    export_query.add_argument("--source", type=Path, help="Source Qwen3-VL-Embedding-2B directory")
    export_query.add_argument("--output", type=Path, help="Output directory for the MLX text query encoder")
    export_query.add_argument("--bits", type=int, default=6, help="Quantization bit width for linear layers (4, 5, 6, or 8)")
    export_query.add_argument("--embed-bits", type=int, default=4, help="Quantization bit width for token embeddings (4, 5, 6, 8, or 16)")
    export_query.add_argument("--group-size", type=int, default=64, help="Quantization group size (32, 64, or 128)")
    export_query.add_argument("--verify", action="store_true", help="Verify cosine similarity against saved benchmark query vectors")
    commands.add_parser("chatgpt", help="Connect a ChatGPT plan account and test image understanding")
    commands.add_parser("stats", help="Show index counts")
    commands.add_parser("worker-run", help="Resume the unattended full-library worker")
    commands.add_parser("worker-status", help="Show unattended worker progress")
    commands.add_parser("indexing-status", help="Show live background indexing and local model status")
    commands.add_parser("indexing-start", help="Load local model and start background indexing immediately")
    commands.add_parser("indexing-stop", help="Stop background indexing and unload local model immediately")
    commands.add_parser("indexing-resume", help="Clear manual override and return to saved indexing schedule")
    commands.add_parser("network-recover", help="Repair the active private model connection")
    commands.add_parser("network-status", help="Show model connection recovery status")

    push = commands.add_parser("sync-push", help="Publish a sanitized snapshot/delta to iCloud Drive")
    push.add_argument("--sync-dir", type=Path, help="Override the iCloud Drive sync folder")
    push.add_argument("--full-snapshot", action="store_true", help="Write a fresh compacted full snapshot")
    push.add_argument("--backfill-cloud-ids", action="store_true", help="Map missing PHCloudIdentifier values before pushing")

    pull = commands.add_parser("sync-pull", help="Apply synced snapshot/delta chunks into a reader database")
    pull.add_argument("--sync-dir", type=Path, help="Override the iCloud Drive sync folder")
    pull.add_argument("--no-resolve-photos", action="store_true", help="Skip resolving PHCloudIdentifier values against local Photos")

    status_cmd = commands.add_parser("sync-status", help="Show local and iCloud Drive sync state")
    status_cmd.add_argument("--sync-dir", type=Path, help="Override the iCloud Drive sync folder")

    backfill_loc = commands.add_parser(
        "backfill-locations",
        help="Read GPS coordinates, reverse-geocode unique grid cells, and update search_docs",
    )
    backfill_loc.add_argument("--limit-geocode", type=int, help="Maximum unique grid cells to reverse-geocode via CoreLocation")
    backfill_loc.add_argument("--offline-only", action="store_true", help="Skip CoreLocation network lookups and only apply cached/offline data")
    backfill_loc.add_argument("--delay-ms", type=int, default=1250, help="Delay between CoreLocation requests in milliseconds")
    backfill_loc.add_argument("--no-photos-gps", action="store_true", help="Skip querying Apple Photos for missing GPS coordinates")
    backfill_loc.add_argument("--sync-push", action="store_true", help="Push updated metadata and search docs to iCloud Drive after backfill")
    backfill_loc.add_argument("--sync-dir", type=Path, help="Override the iCloud Drive sync folder when using --sync-push")

    rebuild_docs = commands.add_parser(
        "rebuild-search-docs",
        help="Rebuild search_docs and search_fts with derived local time-of-day and calendar terms",
    )
    rebuild_docs.add_argument("--sync-push", action="store_true", help="Push updated search docs to iCloud Drive after rebuild")
    rebuild_docs.add_argument("--sync-dir", type=Path, help="Override the iCloud Drive sync folder when using --sync-push")

    backfill_docs = commands.add_parser(
        "backfill-doc-embeddings",
        help="Backfill doc-retrieval-v1 text embeddings over structured photo summaries",
    )
    backfill_docs.add_argument("--limit", type=int, default=0, help="Maximum assets to embed (0 means all pending)")
    backfill_docs.add_argument("--batch-size", type=int, default=4, help="Batch size for local text encoding")
    backfill_docs.add_argument("--sync-push", action="store_true", help="Push updated embeddings to iCloud Drive after backfill")
    backfill_docs.add_argument("--sync-dir", type=Path, help="Override the iCloud Drive sync folder when using --sync-push")

    prepare = commands.add_parser("benchmark-prepare", help="Prepare image/text embedding inputs")
    prepare.add_argument("directory")
    prepare.add_argument("--cases", help="JSON file containing benchmark cases")
    prepare.add_argument("--source-kind", help="Limit images to one imported source kind")

    evaluate = commands.add_parser("benchmark-evaluate", help="Import vectors and score retrieval")
    evaluate.add_argument("directory")

    live_evaluate = commands.add_parser("benchmark-search", help="Evaluate the production hybrid search against saved cases")
    live_evaluate.add_argument("directory")

    query_expansion = commands.add_parser(
        "benchmark-query-expansion", help="Score the live Qwen query-expansion path"
    )
    query_expansion.add_argument("directory")
    return root


def print_results(payload: dict) -> None:
    print("Terms:", ", ".join(payload["plan"].get("terms", [])))
    for index, item in enumerate(payload["results"], 1):
        print(f"{index:>2}. [{item['asset_type']}] {item['short_caption'] or item['filename']}")
        print(f"    id={item['asset_id']} score={item['score']} matched={', '.join(item['matched_terms'])}")


def main(argv: list[str] | None = None) -> int:
    arguments = sys.argv[1:] if argv is None else argv
    if arguments and arguments[0] == "chatgpt":
        from .chatgpt_auth import command
        return command(arguments[1:])
    args = parser().parse_args(argv)
    try:
        if args.command == "build-native":
            build_native()
            return 0
        if args.command == "authorize-photos":
            print(json.dumps(authorize_photos()))
            return 0
        if args.command == "doctor":
            provider = load_provider()
            with Database() as db:
                models = QwenClient(provider).models()
                result = {
                    "app_home": str(APP_HOME),
                    "database": str(DATABASE_PATH),
                    "photo_exporter": PHOTO_EXPORTER.exists(),
                    "vision_ocr": VISION_OCR.exists(),
                    "provider_id": provider.id,
                    "provider_name": provider.name,
                    "provider_url": provider.base_url,
                    "provider_model": provider.model,
                    "models": [item.get("id") for item in models.get("data", [])],
                    "stats": db.stats(),
                }
            print(json.dumps(result, ensure_ascii=False, indent=2))
            return 0
        if args.command == "sample":
            with Database() as db:
                count = import_photos_selection(db, args.limit)
                print(f"Imported {count} selected Photos assets")
                if args.index:
                    print(json.dumps(index_assets(db, limit=args.limit), ensure_ascii=False, indent=2))
            return 0
        if args.command == "sample-library":
            with Database() as db:
                count = import_library_benchmark_sample(db, args.limit)
                print(f"Imported {count} benchmark Photos assets")
                if args.index:
                    print(json.dumps(index_assets(db, limit=args.limit), ensure_ascii=False, indent=2))
            return 0
        if args.command == "ingest":
            with Database() as db:
                count = import_files(db, args.paths, args.limit)
                print(f"Imported {count} image files")
                if args.index:
                    print(json.dumps(index_assets(db, limit=args.limit), ensure_ascii=False, indent=2))
            return 0
        if args.command == "index":
            with Database() as db:
                print(json.dumps(index_assets(db, limit=args.limit), ensure_ascii=False, indent=2))
            return 0
        if args.command == "search":
            with Database() as db:
                result = search(db, args.query, limit=args.limit, expand=args.expand and not args.no_expand, hybrid=not args.lexical_only)
            if args.json:
                print(json.dumps(result, ensure_ascii=False, indent=2))
            else:
                print_results(result)
            return 0
        if args.command == "index-embeddings":
            if args.limit < 1:
                raise ValueError("limit must be positive")
            with Database() as db:
                print(json.dumps(index_embeddings(db, limit=args.limit)))
            return 0
        if args.command == "encoder-serve":
            return serve_encoder()
        if args.command == "export-query-encoder":
            from .mlx_query_encoder import (
                DEFAULT_SOURCE_MODEL_DIR,
                export_mlx_query_encoder,
                verify_mlx_query_encoder,
            )

            summary = export_mlx_query_encoder(
                source_dir=args.source or DEFAULT_SOURCE_MODEL_DIR,
                output_dir=args.output,
                bits=args.bits,
                group_size=args.group_size,
                embed_bits=args.embed_bits,
            )
            if args.verify:
                summary["verification"] = verify_mlx_query_encoder(model_dir=Path(summary["output_dir"]))
            print(json.dumps(summary, ensure_ascii=False, indent=2))
            return 0
        if args.command == "stats":
            with Database() as db:
                print(json.dumps(db.stats(), indent=2))
            return 0
        if args.command == "worker-run":
            print(json.dumps(run_full_library_worker(), ensure_ascii=False, indent=2))
            return 0
        if args.command == "worker-status":
            print(json.dumps(load_worker_status(), ensure_ascii=False, indent=2))
            return 0
        if args.command == "indexing-status":
            print(json.dumps(indexing_control_status(), ensure_ascii=False, indent=2))
            return 0
        if args.command == "indexing-start":
            print(json.dumps(start_indexing_now(), ensure_ascii=False, indent=2))
            return 0
        if args.command == "indexing-stop":
            print(json.dumps(stop_indexing_now(), ensure_ascii=False, indent=2))
            return 0
        if args.command == "indexing-resume":
            print(json.dumps(resume_indexing_schedule(), ensure_ascii=False, indent=2))
            return 0
        if args.command == "network-recover":
            print(json.dumps(recover_model_connection(), ensure_ascii=False, indent=2))
            return 0
        if args.command == "network-status":
            print(json.dumps(load_network_status(), ensure_ascii=False, indent=2))
            return 0
        if args.command == "sync-push":
            from .sync_store import sync_push

            with Database() as db:
                print(
                    json.dumps(
                        sync_push(
                            db,
                            sync_dir=args.sync_dir,
                            full_snapshot=args.full_snapshot,
                            backfill_cloud_ids=args.backfill_cloud_ids,
                        ),
                        ensure_ascii=False,
                        indent=2,
                    )
                )
            return 0
        if args.command == "sync-pull":
            from .sync_store import sync_pull

            with Database() as db:
                print(
                    json.dumps(
                        sync_pull(
                            db,
                            sync_dir=args.sync_dir,
                            resolve_photos=not args.no_resolve_photos,
                        ),
                        ensure_ascii=False,
                        indent=2,
                    )
                )
            return 0
        if args.command == "sync-status":
            from .sync_store import sync_status

            with Database() as db:
                print(json.dumps(sync_status(db, sync_dir=args.sync_dir), ensure_ascii=False, indent=2))
            return 0
        if args.command == "backfill-locations":
            from .geo import backfill_locations
            from .sync_store import sync_push

            with Database() as db:
                summary = backfill_locations(
                    db,
                    export_photos_gps=not args.no_photos_gps,
                    limit_geocode=args.limit_geocode,
                    offline_only=args.offline_only,
                    delay_ms=args.delay_ms,
                    progress=lambda msg: print(msg, file=sys.stderr, flush=True),
                )
                if args.sync_push:
                    summary["sync"] = sync_push(db, sync_dir=args.sync_dir)
            print(json.dumps(summary, ensure_ascii=False, indent=2))
            return 0
        if args.command == "rebuild-search-docs":
            from .sync_store import sync_push

            with Database() as db:
                summary = db.rebuild_all_search_docs()
                if args.sync_push:
                    summary["sync"] = sync_push(db, sync_dir=args.sync_dir)
            print(json.dumps(summary, ensure_ascii=False, indent=2))
            return 0
        if args.command == "backfill-doc-embeddings":
            from .sync_store import sync_push

            if args.limit < 0:
                raise ValueError("limit must be non-negative")
            if args.batch_size < 1:
                raise ValueError("batch-size must be positive")
            with Database() as db:
                summary = index_doc_embeddings(
                    db,
                    limit=None if args.limit == 0 else args.limit,
                    batch_size=args.batch_size,
                    progress=lambda msg, **kw: print(msg, file=sys.stderr, flush=True),
                )
                if args.sync_push:
                    summary["sync"] = sync_push(db, sync_dir=args.sync_dir)
            print(json.dumps(summary, ensure_ascii=False, indent=2))
            return 0
        if args.command == "benchmark-prepare":
            cases = None
            if args.cases:
                cases = json.loads(Path(args.cases).read_text(encoding="utf-8"))
            with Database() as db:
                print(
                    json.dumps(
                        prepare_benchmark(
                            db, Path(args.directory), cases=cases,
                            source_kind=args.source_kind,
                        ),
                        ensure_ascii=False,
                        indent=2,
                    )
                )
            return 0
        if args.command == "benchmark-evaluate":
            with Database() as db:
                print(json.dumps(evaluate_benchmark(db, Path(args.directory)), ensure_ascii=False, indent=2))
            return 0
        if args.command == "benchmark-search":
            with Database() as db:
                print(json.dumps(evaluate_search(db, Path(args.directory)), ensure_ascii=False, indent=2))
            return 0
        if args.command == "benchmark-query-expansion":
            with Database() as db:
                print(
                    json.dumps(
                        evaluate_query_expansion(db, Path(args.directory)),
                        ensure_ascii=False,
                        indent=2,
                    )
                )
            return 0
    except Exception as error:
        print(f"photo-search: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

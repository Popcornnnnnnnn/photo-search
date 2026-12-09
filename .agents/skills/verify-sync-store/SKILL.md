---
name: verify-sync-store
description: "Formally verify the multi-Mac iCloud Drive writer/reader sync protocol in backend/photo_search/sync_store.py using TLA+ and the pstack /statechart skill. Use whenever changing sync_push, _prune_old_chunks, sync_pull, _sync_pull_locked, manifest.json layout, chunk verification, or sync_published / applied_seq persistence."
---

# Verify Multi-Mac iCloud Sync (`sync_store.py`)

This skill checks the crash-recovery and interleaving promises of Photo Search's multi-Mac iCloud Drive sync protocol (`backend/photo_search/sync_store.py`) across every reachable ordering of writer pushes, compaction pruning, iCloud APFS dataless evictions/downloads, reader pulls, and process crashes within a small finite model.

## Coverage record

- **Sync commit:** `c79172d` (`c79172d58c21179cace5d97bec4cc6de88a70249`)
- **Model files:**
  - Spec: `.agents/skills/verify-sync-store/spec/SyncStore.tla`
  - Config: `.agents/skills/verify-sync-store/spec/SyncStore.cfg`
  - Plain-English view: `.agents/skills/verify-sync-store/spec/view.mjs`

| Covered code (`backend/photo_search/sync_store.py`) | TLA+ action(s) | What the step represents |
| --- | --- | --- |
| `sync_push` lines 394–408 | `WriterPushUpToDate` | Early return `"up_to_date"` when no snapshot is needed and `bundles` matches `sync_published`. |
| `sync_push` lines 411–478 (`_atomic_write_ndjson_gz`) | `WriterWriteChunk` | Atomic write of a snapshot or delta `.jsonl.gz` chunk file. |
| `sync_push` line 441 → `_prune_old_chunks` lines 342–356 | `WriterPruneOldChunks` | Unlinking old snapshots and all `deltas/*.jsonl.gz` files during snapshot compaction. |
| `sync_push` lines 489–492 (`_atomic_write_text`) | `WriterWriteManifest` | Atomic replacement of `manifest.json`. |
| `sync_push` lines 494–528 | `WriterCommitPublished` | SQLite transaction updating `sync_published` and `sync_state`. |
| Any crash/kill between the steps above | `WriterCrash` | Process exit leaving already-written/deleted cloud files and uncommitted SQLite rows as-is. |
| `_sync_pull_locked` lines 754–844 | `ReaderVerifyAndStart` | Reading `manifest.json`, computing the snapshot/delta chunk plan, and verifying every planned chunk is locally present (not `.icloud`/dataless) and matches SHA-256 before mutating SQLite. |
| `_sync_pull_locked` lines 856–892 (`flush_batch`) | `ReaderFlushBatch` | SQLite transaction committing a batch of asset/artifact/doc/embedding rows. |
| `_sync_pull_locked` lines 894–933 | `ReaderFinishChunk` | Separate SQLite transaction marking missing snapshot assets unavailable and rebuilding `search_fts`. |
| `_sync_pull_locked` lines 940–955 | `ReaderCommitAppliedSeq` | Final SQLite transaction updating `sync_state["applied_seq"]`. |
| Any crash or mid-pull read failure (`EDEADLK` / `FileNotFoundError`) | `ReaderCrash` | Pull aborts leaving earlier committed SQLite batches on disk. |
| macOS iCloud Drive / FileProvider | `ICloudEvict`, `ICloudMaterialize` | Evicting an active chunk to APFS dataless (`EDEADLK`) or downloading it back. |

## Properties and user harm

1. **`NoUnverifiedChunkApplied` (holds at `c79172d`)**: The reader never mutates SQLite from a chunk that did not pass the pre-apply presence and SHA-256 verification gate. *Harm if broken:* corrupt, truncated, or half-downloaded iCloud files overwrite the reader's photo index.
2. **`SyncedReaderMatchesManifest` (holds at `c79172d`)**: Whenever the reader finishes a pull up to `manifest.json`'s `latest_seq`, its visible library and `search_fts` match the manifest's published state. *Harm if broken:* the reader reports itself up to date while missing photos or showing stale captions.
3. **`ManifestReferencesExist` (currently violated at `c79172d`)**: Every snapshot and delta listed in `manifest.json` exists in `PhotoSearchSync/`. *Harm if broken:* `_prune_old_chunks` deletes deltas before `manifest.json` is replaced, stalling the reader in `waiting_for_icloud_download` if the writer crashes or the reader reads during that window.
4. **`NoSilentDivergence` (currently violated at `c79172d`)**: The writer never returns `"up_to_date"` when its SQLite library differs from `manifest.json`. *Harm if broken:* a crash after writing `manifest.json` and before committing `sync_published` leaves `sync_published` stale, so a subsequent delete/revert makes `sync_push` report `"up_to_date"` while readers stay permanently diverged.
5. **`ReaderAtomicSQLiteView` (currently violated at `c79172d`)**: The reader's SQLite database never commits a half-applied state where `search_fts` disagrees with `assets` or `assets` disagrees with `applied_seq`. *Harm if broken:* a concurrent Photo Search GUI/Raycast query sees missing search results, resurrected deleted photos, or a torn partial sync if pull crashes mid-apply.

## When and how to run the check

1. **Check whether your change touches covered code:**
   ```bash
   git diff c79172d -- backend/photo_search/sync_store.py
   ```
   If the diff modifies `sync_push`, `_prune_old_chunks`, `sync_pull`, `_sync_pull_locked`, or any transaction/file boundary in the table above, you must align the model and run this check.
2. **Align the model before running:**
   Read the changed lines in `backend/photo_search/sync_store.py` and verify every step boundary in `.agents/skills/verify-sync-store/spec/SyncStore.tla` still matches the real code one-to-one (an indivisible step in TLA+ must be an indivisible file replace or SQLite transaction in Python). Update `SyncStore.tla` (and `view.mjs` if step labels change) to reflect the code as written — including if a guard was removed or reordered. Never weaken an invariant in `SyncStore.tla` or drop it from `SyncStore.cfg` to make a run pass.
3. **Run the model checker with `/statechart`:**
   Use the pstack `/statechart` skill on `.agents/skills/verify-sync-store/spec/SyncStore.tla` with config `.agents/skills/verify-sync-store/spec/SyncStore.cfg` and view `.agents/skills/verify-sync-store/spec/view.mjs`, writing output to a fresh scratch directory outside this repository.
4. **Interpret the report:**
   - **Any new failure in `NoUnverifiedChunkApplied`, `SyncedReaderMatchesManifest`, `TypeOK`, or `NoDeadlock`** is a regression introduced by the change.
   - **Failures in `ManifestReferencesExist`, `NoSilentDivergence`, or `ReaderAtomicSQLiteView`** are known open findings at `c79172d` unless your change specifically claims to fix them (in which case they must now pass!).
   - **Never accept "Rules not checked"**: if TLC hits a state cap before checking every invariant, tighten symmetry/irrelevant state rather than dropping invariants.

## Tell a real bug from a modeling error

For every invariant violation `/statechart` reports:

1. Read the shortest counterexample path in plain words from `/statechart`'s report.
2. Replay that exact sequence of actions step-by-step against the real `backend/photo_search/sync_store.py` using `backend/.venv/bin/python` (in a temporary directory with real `Database` instances, injecting a fault only at the exact step boundary between file ops or `db.transaction()` calls that exists in the code).
3. **If the replay reproduces the bad state** (e.g., missing file referenced by `manifest.json`, `"up_to_date"` with diverged asset count, or torn `assets` vs `search_fts` / `applied_seq`), it is a **real bug**. Report it in the code's words and fix the code (or leave it as a reported finding if out of scope).
4. **If the replay cannot reproduce the bad state** because the real code has a guard or atomic step that the TLA+ spec omitted, the **model is out of step with the code**. Fix `SyncStore.tla` to match the real code and rerun `/statechart`.

## Updating the verification and sync commit

When an intended change fixes one of the findings or modifies the sync protocol:

1. Update `.agents/skills/verify-sync-store/spec/SyncStore.tla` (and `view.mjs` if needed) so every action and line-range note matches `backend/photo_search/sync_store.py`.
2. Re-run `/statechart` and confirm all expected invariants hold with zero unchecked rules, plus run `cd backend && .venv/bin/python -m unittest discover -s tests`.
3. Only after confirming the spec matches the new code, update the **Sync commit** and line-number table in this file to the new commit SHA (or run `/maintain-formal-verification-skill`).

## Scope and limitations

- **Bounds checked:** 1 logical asset (`{"none", "v1"}`), sequence numbers `1..3`, `CompactDeltaLimit = 1` (covers initial snapshot, incremental delta, and compaction snapshot), 1 writer Mac, 1 reader Mac, and iCloud eviction/materialization of active chunks (14,372 distinct reachable states checked exhaustively).
- **Not covered by this model:** multiple concurrent writers (`sync_role` enforcement is checked by unit tests, not modeled here), `flock` OS lock bugs in `_sync_pull_lock`, PhotoKit `PHCloudIdentifier` → local identifier resolution (`_resolve_reader_local_identifiers`), gzip/JSON parsing errors, multi-asset batch splitting beyond the snapshot batch vs FTS/tombstone split, and Swift-side SQLite reader queries (`PhotoSearchEngine.swift` / `PhotoSyncStore.swift`).

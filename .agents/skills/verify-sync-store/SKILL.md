---
name: verify-sync-store
description: "Formally verify the multi-Mac iCloud Drive writer/reader sync protocol in backend/photo_search/sync_store.py using TLA+ and the pstack /statechart skill. Use whenever changing sync_push, _prune_old_chunks, sync_pull, _sync_pull_locked, manifest.json layout, chunk verification, or sync_published / applied_seq persistence."
---

# Verify Multi-Mac iCloud Sync (`sync_store.py`)

This skill checks the crash-recovery and interleaving promises of Photo Search's multi-Mac iCloud Drive sync protocol (`backend/photo_search/sync_store.py`) across every reachable ordering of writer pushes, compaction pruning, iCloud APFS dataless evictions/downloads, reader pulls, and process crashes within a small finite model.

## Coverage record

- **Sync commit:** `77bd601` (`77bd6017849dfa6fbae8f4eeca8dc9e452e8156f`)
- **Model files:**
  - Spec: `.agents/skills/verify-sync-store/spec/SyncStore.tla`
  - Config: `.agents/skills/verify-sync-store/spec/SyncStore.cfg`
  - Plain-English view: `.agents/skills/verify-sync-store/spec/view.mjs`

| Covered code (`backend/photo_search/sync_store.py`) | TLA+ action(s) | What the step represents |
| --- | --- | --- |
| `sync_push` lines 390–411 | `WriterPushUpToDate` | Early return `"up_to_date"` only when `published_seq == manifest_seq`, no compaction is needed, and `bundles` matches `sync_published`. |
| `sync_push` lines 413–489 (`_atomic_write_ndjson_gz`) | `WriterWriteChunk` | Atomic write of a snapshot (including recovery snapshot if `published_out_of_sync`) or delta `.jsonl.gz` chunk file. |
| `sync_push` lines 491–494 (`_atomic_write_text`) | `WriterWriteManifest` | Atomic replacement of `manifest.json` before pruning any old chunks. |
| `sync_push` lines 496–529 | `WriterCommitPublished` | SQLite transaction updating `sync_published` and `sync_state["published_seq"]` together. |
| `sync_push` line 533 → `_prune_old_chunks` lines 341–355 | `WriterPruneOldChunks` | Unlinking obsolete snapshots and compacted `deltas/*.jsonl.gz` only after `manifest.json` and `sync_published` point to the new snapshot. |
| Any crash/kill between the steps above | `WriterCrash` | Process exit leaving already-written cloud files and committed SQLite rows as-is. |
| `_sync_pull_locked` lines 760–850 | `ReaderVerifyAndStart` | Reading `manifest.json`, computing the snapshot/delta chunk plan, and verifying every planned chunk is locally present (not `.icloud`/dataless) and matches SHA-256 before mutating SQLite. |
| `_sync_pull_locked` lines 861–953 | `ReaderApplyAndCommitAtomic` | Single atomic SQLite transaction applying all planned chunks, snapshot tombstone sweep, `search_fts` rebuild, and `sync_state["applied_seq"]`. |
| Any crash or mid-pull read failure (`EDEADLK` at lines 954–962 / `OSError`) | `ReaderCrash` | SQLite rolls back the single pull transaction completely with zero visible DB mutations. |
| macOS iCloud Drive / FileProvider | `ICloudEvict`, `ICloudMaterialize` | Evicting an active chunk to APFS dataless (`EDEADLK`) or downloading it back. |

## Properties and user harm

All five protocol invariants plus `TypeOK` and `NoDeadlock` **hold at `77bd601`** across all 13,380 reachable states:

1. **`NoUnverifiedChunkApplied`**: The reader never mutates SQLite from a chunk that did not pass the pre-apply presence and SHA-256 verification gate. *Harm if broken:* corrupt, truncated, or half-downloaded iCloud files overwrite the reader's photo index.
2. **`SyncedReaderMatchesManifest`**: Whenever the reader finishes a pull up to `manifest.json`'s `latest_seq`, its visible library and `search_fts` match the manifest's published state. *Harm if broken:* the reader reports itself up to date while missing photos or showing stale captions.
3. **`ManifestReferencesExist`**: Every snapshot and delta listed in `manifest.json` exists in `PhotoSearchSync/`. *Harm if broken:* pruning a chunk still referenced by `manifest.json` stalls the reader in `waiting_for_icloud_download`.
4. **`NoSilentDivergence`**: The writer never returns `"up_to_date"` when its SQLite library differs from `manifest.json`. *Harm if broken:* a crash after writing `manifest.json` and before committing `sync_published` leaves readers permanently diverged from the writer DB.
5. **`ReaderAtomicSQLiteView`**: The reader's SQLite database never commits a half-applied state where `search_fts` disagrees with `assets` or `assets` disagrees with `applied_seq`. *Harm if broken:* a concurrent Photo Search GUI/Raycast query sees missing search results, resurrected deleted photos, or a torn partial sync if pull crashes mid-apply.

## When and how to run the check

1. **Check whether your change touches covered code:**
   ```bash
   git diff 77bd601 -- backend/photo_search/sync_store.py
   ```
   If the diff modifies `sync_push`, `_prune_old_chunks`, `sync_pull`, `_sync_pull_locked`, or any transaction/file boundary in the table above, you must align the model and run this check.
2. **Align the model before running:**
   Read the changed lines in `backend/photo_search/sync_store.py` and verify every step boundary in `.agents/skills/verify-sync-store/spec/SyncStore.tla` still matches the real code one-to-one (an indivisible step in TLA+ must be an indivisible file replace or SQLite transaction in Python). Update `SyncStore.tla` (and `view.mjs` if step labels change) to reflect the code as written — including if a guard was removed or reordered. Never weaken an invariant in `SyncStore.tla` or drop it from `SyncStore.cfg` to make a run pass.
3. **Run the model checker with `/statechart`:**
   Use the pstack `/statechart` skill on `.agents/skills/verify-sync-store/spec/SyncStore.tla` with config `.agents/skills/verify-sync-store/spec/SyncStore.cfg` and view `.agents/skills/verify-sync-store/spec/view.mjs`, writing output to a fresh scratch directory outside this repository.
   Without the skill, run TLC directly from the repo root. Use a JDK's `java` (the macOS stub is not one) and set `TLA2TOOLS` to a local TLC 2.19 `tla2tools.jar`.
   `java -cp "$TLA2TOOLS" tlc2.TLC -workers 1 -metadir "$(mktemp -d)" -config .agents/skills/verify-sync-store/spec/SyncStore.cfg .agents/skills/verify-sync-store/spec/SyncStore.tla`
4. **Interpret the report:**
   - **Every invariant in `SyncStore.cfg` plus `NoDeadlock` must hold** (exit 0, zero violations, zero unchecked rules). Any violation is a regression or a modeling drift that must be investigated.
   - **Never accept "Rules not checked"**: if TLC hits a state cap before checking every invariant, tighten symmetry/irrelevant state rather than dropping invariants.

## Tell a real bug from a modeling error

For every invariant violation `/statechart` reports:

1. Read the shortest counterexample path in plain words from `/statechart`'s report.
2. Replay that exact sequence of actions step-by-step against the real `backend/photo_search/sync_store.py` using `backend/.venv/bin/python` (in a temporary directory with real `Database` instances, injecting a fault only at the exact step boundary between file ops or `db.transaction()` calls that exists in the code).
3. **If the replay reproduces the bad state** (e.g., missing file referenced by `manifest.json`, `"up_to_date"` with diverged asset count, or torn `assets` vs `search_fts` / `applied_seq`), it is a **real bug**. Report it in the code's words and fix the code.
4. **If the replay cannot reproduce the bad state** because the real code has a guard or atomic step that the TLA+ spec omitted, the **model is out of step with the code**. Fix `SyncStore.tla` to match the real code and rerun `/statechart`.

## Updating the verification and sync commit

When an intended change modifies the sync protocol:

1. Update `.agents/skills/verify-sync-store/spec/SyncStore.tla` (and `view.mjs` if needed) so every action and line-range note matches `backend/photo_search/sync_store.py`.
2. Re-run `/statechart` and confirm all invariants hold with zero unchecked rules, plus run `cd backend && .venv/bin/python -m unittest discover -s tests`.
3. Only after confirming the spec matches the new code, update the **Sync commit** and line-number table in this file to the new commit SHA (or run `/maintain-formal-verification-skill`).

## Scope and limitations

- **Bounds checked:** 1 logical asset (`{"none", "v1"}`), sequence numbers `1..3`, `CompactDeltaLimit = 1` (covers initial snapshot, incremental delta, crash recovery snapshot, and compaction snapshot), 1 writer Mac, 1 reader Mac, and iCloud eviction/materialization of active chunks (13,380 distinct reachable states checked exhaustively).
- **Not covered by this model:** multiple concurrent writers (`sync_role` enforcement is checked by unit tests, not modeled here), `flock` OS lock bugs in `_sync_pull_lock`, PhotoKit `PHCloudIdentifier` → local identifier resolution (`_resolve_reader_local_identifiers`), gzip/JSON parsing errors, and Swift-side SQLite reader queries (`PhotoSearchEngine.swift` / `PhotoSyncStore.swift`).

---- MODULE SyncStore ----
EXTENDS Naturals, Sequences, FiniteSets

(*
  Faithful protocol model of backend/photo_search/sync_store.py
  Covering sync_push (lines 359-542), _prune_old_chunks (lines 342-356),
  and _sync_pull_locked (lines 745-965).

  Scope / bounds:
    - One logical photo asset taking values in {"none", "v1"} (absent vs present).
    - Sequence numbers 1..MaxSeq (MaxSeq = 3), CompactDeltaLimit = 1
      (so seq 1 = snapshot, seq 2 = delta, seq 3 = compaction snapshot).
    - Single writer Mac and single reader Mac sharing one iCloud Drive folder.
    - Each atomic step corresponds directly to a real indivisible file or SQLite
      transaction boundary in sync_store.py.
*)

CONSTANTS
    MaxSeq,
    CompactDeltaLimit

Values == {"none", "v1"}
FileStates == {"absent", "present", "dataless"}
ChunkKinds == {"none", "snapshot", "delta"}
WriterPCs == {"idle", "chunk_written", "pruned", "manifest_written"}
ReaderPCs == {"idle", "verified", "batch_committed", "chunks_applied"}

VARIABLES
    \* Writer SQLite state (sync_store.py:385-389, 494-528)
    writerLib,              \* Current asset bundle value in writer DB
    writerPublished,        \* Last content_hash recorded in sync_published
    writerPc,               \* Step boundary inside sync_push
    writerPendingSeq,       \* next_seq chosen for in-flight push (0 if idle)
    writerPendingKind,      \* "snapshot" or "delta" for in-flight push
    writerPendingVal,       \* Asset value written into in-flight chunk
    writerReportedUpToDate, \* TRUE immediately after sync_push returns "up_to_date"

    \* iCloud Drive sync folder state (PhotoSearchSync/)
    manifestSeq,            \* manifest.json["latest_seq"] (0 = no manifest)
    manifestSnapSeq,        \* manifest.json["snapshot"]["seq"]
    manifestDeltas,         \* Sequence of delta seqs listed in manifest.json
    cloudFiles,             \* [1..MaxSeq -> FileStates]
    chunkVal,               \* [1..MaxSeq -> Values] (value published at seq)
    chunkKind,              \* [1..MaxSeq -> ChunkKinds]

    \* Reader SQLite state (_sync_pull_locked, sync_store.py:745-965)
    readerAppliedSeq,       \* sync_state["applied_seq"]
    readerLib,              \* Visible asset value in reader SQLite `assets` table
    readerFtsSynced,        \* TRUE iff reader `search_fts` + tombstone sweep match `assets`
    readerPc,               \* Step boundary inside _sync_pull_locked
    readerPlan,             \* Remaining chunk seqs to apply in current pull
    readerVerifiedSeqs,     \* Set of chunk seqs verified present + SHA-256 matched at lines 822-844
    readerTargetSeq,        \* latest_seq captured from manifest.json at start of pull
    readerAppliedUnverified \* Ghost flag: TRUE if reader ever mutated SQLite from an unverified chunk

vars == <<
    writerLib, writerPublished, writerPc, writerPendingSeq,
    writerPendingKind, writerPendingVal, writerReportedUpToDate,
    manifestSeq, manifestSnapSeq, manifestDeltas,
    cloudFiles, chunkVal, chunkKind,
    readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
    readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
>>

ManifestEffectiveVal ==
    IF manifestSeq = 0 THEN "none" ELSE chunkVal[manifestSeq]

AppliedEffectiveVal ==
    IF readerAppliedSeq = 0 THEN "none" ELSE chunkVal[readerAppliedSeq]

\* Helper: compute the chunk plan chosen by _sync_pull_locked (lines 784-802)
RECURSIVE FilterGreater(_, _)
FilterGreater(s, threshold) ==
    IF Len(s) = 0 THEN << >>
    ELSE IF Head(s) > threshold
         THEN << Head(s) >> \o FilterGreater(Tail(s), threshold)
         ELSE FilterGreater(Tail(s), threshold)

NeedReaderSnapshot ==
    \/ readerAppliedSeq = 0
    \/ manifestSnapSeq > readerAppliedSeq
    \/ LET pending == FilterGreater(manifestDeltas, readerAppliedSeq)
       IN /\ Len(pending) > 0
          /\ Head(pending) # readerAppliedSeq + 1

ReaderChunkPlan ==
    IF manifestSeq = 0 THEN << >>
    ELSE IF NeedReaderSnapshot
         THEN << manifestSnapSeq >> \o FilterGreater(manifestDeltas, manifestSnapSeq)
         ELSE FilterGreater(manifestDeltas, readerAppliedSeq)

AllPlanChunksPresent(plan) ==
    \A i \in 1..Len(plan) : cloudFiles[plan[i]] = "present"

\* Only manifest-referenced or in-flight-reader chunks matter for iCloud eviction/download
ActiveSeqs ==
    (IF manifestSnapSeq > 0 THEN {manifestSnapSeq} ELSE {})
    \cup { manifestDeltas[i] : i \in 1..Len(manifestDeltas) }
    \cup { readerPlan[i] : i \in 1..Len(readerPlan) }

Init ==
    /\ writerLib = "v1"
    /\ writerPublished = "none"
    /\ writerPc = "idle"
    /\ writerPendingSeq = 0
    /\ writerPendingKind = "none"
    /\ writerPendingVal = "none"
    /\ writerReportedUpToDate = FALSE
    /\ manifestSeq = 0
    /\ manifestSnapSeq = 0
    /\ manifestDeltas = << >>
    /\ cloudFiles = [s \in 1..MaxSeq |-> "absent"]
    /\ chunkVal = [s \in 1..MaxSeq |-> "none"]
    /\ chunkKind = [s \in 1..MaxSeq |-> "none"]
    /\ readerAppliedSeq = 0
    /\ readerLib = "none"
    /\ readerFtsSynced = TRUE
    /\ readerPc = "idle"
    /\ readerPlan = << >>
    /\ readerVerifiedSeqs = {}
    /\ readerTargetSeq = 0
    /\ readerAppliedUnverified = FALSE

\* ---------------------------------------------------------------------------
\* Writer actions (backend/photo_search/sync_store.py: sync_push)
\* ---------------------------------------------------------------------------

\* Library changes on the writer Mac while no push is active
WriterEdit ==
    /\ writerPc = "idle"
    /\ \E v \in Values \ {writerLib} :
        /\ writerLib' = v
        /\ writerReportedUpToDate' = FALSE
    /\ UNCHANGED <<
        writerPublished, writerPc, writerPendingSeq, writerPendingKind, writerPendingVal,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* sync_push lines 394-408: returns "up_to_date" when no snapshot needed and bundles == sync_published
WriterPushUpToDate ==
    /\ writerPc = "idle"
    /\ manifestSeq > 0
    /\ Len(manifestDeltas) < CompactDeltaLimit
    /\ writerLib = writerPublished
    /\ writerReportedUpToDate = FALSE
    /\ writerReportedUpToDate' = TRUE
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* sync_push lines 411-478: atomically writes snapshot or delta chunk file (.jsonl.gz)
WriterWriteChunk ==
    /\ writerPc = "idle"
    /\ manifestSeq < MaxSeq
    /\ LET needSnap == (manifestSeq = 0) \/ (Len(manifestDeltas) >= CompactDeltaLimit)
           hasDiff  == (writerLib # writerPublished)
           nextSeq  == manifestSeq + 1
       IN /\ (needSnap \/ hasDiff)
          /\ writerPc' = "chunk_written"
          /\ writerPendingSeq' = nextSeq
          /\ writerPendingKind' = IF needSnap THEN "snapshot" ELSE "delta"
          /\ writerPendingVal' = writerLib
          /\ writerReportedUpToDate' = FALSE
          /\ cloudFiles' = [cloudFiles EXCEPT ![nextSeq] = "present"]
          /\ chunkVal' = [chunkVal EXCEPT ![nextSeq] = writerLib]
          /\ chunkKind' = [chunkKind EXCEPT ![nextSeq] = IF needSnap THEN "snapshot" ELSE "delta"]
    /\ UNCHANGED <<
        writerLib, writerPublished,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* sync_push line 441 -> _prune_old_chunks (lines 342-356):
\* Runs BEFORE manifest.json is rewritten; keeps current + new snapshot, unlinks ALL deltas.
WriterPruneOldChunks ==
    /\ writerPc = "chunk_written"
    /\ writerPendingKind = "snapshot"
    /\ writerPc' = "pruned"
    /\ cloudFiles' = [s \in 1..MaxSeq |->
            IF chunkKind[s] = "delta" THEN "absent"
            ELSE IF chunkKind[s] = "snapshot" /\ s # writerPendingSeq /\ s # manifestSnapSeq
                 THEN "absent"
            ELSE cloudFiles[s]]
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPendingSeq, writerPendingKind, writerPendingVal,
        writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* sync_push lines 489-492: _atomic_write_text(manifest.json)
WriterWriteManifest ==
    /\ \/ (writerPc = "pruned" /\ writerPendingKind = "snapshot")
       \/ (writerPc = "chunk_written" /\ writerPendingKind = "delta")
    /\ writerPc' = "manifest_written"
    /\ manifestSeq' = writerPendingSeq
    /\ manifestSnapSeq' = IF writerPendingKind = "snapshot" THEN writerPendingSeq ELSE manifestSnapSeq
    /\ manifestDeltas' = IF writerPendingKind = "snapshot"
                         THEN << >>
                         ELSE Append(manifestDeltas, writerPendingSeq)
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPendingSeq, writerPendingKind, writerPendingVal,
        writerReportedUpToDate,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* sync_push lines 494-528: SQLite transaction updating sync_published & sync_state
WriterCommitPublished ==
    /\ writerPc = "manifest_written"
    /\ writerPublished' = writerPendingVal
    /\ writerPc' = "idle"
    /\ writerPendingSeq' = 0
    /\ writerPendingKind' = "none"
    /\ writerPendingVal' = "none"
    /\ UNCHANGED <<
        writerLib, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* Process crash / kill between sync_push steps (leaves on-disk files/manifest as written)
WriterCrash ==
    /\ writerPc \in {"chunk_written", "pruned", "manifest_written"}
    /\ writerPc' = "idle"
    /\ writerPendingSeq' = 0
    /\ writerPendingKind' = "none"
    /\ writerPendingVal' = "none"
    /\ UNCHANGED <<
        writerLib, writerPublished, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* ---------------------------------------------------------------------------
\* iCloud FileProvider actions (APFS dataless eviction / download)
\* ---------------------------------------------------------------------------

ICloudEvict ==
    /\ \E s \in ActiveSeqs :
        /\ cloudFiles[s] = "present"
        /\ cloudFiles' = [cloudFiles EXCEPT ![s] = "dataless"]
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

ICloudMaterialize ==
    /\ \E s \in ActiveSeqs :
        /\ cloudFiles[s] = "dataless"
        /\ cloudFiles' = [cloudFiles EXCEPT ![s] = "present"]
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* ---------------------------------------------------------------------------
\* Reader actions (backend/photo_search/sync_store.py: _sync_pull_locked)
\* ---------------------------------------------------------------------------

\* _sync_pull_locked lines 754-844: reads manifest and verifies all planned chunks are present
ReaderVerifyAndStart ==
    /\ readerPc = "idle"
    /\ manifestSeq > 0
    /\ readerAppliedSeq < manifestSeq
    /\ LET plan == ReaderChunkPlan
       IN /\ Len(plan) > 0
          /\ AllPlanChunksPresent(plan)
          /\ readerPc' = "verified"
          /\ readerPlan' = plan
          /\ readerVerifiedSeqs' = { plan[i] : i \in 1..Len(plan) }
          /\ readerTargetSeq' = manifestSeq
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerAppliedUnverified
       >>

\* _sync_pull_locked lines 856-892: flush_batch commits asset rows in its own SQLite transaction.
\* For a snapshot chunk, search_fts & tombstone sweep are NOT updated until line 894.
ReaderFlushBatch ==
    /\ readerPc = "verified"
    /\ Len(readerPlan) > 0
    /\ LET s == Head(readerPlan)
       IN /\ cloudFiles[s] = "present"
          /\ readerLib' = chunkVal[s]
          /\ readerFtsSynced' = IF chunkKind[s] = "snapshot" THEN FALSE ELSE TRUE
          /\ readerPc' = "batch_committed"
          /\ readerAppliedUnverified' = (readerAppliedUnverified \/ ~(s \in readerVerifiedSeqs))
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerPlan, readerVerifiedSeqs, readerTargetSeq
       >>

\* _sync_pull_locked lines 894-933: separate SQLite transaction for snapshot tombstones + search_fts
ReaderFinishChunk ==
    /\ readerPc = "batch_committed"
    /\ Len(readerPlan) > 0
    /\ readerFtsSynced' = TRUE
    /\ readerPlan' = Tail(readerPlan)
    /\ readerPc' = IF Len(Tail(readerPlan)) > 0 THEN "verified" ELSE "chunks_applied"
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* _sync_pull_locked lines 940-955: final SQLite transaction updating sync_state["applied_seq"]
ReaderCommitAppliedSeq ==
    /\ readerPc = "chunks_applied"
    /\ readerAppliedSeq' = readerTargetSeq
    /\ readerPc' = "idle"
    /\ readerVerifiedSeqs' = {}
    /\ readerTargetSeq' = 0
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerLib, readerFtsSynced, readerPlan, readerAppliedUnverified
       >>

\* Reader process crash or mid-pull read failure (e.g. chunk pruned/evicted before gzip.open)
ReaderCrash ==
    /\ readerPc \in {"verified", "batch_committed", "chunks_applied"}
    /\ readerPc' = "idle"
    /\ readerPlan' = << >>
    /\ readerVerifiedSeqs' = {}
    /\ readerTargetSeq' = 0
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerAppliedUnverified
       >>

\* Terminal stutter step once bounded MaxSeq is reached and synced
Done ==
    /\ manifestSeq = MaxSeq
    /\ writerPc = "idle"
    /\ readerPc = "idle"
    /\ readerAppliedSeq = manifestSeq
    /\ UNCHANGED vars

Next ==
    \/ WriterEdit
    \/ WriterPushUpToDate
    \/ WriterWriteChunk
    \/ WriterPruneOldChunks
    \/ WriterWriteManifest
    \/ WriterCommitPublished
    \/ WriterCrash
    \/ ICloudEvict
    \/ ICloudMaterialize
    \/ ReaderVerifyAndStart
    \/ ReaderFlushBatch
    \/ ReaderFinishChunk
    \/ ReaderCommitAppliedSeq
    \/ ReaderCrash
    \/ Done

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Invariants (promises of sync_store.py)
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ writerLib \in Values
    /\ writerPublished \in Values
    /\ writerPc \in WriterPCs
    /\ manifestSeq \in 0..MaxSeq
    /\ readerAppliedSeq \in 0..MaxSeq
    /\ readerLib \in Values
    /\ readerFtsSynced \in BOOLEAN
    /\ readerPc \in ReaderPCs
    /\ readerAppliedUnverified \in BOOLEAN

\* P1: Verification gate holds — reader never mutates SQLite from an unverified/missing chunk.
NoUnverifiedChunkApplied ==
    ~readerAppliedUnverified

\* P2: When reader cleanly completes a pull up to manifestSeq, readerLib matches manifest.
SyncedReaderMatchesManifest ==
    (readerPc = "idle" /\ manifestSeq > 0 /\ readerAppliedSeq = manifestSeq)
        => (readerLib = ManifestEffectiveVal /\ readerFtsSynced)

\* P3: Every snapshot and delta referenced by manifest.json must still exist in the sync folder.
\*     (Guards _prune_old_chunks ordering vs manifest.json write at lines 441-492.)
ManifestReferencesExist ==
    manifestSeq > 0 =>
        /\ cloudFiles[manifestSnapSeq] # "absent"
        /\ \A i \in 1..Len(manifestDeltas) : cloudFiles[manifestDeltas[i]] # "absent"

\* P4: Writer must never report "up_to_date" when its DB diverges from the published manifest.
\*     (Guards crash window between manifest.json write at line 489 and sync_published commit at line 494.)
NoSilentDivergence ==
    writerReportedUpToDate => (writerLib = ManifestEffectiveVal)

\* P5: Reader SQLite must never expose a torn state to concurrent Photo Search readers:
\*     search_fts must stay in sync with assets, and visible assets must match applied_seq.
\*     (Guards multi-transaction apply across lines 860, 894, and 940.)
ReaderAtomicSQLiteView ==
    /\ readerFtsSynced
    /\ readerLib = AppliedEffectiveVal

====

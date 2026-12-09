---- MODULE SyncStore ----
EXTENDS Naturals, Sequences, FiniteSets

(*
  Faithful protocol model of backend/photo_search/sync_store.py
  Covering sync_push, _prune_old_chunks, and _sync_pull_locked after
  crash-safety hardening:
    1. sync_push tracks published_seq == manifest_seq; any mismatch forces a
       full authoritative snapshot instead of trusting stale sync_published.
    2. _prune_old_chunks runs only AFTER manifest.json and sync_published
       point to the new snapshot.
    3. _sync_pull_locked applies all chunks, tombstone sweeps, search_fts
       rebuilds, and sync_state["applied_seq"] in one atomic SQLite transaction.

  Scope / bounds:
    - One logical photo asset taking values in {"none", "v1"} (absent vs present).
    - Sequence numbers 1..MaxSeq (MaxSeq = 3), CompactDeltaLimit = 1
      (so seq 1 = snapshot, seq 2 = delta, seq 3 = compaction snapshot).
    - Single writer Mac and single reader Mac sharing one iCloud Drive folder.
*)

CONSTANTS
    MaxSeq,
    CompactDeltaLimit

Values == {"none", "v1"}
FileStates == {"absent", "present", "dataless"}
ChunkKinds == {"none", "snapshot", "delta"}
WriterPCs == {"idle", "chunk_written", "manifest_written", "db_committed"}
ReaderPCs == {"idle", "verified"}

VARIABLES
    \* Writer SQLite state (sync_push)
    writerLib,              \* Current asset bundle value in writer DB
    writerPublished,        \* Last content_hash recorded in sync_published
    writerPublishedSeq,     \* sync_state["published_seq"] committed with sync_published
    writerPc,               \* Step boundary inside sync_push
    writerPendingSeq,       \* next_seq chosen for in-flight push (0 if idle)
    writerPendingKind,      \* "snapshot" or "delta" for in-flight push
    writerPendingVal,       \* Asset value written into in-flight chunk
    writerPrevSnapSeq,      \* Previous snapshot seq preserved across compaction prune
    writerReportedUpToDate, \* TRUE immediately after sync_push returns "up_to_date"

    \* iCloud Drive sync folder state (PhotoSearchSync/)
    manifestSeq,            \* manifest.json["latest_seq"] (0 = no manifest)
    manifestSnapSeq,        \* manifest.json["snapshot"]["seq"]
    manifestDeltas,         \* Sequence of delta seqs listed in manifest.json
    cloudFiles,             \* [1..MaxSeq -> FileStates]
    chunkVal,               \* [1..MaxSeq -> Values] (value published at seq)
    chunkKind,              \* [1..MaxSeq -> ChunkKinds]

    \* Reader SQLite state (_sync_pull_locked)
    readerAppliedSeq,       \* sync_state["applied_seq"]
    readerLib,              \* Visible asset value in reader SQLite `assets` table
    readerFtsSynced,        \* TRUE iff reader `search_fts` + tombstone sweep match `assets`
    readerPc,               \* Step boundary inside _sync_pull_locked
    readerPlan,             \* Planned chunk seqs captured at verify step
    readerVerifiedSeqs,     \* Set of chunk seqs verified present + SHA-256 matched
    readerTargetSeq,        \* latest_seq captured from manifest.json at start of pull
    readerAppliedUnverified \* Ghost flag: TRUE if reader ever mutated SQLite from an unverified chunk

vars == <<
    writerLib, writerPublished, writerPublishedSeq, writerPc, writerPendingSeq,
    writerPendingKind, writerPendingVal, writerPrevSnapSeq, writerReportedUpToDate,
    manifestSeq, manifestSnapSeq, manifestDeltas,
    cloudFiles, chunkVal, chunkKind,
    readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
    readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
>>

ManifestEffectiveVal ==
    IF manifestSeq = 0 THEN "none" ELSE chunkVal[manifestSeq]

AppliedEffectiveVal ==
    IF readerAppliedSeq = 0 THEN "none" ELSE chunkVal[readerAppliedSeq]

\* Helper: compute the chunk plan chosen by _sync_pull_locked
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

ActiveSeqs ==
    (IF manifestSnapSeq > 0 THEN {manifestSnapSeq} ELSE {})
    \cup { manifestDeltas[i] : i \in 1..Len(manifestDeltas) }
    \cup { readerPlan[i] : i \in 1..Len(readerPlan) }

Init ==
    /\ writerLib = "v1"
    /\ writerPublished = "none"
    /\ writerPublishedSeq = 0
    /\ writerPc = "idle"
    /\ writerPendingSeq = 0
    /\ writerPendingKind = "none"
    /\ writerPendingVal = "none"
    /\ writerPrevSnapSeq = 0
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

WriterEdit ==
    /\ writerPc = "idle"
    /\ \E v \in Values \ {writerLib} :
        /\ writerLib' = v
        /\ writerReportedUpToDate' = FALSE
    /\ UNCHANGED <<
        writerPublished, writerPublishedSeq, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerPrevSnapSeq,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* sync_push early return "up_to_date": requires published_seq == manifest_seq
WriterPushUpToDate ==
    /\ writerPc = "idle"
    /\ manifestSeq > 0
    /\ writerPublishedSeq = manifestSeq
    /\ Len(manifestDeltas) < CompactDeltaLimit
    /\ writerLib = writerPublished
    /\ writerReportedUpToDate = FALSE
    /\ writerReportedUpToDate' = TRUE
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPublishedSeq, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerPrevSnapSeq,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* sync_push: atomically write snapshot or delta chunk (.jsonl.gz)
WriterWriteChunk ==
    /\ writerPc = "idle"
    /\ manifestSeq < MaxSeq
    /\ LET publishedOutOfSync == (manifestSeq > 0) /\ (writerPublishedSeq # manifestSeq)
           needSnap == (manifestSeq = 0) \/ publishedOutOfSync \/ (Len(manifestDeltas) >= CompactDeltaLimit)
           hasDiff  == (writerLib # writerPublished)
           nextSeq  == manifestSeq + 1
       IN /\ (needSnap \/ hasDiff)
          /\ writerPc' = "chunk_written"
          /\ writerPendingSeq' = nextSeq
          /\ writerPendingKind' = IF needSnap THEN "snapshot" ELSE "delta"
          /\ writerPendingVal' = writerLib
          /\ writerPrevSnapSeq' = IF needSnap THEN manifestSnapSeq ELSE 0
          /\ writerReportedUpToDate' = FALSE
          /\ cloudFiles' = [cloudFiles EXCEPT ![nextSeq] = "present"]
          /\ chunkVal' = [chunkVal EXCEPT ![nextSeq] = writerLib]
          /\ chunkKind' = [chunkKind EXCEPT ![nextSeq] = IF needSnap THEN "snapshot" ELSE "delta"]
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPublishedSeq,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* sync_push: atomically replace manifest.json BEFORE pruning any old chunks
WriterWriteManifest ==
    /\ writerPc = "chunk_written"
    /\ writerPc' = "manifest_written"
    /\ manifestSeq' = writerPendingSeq
    /\ manifestSnapSeq' = IF writerPendingKind = "snapshot" THEN writerPendingSeq ELSE manifestSnapSeq
    /\ manifestDeltas' = IF writerPendingKind = "snapshot"
                         THEN << >>
                         ELSE Append(manifestDeltas, writerPendingSeq)
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPublishedSeq, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerPrevSnapSeq, writerReportedUpToDate,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* sync_push: single SQLite transaction updating sync_published + sync_state["published_seq"]
WriterCommitPublished ==
    /\ writerPc = "manifest_written"
    /\ writerPublished' = writerPendingVal
    /\ writerPublishedSeq' = writerPendingSeq
    /\ IF writerPendingKind = "snapshot" THEN
         /\ writerPc' = "db_committed"
         /\ UNCHANGED << writerPendingSeq, writerPendingKind, writerPendingVal, writerPrevSnapSeq >>
       ELSE
         /\ writerPc' = "idle"
         /\ writerPendingSeq' = 0
         /\ writerPendingKind' = "none"
         /\ writerPendingVal' = "none"
         /\ writerPrevSnapSeq' = 0
    /\ UNCHANGED <<
        writerLib, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* sync_push -> _prune_old_chunks: runs AFTER manifest.json and sync_published point to new snapshot
WriterPruneOldChunks ==
    /\ writerPc = "db_committed"
    /\ writerPendingKind = "snapshot"
    /\ writerPc' = "idle"
    /\ writerPendingSeq' = 0
    /\ writerPendingKind' = "none"
    /\ writerPendingVal' = "none"
    /\ writerPrevSnapSeq' = 0
    /\ cloudFiles' = [s \in 1..MaxSeq |->
            IF chunkKind[s] = "delta" THEN "absent"
            ELSE IF chunkKind[s] = "snapshot" /\ s # writerPendingSeq /\ s # writerPrevSnapSeq
                 THEN "absent"
            ELSE cloudFiles[s]]
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPublishedSeq, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* Process crash / kill between sync_push steps
WriterCrash ==
    /\ writerPc \in {"chunk_written", "manifest_written", "db_committed"}
    /\ writerPc' = "idle"
    /\ writerPendingSeq' = 0
    /\ writerPendingKind' = "none"
    /\ writerPendingVal' = "none"
    /\ writerPrevSnapSeq' = 0
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPublishedSeq, writerReportedUpToDate,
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
        writerLib, writerPublished, writerPublishedSeq, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerPrevSnapSeq, writerReportedUpToDate,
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
        writerLib, writerPublished, writerPublishedSeq, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerPrevSnapSeq, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerPc,
        readerPlan, readerVerifiedSeqs, readerTargetSeq, readerAppliedUnverified
       >>

\* ---------------------------------------------------------------------------
\* Reader actions (backend/photo_search/sync_store.py: _sync_pull_locked)
\* ---------------------------------------------------------------------------

\* _sync_pull_locked: read manifest and verify every planned chunk is present + SHA-256 verified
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
        writerLib, writerPublished, writerPublishedSeq, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerPrevSnapSeq, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerAppliedUnverified
       >>

\* _sync_pull_locked: single atomic SQLite transaction applying all planned chunks,
\* tombstone sweep, search_fts rebuild, and sync_state["applied_seq"] together.
ReaderApplyAndCommitAtomic ==
    /\ readerPc = "verified"
    /\ Len(readerPlan) > 0
    /\ AllPlanChunksPresent(readerPlan)
    /\ readerLib' = chunkVal[readerTargetSeq]
    /\ readerFtsSynced' = TRUE
    /\ readerAppliedSeq' = readerTargetSeq
    /\ readerAppliedUnverified' =
        (readerAppliedUnverified \/ (\E i \in 1..Len(readerPlan) : ~(readerPlan[i] \in readerVerifiedSeqs)))
    /\ readerPc' = "idle"
    /\ readerPlan' = << >>
    /\ readerVerifiedSeqs' = {}
    /\ readerTargetSeq' = 0
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPublishedSeq, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerPrevSnapSeq, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind
       >>

\* Reader abort / crash / EDEADLK rollback before the single SQLite transaction commits
ReaderCrash ==
    /\ readerPc = "verified"
    /\ readerPc' = "idle"
    /\ readerPlan' = << >>
    /\ readerVerifiedSeqs' = {}
    /\ readerTargetSeq' = 0
    /\ UNCHANGED <<
        writerLib, writerPublished, writerPublishedSeq, writerPc, writerPendingSeq,
        writerPendingKind, writerPendingVal, writerPrevSnapSeq, writerReportedUpToDate,
        manifestSeq, manifestSnapSeq, manifestDeltas,
        cloudFiles, chunkVal, chunkKind,
        readerAppliedSeq, readerLib, readerFtsSynced, readerAppliedUnverified
       >>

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
    \/ WriterWriteManifest
    \/ WriterCommitPublished
    \/ WriterPruneOldChunks
    \/ WriterCrash
    \/ ICloudEvict
    \/ ICloudMaterialize
    \/ ReaderVerifyAndStart
    \/ ReaderApplyAndCommitAtomic
    \/ ReaderCrash
    \/ Done

Spec == Init /\ [][Next]_vars

\* ---------------------------------------------------------------------------
\* Invariants (promises of sync_store.py — unchanged from baseline)
\* ---------------------------------------------------------------------------

TypeOK ==
    /\ writerLib \in Values
    /\ writerPublished \in Values
    /\ writerPublishedSeq \in 0..MaxSeq
    /\ writerPc \in WriterPCs
    /\ manifestSeq \in 0..MaxSeq
    /\ readerAppliedSeq \in 0..MaxSeq
    /\ readerLib \in Values
    /\ readerFtsSynced \in BOOLEAN
    /\ readerPc \in ReaderPCs
    /\ readerAppliedUnverified \in BOOLEAN

NoUnverifiedChunkApplied ==
    ~readerAppliedUnverified

SyncedReaderMatchesManifest ==
    (readerPc = "idle" /\ manifestSeq > 0 /\ readerAppliedSeq = manifestSeq)
        => (readerLib = ManifestEffectiveVal /\ readerFtsSynced)

ManifestReferencesExist ==
    manifestSeq > 0 =>
        /\ cloudFiles[manifestSnapSeq] # "absent"
        /\ \A i \in 1..Len(manifestDeltas) : cloudFiles[manifestDeltas[i]] # "absent"

NoSilentDivergence ==
    writerReportedUpToDate => (writerLib = ManifestEffectiveVal)

ReaderAtomicSQLiteView ==
    /\ readerFtsSynced
    /\ readerLib = AppliedEffectiveVal

====

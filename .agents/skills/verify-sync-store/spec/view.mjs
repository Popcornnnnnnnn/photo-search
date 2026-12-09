export const title = "Multi-Mac iCloud Sync Protocol (sync_store.py)";

export const state = (v) => ({
  Writer:
    v.writerPc === "idle"
      ? v.writerReportedUpToDate
        ? `Idle (up_to_date, lib=${v.writerLib})`
        : `Idle (lib=${v.writerLib})`
      : v.writerPc === "chunk_written"
        ? `Wrote ${v.writerPendingKind} seq ${v.writerPendingSeq}`
        : v.writerPc === "pruned"
          ? `Pruned deltas before manifest seq ${v.writerPendingSeq}`
          : `Wrote manifest seq ${v.writerPendingSeq} (DB uncommitted)`,
  Reader:
    v.readerPc === "idle"
      ? `Idle (applied=seq ${v.readerAppliedSeq}, lib=${v.readerLib}${v.readerFtsSynced ? "" : ", FTS stale"})`
      : v.readerPc === "verified"
        ? `Verified chunks -> seq ${v.readerTargetSeq}`
        : v.readerPc === "batch_committed"
          ? `Committed batch (FTS ${v.readerFtsSynced ? "ok" : "stale"})`
          : `Chunks applied, seq uncommitted`,
});

export const step = (action, from, to) => {
  switch (action) {
    case "WriterEdit":
      return `writer library changes ${from.writerLib} -> ${to.writerLib}`;
    case "WriterPushUpToDate": {
      const mval = to.manifestSeq === 0 ? "none" : to.chunkVal[to.manifestSeq];
      return `sync_push returns up_to_date (manifest=${mval})`;
    }
    case "WriterWriteChunk":
      return `sync_push writes ${to.writerPendingKind} seq ${to.writerPendingSeq} (${to.writerPendingVal})`;
    case "WriterPruneOldChunks":
      return `sync_push prunes all deltas before manifest seq ${to.writerPendingSeq}`;
    case "WriterWriteManifest":
      return `sync_push atomically writes manifest.json (seq ${to.manifestSeq})`;
    case "WriterCommitPublished":
      return `sync_push commits sync_published (${to.writerPublished})`;
    case "WriterCrash":
      return `writer process crashes mid-push`;
    case "ICloudEvict":
      return `iCloud evicts a local chunk to dataless`;
    case "ICloudMaterialize":
      return `iCloud downloads a dataless chunk`;
    case "ReaderVerifyAndStart":
      return `sync_pull verifies all chunks for seq ${to.readerTargetSeq}`;
    case "ReaderFlushBatch":
      return `sync_pull commits asset batch (${to.readerLib})`;
    case "ReaderFinishChunk":
      return `sync_pull rebuilds FTS and finishes chunk`;
    case "ReaderCommitAppliedSeq":
      return `sync_pull commits applied_seq=seq ${to.readerAppliedSeq}`;
    case "ReaderCrash":
      return `reader crashes or fails mid-pull`;
    case "Done":
      return null;
    default:
      return action;
  }
};

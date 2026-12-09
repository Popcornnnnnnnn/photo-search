export const title = "Multi-Mac iCloud Sync Protocol (sync_store.py)";

export const state = (v) => ({
  Writer:
    v.writerPc === "idle"
      ? v.writerReportedUpToDate
        ? `Idle (up_to_date, lib=${v.writerLib})`
        : `Idle (lib=${v.writerLib})`
      : v.writerPc === "chunk_written"
        ? `Wrote ${v.writerPendingKind} seq ${v.writerPendingSeq}`
        : v.writerPc === "manifest_written"
          ? `Wrote manifest seq ${v.writerPendingSeq} (DB uncommitted)`
          : `Committed DB seq ${v.writerPendingSeq} (ready to prune)`,
  Reader:
    v.readerPc === "idle"
      ? `Idle (applied=seq ${v.readerAppliedSeq}, lib=${v.readerLib})`
      : `Verified chunks -> seq ${v.readerTargetSeq}`,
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
    case "WriterWriteManifest":
      return `sync_push atomically writes manifest.json (seq ${to.manifestSeq})`;
    case "WriterCommitPublished":
      return `sync_push commits sync_published + published_seq=${to.writerPublishedSeq}`;
    case "WriterPruneOldChunks":
      return `sync_push prunes compacted deltas after manifest + DB commit`;
    case "WriterCrash":
      return `writer process crashes mid-push`;
    case "ICloudEvict":
      return `iCloud evicts a local chunk to dataless`;
    case "ICloudMaterialize":
      return `iCloud downloads a dataless chunk`;
    case "ReaderVerifyAndStart":
      return `sync_pull verifies all chunks for seq ${to.readerTargetSeq}`;
    case "ReaderApplyAndCommitAtomic":
      return `sync_pull atomically commits chunks + FTS + applied_seq=${to.readerAppliedSeq}`;
    case "ReaderCrash":
      return `reader rolls back or aborts mid-pull`;
    case "Done":
      return null;
    default:
      return action;
  }
};

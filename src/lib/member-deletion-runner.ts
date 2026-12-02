// The protocol has no environment access and can be tested with fake adapters.
export type DeletionTarget = { id: string; kind: "storage" | "auth"; bucket: string; target: string };
export type DeletionAdapter = {
  renew(): Promise<void>; database(): Promise<void>; targets(): Promise<DeletionTarget[]>;
  remove(target: DeletionTarget): Promise<void>; acknowledge(target: DeletionTarget): Promise<void>;
  finish(): Promise<void>; pause(error: { code: string; message: string; step: string }): Promise<void>;
};
export async function runMemberDeletionBatch(adapter: DeletionAdapter, maxTargets = 1, shouldYield: () => boolean = () => false) {
  let step = "database";
  try {
    await adapter.renew();
    await adapter.database(); // Idempotent SQL phase.
    const pending = await adapter.targets();
    let processed = 0;
    for (const target of pending.slice(0, maxTargets)) {
      if (shouldYield()) break;
      step = target.kind;
      await adapter.renew();
      await adapter.remove(target); // Accept an already absent target.
      await adapter.acknowledge(target); // SQL verifies actual absence.
      processed++;
    }
    if (pending.length > processed) {
      await adapter.pause({ code: "CONTINUE_REQUIRED", message: "Étape enregistrée. Poursuivez les cibles restantes.", step });
      return "paused" as const;
    }
    step = "verification";
    await adapter.renew();
    await adapter.finish();
    return "completed" as const;
  } catch (error) {
    const detail = error as { code?: unknown; message?: unknown };
    await adapter.pause({ code: typeof detail?.code === "string" ? detail.code : "DELETION_STEP_FAILED",
      message: typeof detail?.message === "string" ? detail.message : "Erreur technique inconnue", step });
    return "failed" as const;
  }
}

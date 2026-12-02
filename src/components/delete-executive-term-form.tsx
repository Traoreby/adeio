"use client";

import { useState } from "react";
import { deleteExecutiveTermAction } from "@/app/admin/actions";

export function DeleteExecutiveTermForm({ termId, title }: { termId: string; title: string }) {
  const [reason, setReason] = useState("");
  return <form action={deleteExecutiveTermAction} className="executive-term-delete-form"
    onSubmit={(event) => { if (!window.confirm(`Supprimer le mandat ${title} ? Les affectations seront supprimées. Tout plan vide sera détaché et conservé. Un mandat avec des échéances ou un historique financier sera protégé.`)) event.preventDefault(); }}>
    <input type="hidden" name="term_id" value={termId} />
    <label>Motif de suppression (10 caractères minimum)
      <input name="reason" required minLength={10} maxLength={1000} value={reason} onChange={(event) => setReason(event.target.value)} />
    </label>
    <button className="text-action danger-action" type="submit" disabled={reason.trim().length < 10}>Supprimer le mandat</button>
  </form>;
}

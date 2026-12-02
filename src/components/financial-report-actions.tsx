"use client";

import Link from "next/link";
import { useState, type FormEvent } from "react";
import { ArchiveRestore, RefreshCw, Trash2 } from "lucide-react";
import {
  deleteFinancialReportAction,
  republishFinancialReportAction,
  withdrawFinancialReportAction,
} from "@/app/gestion-financiere/actions";

type Props = { reportId: string; status: string };

export function FinancialReportActions({ reportId, status }: Props) {
  const [reason, setReason] = useState("");
  const isPublished = status === "published";
  const isWithdrawn = status === "withdrawn";
  const canWithdraw = isPublished;
  const canRepublish = isWithdrawn;

  function confirm(event: FormEvent<HTMLFormElement>, action: "withdraw" | "republish" | "delete") {
    const details = action === "withdraw"
      ? "Le bilan sera retiré. Les membres ne le verront plus. Vous pourrez le republier ensuite."
      : action === "republish"
        ? "Le bilan redeviendra visible par les membres."
        : "Le bilan sera supprimé définitivement. Une version antérieure ne peut être supprimée tant qu’une version suivante existe.";
    if (!window.confirm(`${details}\n\nConfirmer cette action ?`)) event.preventDefault();
  }

  return <div className="financial-report-management-actions">
    {isPublished && <Link className="button-secondary financial-report-action-button" href={`/gestion-financiere/bilans/${reportId}?mode=remplacer`}><RefreshCw size={16} /> Remplacer par une nouvelle version</Link>}
    {canWithdraw && <details className="financial-report-action-panel">
      <summary className="button-secondary financial-report-action-button"><ArchiveRestore size={16} /> Retirer pour correction</summary>
      <form action={withdrawFinancialReportAction} onSubmit={(event) => confirm(event, "withdraw")}>
        <input type="hidden" name="report_id" value={reportId} />
        <label>Motif du retrait (10 caractères minimum)<textarea name="reason" required minLength={10} maxLength={1000} value={reason} onChange={(event) => setReason(event.target.value)} /></label>
        <button className="button-primary financial-report-action-button" type="submit" disabled={reason.trim().length < 10}>Retirer le bilan</button>
      </form>
    </details>}
    {canRepublish && <details className="financial-report-action-panel">
      <summary className="button-secondary financial-report-action-button"><ArchiveRestore size={16} /> Republier</summary>
      <form action={republishFinancialReportAction} onSubmit={(event) => confirm(event, "republish")}>
        <input type="hidden" name="report_id" value={reportId} />
        <label>Motif de republication (10 caractères minimum)<textarea name="reason" required minLength={10} maxLength={1000} value={reason} onChange={(event) => setReason(event.target.value)} /></label>
        <button className="button-primary financial-report-action-button" type="submit" disabled={reason.trim().length < 10}>Republier le bilan</button>
      </form>
    </details>}
    <details className="financial-report-action-panel">
      <summary className="button-danger financial-report-action-button"><Trash2 size={16} /> Supprimer</summary>
      <form action={deleteFinancialReportAction} onSubmit={(event) => confirm(event, "delete")}>
        <input type="hidden" name="report_id" value={reportId} />
        <label>Motif de suppression (10 caractères minimum)<textarea name="reason" required minLength={10} maxLength={1000} value={reason} onChange={(event) => setReason(event.target.value)} /></label>
        <button className="button-danger financial-report-action-button" type="submit" disabled={reason.trim().length < 10}>Supprimer définitivement</button>
      </form>
    </details>
  </div>;
}
